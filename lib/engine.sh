# shellcheck shell=bash
# Isolated Docker engine: a Docker-in-Docker (dind) sibling container.
# Sourced by bin/sandbox.sh after mounts.env. Exposes `bin/sandbox.sh engine`.
#
# Design (see README "Isolated Docker engine"):
#   - The engine is its own privileged container with its own network and
#     named volumes. It gets NO host bind mounts and NO host Docker socket.
#   - The endpoint is TLS on 127.0.0.1 only, with client certificates.
#     A plain TCP port with TLS off would let any local process drive it.
#   - Consumers use only standard Docker variables, per command:
#       DOCKER_HOST, DOCKER_TLS_VERIFY, DOCKER_CERT_PATH, DOCKER_CONFIG
#     DOCKER_CONFIG points at a clean folder: no auths, no credHelpers, no
#     credsStore. So host registry credentials never reach this engine.
#   - The sandbox container gets only a Docker client plus the endpoint.
#     It is never the engine host.
#
# Every name below is generic. The sandbox does not know its consumers.

ENGINE_IMAGE="${SANDBOX_ENGINE_IMAGE:-docker:29.9.3-dind}"
ENGINE_CONTAINER="${SANDBOX_LOGIN}-engine"
ENGINE_NETWORK="${SANDBOX_LOGIN}-engine-net"
ENGINE_VOL_DATA="${SANDBOX_LOGIN}-engine-data"
ENGINE_VOL_CERTS="${SANDBOX_LOGIN}-engine-certs"
ENGINE_ALIAS="sandbox-engine"
ENGINE_PORT="${SANDBOX_ENGINE_PORT:-23760}"
# Host-side clean DOCKER_CONFIG. It must stay OUTSIDE every folder that is
# bind-mounted into the sandbox: it holds cli-plugins links that the host
# docker CLI executes, so a writable copy inside the sandbox would let code
# in the sandbox run on the host.
ENGINE_CONFIG_DIR="${SANDBOX_ENGINE_CONFIG_DIR:-$HOME/.config/sandbox/engine/$SANDBOX_LOGIN}"
# In-container clean DOCKER_CONFIG (certs only; plugins come from the image).
ENGINE_INNER_CONFIG_DIR="/workspace/home/.sandbox/engine-config"

engine_running() {
  docker ps --format '{{.Names}}' | grep -qx "$ENGINE_CONTAINER"
}

engine_is_rootless() {
  docker info --format '{{join .SecurityOptions ","}}' 2>/dev/null | grep -q 'name=rootless'
}

# Print the per-command variables. One KEY=value per line, so a consumer
# can run:  env $(bin/sandbox.sh engine env) <docker tool> ...
engine_env_lines() {
  local host="$1" cfg="$2"
  printf 'DOCKER_HOST=%s\n' "$host"
  printf 'DOCKER_TLS_VERIFY=1\n'
  printf 'DOCKER_CERT_PATH=%s\n' "$cfg"
  printf 'DOCKER_CONFIG=%s\n' "$cfg"
}

# Run a docker command against the isolated engine from the host.
engine_docker() {
  env -u DOCKER_CONTEXT \
      DOCKER_HOST="tcp://127.0.0.1:$ENGINE_PORT" DOCKER_TLS_VERIFY=1 \
      DOCKER_CERT_PATH="$ENGINE_CONFIG_DIR" DOCKER_CONFIG="$ENGINE_CONFIG_DIR" \
      "$SANDBOX_RT" "$@"
}

engine_wait_ready() {
  for _ in $(seq 1 120); do
    if docker exec "$ENGINE_CONTAINER" test -s /certs/client/key.pem >/dev/null 2>&1 \
       && docker exec "$ENGINE_CONTAINER" docker version >/dev/null 2>&1; then
      return 0
    fi
    if ! engine_running; then
      echo "sandbox engine: engine container exited during start" >&2
      docker logs --tail 30 "$ENGINE_CONTAINER" >&2 || true
      return 1
    fi
    sleep 0.5
  done
  echo "sandbox engine: timed out waiting for the engine" >&2
  docker logs --tail 30 "$ENGINE_CONTAINER" >&2 || true
  return 1
}

