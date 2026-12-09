BEGIN;
-- The roles themselves are kept: other databases in the cluster may use them.
REVOKE ALL ON customers, accounts, transactions, ledger_entries, audit_log
    FROM mybank_app, mybank_readonly;
REVOKE ALL ON SEQUENCE customers_id_seq, accounts_id_seq, transactions_id_seq,
    ledger_entries_id_seq, audit_log_id_seq FROM mybank_app;
REVOKE USAGE ON SCHEMA public FROM mybank_app, mybank_readonly;
COMMIT;
