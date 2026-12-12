#!/usr/bin/env bash
# Test harness for the sandbox repo. Same script runs locally and in CI.
#
#   tests/run.sh static       static lint only (shellcheck + sync + JSON parse)
#   tests/run.sh build        docker build only
#   tests/run.sh functional   run image-based behavior tests (requires built image)
#   tests/run.sh engine       live isolated-engine smoke (dind; needs privileged)
#   tests/run.sh all          static → build → functional
#
# Behavior tests use NON-SECRET fixture tokens (literal string "fake-token-xxxxx"
# whose only purpose is to exercise the entrypoint's read+shred path). Real GitHub
# auth is NOT exercised in CI (out of scope, identity-isolation principle: a CI
# runner should never hold a real GitHub credential).
#
# Skipped in CI (documented, not hidden):
#   - real `gh auth login --with-token` against api.github.com
#   - OrbStack-specific behavior (CI is Linux, no OrbStack)
#   - actual `apt install` package-discovery diff (slow, varies by mirror)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# shellcheck source=../mounts.env
source mounts.env
TEST_IMAGE="$IMAGE_NAME:test"
TEST_CONTAINER="${SANDBOX_LOGIN}-sandbox-test-$$"

# srt (bwrap) needs mount propagation inside the test containers. On hosts
# whose docker daemon enforces apparmor (GitHub ubuntu runners; most Linux),
# the docker-default profile denies it even with the userns sysctl open —
# observed on CI as "bwrap: Failed to make / slave: Permission denied"
# while the same tests pass on Docker Desktop (no apparmor in its VM).
SRT_SECURITY_OPTS=(--security-opt "seccomp=$REPO_ROOT/seccomp-bwrap.json")
if docker info --format '{{join .SecurityOptions ","}}' 2>/dev/null | grep -q apparmor; then
  SRT_SECURITY_OPTS+=(--security-opt apparmor=unconfined)
fi

PASS=0; FAIL=0
say() { printf "  %-7s %s\n" "$1" "$2"; }
ok()   { say PASS "$1"; PASS=$((PASS+1)); }
fail() { say FAIL "$1"; FAIL=$((FAIL+1)); }

