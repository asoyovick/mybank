BEGIN;

-- Rows in these tables can never be removed, and some can never change.
CREATE FUNCTION forbid_mutation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% is not allowed on %', TG_OP, TG_TABLE_NAME
        USING ERRCODE = 'restrict_violation';
END $$;

CREATE TRIGGER ledger_entries_immutable BEFORE UPDATE OR DELETE ON ledger_entries
    FOR EACH ROW EXECUTE FUNCTION forbid_mutation();
CREATE TRIGGER audit_log_immutable BEFORE UPDATE OR DELETE ON audit_log
    FOR EACH ROW EXECUTE FUNCTION forbid_mutation();
CREATE TRIGGER customers_no_delete BEFORE DELETE ON customers
    FOR EACH ROW EXECUTE FUNCTION forbid_mutation();
CREATE TRIGGER accounts_no_delete BEFORE DELETE ON accounts
    FOR EACH ROW EXECUTE FUNCTION forbid_mutation();
CREATE TRIGGER transactions_no_delete BEFORE DELETE ON transactions
    FOR EACH ROW EXECUTE FUNCTION forbid_mutation();

CREATE TRIGGER customers_no_truncate BEFORE TRUNCATE ON customers
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_mutation();
CREATE TRIGGER accounts_no_truncate BEFORE TRUNCATE ON accounts
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_mutation();
CREATE TRIGGER transactions_no_truncate BEFORE TRUNCATE ON transactions
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_mutation();
CREATE TRIGGER ledger_entries_no_truncate BEFORE TRUNCATE ON ledger_entries
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_mutation();
CREATE TRIGGER audit_log_no_truncate BEFORE TRUNCATE ON audit_log
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_mutation();

-- Timestamps come from the server, so records cannot be backdated.
CREATE FUNCTION stamp_created_at() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.created_at := now();
    RETURN NEW;
END $$;
CREATE TRIGGER audit_log_stamp BEFORE INSERT ON audit_log
    FOR EACH ROW EXECUTE FUNCTION stamp_created_at();

CREATE FUNCTION guard_account() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.balance_minor <> 0 OR NEW.version <> 0 THEN
            RAISE EXCEPTION 'new accounts must start with zero balance and version'
                USING ERRCODE = 'check_violation';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.customer_id, NEW.account_no, NEW.currency, NEW.type, NEW.opened_at)
       IS DISTINCT FROM
       (OLD.id, OLD.customer_id, OLD.account_no, OLD.currency, OLD.type, OLD.opened_at) THEN
        RAISE EXCEPTION 'account identity columns are immutable'
            USING ERRCODE = 'restrict_violation';
    END IF;
    IF OLD.status = 'closed' AND NEW.status <> 'closed' THEN
        RAISE EXCEPTION 'a closed account cannot be reopened'
            USING ERRCODE = 'check_violation';
    END IF;
    NEW.version := OLD.version + 1;
    RETURN NEW;
END $$;
CREATE TRIGGER accounts_guard BEFORE INSERT OR UPDATE ON accounts
    FOR EACH ROW EXECUTE FUNCTION guard_account();

-- Lifecycle: pending -> posted | failed, posted -> reversed. Nothing else changes.
CREATE FUNCTION guard_transaction() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'pending' THEN
            RAISE EXCEPTION 'transactions must be created as pending'
                USING ERRCODE = 'check_violation';
        END IF;
        NEW.created_at := now();
        RETURN NEW;
    END IF;
    IF (to_jsonb(NEW) - 'status') IS DISTINCT FROM (to_jsonb(OLD) - 'status') THEN
        RAISE EXCEPTION 'only the status of a transaction can change'
            USING ERRCODE = 'restrict_violation';
    END IF;
    IF NOT ((OLD.status = 'pending' AND NEW.status IN ('posted', 'failed'))
         OR (OLD.status = 'posted' AND NEW.status = 'reversed')) THEN
        RAISE EXCEPTION 'invalid transaction status change: % -> %', OLD.status, NEW.status
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER transactions_guard BEFORE INSERT OR UPDATE ON transactions
    FOR EACH ROW EXECUTE FUNCTION guard_transaction();

-- Applies each new entry to the cached balance. SECURITY DEFINER lets the
-- application post entries without holding UPDATE on accounts.balance_minor.
CREATE FUNCTION apply_ledger_entry() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    txn_status     TEXT;
    account_status TEXT;
