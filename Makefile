# Deployment entrypoints for the reborn-cloud stacks.
# `deploy` and `rollback` are meant to run ON the server, inside this checkout.
# Read docs/runbook-deploy.md before using this for the first time.

STACKS ?= traefik timescaledb nextcloud

.PHONY: help validate deploy status drift rollback

help: ## Show this help
	@grep -E '^[a-z-]+:.*?## ' $(MAKEFILE_LIST) | sed -e 's/:.*## /\t/'

# Stacks that declare `env_file:` need a .env to exist even just to parse, so
# stub one from .env-example when it is missing (i.e. anywhere but the server)
# and remove it again on the way out.
validate: ## Check every stack's compose file parses (safe to run anywhere)
	@rc=0; created=""; \
	trap 'for f in $$created; do rm -f "$$f"; done' EXIT; \
	for s in $(STACKS); do \
	  if [ ! -f docker/$$s/.env ]; then \
	    cp docker/$$s/.env-example docker/$$s/.env; \
	    created="$$created docker/$$s/.env"; \
	  fi; \
	  echo "--- $$s"; \
	  docker compose -f docker/$$s/docker-compose.yml config -q || rc=1; \
	done; \
	[ $$rc -eq 0 ] && echo "all stacks parse"; \
	exit $$rc

deploy: ## Pull the repo and reconcile the stacks (server only)
	git pull --ff-only
	@for s in $(STACKS); do \
	  echo "--- $$s"; \
	  docker compose -f docker/$$s/docker-compose.yml up -d || exit 1; \
	done

status: ## Show container status per stack
	@for s in $(STACKS); do \
	  echo "--- $$s"; \
	  docker compose -f docker/$$s/docker-compose.yml ps; \
	done

drift: ## Fail if anything was edited directly on the server
	@test -z "$$(git status --porcelain)" \
	  || { echo "DRIFT: the checkout has uncommitted changes:"; git status --short; exit 1; }
	@echo "no drift"

rollback: ## Roll back to a tag: make rollback TAG=deployed-2026-08-10
	@test -n "$(TAG)" || { echo "usage: make rollback TAG=<tag>"; exit 1; }
	git checkout $(TAG)
	@for s in $(STACKS); do \
	  echo "--- $$s"; \
	  docker compose -f docker/$$s/docker-compose.yml up -d || exit 1; \
	done
