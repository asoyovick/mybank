# Database migrations (MB-002)

## Local workflow

Requires PostgreSQL 14+ and Go. Migrate with an owner account that can create
tables and roles (`CREATEROLE`), never with the application role.

```bash
export MIGRATION_DATABASE_URL='postgres://OWNER:PASSWORD@localhost:5432/mybank?sslmode=disable'
make migrate-up
make migrate-version
APP_ENV=development make migrate-down    # undo the latest step
APP_ENV=development make migrate-reset   # undo everything (destroys data)
make migrate-create name=add_users
```

Give the application role a login once per local cluster (`\password` keeps the
password out of files and shell history):

```bash
psql "$MIGRATION_DATABASE_URL" -c 'ALTER ROLE mybank_app LOGIN' -c '\password mybank_app'
```

Then set `DB_USER=mybank_app` and `DB_PASSWORD`.

Production is forward-only. Never edit a released migration. If a migration
fails, `golang-migrate` marks the version dirty: inspect the database, then use
`migrate force <last good version>` before retrying.

## Roles

| Role | Can | Cannot |
| --- | --- | --- |
| migration owner | DDL, create roles | should not be used by the application |
| `mybank_app` | read; insert; update customer name, national ID, KYC status, account status, transaction status | DDL, delete, truncate, set balances, change ledger or audit rows |
| `mybank_readonly` | read, except `customers.national_id` | write |

The roles must not own the tables or be members of the owner role.

## Posting contract (for MB-007)

In one database transaction:

1. Lock the accounts with `SELECT ... FOR UPDATE` in ascending id order.
2. Insert the `transactions` row as `pending`.
3. Insert the `ledger_entries`. The database sets `balance_after` and updates
   `accounts.balance_minor` and `version`. **Do not update balances in Go.**
   `balance_after` is required by the schema but any supplied value is replaced.
4. Set the transaction to `posted`.
5. Insert the audit row, then commit.

For a reversal, also set the original to `reversed` before committing.
Balancing and reversal rules are checked at `COMMIT`, so handle commit errors.

Balance is `credits - debits`. A deposit credits the customer account and debits
an internal account, which may go negative.

## Assumptions and decisions

- Schema follows `README.md` section 4: `BIGINT` minor units, lowercase values.
- Internal accounts have no customer; all others require one.
- `dormant` is allowed as an account status because the Go model has it.
- Frozen and dormant accounts accept credits but not debits. Closed accounts
  accept nothing, must be empty, and cannot be reopened.
- Holds, users, outbox and idempotency request hashes belong to later migrations.
- `national_id` has no unique constraint because its encryption scheme is not
  yet defined (MB-032).
- Triggers also apply to the owner, but an owner or superuser can disable them.
