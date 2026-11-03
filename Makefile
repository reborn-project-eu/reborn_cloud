# Deployment entrypoints for the reborn-cloud stacks.
# `deploy` and `rollback` are meant to run ON the server, inside this checkout.
# Read docs/runbook-deploy.md before using this for the first time.

STACKS ?= traefik timescaledb api nextcloud mosquitto bastion

.PHONY: help validate render deploy check-env reconcile status drift rollback db-migrate \
        backup backup-status backup-list backup-check

BACKUP := /usr/local/sbin/reborn-backup

help: ## Show this help
	@grep -E '^[a-z-]+:.*?## ' $(MAKEFILE_LIST) | sed -e 's/:.*## /\t/'

# Stacks that declare `env_file:` need a .env to exist even just to parse, so
# stub one from .env-example when it is missing (i.e. anywhere but the server)
# and remove it again on the way out. Stacks with no .env-example at all (e.g.
# bastion, which needs no .env) are skipped.
validate: ## Check every stack's compose file parses (safe to run anywhere)
	@rc=0; created=""; \
	trap 'for f in $$created; do rm -f "$$f"; done' EXIT; \
	for s in $(STACKS); do \
	  if [ ! -f $$s/.env ] && [ -f $$s/.env-example ]; then \
	    cp $$s/.env-example $$s/.env; \
	    created="$$created $$s/.env"; \
	  fi; \
	  echo "--- $$s"; \
	  docker compose -f $$s/docker-compose.yml config -q || rc=1; \
	done; \
	[ $$rc -eq 0 ] && echo "all stacks parse"; \
	exit $$rc

# Traefik reads its static config only from the file OR from environment
# variables, never both: with traefik.yml present, TRAEFIK_* env vars and CLI
# flags are silently ignored. So a value that must live in .env has to be
# substituted into the file before Traefik starts.
render: ## Generate traefik/traefik.yml from its template (server only)
	@command -v envsubst >/dev/null \
	  || { echo "envsubst missing: apt-get install gettext-base"; exit 1; }
	@set -a; . ./traefik/.env; set +a; \
	  [ -n "$${LE_MAIL:-}" ] || { echo "LE_MAIL not set in traefik/.env"; exit 1; }; \
	  envsubst '$$LE_MAIL' < traefik/traefik.yml.template > traefik/traefik.yml
	@echo "rendered traefik/traefik.yml"

# make has already parsed this Makefile before `git pull` runs, so the rest of
# the deploy goes through a fresh make that reads the version just pulled.
# Otherwise a change to the steps below only takes effect one deploy later.
#
# A detached checkout (left by `make rollback`) has no branch to pull, and git's
# own error does not say how to get back.
deploy: ## Pull the repo, render config and reconcile the stacks (server only)
	@git symbolic-ref -q HEAD >/dev/null || { \
	  echo "Not on a branch: the checkout is at $$(git describe --tags --always)" \
	       "(left there by make rollback?)."; \
	  echo "Return to main first:  git checkout main"; exit 1; }
	git pull --ff-only
	$(MAKE) reconcile

# Every variable a stack's .env-example lists must have a value in its .env.
# Compose replaces an unset variable with an empty string and only warns, so a
# forgotten password otherwise shows up much later, e.g. as a database that
# started without its roles. Runs for all stacks before any of them is touched.
check-env: ## Fail if a stack's .env lacks a value its .env-example lists
	@rc=0; \
	for s in $(STACKS); do \
	  [ -f $$s/.env-example ] || continue; \
	  if [ ! -f $$s/.env ]; then \
	    echo "$$s/.env is missing (see $$s/.env-example)"; rc=1; continue; \
	  fi; \
	  for v in $$(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' $$s/.env-example); do \
	    grep -qE "^$$v=['\"]?[^'\"[:space:]]" $$s/.env \
	      || { echo "$$s/.env: $$v is missing or empty"; rc=1; }; \
	  done; \
	done; \
	[ $$rc -eq 0 ] && echo "all .env files complete"; \
	exit $$rc

# Traefik reads traefik.yml only at startup, and `up -d` does not recreate a
# container when a bind-mounted file's content changes, so restart Traefik
# whenever render changed the file. Render only when traefik is deployed, and
# restart straight after its own `up -d`, so a change is never rendered without
# the restart that applies it.
#
# Mosquitto likewise reads its config (mosquitto/config/) only at startup, so
# restart the broker when a file there is newer than the running container.
# A container `up -d` just recreated has already read the new files.
#
# --build: stacks built from a Dockerfile here (bastion, the MQTT ingester) are
# rebuilt when their files changed; a no-op otherwise. It does not pull newer
# base images - see docs/runbook-bastion.md for security updates.
reconcile: check-env
	@for s in $(STACKS); do \
	  echo "--- $$s"; \
	  if [ $$s = traefik ]; then \
	    before=$$(sha256sum traefik/traefik.yml 2>/dev/null); \
	    $(MAKE) render || exit 1; \
	  fi; \
	  docker compose -f $$s/docker-compose.yml up -d --build || exit 1; \
	  if [ $$s = traefik ] && [ "$$before" != "$$(sha256sum traefik/traefik.yml)" ]; then \
	    echo "traefik.yml changed, restarting traefik"; \
	    docker compose -f traefik/docker-compose.yml restart traefik || exit 1; \
	  fi; \
	  if [ $$s = mosquitto ] && [ -n "$$(find mosquitto/config -newermt \
	       "$$(docker inspect -f '{{.State.StartedAt}}' mosquitto)" 2>/dev/null)" ]; then \
	    echo "mosquitto config changed, restarting mosquitto"; \
	    docker compose -f mosquitto/docker-compose.yml restart mosquitto || exit 1; \
	  fi; \
	done

status: ## Show container status per stack
	@for s in $(STACKS); do \
	  echo "--- $$s"; \
	  docker compose -f $$s/docker-compose.yml ps; \
	done

drift: ## Fail if anything was edited directly on the server
	@test -z "$$(git status --porcelain)" \
	  || { echo "DRIFT: the checkout has uncommitted changes:"; git status --short; exit 1; }
	@echo "no drift"

# Deliberately not part of `deploy`: a schema change is applied on purpose.
db-migrate: ## Apply new TimescaleDB migrations (server only)
	docker exec timescaledb_server /migrations/migrate.sh

# The backup runs as root and reads a root-only config, so these shell out to
# the installed copy rather than reimplementing anything here.
backup: ## Run a backup now (server only)
	sudo $(BACKUP) --backup

backup-status: ## Fail if the newest archive is older than 48h
	@sudo $(BACKUP) --status

backup-list: ## List archives
	@sudo $(BACKUP) --list

backup-check: ## Verify repository integrity (borg check --verify-data, slow)
	sudo $(BACKUP) --check

rollback: ## Roll back to a tag: make rollback TAG=deployed-2026-08-10
	@test -n "$(TAG)" || { echo "usage: make rollback TAG=<tag>"; exit 1; }
	git checkout $(TAG)
	@for s in $(STACKS); do \
	  echo "--- $$s"; \
	  docker compose -f $$s/docker-compose.yml up -d --build || exit 1; \
	done