# Write the host-side clean DOCKER_CONFIG: empty config.json, client certs,
# and links to the host's user cli-plugins (so `docker compose` works).
# System plugin dirs are searched by the CLI anyway.
engine_write_host_config() {
  local d="$ENGINE_CONFIG_DIR" f p target
  mkdir -p "$d"
  chmod 0700 "$d"
  printf '{}\n' > "$d/config.json"
  for f in ca cert key; do
    docker exec "$ENGINE_CONTAINER" cat "/certs/client/$f.pem" > "$d/$f.pem"
    chmod 0600 "$d/$f.pem"
  done
  rm -rf "$d/cli-plugins"
  mkdir -p "$d/cli-plugins"
  local src="${SANDBOX_ENGINE_PLUGIN_SRC:-$HOME/.docker/cli-plugins}"
  if [[ -d "$src" ]]; then
    for p in "$src"/docker-*; do
      [[ -e "$p" ]] || continue
      # Resolve one level so the link survives if the source dir changes.
      target="$p"
      if [[ -L "$p" ]]; then
        target="$(readlink "$p")"
        [[ "$target" == /* ]] || target="$src/$target"
      fi
      ln -s "$target" "$d/cli-plugins/$(basename "$p")"
    done
  fi
}

# Give a running sandbox container the client side only: join the engine
# network and write certs + an empty config.json into the dev HOME.
engine_attach_sandbox() {
  docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME" || return 0
  engine_running || return 0
  if ! docker inspect "$CONTAINER_NAME" \
       --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' \
       | tr ' ' '\n' | grep -qx "$ENGINE_NETWORK"; then
    docker network connect "$ENGINE_NETWORK" "$CONTAINER_NAME"
  fi
  docker exec --user dev "$CONTAINER_NAME" sh -c \
    "mkdir -p '$ENGINE_INNER_CONFIG_DIR' && chmod 0700 '$ENGINE_INNER_CONFIG_DIR' && printf '{}\n' > '$ENGINE_INNER_CONFIG_DIR/config.json'"
  local f
  for f in ca cert key; do
    # stdin pipe, not docker cp (hazard #3: docker cp lands files as root).
    docker exec "$ENGINE_CONTAINER" cat "/certs/client/$f.pem" \
      | docker exec -i --user dev "$CONTAINER_NAME" sh -c \
          "cat > '$ENGINE_INNER_CONFIG_DIR/$f.pem' && chmod 0600 '$ENGINE_INNER_CONFIG_DIR/$f.pem'"
  done
  echo "sandbox engine: sandbox container $CONTAINER_NAME can reach the engine (inside: bin/sandbox.sh engine env --inside)"
}

engine_up() {
  if engine_is_rootless; then
    echo "sandbox engine: the host engine is rootless Docker." >&2
    echo "  dind needs --privileged, which rootless Docker cannot grant." >&2
    echo "  See README 'Isolated Docker engine' -> Linux rootless for the manual steps." >&2
    return 69
  fi
  case "${DOCKER_CONFIG:-}" in
    "$ENGINE_CONFIG_DIR"|"$ENGINE_INNER_CONFIG_DIR")
      echo "sandbox engine: DOCKER_CONFIG points at the isolated engine. Run this without the engine variables." >&2
      return 64 ;;
  esac

  if ! engine_running; then
    docker rm -f "$ENGINE_CONTAINER" >/dev/null 2>&1 || true
    docker network inspect "$ENGINE_NETWORK" >/dev/null 2>&1 \
      || docker network create "$ENGINE_NETWORK" >/dev/null
    # No -v of a host path and no docker.sock: only named volumes.
    # No --env other than the TLS settings: no host credentials enter.
    docker run -d \
      --name "$ENGINE_CONTAINER" \
      --hostname "$ENGINE_ALIAS" \
      --privileged \
      --network "$ENGINE_NETWORK" \
      --network-alias "$ENGINE_ALIAS" \
      --env DOCKER_TLS_CERTDIR=/certs \
      --env "DOCKER_TLS_SAN=DNS:$ENGINE_ALIAS" \
      --mount "type=volume,source=$ENGINE_VOL_CERTS,target=/certs" \
      --mount "type=volume,source=$ENGINE_VOL_DATA,target=/var/lib/docker" \
      --publish "127.0.0.1:$ENGINE_PORT:2376" \
      --label "sandbox.role=engine" \
      "$ENGINE_IMAGE" >/dev/null
  fi
  engine_wait_ready
  engine_write_host_config
  engine_attach_sandbox
  local id
  id="$(engine_docker info --format '{{.ID}}')"
  echo "sandbox engine: up ($ENGINE_CONTAINER, engine id $id)"
  echo "  use per command:  env \$(bin/sandbox.sh engine env) docker ..."
}

engine_down() {
  local purge=0 arg
  for arg in "$@"; do
    case "$arg" in
      --purge) purge=1 ;;
      *) echo "sandbox engine down: unknown flag $arg" >&2; return 2 ;;
    esac
  done
  if docker ps -a --format '{{.Names}}' | grep -qx "$ENGINE_CONTAINER"; then
    docker rm -f "$ENGINE_CONTAINER" >/dev/null
  fi
  if docker ps --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    docker network disconnect "$ENGINE_NETWORK" "$CONTAINER_NAME" >/dev/null 2>&1 || true
  fi
  docker network rm "$ENGINE_NETWORK" >/dev/null 2>&1 || true
  if [[ $purge -eq 1 ]]; then
    docker volume rm "$ENGINE_VOL_DATA" "$ENGINE_VOL_CERTS" >/dev/null 2>&1 || true
    rm -rf "$ENGINE_CONFIG_DIR"
    echo "sandbox engine: removed engine, network, volumes and $ENGINE_CONFIG_DIR"
  else
    echo "sandbox engine: stopped. Volumes $ENGINE_VOL_DATA, $ENGINE_VOL_CERTS kept (--purge removes them)."
  fi
}

engine_status() {
  if ! engine_running; then
    echo "sandbox engine: not running ($ENGINE_CONTAINER)"
    return 3
  fi
  local iso host
  iso="$(engine_docker info --format '{{.ID}} {{.ServerVersion}}' 2>/dev/null)" || {
    echo "sandbox engine: container runs but the endpoint does not answer" >&2
    return 1
  }
  host="$(docker info --format '{{.ID}}' 2>/dev/null || echo '?')"
  echo "sandbox engine: running"
  echo "  container:  $ENGINE_CONTAINER ($ENGINE_IMAGE)"
  echo "  endpoint:   tcp://127.0.0.1:$ENGINE_PORT (TLS, client certs)"
  echo "  config:     $ENGINE_CONFIG_DIR"
  echo "  engine id:  ${iso%% *} (server ${iso##* })"
  echo "  host id:    $host"
  if [[ "${iso%% *}" == "$host" ]]; then
    echo "  FAIL the isolated engine and the host engine have the same id" >&2
    return 1
  fi
}

engine_env() {
  local inside=0 arg
  for arg in "$@"; do
    case "$arg" in
      --inside) inside=1 ;;
      *) echo "sandbox engine env: unknown flag $arg" >&2; return 2 ;;
    esac
  done
  if [[ $inside -eq 1 ]]; then
    engine_env_lines "tcp://$ENGINE_ALIAS:2376" "$ENGINE_INNER_CONFIG_DIR"
    return 0
  fi
  if [[ ! -s "$ENGINE_CONFIG_DIR/key.pem" ]]; then
    echo "sandbox engine env: no client config at $ENGINE_CONFIG_DIR. Run bin/sandbox.sh engine up first." >&2
    return 3
  fi
  if [[ "$ENGINE_CONFIG_DIR" == *[[:space:]]* ]]; then
    echo "sandbox engine env: $ENGINE_CONFIG_DIR contains a space; set SANDBOX_ENGINE_CONFIG_DIR to a path without one." >&2
    return 64
  fi
  engine_env_lines "tcp://127.0.0.1:$ENGINE_PORT" "$ENGINE_CONFIG_DIR"
}

cmd_engine() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    up)     engine_up "$@" ;;
    down)   engine_down "$@" ;;
    status) engine_status "$@" ;;
    env)    engine_env "$@" ;;
    *)
      cat >&2 <<EOF
usage: bin/sandbox.sh engine up|down [--purge]|status|env [--inside]
  up      start the isolated dind engine (TLS on 127.0.0.1:$ENGINE_PORT)
  down    remove the engine container and network; --purge also volumes + config
  status  show the endpoint and prove the engine id differs from the host
  env     print the per-command variables; use: env \$(bin/sandbox.sh engine env) docker ...
          --inside prints the values for use inside the sandbox container
EOF
      [[ -z "$sub" ]] && return 2
      [[ "$sub" == "-h" || "$sub" == "--help" || "$sub" == "help" ]] && return 0
      return 2 ;;
  esac
}