BEGIN
    -- Locking the parent stops entries being appended while it is being posted.
    SELECT status INTO txn_status FROM public.transactions
     WHERE id = NEW.transaction_id FOR UPDATE;
    IF txn_status IS DISTINCT FROM 'pending' THEN
        RAISE EXCEPTION 'entries can only be added to a pending transaction'
            USING ERRCODE = 'check_violation';
    END IF;

    SELECT status INTO account_status FROM public.accounts
     WHERE id = NEW.account_id FOR UPDATE;
    IF account_status = 'closed'
       OR (account_status <> 'active' AND NEW.direction = 'debit') THEN
        RAISE EXCEPTION 'account % is %; % not allowed', NEW.account_id, account_status, NEW.direction
            USING ERRCODE = 'check_violation';
    END IF;

    UPDATE public.accounts
       SET balance_minor = balance_minor
           + CASE NEW.direction WHEN 'credit' THEN NEW.amount_minor ELSE -NEW.amount_minor END
     WHERE id = NEW.account_id AND currency = NEW.currency
    RETURNING balance_minor INTO NEW.balance_after;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'no account % with currency %', NEW.account_id, NEW.currency
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    NEW.created_at := now();
    RETURN NEW;
END $$;
CREATE TRIGGER ledger_entries_apply BEFORE INSERT ON ledger_entries
    FOR EACH ROW EXECUTE FUNCTION apply_ledger_entry();

-- Runs at COMMIT, once the whole unit of work is visible.
CREATE FUNCTION check_transaction_consistency() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    txn_id BIGINT;
    txn    public.transactions%ROWTYPE;
    n      BIGINT;
BEGIN
    IF TG_TABLE_NAME = 'ledger_entries' THEN
        txn_id := NEW.transaction_id;
    ELSE
        txn_id := NEW.id;
    END IF;
    SELECT * INTO txn FROM public.transactions WHERE id = txn_id;
    SELECT count(*) INTO n FROM public.ledger_entries WHERE transaction_id = txn_id;

    IF txn.status IN ('pending', 'failed') THEN
        IF n <> 0 THEN
            RAISE EXCEPTION 'transaction % is % but has ledger entries', txn_id, txn.status
                USING ERRCODE = 'check_violation';
        END IF;
        RETURN NULL;
    END IF;

    IF n < 2 OR EXISTS (
        SELECT 1 FROM public.ledger_entries WHERE transaction_id = txn_id
         GROUP BY currency
        HAVING sum(CASE direction WHEN 'debit' THEN amount_minor ELSE -amount_minor END) <> 0
    ) THEN
        RAISE EXCEPTION 'transaction % does not balance', txn_id
            USING ERRCODE = 'check_violation';
    END IF;

    IF txn.status = 'reversed' AND NOT EXISTS (
        SELECT 1 FROM public.transactions
         WHERE reverses_id = txn_id AND status IN ('posted', 'reversed')
    ) THEN
        RAISE EXCEPTION 'transaction % is marked reversed without a posted reversal', txn_id
            USING ERRCODE = 'check_violation';
    END IF;

    IF txn.kind = 'reversal' THEN
        IF NOT EXISTS (
            SELECT 1 FROM public.transactions
             WHERE id = txn.reverses_id AND status = 'reversed' AND kind <> 'reversal'
        ) THEN
            RAISE EXCEPTION 'reversal % requires a non-reversal original marked reversed', txn_id
                USING ERRCODE = 'check_violation';
        END IF;
        -- Net effect per account and currency of original plus reversal must be zero.
        IF EXISTS (
            SELECT 1 FROM public.ledger_entries
             WHERE transaction_id IN (txn_id, txn.reverses_id)
             GROUP BY account_id, currency
            HAVING sum(CASE direction WHEN 'debit' THEN amount_minor ELSE -amount_minor END) <> 0
        ) THEN
            RAISE EXCEPTION 'reversal % does not mirror transaction %', txn_id, txn.reverses_id
                USING ERRCODE = 'check_violation';
        END IF;
    END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER transactions_consistent AFTER INSERT OR UPDATE ON transactions
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION check_transaction_consistency();
CREATE CONSTRAINT TRIGGER ledger_entries_consistent AFTER INSERT ON ledger_entries
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION check_transaction_consistency();

COMMIT;