# --- Static checks ---------------------------------------------------------
test_static() {
  echo "=== static ==="

  if python3 tests/test_inspection.py; then
    ok "typed read-only inspection"
  else
    fail "typed read-only inspection"
  fi

  if command -v shellcheck >/dev/null; then
    if shellcheck --severity=warning bin/*.sh lib/*.sh tools/*.sh tests/*.sh entrypoint.sh container-autosave.sh; then
      ok "shellcheck"
    else
      fail "shellcheck"
    fi
  else
    say SKIP "shellcheck not installed"
  fi

  # Isolated engine invariants (lib/engine.sh). The engine container must
  # get only named volumes: a host bind or the host docker.sock would join
  # the isolated engine back to the host. No file may mount docker.sock.
  if cat mounts.env docker-compose.yml lib/engine.sh bin/sandbox.sh | grep -v '^[[:space:]]*#' | grep -q 'docker\.sock'; then
    fail "no host docker.sock in any mount declaration"
  else
    ok "no host docker.sock in any mount declaration"
  fi
  local engine_run
  engine_run="$(sed -n '/^engine_up()/,/^}/p' lib/engine.sh | grep -v '^[[:space:]]*#')"
  if grep -qE 'type=bind|--volume|[[:space:]]-v[[:space:]]' <<<"$engine_run"; then
    fail "engine run uses only named volumes (found a bind)"
  elif ! grep -q -- '--publish "127.0.0.1:' <<<"$engine_run" || ! grep -q 'DOCKER_TLS_CERTDIR=/certs' <<<"$engine_run"; then
    fail "engine endpoint is TLS on 127.0.0.1 only"
  else
    ok "engine: named volumes only, TLS endpoint on 127.0.0.1"
  fi
  # The contract is only standard Docker variables, one per line.
  local env_names
  env_names="$(bash -c 'source lib/engine.sh 2>/dev/null; engine_env_lines tcp://h:1 /c' | cut -d= -f1 | tr '\n' ' ')"
  if [[ "$env_names" == "DOCKER_HOST DOCKER_TLS_VERIFY DOCKER_CERT_PATH DOCKER_CONFIG " ]]; then
    ok "engine env prints only standard Docker variables"
  else
    fail "engine env names: '$env_names'"
  fi

  # probe_env_secrets contract. The credential file is the only credential
  # path a Linux or WSL2 host has -- no keychain exists there -- so a
  # near-miss reader hands the container a confident wrong value instead of
  # failing. Each case below was proven red against a deliberate mutation.
  if command -v bash >/dev/null; then
    local es_tmp es_out es_fails=0 es_checks=0
    es_tmp="$(mktemp -d)"
    cat > "$es_tmp/.env.secrets" <<'ESEOF'
GH_TOKEN_CHESHIRECODE=owner-token
NOTE=mentions OPENROUTER_API_KEY=not-an-assignment
OPENROUTER_API_KEY=router-key
DUPLICATE=first-assignment
DUPLICATE=second-assignment
QUOTED="quoted-key"
EMPTY=
ESEOF
    printf 'CRLF_KEY=crlf-key\r\n' >> "$es_tmp/.env.secrets"
    chmod 600 "$es_tmp/.env.secrets"

    # Extract JUST the function. Sourcing bin/sandbox.sh would run its
    # dispatcher, and a truncated copy of the top of the file runs the arg
    # parsing instead of defining anything -- measured: probe_env_secrets was
    # then undefined and every case returned empty, which reads like a real
    # red rather than a broken fixture.
    sed -n '/^probe_env_secrets() {/,/^}/p' bin/sandbox.sh > "$es_tmp/lib.sh"
    if ! grep -q '^probe_env_secrets() {' "$es_tmp/lib.sh"; then
      fail "could not extract probe_env_secrets from bin/sandbox.sh"
      rm -rf "$es_tmp"
      return 1
    fi
    es_call() {
      ENV_SECRETS_FILE="$es_tmp/.env.secrets" \
        bash -c '. "$1"; shift; probe_env_secrets "$@"' _ "$es_tmp/lib.sh" "$@" 2>/dev/null
    }

    es_expect() { # es_expect <want> <label> <key>...
      local want="$1" label="$2"; shift 2
      es_checks=$((es_checks + 1))
      es_out="$(es_call "$@")"
      if [ "$es_out" != "$want" ]; then
        echo "    probe_env_secrets: $label -- got '$es_out', want '$want'" >&2
        # A stray CR or trailing space otherwise prints a mismatch whose two
        # sides look identical, which reads like a passing test.
        echo "      bytes got:  $(printf '%s' "$es_out" | od -c | sed -n 1p | cut -c9-)" >&2
        echo "      bytes want: $(printf '%s' "$want"   | od -c | sed -n 1p | cut -c9-)" >&2
        es_fails=$((es_fails + 1))
      fi
    }

    es_expect owner-token "owner-scoped key resolves"      GH_TOKEN_CHESHIRECODE
    es_expect router-key  "ignores a key named mid-line"   OPENROUTER_API_KEY
    es_expect quoted-key  "strips quotes"                  QUOTED
    es_expect crlf-key    "strips the CR of a CRLF file"   CRLF_KEY
    es_expect first-assignment "takes the first assignment, not the last" DUPLICATE
    es_expect owner-token "first key wins over later ones" GH_TOKEN_CHESHIRECODE GH_TOKEN

    # An empty value and an absent key are both rc 1, never rc 0 with an
    # empty string -- the caller reads rc 0 as "credential found".
    for es_key in EMPTY ABSENT; do
      es_checks=$((es_checks + 1))
      if es_call "$es_key" >/dev/null 2>&1; then
        echo "    probe_env_secrets: $es_key returned rc 0, want rc 1" >&2
        es_fails=$((es_fails + 1))
      fi
    done

    # An unreadable file must fail, not crash the caller.
    es_checks=$((es_checks + 1))
    if ENV_SECRETS_FILE="$es_tmp/nope" \
       bash -c '. "$1"; probe_env_secrets GH_TOKEN' _ "$es_tmp/lib.sh" >/dev/null 2>&1; then
      echo "    probe_env_secrets: absent file returned rc 0" >&2
      es_fails=$((es_fails + 1))
    fi

    rm -rf "$es_tmp"
    if [ "$es_checks" -lt 9 ]; then
      # A computed count, not a literal: a hardcoded number goes stale the
      # moment a case is added, and a lane that stops running its cases
      # reports a pass either way.
      fail "probe_env_secrets ran only $es_checks case(s); the lane is inert"
    elif [ "$es_fails" -eq 0 ]; then
      ok "probe_env_secrets reads one key correctly ($es_checks cases)"
    else
      fail "probe_env_secrets: $es_fails of $es_checks case(s) wrong"
    fi
  fi

  if ./tools/check-mounts-sync.sh; then
    ok "mounts.env ↔ devcontainer.json sync"
  else
    fail "mount-target drift"
  fi

  if python3 -c "
import json, re
t = open('.devcontainer/devcontainer.json').read()
t = re.sub(r'^\s*//.*$', '', t, flags=re.MULTILINE)
json.loads(t)
" 2>/dev/null; then
    ok "devcontainer.json parses"
  else
    fail "devcontainer.json malformed"
  fi

  # Runtime shim contract (mounts.env). Each was proven red against the
  # pre-shim mounts.env before landing.
  if (SANDBOX_RUNTIME=bogus "$BASH" -c 'source mounts.env' 2>/dev/null); then
    fail "shim rejects unknown SANDBOX_RUNTIME"
  else
    ok "shim rejects unknown SANDBOX_RUNTIME"
  fi
  shim_out=$(SANDBOX_RUNTIME=podman PATH="$(mktemp -d)" "$BASH" -c 'source mounts.env' 2>&1 || true)
  if printf '%s' "$shim_out" | grep -q 'not on PATH'; then
    ok "shim names a runtime missing from PATH"
  else
    fail "shim names a runtime missing from PATH"
  fi
  if "$BASH" -c 'source mounts.env >/dev/null 2>&1; [ -n "$SANDBOX_RT" ] && declare -F docker >/dev/null'; then
    ok "shim resolves a runtime and shadows docker"
  else
    fail "shim resolves a runtime and shadows docker"
  fi

  # Tailored seccomp profile: committed, parseable, carries the bwrap rule,
  # and mounts.env uses it instead of blanket unconfined.
  if jq -e '.syscalls[] | select(.comment? // "" | contains("bubblewrap userns"))' seccomp-bwrap.json >/dev/null 2>&1; then
    ok "seccomp-bwrap.json parses and carries the bwrap rule"
  else
    fail "seccomp-bwrap.json missing, malformed, or lost the bwrap rule"
  fi
  if grep -q 'seccomp=unconfined' mounts.env; then
    fail "mounts.env still uses seccomp=unconfined"
  elif grep -q 'seccomp-bwrap.json' mounts.env; then
    ok "mounts.env uses the tailored seccomp profile"
  else
    fail "mounts.env references no seccomp profile"
  fi

  # srt policy provenance. srt-settings.json is a vendored render of the
  # srt-policy-packs generic-agent pack; a hand-edit here silently forks the
  # sandbox off the pack. The marker check needs no pack checkout, so it
  # always runs; the drift check needs one and SKIPs (exit 93) without it.
  if jq -e '._source | strings | contains("srt-policy-packs")' srt-settings.json >/dev/null 2>&1; then
    ok "srt-settings.json declares its pack provenance"
  else
    fail "srt-settings.json lost its _source provenance marker"
  fi
  srt_sync_rc=0
  srt_sync_out=$(./tools/sync-srt-policy.sh --check 2>&1) || srt_sync_rc=$?
  if [ $srt_sync_rc -eq 0 ]; then
    ok "srt-settings.json matches the generic-agent pack + overlay"
  elif [ $srt_sync_rc -eq 93 ]; then
    say SKIP "no srt-policy-packs checkout (set SRT_POLICY_PACKS to drift-check)"
  else
    printf '%s\n' "$srt_sync_out"
    fail "srt-settings.json drifted from the pack (run tools/sync-srt-policy.sh)"
  fi

  # A worktree in its own folder derives a new, empty workspace. doctor must
  # warn; the main checkout and a sibling worktree (README layout) must not.
  local wt wt_out
  wt="$(mktemp -d "${TMPDIR:-/tmp}/sandbox-wt.XXXXXX")"
  mkdir -p "$wt/oss/main" "$wt/oss/.sandbox-home"
  git ls-files -z | tar --null -T - -cf - | tar -C "$wt/oss/main" -xf -
  (cd "$wt/oss/main" && git init -q && git add -A \
     && git -c user.name=t -c user.email=t@example.invalid commit -qm t \
     && git worktree add -q "$wt/oss/main-worktrees/w" && git worktree add -q "$wt/oss/sibling") >/dev/null 2>&1
  wt_doctor() { (cd "$1" && env -u SANDBOX_WORKSPACE -u SANDBOX_PROJECTS_DIR SANDBOX_LOGIN=wttest bin/sandbox.sh doctor 2>&1); }
  wt_out="$(wt_doctor "$wt/oss/main-worktrees/w")"
  if grep -q 'WARN this checkout is a git worktree' <<<"$wt_out" \
     && grep -q "SANDBOX_WORKSPACE=[^ ]*/oss to use" <<<"$wt_out"; then
    ok "doctor warns on a worktree whose derived workspace has no .sandbox-home"
  else
    printf '%s\n' "$wt_out"
    fail "doctor did not warn on a nested worktree workspace"
  fi
  if wt_doctor "$wt/oss/main" | grep -q 'WARN this checkout' \
     || wt_doctor "$wt/oss/sibling" | grep -q 'WARN this checkout'; then
    fail "doctor warns on the main checkout or a sibling worktree"
  else
    ok "doctor stays quiet on the main checkout and a sibling worktree"
  fi
  rm -rf "$wt"
}

