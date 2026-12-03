# Database migrations (golang-migrate, run without adding a module dependency).
MIGRATE_VERSION ?= v4.18.1
MIGRATE = go run -tags postgres github.com/golang-migrate/migrate/v4/cmd/migrate@$(MIGRATE_VERSION)

# Owner/DDL credentials. Falls back to DATABASE_URL, which CI provides.
MIGRATION_DATABASE_URL ?= $(DATABASE_URL)
export MIGRATION_DATABASE_URL
RUN = $(MIGRATE) -path migrations -database "$$MIGRATION_DATABASE_URL"

.PHONY: migrate-up migrate-down migrate-reset migrate-version migrate-create require-db require-nonprod

require-db:
	@test -n "$$MIGRATION_DATABASE_URL" || { echo "set MIGRATION_DATABASE_URL"; exit 1; }

# Rollbacks drop financial tables, so they must be opted into explicitly.
require-nonprod:
	@case "$(APP_ENV)" in development|test) ;; *) echo "rollback requires APP_ENV=development or test"; exit 1;; esac

migrate-up: require-db
	@$(RUN) up

migrate-down: require-nonprod require-db
	@$(RUN) down 1

migrate-reset: require-nonprod require-db
	@$(RUN) down -all

migrate-version: require-db
	@$(RUN) version

migrate-create:
	@test -n "$(name)" || { echo "usage: make migrate-create name=add_users"; exit 1; }
	@$(MIGRATE) create -ext sql -dir migrations -format 20060102150405 $(name)
