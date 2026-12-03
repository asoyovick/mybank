BEGIN;

-- Roles are cluster-wide, so create them only if missing. No passwords live in
-- migrations; operators enable LOGIN per environment.
DO $$
DECLARE r TEXT;
BEGIN
    FOREACH r IN ARRAY ARRAY['mybank_app', 'mybank_readonly'] LOOP
        BEGIN
            EXECUTE format('CREATE ROLE %I NOLOGIN', r);
        EXCEPTION WHEN duplicate_object OR unique_violation THEN
            NULL;
        END;
        IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = r
                    AND (rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls)) THEN
            RAISE EXCEPTION 'role % has elevated attributes; refusing to grant', r;
        END IF;
    END LOOP;
END $$;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO mybank_app, mybank_readonly;

REVOKE ALL ON customers, accounts, transactions, ledger_entries, audit_log
    FROM PUBLIC, mybank_app, mybank_readonly;

GRANT SELECT ON customers, accounts, transactions, ledger_entries, audit_log TO mybank_app;
GRANT INSERT ON customers, accounts, transactions, ledger_entries, audit_log TO mybank_app;
GRANT UPDATE (full_name, national_id, kyc_status) ON customers TO mybank_app;
-- Also what permits SELECT ... FOR UPDATE on these two tables.
GRANT UPDATE (status) ON accounts, transactions TO mybank_app;
GRANT USAGE ON SEQUENCE customers_id_seq, accounts_id_seq, transactions_id_seq,
    ledger_entries_id_seq, audit_log_id_seq TO mybank_app;

-- Reporting role: no access to national_id.
GRANT SELECT (id, external_ref, full_name, date_of_birth, kyc_status, created_at)
    ON customers TO mybank_readonly;
GRANT SELECT ON accounts, transactions, ledger_entries, audit_log TO mybank_readonly;

REVOKE ALL ON FUNCTION apply_ledger_entry(), check_transaction_consistency() FROM PUBLIC;

COMMIT;