# --- Build -----------------------------------------------------------------
test_build() {
  echo "=== build ==="
  # CI hands in a buildx-built image (GHA layer cache); a classic docker
  # build cannot reuse that cache, so retag instead of rebuilding. The
  # size budget below still runs against the tagged image either way.
  if [[ -n "${SANDBOX_PREBUILT_IMAGE:-}" ]]; then
    if docker tag "$SANDBOX_PREBUILT_IMAGE" "$TEST_IMAGE"; then
      ok "docker build (prebuilt: $SANDBOX_PREBUILT_IMAGE)"
    else
      fail "prebuilt image $SANDBOX_PREBUILT_IMAGE not found"
      return 1
    fi
  elif docker build \
        --build-arg "HOST_UID=$(id -u 2>/dev/null || echo 1000)" \
        --build-arg "HOST_GID=$(id -g 2>/dev/null || echo 1000)" \
        -t "$TEST_IMAGE" \
        . >/dev/null; then
    ok "docker build"
  else
    fail "docker build"
    return 1
  fi

  # Size budget: unpacked bytes of the image's file tree (`du` inside a
  # container). `docker image inspect .Size` is not used: with the
  # containerd image store (CI) it is the compressed size, and with other
  # stores it is the unpacked size, so one budget cannot fit both.
  local budget_mb="${SANDBOX_SIZE_BUDGET_MB:-1700}" bytes mb
  bytes=$(docker run --rm --user 0 --network none --entrypoint du \
            "$TEST_IMAGE" -sxb / 2>/dev/null | cut -f1)
  echo "  DEBUG history_sum=$(docker history --human=false --format '{{.Size}}' "$TEST_IMAGE" | awk '{s+=$1} END{print s}') du=$bytes arch=$(docker image inspect "$TEST_IMAGE" --format '{{.Architecture}}')"
  if [[ ! "$bytes" =~ ^[0-9]+$ ]]; then
    fail "image size: du inside $TEST_IMAGE gave no number"
    return 1
  fi
  mb=$((bytes / 1024 / 1024))
  if [[ $mb -le $budget_mb ]]; then
    ok "image size ${mb}MB unpacked <= ${budget_mb}MB budget"
  else
    fail "image size ${mb}MB unpacked exceeds ${budget_mb}MB budget"
  fi
}

