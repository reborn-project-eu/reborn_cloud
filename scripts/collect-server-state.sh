#!/usr/bin/env bash
# Read-only inventory of what is actually running on the server.
#
# Run this ON the server, then copy the report back and diff it against this
# repo. It only reads: no container is started, stopped, pulled or recreated.
#
#   ./scripts/collect-server-state.sh
#
# The report deliberately contains no secret values. Environment variables are
# listed by name only, and compose files are rendered with --no-interpolate so
# ${VAR} references stay unresolved.

set -uo pipefail

OUT="${1:-server-state-$(date +%F).txt}"

section() { printf '\n===== %s =====\n' "$1"; }

{
  section "HOST"
  hostname
  date -Is
  docker version --format 'docker {{.Server.Version}}'
  docker compose version

  section "CONTAINERS"
  docker ps -a --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Label "com.docker.compose.project"}}'

  for c in $(docker ps -aq); do
    name=$(docker inspect -f '{{.Name}}' "$c" | sed 's|^/||')
    section "CONTAINER $name"
    docker inspect -f 'id:            {{.Id}}
image:         {{.Config.Image}}
image_digest:  {{.Image}}
started:       {{.State.StartedAt}}
restart:       {{.HostConfig.RestartPolicy.Name}}
project:       {{index .Config.Labels "com.docker.compose.project"}}
working_dir:   {{index .Config.Labels "com.docker.compose.project.working_dir"}}
config_files:  {{index .Config.Labels "com.docker.compose.project.config_files"}}
service:       {{index .Config.Labels "com.docker.compose.service"}}' "$c"

    echo "networks:"
    docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}  {{$k}} ip={{$v.IPAddress}}
{{end}}' "$c"

    echo "mounts:"
    docker inspect -f '{{range .Mounts}}  {{.Type}} {{.Source}} -> {{.Destination}} rw={{.RW}}
{{end}}' "$c"

    echo "env (names only):"
    docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$c" | cut -d= -f1 | grep -v '^$' | sort | sed 's/^/  /'

    echo "labels:"
    docker inspect -f '{{range $k, $v := .Config.Labels}}  {{$k}}={{$v}}
{{end}}' "$c" | grep -v 'com.docker.compose'
  done

  section "VOLUMES"
  docker volume ls
  echo
  for v in $(docker volume ls -q); do
    docker volume inspect -f '{{.Name}}  driver={{.Driver}}  mount={{.Mountpoint}}' "$v"
  done

  section "NETWORKS"
  docker network ls
  echo
  for n in $(docker network ls -q); do
    docker network inspect -f '{{.Name}}  internal={{.Internal}}  driver={{.Driver}}  containers={{len .Containers}}' "$n"
  done

  section "COMPOSE PROJECTS"
  docker compose ls --all

  # Resolve each project directory from the compose label rather than guessing.
  dirs=$(docker ps -a --format '{{.Label "com.docker.compose.project.working_dir"}}' | grep -v '^$' | sort -u)
  for d in $dirs; do
    section "PROJECT DIR $d"
    ls -la "$d"

    echo
    echo "--- files (mode, size, path) ---"
    find "$d" -type f -printf '%M %8s %P\n' | sort -k3

    echo
    echo "--- sha256, secrets excluded ---"
    find "$d" -type f ! -name '.env' ! -name '.env.*' ! -name 'acme*.json' \
      ! -name 'passwords_output.csv' ! -name 'userlist.csv' \
      -exec sha256sum {} + | sed "s| $d/| |"

    # Bind-mounted config files are part of the deployed configuration but do
    # not appear in `docker compose config`, so drift in them is otherwise
    # invisible. acme.json is deliberately not matched here.
    echo
    echo "--- bind-mounted config file contents ---"
    find "$d" -type f \( -name '*.yml' -o -name '*.yaml' -o -name '*.toml' -o -name '*.sh' \) \
      ! -name 'docker-compose.yml' | sort | while read -r f; do
        printf '\n----- %s -----\n' "${f#"$d"/}"
        cat "$f"
      done

    echo
    echo "--- docker compose config --no-interpolate ---"
    (cd "$d" && docker compose config --no-interpolate) 2>&1
  done
} >"$OUT" 2>&1

# Guard: the report should never contain an assigned secret value. Variable
# names are printed bare, and --no-interpolate leaves ${VAR} in place, so a hit
# here means something leaked and the report must not be shared as-is.
echo "Report written to $OUT"
if grep -nEi '(password|secret|token|passwd|_key)[[:space:]]*[=:][[:space:]]*[^[:space:]$]' "$OUT"; then
  echo
  echo "WARNING: the lines above look like assigned secret values. Review and redact before sharing $OUT."
else
  echo "Secret self-check: clean."
fi
