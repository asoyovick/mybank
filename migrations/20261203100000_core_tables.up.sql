BEGIN;

-- Money is stored as integer minor units (README 4.1).
CREATE TABLE customers (
    id            BIGSERIAL PRIMARY KEY,
    external_ref  UUID        NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    full_name     TEXT        NOT NULL CHECK (btrim(full_name) <> ''),
    date_of_birth DATE        NOT NULL,
    national_id   TEXT        NOT NULL CHECK (btrim(national_id) <> ''), -- encrypted by the application
    kyc_status    TEXT        NOT NULL DEFAULT 'pending'
                  CHECK (kyc_status IN ('pending', 'verified', 'rejected', 'review')),
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE accounts (
    id            BIGSERIAL PRIMARY KEY,
    customer_id   BIGINT      REFERENCES customers (id),
    account_no    TEXT        NOT NULL UNIQUE CHECK (btrim(account_no) <> ''),
    currency      CHAR(3)     NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
    type          TEXT        NOT NULL CHECK (type IN ('savings', 'current', 'internal')),
    status        TEXT        NOT NULL DEFAULT 'active'
                  CHECK (status IN ('active', 'frozen', 'dormant', 'closed')),
    balance_minor BIGINT      NOT NULL DEFAULT 0, -- maintained by the ledger trigger: credits - debits
    version       BIGINT      NOT NULL DEFAULT 0,
    opened_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT accounts_owner CHECK ((type = 'internal') = (customer_id IS NULL)),
    CONSTRAINT accounts_no_overdraft CHECK (type = 'internal' OR balance_minor >= 0),
    CONSTRAINT accounts_closed_is_empty CHECK (status <> 'closed' OR balance_minor = 0),
    UNIQUE (id, currency) -- target for the ledger's currency-matching foreign key
);
CREATE INDEX accounts_customer_id_idx ON accounts (customer_id);

CREATE TABLE transactions (
    id              BIGSERIAL PRIMARY KEY,
    idempotency_key TEXT        NOT NULL UNIQUE CHECK (btrim(idempotency_key) <> ''),
    kind            TEXT        NOT NULL
                    CHECK (kind IN ('deposit', 'withdrawal', 'transfer', 'reversal', 'fee')),
    status          TEXT        NOT NULL DEFAULT 'pending'
                    CHECK (status IN ('pending', 'posted', 'failed', 'reversed')),
    reference       TEXT,
    reverses_id     BIGINT      REFERENCES transactions (id),
    initiated_by    BIGINT, -- user id; foreign key arrives with the users table (MB-015)
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT transactions_reversal_link CHECK ((kind = 'reversal') = (reverses_id IS NOT NULL)),
    CONSTRAINT transactions_not_self_reversal CHECK (reverses_id <> id)
);
-- A transaction can have only one live reversal.
CREATE UNIQUE INDEX transactions_one_reversal_idx
    ON transactions (reverses_id) WHERE status <> 'failed';

CREATE TABLE ledger_entries (
    id             BIGSERIAL PRIMARY KEY,
    transaction_id BIGINT      NOT NULL REFERENCES transactions (id),
    account_id     BIGINT      NOT NULL,
    direction      TEXT        NOT NULL CHECK (direction IN ('debit', 'credit')),
    amount_minor   BIGINT      NOT NULL CHECK (amount_minor > 0),
    currency       CHAR(3)     NOT NULL,
    balance_after  BIGINT      NOT NULL, -- set by the ledger trigger
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    FOREIGN KEY (account_id, currency) REFERENCES accounts (id, currency)
);
CREATE INDEX ledger_entries_transaction_id_idx ON ledger_entries (transaction_id);
CREATE INDEX ledger_entries_account_id_idx ON ledger_entries (account_id, id);

CREATE TABLE audit_log (
    id         BIGSERIAL PRIMARY KEY,
    actor_id   BIGINT,
    actor_role TEXT,
    action     TEXT        NOT NULL CHECK (btrim(action) <> ''),
    entity     TEXT        NOT NULL CHECK (btrim(entity) <> ''),
    entity_id  TEXT,
    request_id TEXT,
    ip_address INET,
    details    JSONB,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX audit_log_entity_idx ON audit_log (entity, entity_id);

COMMIT;