# --- Functional -----------------------------------------------------------
cleanup_test_container() {
  docker rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true
  # Inbox is a bind mount — clean per test so earlier-run env.diffs can't
  # leak into a current test's assertions (e.g., test #9's secret-shape check).
  rm -rf "${SANDBOX_INBOX_DIR:?}"/*  2>/dev/null || true
}

# Run entrypoint with given env / stdin token. Returns exit code.
# Stdout/stderr are captured to $1 (out file) / $2 (err file).
run_entry() {
  local outf="$1" errf="$2"; shift 2
  cleanup_test_container
  docker run --rm \
    --name "$TEST_CONTAINER" \
    "$@" \
    --entrypoint /usr/local/bin/sandbox-entrypoint \
    "$TEST_IMAGE" \
    true \
    >"$outf" 2>"$errf"
}

# Run entrypoint then exec an arbitrary check command inside.
# Container stays around for `docker exec` queries, removed at end.
# shellcheck disable=SC2120 # extra args forwarded variadically; callers may pass zero
start_test_container() {
  cleanup_test_container
  # tmpfs mount only materializes at `docker start`, not at `docker create`.
  # So: create → start → exec-to-plant-token while entrypoint waits briefly.
  # The previous ordering (create → cp → start) worked on macOS Docker
  # Desktop but failed in CI's Docker because /run/secrets didn't exist yet.
  mkdir -p "$SANDBOX_HOME_DIR/.sandbox"
  rm -f "$SANDBOX_HOME_DIR/.sandbox/entrypoint-ready"

  docker create \
    --name "$TEST_CONTAINER" \
    --mount "type=tmpfs,target=/run/secrets" \
    -e "SANDBOX_WAIT_FOR_SECRETS=1" \
    "$@" \
    "$TEST_IMAGE" \
    sleep infinity >/dev/null

  docker start "$TEST_CONTAINER" >/dev/null

  # Plant fake token via stdin (no host tmp file, no docker cp race).
  # The string is a literal non-functional ASCII pattern; never a real cred.
  docker exec -i "$TEST_CONTAINER" sh -c \
    'cat > /run/secrets/gh_token && chmod 0400 /run/secrets/gh_token' \
    <<<'fake-token-for-test-only-not-a-real-credential'

  # Plant a structurally-valid-but-non-functional Anthropic credentials blob.
  # Same pattern as gh_token — exercises the entrypoint's read-and-shred logic
  # plus the named-volume write to ~/.claude/.credentials.json.
  docker exec -i "$TEST_CONTAINER" sh -c \
    'cat > /run/secrets/anthropic_token && chmod 0400 /run/secrets/anthropic_token' \
    <<<'{"access_token":"fake-anthropic-oauth-not-a-real-credential","refresh_token":"fake-refresh"}'

  # Plant a structurally-valid-but-non-functional Codex auth.json blob.
  # Mirrors the Anthropic plant exactly so test #4e-#4g exercise the same
  # read-and-shred path for the openai_token tmpfs entry.
  docker exec -i "$TEST_CONTAINER" sh -c \
    'cat > /run/secrets/openai_token && chmod 0400 /run/secrets/openai_token' \
    <<<'{"OPENAI_API_KEY":"sk-fake-not-a-real-credential","auth_mode":"oauth","tokens":{"access_token":"fake","refresh_token":"fake"}}'

  # Plant a fake OpenRouter token for Hermes Agent tests.
  docker exec -i "$TEST_CONTAINER" sh -c \
    'cat > /run/secrets/openrouter_token && chmod 0400 /run/secrets/openrouter_token' \
    <<<'sk-or-v1-fake-openrouter-token-for-test-only'

  # Entrypoint is PID1 and waits briefly for the tmpfs token before setup.
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if docker exec "$TEST_CONTAINER" test -f /workspace/home/.sandbox/entrypoint-ready >/dev/null 2>&1; then
      return
    fi
    sleep 0.25
  done
  fail "entrypoint did not become ready"
}

test_functional() {
  echo "=== functional ==="

  # These tests clear the inbox and rewrite Git/SRT configuration. Never use
  # mounts.env's live workspace paths, even when a real sandbox is running.
  TEST_RUNTIME_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sandbox-tests.XXXXXX")"
  SANDBOX_HOME_DIR="$TEST_RUNTIME_DIR/home"
  SANDBOX_INBOX_DIR="$TEST_RUNTIME_DIR/inbox"
  mkdir -p "$SANDBOX_HOME_DIR" "$SANDBOX_INBOX_DIR"
  trap 'cleanup_test_container; rm -rf "$TEST_RUNTIME_DIR"' EXIT

  # 1. Refuses GITHUB_TOKEN env (work-identity-shaped).
  local out err
  out=$(mktemp); err=$(mktemp)
  if ! run_entry "$out" "$err" -e "GITHUB_TOKEN=fake"; then
    if grep -q "refusing to start" "$err"; then
      ok "refuses GITHUB_TOKEN env"
    else
      fail "non-zero exit but missing 'refusing to start' message"
    fi
  else
    fail "did NOT refuse GITHUB_TOKEN (zero exit)"
  fi
  rm -f "$out" "$err"

  # 2. Refuses any env matching SANDBOX_REFUSE_PATTERNS (user-configurable
  # via .envrc; default empty means only GITHUB_TOKEN/GH_ENTERPRISE_TOKEN refused).
  # Test sets a synthetic pattern + env that matches it; entrypoint must refuse.
  out=$(mktemp); err=$(mktemp)
  if ! run_entry "$out" "$err" \
        -e "SANDBOX_REFUSE_PATTERNS=TESTREFUSE" \
        -e "TESTREFUSE_PROBE=v"; then
    if grep -q "refusing to start" "$err"; then
      ok "refuses env matching SANDBOX_REFUSE_PATTERNS"
    else
      fail "non-zero exit but missing 'refusing to start' message"
    fi
  else
    fail "did NOT refuse env matching SANDBOX_REFUSE_PATTERNS"
  fi
  rm -f "$out" "$err"

  # 3-7: start a long-lived container and exec checks.
  start_test_container

  # 3. Snapshot directory created.
  if docker exec "$TEST_CONTAINER" test -d /workspace/home/.sandbox/snapshot-entry; then
    ok "snapshot-entry/ created"
  else
    fail "snapshot-entry/ missing"
  fi

  # 4. Token file shredded after entrypoint consumed it.
  if ! docker exec "$TEST_CONTAINER" test -f /run/secrets/gh_token; then
    ok "tmpfs gh token wiped after entrypoint read"
  else
    fail "tmpfs gh token still present (not shredded)"
  fi

  # 4b. Anthropic tmpfs token also shredded.
  if ! docker exec "$TEST_CONTAINER" test -f /run/secrets/anthropic_token; then
    ok "tmpfs anthropic token wiped after entrypoint read"
  else
    fail "tmpfs anthropic token still present (not shredded)"
  fi

  # 4c. Anthropic credentials installed at ~/.claude/.credentials.json
  # (named-volume-backed; persists across docker rm).
  if docker exec "$TEST_CONTAINER" test -f /workspace/home/.claude/.credentials.json; then
    # Mode must be 0600 — exposed creds inside the container should not be
    # world-readable. Check octal.
    mode=$(docker exec "$TEST_CONTAINER" stat -c '%a' /workspace/home/.claude/.credentials.json 2>/dev/null)
    if [[ "$mode" == "600" ]]; then
      ok "Anthropic credentials installed at ~/.claude/.credentials.json mode 0600"
    else
      fail "Anthropic credentials mode is '$mode' (expected 600)"
    fi
  else
    fail "Anthropic credentials not installed at ~/.claude/.credentials.json"
  fi

  # 4d. Work-context exclusion (structural): no host ~/.claude bind mount.
  # The credentials are read from the EPHEMERAL tmpfs path, not from a
  # bind-mounted host directory. Host conversations + work MCP configs
  # therefore cannot reach the sandbox.
  bind_count=$(docker inspect "$TEST_CONTAINER" \
    --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}} {{end}}{{end}}' \
    2>/dev/null | tr ' ' '\n' | grep -cE '\.claude$' || true)
  if [[ "$bind_count" == "0" ]]; then
    ok "no host ~/.claude/ bind mount (work conversations isolated)"
  else
    fail "found $bind_count bind mount(s) targeting a .claude dir (potential work-context leak)"
  fi

  # 4e. Codex tmpfs token also shredded.
  if ! docker exec "$TEST_CONTAINER" test -f /run/secrets/openai_token; then
    ok "tmpfs openai/codex token wiped after entrypoint read"
  else
    fail "tmpfs openai/codex token still present (not shredded)"
  fi

  # 4f. Codex auth.json installed at ~/.codex/ mode 0600.
  if docker exec "$TEST_CONTAINER" test -f /workspace/home/.codex/auth.json; then
    mode=$(docker exec "$TEST_CONTAINER" stat -c '%a' /workspace/home/.codex/auth.json 2>/dev/null)
    if [[ "$mode" == "600" ]]; then
      ok "Codex credentials installed at ~/.codex/auth.json mode 0600"
    else
      fail "Codex credentials mode is '$mode' (expected 600)"
    fi
  else
    fail "Codex credentials not installed at ~/.codex/auth.json"
  fi

  # 4k. OpenRouter tmpfs token also shredded.
  if ! docker exec "$TEST_CONTAINER" test -f /run/secrets/openrouter_token; then
    ok "tmpfs openrouter token wiped after entrypoint read"
  else
    fail "tmpfs openrouter token still present (not shredded)"
  fi

  # 4l. Hermes Agent config/env installed at ~/.hermes/ mode 0600.
  if docker exec "$TEST_CONTAINER" test -f /workspace/home/.hermes/.env; then
    mode=$(docker exec "$TEST_CONTAINER" stat -c '%a' /workspace/home/.hermes/.env 2>/dev/null)
    if [[ "$mode" == "600" ]]; then
      ok "Hermes credentials installed at ~/.hermes/.env mode 0600"
    else
      fail "Hermes credentials mode is '$mode' (expected 600)"
    fi
  else
    fail "Hermes credentials not installed at ~/.hermes/.env"
  fi

  # 4j. Entrypoint clears stale .gitconfig.lock without aborting.
  # Regression: a prior killed entrypoint left a lock that made every
  # subsequent `up` exit 255 before `exec sleep infinity` ran.
  cleanup_test_container
  # Create a stale lock in the bind-mount target (simulating a prior crash).
  mkdir -p "${SANDBOX_HOME_DIR:?}"
  touch "$SANDBOX_HOME_DIR/.gitconfig.lock"
  docker run -d --name "$TEST_CONTAINER" \
    --mount "type=tmpfs,target=/run/secrets" \
    --mount "type=bind,source=$SANDBOX_HOME_DIR,target=/workspace/home" \
    --entrypoint /usr/bin/sleep \
    --user dev \
    "$TEST_IMAGE" 60 >/dev/null
  if docker exec "$TEST_CONTAINER" /usr/local/bin/sandbox-entrypoint true >/dev/null 2>&1; then
    ok "entrypoint completes despite stale .gitconfig.lock (cleared idempotently)"
  else
    fail "entrypoint aborted on stale .gitconfig.lock"
  fi
  rm -f "$SANDBOX_HOME_DIR/.gitconfig.lock"
  cleanup_test_container

  # 4i. Named-volume mount points are writable by dev (the actual container user).
  # Regression test for a real bug found during dogfood: image's mount targets
  # were root-owned, so when docker initialized empty named volumes from the
  # image, the resulting volumes were unwritable by dev. The prior 16 tests
  # missed this because the test container didn't run with `--user dev`.
  cleanup_test_container
  docker run -d --name "$TEST_CONTAINER" \
    --mount "type=volume,source=test-claude-vol,target=/workspace/home/.claude" \
    --mount "type=volume,source=test-codex-vol,target=/workspace/home/.codex" \
    --mount "type=volume,source=test-hermes-vol,target=/workspace/home/.hermes" \
    --user dev \
    "$TEST_IMAGE" 60 >/dev/null
  if docker exec "$TEST_CONTAINER" sh -c \
      'touch /workspace/home/.claude/.write-probe && touch /workspace/home/.codex/.write-probe && touch /workspace/home/.hermes/.write-probe'; then
    ok "named-volume mount points writable by dev user"
  else
    fail "named-volume mount points NOT writable by dev (root-owned image dirs?)"
  fi
  docker rm -f "$TEST_CONTAINER" >/dev/null 2>&1 || true
  docker volume rm test-claude-vol test-codex-vol test-hermes-vol >/dev/null 2>&1 || true

  # 4h. Graceful no-credentials startup (Linux/CI parity).
  # Asserts the entrypoint runs cleanly when ZERO LLM tokens are piped —
  # the "host has no LLM CLI installed" path that CI always exercises.
  cleanup_test_container
  docker run -d --name "$TEST_CONTAINER" \
    --mount "type=tmpfs,target=/run/secrets" \
    --entrypoint /usr/bin/sleep \
    "$TEST_IMAGE" 60 >/dev/null
  # Run entrypoint WITHOUT planting any tokens
  if docker exec "$TEST_CONTAINER" /usr/local/bin/sandbox-entrypoint true >/dev/null 2>&1; then
    ok "entrypoint completes cleanly with zero LLM tokens piped"
  else
    fail "entrypoint failed when no LLM tokens were piped"
  fi
  cleanup_test_container

  # Restart the standard test container for the remaining assertions
  start_test_container

  # 4g. Work-context exclusion (structural): no host ~/.codex bind mount.
  bind_count_codex=$(docker inspect "$TEST_CONTAINER" \
    --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}} {{end}}{{end}}' \
    2>/dev/null | tr ' ' '\n' | grep -cE '\.codex$' || true)
  if [[ "$bind_count_codex" == "0" ]]; then
    ok "no host ~/.codex/ bind mount (Codex sessions isolated)"
  else
    fail "found $bind_count_codex bind mount(s) targeting a .codex dir"
  fi

  # 5. HTTPS insteadOf installed. git stores the key as `insteadOf` with
  # capital O; --get-all on the canonical key avoids case-sensitivity drift.
  if docker exec "$TEST_CONTAINER" git config --global --get-all 'url.https://github.com/.insteadOf' 2>/dev/null \
       | grep -q 'git@github.com:'; then
    ok "HTTPS insteadOf rewrite installed"
  else
    fail "HTTPS insteadOf rewrite missing"
  fi

  # 6. Git identity falls through to "user" under fake-token (which fails
  # `gh api user`). Entrypoint precedence: GIT_AUTHOR_NAME → gh api .login →
  # literal fallback "user". This test asserts the fallback path. The
  # override-wins path (GIT_AUTHOR_NAME respected when set) is test #8.
  name=$(docker exec "$TEST_CONTAINER" git config --global user.name 2>/dev/null || true)
  if [[ "$name" == "user" ]]; then
    ok "git identity falls through to 'user' on fake-token (entrypoint chain works)"
  else
    fail "git identity is '$name' (expected 'user' — fake token shouldn't auth gh api)"
  fi

  # 7. commit.gpgsign disabled.
  gpg=$(docker exec "$TEST_CONTAINER" git config --global commit.gpgsign 2>/dev/null || true)
  if [[ "$gpg" == "false" ]]; then
    ok "commit.gpgsign=false"
  else
    fail "commit.gpgsign='$gpg' (expected false)"
  fi

  cleanup_test_container

  # 9. Secret-shape filter strips AWS/Google/OpenAI/GitHub key shapes.
  # `pragma: allowlist secret` comments below mark intentional fake-but-
  # shaped values for secret scanners; these are non-functional ASCII.
  start_test_container
  # pragma: allowlist secret
  docker exec "$TEST_CONTAINER" bash -c '
    export AWS_ACCESS_KEY_ID=AKIA0000FAKEFAKEFAKE  # pragma: allowlist secret
    export GOOGLE_API_KEY=AIza0000FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE  # pragma: allowlist secret
    export OPENAI_API_KEY=sk-0000FAKEFAKEFAKEFAKEFAKEFAKE  # pragma: allowlist secret
    export GH_PAT=ghp_0000FAKEFAKEFAKEFAKEFAKEFAKE  # pragma: allowlist secret
    bash /usr/local/bin/container-autosave final >/dev/null 2>&1
    # Find env.diff files; check each for key-shaped leaks. Zero files = CLEAN
    # (filter stripped enough that diff was empty and auto-pruned).
    diff_files=$(find /workspace/inbox -name env.diff -type f 2>/dev/null)
    if [[ -z "$diff_files" ]]; then
      echo CLEAN
    elif echo "$diff_files" | xargs grep -lE "AKIA|AIza|sk-0000FAKE|ghp_" >/dev/null 2>&1; then
      echo LEAK
    else
      echo CLEAN
    fi
  ' > /tmp/secret-filter-result.txt 2>/dev/null
  filter_result=$(cat /tmp/secret-filter-result.txt | tail -1)
  if [[ "$filter_result" == "CLEAN" ]]; then
    ok "container-autosave strips AWS/Google/OpenAI/GitHub key shapes"
  else
    fail "container-autosave LEAKED key-shaped env vars to env.diff"
  fi
  rm -f /tmp/secret-filter-result.txt
  cleanup_test_container

  # 8. GIT_AUTHOR_NAME override wins.
  start_test_container -e "GIT_AUTHOR_NAME=override-name"
  name=$(docker exec "$TEST_CONTAINER" git config --global user.name 2>/dev/null || true)
  if [[ "$name" == "override-name" ]]; then
    ok "GIT_AUTHOR_NAME env override wins"
  else
    fail "GIT_AUTHOR_NAME override ignored (got '$name')"
  fi
  cleanup_test_container

  # Hermes Agent CLI. README and `bin/sandbox.sh hermes` promise it, but the
  # old install line failed on every build and `|| true` hid that. --help
  # does no network call (--version checks for updates).
  if docker run --rm --user dev --entrypoint bash "$TEST_IMAGE" -lc 'hermes --help' >/dev/null 2>&1; then
    ok "hermes installed in image (bin/sandbox.sh hermes works)"
  else
    fail "hermes missing from image"
  fi

  # srt policy layer. Each inner script exits 93 when srt itself is missing,
  # so a missing binary fails the test instead of false-greening through the
  # "blocked" branch (the adjacent-pattern trap).
  if docker run --rm --entrypoint bash "$TEST_IMAGE" -lc 'srt --version' >/dev/null 2>&1; then
    ok "srt installed in image"
  else
    fail "srt missing from image"
  fi
  # The path matters: on Ubuntu 25.04+ hosts the bwrap-userns-restrict
  # AppArmor profile attaches to /usr/bin/bwrap and breaks every srt command
  # (see Dockerfile). Checked here so a host without that profile (macOS)
  # still catches a lost copy.
  if [[ "$(docker run --rm --entrypoint bash "$TEST_IMAGE" -lc 'command -v bwrap' 2>/dev/null)" == /usr/local/bin/bwrap ]]; then
    ok "srt runs bwrap from /usr/local/bin (no host AppArmor profile attaches)"
  else
    fail "bwrap resolves to /usr/bin/bwrap; Ubuntu 25.04+ hosts break srt"
  fi
  # srt default-policy upgrade: an UNEDITED stale default in the home volume
  # must be replaced by the current baked default (with a .bak), not kept
  # forever. Pre-seed a stale file, run the entrypoint, assert upgrade.
  mkdir -p "$SANDBOX_HOME_DIR"
  printf '{"stale": true}\n' > "$SANDBOX_HOME_DIR/.srt-settings.json"
  rm -f "$SANDBOX_HOME_DIR/.sandbox/srt-settings.default.sha256"
  out=$(mktemp); err=$(mktemp)
  run_entry "$out" "$err" -v "$SANDBOX_HOME_DIR:/workspace/home" || true
  if grep -q '"stale"' "$SANDBOX_HOME_DIR/.srt-settings.json" 2>/dev/null; then
    fail "stale srt default policy was not upgraded"
  elif [ -f "$SANDBOX_HOME_DIR/.srt-settings.json.bak" ] \
      && grep -q 'enableWeakerNestedSandbox' "$SANDBOX_HOME_DIR/.srt-settings.json"; then
    ok "stale srt default policy upgraded with backup"
  else
    fail "srt policy upgrade left an unexpected state"
  fi
  rm -f "$out" "$err" "$SANDBOX_HOME_DIR/.srt-settings.json" \
    "$SANDBOX_HOME_DIR/.srt-settings.json.bak" \
    "$SANDBOX_HOME_DIR/.sandbox/srt-settings.default.sha256"

  # Positive control FIRST: an allowed action must SUCCEED under srt with
  # the baked policy. Without this, a policy file srt cannot even read makes
  # every "blocked" check below pass for the wrong reason (observed: COPY
  # --chmod=0644 left the parent dir non-traversable and all fences
  # false-greened while srt just errored).
  if docker run --rm "${SRT_SECURITY_OPTS[@]}" --entrypoint bash "$TEST_IMAGE" -lc '
        command -v srt >/dev/null || exit 93
        cd /tmp
        srt --settings /usr/local/share/sandbox/srt-settings.json bash -c "touch /tmp/srt-ok-probe" \
          && [ -f /tmp/srt-ok-probe ]'; then
    ok "srt allows a policy-permitted write (positive control)"
  else
    fail "srt positive control failed — fences below are not trustworthy"
  fi
  if docker run --rm "${SRT_SECURITY_OPTS[@]}" --entrypoint bash "$TEST_IMAGE" -lc '
        command -v srt >/dev/null || exit 93
        cd /tmp
        touch "$HOME/ctl-probe" || exit 90
        if srt --settings /usr/local/share/sandbox/srt-settings.json bash -c "touch \"$HOME/srt-probe\"" 2>/dev/null; then
          exit 91
        fi
        [ ! -f "$HOME/srt-probe" ]'; then
    ok "srt blocks writes outside allowWrite"
  else
    fail "srt write fence did not hold"
  fi
  # curl flags must ride inside bash -c: bare `srt curl -sS ...` lets
  # commander parse -sS as srt's own -s(ettings) flag with value "S", and the
  # resulting refusal false-greened this check (observed live).
  # Both egress checks run with the cwd their write siblings use (/tmp, as
  # `cd /tmp` there): from the image WORKDIR (/) srt's bwrap template fails
  # "Can't find source path /home/dev/.bashrc: Permission denied" on some
  # kernels (measured on Docker Desktop's WSL2 VM, 2026-09-22) while CI's
  # tolerates it. Without the cd the block check passes vacuously — bwrap
  # dies before curl runs, the refusal reads as a fence — and the allow
  # control is what catches it, per its own failure text.
  if docker run --rm "${SRT_SECURITY_OPTS[@]}" --entrypoint bash "$TEST_IMAGE" -lc '
        command -v srt >/dev/null || exit 93
        cd /tmp
        if srt --settings /usr/local/share/sandbox/srt-settings.json bash -c "curl -sS --max-time 10 https://example.com" >/dev/null 2>&1; then
          exit 91
        fi
        exit 0'; then
    ok "srt blocks non-allowlisted egress"
  else
    fail "srt egress allowlist did not block example.com"
  fi
  if docker run --rm "${SRT_SECURITY_OPTS[@]}" --entrypoint bash "$TEST_IMAGE" -lc '
        command -v srt >/dev/null || exit 93
        cd /tmp
        srt --settings /usr/local/share/sandbox/srt-settings.json bash -c "curl -sS --max-time 20 https://api.github.com/zen" >/dev/null'; then
    ok "srt allows allowlisted egress (positive control)"
  else
    fail "srt allowlisted egress broken — the block above may be a refusal, not a fence"
  fi
}

# --- Isolated engine (live) ------------------------------------------------
# Brings up a THROWAWAY engine under a separate login, port and config dir,
# so a real engine of the active profile is never touched. Proves:
# separate engine, host cannot see its images, clean config, no binds,
# TLS client certs required, and (when the test image exists) that the
# sandbox image's Docker client reaches the engine over the engine network.
test_engine() {
  echo "=== engine ==="
  local login="sbxenginetest$$" port="${SANDBOX_ENGINE_TEST_PORT:-23769}" cfg tag
  cfg="$(mktemp -d "${TMPDIR:-/tmp}/sandbox-engine-test.XXXXXX")/config"
  tag="sandbox-engine-smoke-$$:latest"
  local sb=(env SANDBOX_LOGIN="$login" SANDBOX_ENGINE_PORT="$port" SANDBOX_ENGINE_CONFIG_DIR="$cfg" "$REPO_ROOT/bin/sandbox.sh")
  # shellcheck disable=SC2064 # expand now: the values are fixed for this run
  trap "${sb[*]} engine down --purge >/dev/null 2>&1 || true; rm -rf '$(dirname "$cfg")'" EXIT

  if "${sb[@]}" engine up; then ok "engine up"; else fail "engine up"; return 1; fi
  if "${sb[@]}" engine status; then ok "engine status: engine id differs from host id"; else fail "engine status"; fi

  local envl
  envl="$("${sb[@]}" engine env)"
  # shellcheck disable=SC2086 # word splitting is the documented usage
  if printf 'FROM busybox:1.36\nRUN echo isolated > /proof\n' \
       | env $envl docker build -q -t "$tag" - >/dev/null; then
    ok "build a tiny image on the isolated engine"
  else
    fail "build on the isolated engine"
  fi
  # shellcheck disable=SC2086
  if env $envl docker image inspect "$tag" >/dev/null 2>&1; then
    ok "isolated engine has the image"
  else
    fail "isolated engine lacks the image"
  fi
  if docker image inspect "$tag" >/dev/null 2>&1; then
    fail "host engine can see the isolated image"
  else
    ok "host engine does not see the isolated image"
  fi
  # shellcheck disable=SC2086
  if env $envl docker compose version >/dev/null 2>&1; then
    ok "docker compose works under the clean config"
  else
    say SKIP "docker compose plugin not installed on this host"
  fi

  if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(1 if set(d)&{"auths","credHelpers","credsStore"} else 0)' "$cfg/config.json"; then
    ok "clean config: no auths, credHelpers or credsStore"
  else
    fail "clean config holds credentials"
  fi

  local mounts
  mounts="$(docker inspect "$login-engine" --format '{{range .Mounts}}{{.Type}}:{{.Source}} {{end}}')"
  if grep -qE 'bind:|docker\.sock' <<<"$mounts"; then
    fail "engine has a host bind: $mounts"
  else
    ok "engine has no host binds and no host socket"
  fi
  if [[ "$(docker inspect "$login-engine" --format '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostIp}}{{end}}{{end}}')" == "127.0.0.1" ]]; then
    ok "engine port is bound to 127.0.0.1 only"
  else
    fail "engine port is not limited to 127.0.0.1"
  fi
  local empty_cfg
  empty_cfg="$(mktemp -d)"
  printf '{}\n' > "$empty_cfg/config.json"
  if env -u DOCKER_CONTEXT DOCKER_HOST="tcp://127.0.0.1:$port" DOCKER_CONFIG="$empty_cfg" docker info >/dev/null 2>&1 \
     || env -u DOCKER_CONTEXT DOCKER_HOST="tcp://127.0.0.1:$port" DOCKER_TLS_VERIFY=1 DOCKER_CERT_PATH="$empty_cfg" DOCKER_CONFIG="$empty_cfg" docker info >/dev/null 2>&1; then
    fail "engine answers without client certificates"
  else
    ok "engine refuses clients without its certificates"
  fi
  rm -rf "$empty_cfg"

  # docker save | docker load is the documented way to bring a host image in.
  local loaded
  loaded="sandbox-engine-load-$$:latest"
  # shellcheck disable=SC2086
  if docker image inspect busybox:1.36 >/dev/null 2>&1 || docker pull -q busybox:1.36 >/dev/null 2>&1; then
    docker tag busybox:1.36 "$loaded"
    if docker save "$loaded" | env $envl docker load -q >/dev/null && env $envl docker image inspect "$loaded" >/dev/null 2>&1; then
      ok "docker save | docker load moves a host image into the engine"
    else
      fail "docker save | docker load into the engine"
    fi
    docker image rm "$loaded" >/dev/null 2>&1 || true
  else
    say SKIP "busybox not available on the host engine for the save|load check"
  fi

  # In-sandbox client: the sandbox image has only a Docker client. Join the
  # engine network, as engine_attach_sandbox does for the real container.
  if docker image inspect "$TEST_IMAGE" >/dev/null 2>&1; then
    local certs out
    certs="$(dirname "$cfg")/inner"
    mkdir -p "$certs"; cp "$cfg"/ca.pem "$cfg"/cert.pem "$cfg"/key.pem "$certs"/; printf '{}\n' > "$certs/config.json"
    chmod 0644 "$certs"/*.pem
    out="$(docker run --rm --network "$login-engine-net" --user dev \
      --mount "type=bind,source=$certs,target=/engine,readonly" \
      -e DOCKER_HOST=tcp://sandbox-engine:2376 -e DOCKER_TLS_VERIFY=1 \
      -e DOCKER_CERT_PATH=/engine -e DOCKER_CONFIG=/engine \
      --entrypoint sh "$TEST_IMAGE" -c 'if [ -S /var/run/docker.sock ] || command -v dockerd >/dev/null; then echo daemon=yes; else echo daemon=no; fi; docker image inspect '"$tag"' --format ok' 2>&1)" || true
    if grep -qx 'daemon=no' <<<"$out" && grep -qx ok <<<"$out"; then
      ok "sandbox image: client only, reaches the engine at sandbox-engine:2376"
    else
      fail "sandbox image client check: $out"
    fi
  else
    say SKIP "sandbox image $TEST_IMAGE not built; in-sandbox client check skipped"
  fi

  if "${sb[@]}" engine down --purge >/dev/null \
     && ! docker ps -a --format '{{.Names}}' | grep -qx "$login-engine" \
     && ! docker volume ls --format '{{.Name}}' | grep -q "^$login-engine" \
     && [[ ! -e "$cfg" ]]; then
    ok "engine down --purge removes container, volumes and config"
  else
    fail "engine down --purge left state behind"
  fi
}

# --- Dispatch --------------------------------------------------------------
case "${1:-all}" in
  static)     test_static ;;
  build)      test_build ;;
  functional) test_functional ;;
  engine)     test_engine ;;
  all)        test_static; test_build && test_functional ;;
  *) echo "usage: $0 {static|build|functional|engine|all}" >&2; exit 2 ;;
esac

echo
echo "tests: $PASS pass, $FAIL fail"
[[ $FAIL -eq 0 ]]
