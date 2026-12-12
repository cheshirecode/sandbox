# sandbox

Ephemeral Docker dev sandbox for personal-OSS work, with **structural identity
isolation** from your work-machine credentials.

The sandbox auto-detects your GitHub login via `gh api user` and ties every
volume, image tag, and container name to it — so this repo works for any
fork without editing config.

Designed by a Karpathy-style multi-agent council. Decision trail lives in
the commit history (search for "council Stage 6" in `git log`).

## Why

- You have two GitHub identities (work + personal). You want a structural
  wall between them, not a `direnv exec` discipline alone.
- You want to `apt install <thing>` while exploring a repo without
  polluting your host OS.
- You want learnings from each session to flow back into committable
  artifacts (dotfiles install scripts, manifest entries, skills) via the
  snapshot-diff autosave hook.

## Zero-config LLM auth & Hermes Agent

The sandbox auto-pipes host LLM credentials into the container via tmpfs:
- **Hermes Agent (Nous Research)**: Pre-installed via `uv`. Inherits OpenRouter credentials from host (`~/.local/share/opencode/auth.json` or `OPENROUTER_API_KEY`) or existing `~/.hermes/config.json`. Persistent memory, skills, cron schedules, and sessions survive `docker rm` in the `<login>-hermes` named volume.
- **Claude Code**: Inherits Anthropic OAuth credentials. Sessions persist in `<login>-claude`.
- **OpenAI Codex**: Inherits Codex credentials. Sessions persist in `<login>-codex`.

**No keys, env vars, or login flows required** as long as your host has working credentials. Run Hermes Agent instantly with:
```bash
bin/sandbox.sh hermes
```
or start the messaging gateway with `bin/sandbox.sh gateway`.

## First-time setup (fresh machine walkthrough)

```bash
# 1. Host prereqs (macOS shown; Linux is `apt`/`dnf`/`brew`).
brew install gh docker direnv orbstack
gh auth login                          # personal GitHub account
                                       # (work-account login goes elsewhere)

# 2. Choose a workspace directory. The sandbox repo will sit INSIDE it;
#    the workspace is what gets bind-mounted into the container as /workspace/oss.
mkdir -p ~/oss && cd ~/oss

# 3. Clone the sandbox. Its location determines the workspace (the parent dir).
git clone https://github.com/<your-login>/sandbox.git
cd sandbox

# 4. Verify the auto-detection picked your identity:
bin/sandbox.sh doctor

# Expected output:
#   INFO github login:   <your-login>
#   INFO image:          <your-login>/sandbox:v1
#   INFO container name: <your-login>-sandbox
#   INFO volumes:        <your-login>-toolchains, <your-login>-gh
#   OK   workspace      /Users/<you>/oss
#   OK   sandbox $HOME  /Users/<you>/oss/.sandbox-home
#   OK   inbox          /Users/<you>/oss/learnings-inbox

# 5. First run — builds the image, drops you into a shell.
bin/sandbox.sh up

# Inside the container you have:
#   - The host workspace (cloned repos, edit-in-place) at /workspace/oss
#   - Persistent $HOME at /workspace/home (bind, host-inspectable)
#   - Toolchain caches at /workspace/home/.cache/toolchains (named volume)
#   - gh auth state at /workspace/home/.config/gh (named volume)
#   - HTTPS-only git remotes (SSH keys don't tunnel in)
#   - gpgsign off, refused-env guard for work-identity-shaped env vars
```

## Layout (auto-derived)

```
host                                       container             type      purpose
$SANDBOX_WORKSPACE/                    →   /workspace/oss        bind      OSS source-of-truth
$SANDBOX_WORKSPACE/.sandbox-home/      →   /workspace/home       bind      $HOME (gitignored runtime)
$SANDBOX_WORKSPACE/learnings-inbox/    →   /workspace/inbox      bind      autosave dumps (gitignored)
<login>-toolchains volume              →   /workspace/home/.{nvm,rustup,cargo}     toolchain caches (GB-scale)
<login>-gh volume                      →   /workspace/home/.config/gh              gh oauth state
<login>-hermes volume                  →   /workspace/home/.hermes                 Hermes memories, skills, cron, sessions
<login>-claude volume                  →   /workspace/home/.claude                 Claude Code sessions & state
<login>-codex volume                   →   /workspace/home/.codex                  Codex sessions & state
```

`SANDBOX_WORKSPACE` defaults to the directory CONTAINING this repo. Override
via `SANDBOX_WORKSPACE=/some/path bin/sandbox.sh up`.

Two named volumes survive `docker rm` (toolchains stay; gh auth persists).
Everything else is on host bind mounts and inspectable from your editor.

## Identity isolation

- HTTPS-only remotes inside the container. No SSH agent forwarding — that
  would tunnel your work SSH key into the sandbox.
- `GH_TOKEN` piped via tmpfs `/run/secrets/`, never `-e`, never build args.
  Re-injected on every `sandbox.sh up`; shredded after the entrypoint reads it.
- Entrypoint REFUSES to start if `GITHUB_TOKEN` (work-identity-shaped) is
  present, or if any env var name matches `SANDBOX_REFUSE_PATTERNS`. That
  pattern is yours to set in your personal `.envrc` (e.g.
  `MYCORP|VENDOR_INTERNAL`); it defaults to empty, so set it or nothing extra
  is refused.
- Git identity AUTO-DERIVED from `gh api user` against the piped token —
  whoever owns the token gets credited; no hardcoded names.
- gpg signing disabled inside the sandbox.
- Per-command policy via `srt` (Anthropic sandbox-runtime, preinstalled):
  `srt <cmd>` runs `<cmd>` under a deny-by-default egress allowlist plus a
  secrets fence (`~/.ssh`, `/run/secrets`, piped credential files are
  read-denied). Default policy is installed to `~/.srt-settings.json` on
  first start; edit that copy to customize. Inside a container srt runs in
  `enableWeakerNestedSandbox` mode — weaker than host srt, still a real
  egress allowlist for untrusted commands.
- srt on an Ubuntu 24.04+ host needs
  `sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0`. Ubuntu
  25.04+ also loads the AppArmor profile `bwrap-userns-restrict`, which
  attaches to `/usr/bin/bwrap` and makes every srt command fail with
  `apply-seccomp: write /proc/self/setgroups ... Permission denied`. The
  image puts a copy of bwrap at `/usr/local/bin/bwrap`, which srt uses and
  no host profile names, so you do not have to change that profile.
- The policy content comes from the `generic-agent` pack of
  [srt-policy-packs](https://github.com/cheshirecode/srt-policy-packs); this
  repo is its first consumer. `srt-settings.json` is a **vendored** render of
  that pack plus `srt-settings.overlay.json` (the sandbox-only extras) and the
  `--nested` derivation — so container start does no network fetch. Do not
  hand-edit `srt-settings.json`: edit the overlay, then run
  `tools/sync-srt-policy.sh`. `tests/run.sh static` fails on drift when a
  pack checkout is present (`SRT_POLICY_PACKS=/path/to/srt-policy-packs`).

## Workflow extraction

Snapshot-diff, not interception. On entry: `dpkg --get-selections`,
`pip freeze`, `npm ls -g`, `env`, `ls $HOME/bin/`. On exit (TERM/INT/EXIT
trap): diff and dump to `$SANDBOX_INBOX_DIR/<iso-timestamp>/`. SIGKILL
loses ≤5min thanks to a periodic background autosave.

Secret-shape filter: env diffs strip values matching AWS (`AKIA*`),
Google (`AIza*`), OpenAI (`sk-*`), GitHub (`ghp_*`, `github_pat_*`) so
key shapes never land in inbox files.

You never get an auto-commit. Use your editor:
```
ls -lt $SANDBOX_INBOX_DIR/
$EDITOR $SANDBOX_INBOX_DIR/<latest>/
```
Cherry-pick what's worth promoting into the relevant dotfiles file by hand.

## Tied to which login?

- `gh api user` against the host's `gh auth token` (your personal account).
- Override: `SANDBOX_LOGIN=somename bin/sandbox.sh up`.

Inside the container, `gh api user` against the piped token confirms the
same login — both sides agree. If you forked this repo, the volumes
auto-namespace to your login on first `up`.

## Workspace-local repos

Two bind mounts (see `mounts.env`):

| Host | Container | Use |
|------|-----------|-----|
| `$SANDBOX_WORKSPACE` (default: parent of this repo, e.g. `~/Documents/oss`) | `/workspace/oss` | Personal-OSS repos (`_worklog`, `dotfiles`, …) |
| `$SANDBOX_PROJECTS_DIR` (default: sibling `~/Documents/projects`) | `/workspace/projects` | Work-internal repos (`factory-brief`, `ui`, …) |

Edit and commit on the host with the matching tree identity (`oss/.envrc` vs
`projects/.envrc`). Use the sandbox only to verify (e.g. `npm test`):

```bash
docker exec cheshirecode-sandbox bash -lc 'cd /workspace/projects/factory-brief && npm test'
```

Recreate the container after mount changes: `bin/sandbox.sh down && bin/sandbox.sh up --no-attach`.

Use `source ~/Documents/oss/.envrc` before `up` so the piped gh token is
`cheshirecode`, not a work account.

## Subcommands

```
bin/sandbox.sh up               build (if needed) + run + drop into shell
bin/sandbox.sh hermes [args...] launch Hermes Agent interactive TUI
bin/sandbox.sh gateway [args...]launch Hermes Agent messaging gateway
bin/sandbox.sh exec <cmd>       run <cmd> in the running container
bin/sandbox.sh run-headless <cmd> [args...]
                                non-TTY run with stdout/stderr/exit/meta artifacts
bin/sandbox.sh status           list all sandbox profiles on host
bin/sandbox.sh list             list all sandbox profiles on host
bin/sandbox.sh test-repo <name> clone + install + npm test (cheshirecode/*)
bin/sandbox.sh down             stop the container (autosave fires)
bin/sandbox.sh rebuild          force rebuild the image
bin/sandbox.sh doctor           check host preconditions + show layout
bin/sandbox.sh verify-llm-auth  in-container check: piped LLM creds work?
bin/sandbox.sh nuke [--all]     remove container + image + named volumes
                                + the isolated engine (--all also removes runtime dirs)
bin/sandbox.sh engine up|status|env|down
                                isolated Docker engine (see "Isolated Docker engine")
```

For daemon or agent callers, prefer `run-headless` over `exec`:

```bash
bin/sandbox.sh up --no-attach
bin/sandbox.sh run-headless bash -lc 'pwd; git status --short'
```

Each invocation writes a host-inspectable artifact directory under
`learnings-inbox/headless-runs/<run-id>/` containing `command.txt`,
`stdout.log`, `stderr.log`, `exit_code`, and `meta.env`. This is the
intended wrapper for worklog-manager dry-runs: inspect full artifacts locally,
then post only redacted summaries back to GitHub Issues.

Agents can inspect the active profile without parsing the human table or raw logs
(host Python 3 required):

```bash
bin/sandbox.sh status --json
bin/sandbox.sh run-result 20260918T120000Z-123
# Both accept the existing --profile=<name> selector.
```

Both commands emit JSON with `schema_version: 1` and `profile` (`null` for the
implicit default). Status uses the selected Docker/Podman runtime and returns `container` and
`state`, including `absent`; a runtime failure returns
`error: "runtime_unavailable"` and exits 2.
Plain `status` retains the all-profile human table. Run results return `run_id`,
`state`, `exit_code`, `started_at`, and `ended_at`. States are `succeeded`,
`failed`, or `incomplete`. Incomplete means completion is unproven, including
an active or interrupted run; it does not claim the command is still running.
Completion requires matching exit codes and end metadata. A failed command is
still a successfully retrieved result (CLI exit 0); inspection errors exit 2.

Receipt reads are size-limited, refuse symlinks and non-regular files, and check
the recorded profile, login, container, and workspace. Commands, logs, environment,
and filesystem paths are excluded from JSON. Existing receipts remain readable;
missing, malformed, or mismatched evidence never becomes a successful run.
Profile selectors must start with a letter or digit and contain only letters,
digits, dots, underscores, and hyphens. Profile files remain trusted local shell
configuration, not a boundary for untrusted callers.

This adapts [Impresspress](https://github.com/impresspress/impresspress)'s typed
operations and explicit result states to the
existing CLI. It does not expose Docker or arbitrary shell execution through
WebMCP. A future browser integration must use its own authenticated operation
allowlist; this ephemeral sandbox still publishes no browser ports.

Inbox curation: just `ls -lt $SANDBOX_INBOX_DIR/`. Files are files.

Functional tests use a disposable home, inbox, and uniquely named container;
they do not clear live run receipts or rewrite the active sandbox identity.

## Isolated Docker engine

`bin/sandbox.sh engine` starts a second Docker engine that is separate from
your host engine. Use it for untrusted builds and runs. Any Docker tool can
use it through standard Docker variables. The sandbox does not know or name
its consumers.

```
bin/sandbox.sh engine up              start the engine
bin/sandbox.sh engine status          endpoint, engine id, host id (must differ)
bin/sandbox.sh engine env             print the variables to use
bin/sandbox.sh engine env --inside    the same, for use inside the sandbox container
bin/sandbox.sh engine down [--purge]  remove it (--purge also removes volumes + config)
```

**How it is built.** The engine is a Docker-in-Docker (dind) container,
`<login>-engine`, image `docker:29.9.3-dind` (override with
`SANDBOX_ENGINE_IMAGE`). It has its own network (`<login>-engine-net`) and its
own named volumes (`<login>-engine-data`, `<login>-engine-certs`). It gets no
host bind mounts and no host Docker socket. The sandbox container gets only a
Docker client and the endpoint. It is never the engine host.

**Endpoint.** TLS with client certificates on `127.0.0.1:23760` only (override
with `SANDBOX_ENGINE_PORT`). A client without the certificates cannot connect.
Inside the sandbox container, the endpoint is `tcp://sandbox-engine:2376`.

**How a consumer uses it.** Set the variables for one command. Do not export
them in your shell: an export also moves every other Docker call, including
the host calls in `bin/sandbox.sh`.

```bash
env $(bin/sandbox.sh engine env) docker build -t demo .
env $(bin/sandbox.sh engine env) docker compose up -d
env $(bin/sandbox.sh engine env) <any tool that runs docker>
```

`engine env` prints four lines: `DOCKER_HOST`, `DOCKER_TLS_VERIFY`,
`DOCKER_CERT_PATH` and `DOCKER_CONFIG`. `DOCKER_CONFIG` is a clean folder at
`~/.config/sandbox/engine/<login>/` (override with
`SANDBOX_ENGINE_CONFIG_DIR`). It holds the client certificates, an empty
`config.json` (no `auths`, `credHelpers` or `credsStore`), and links to your
`~/.docker/cli-plugins`, so `docker compose` and `docker buildx` work. This
folder is outside every sandbox bind mount, so code in the sandbox cannot
change the plugins that your host CLI runs.

Why not only a Docker context name: a clean `DOCKER_CONFIG` hides the host
contexts, and without a clean config the host CLI sends your registry
credentials to the isolated engine. So the contract is the endpoint plus the
clean config. To check which engine a tool uses, run
`env $(bin/sandbox.sh engine env) docker info --format '{{.ID}}'` and compare
with `docker info --format '{{.ID}}'`. `docker context show` does not tell you,
because `DOCKER_HOST` overrides the context.

**Host paths do not exist on this engine.** The engine cannot see your host
files. A bind mount such as `-v "$PWD:/src"` or a compose `./dir:/x` volume
does not fail. The engine creates an empty folder and mounts that, with no
error. Consumers must move files in a different way:

- Build: stream the context. `tar -c . | docker build -` or `docker build -
  < Dockerfile`. `docker build .` also works, because the CLI uploads the
  context.
- Run with input files: create a named volume, `docker create` a container
  that uses it, `docker cp` the files in, then `docker start -a`.
- Get output files: `docker cp <container>:/out ./out`.

**Private images.** The engine has no registry credentials, by design, so it
cannot pull private images. Pull on your host engine, then copy the image in:

```bash
docker pull <private-image>
docker save <private-image> | env $(bin/sandbox.sh engine env) docker load
```

**Security notes.** dind needs `--privileged`. Code that controls the engine
is root in the engine container, and a privileged container can reach the
kernel of the Docker VM or Linux host. The engine is a separate engine with
no host files and no host credentials. It is not a VM boundary. Never use a
default OrbStack machine for this: it mounts `/Users` read-write.

### Per platform

| Platform | Status | Steps |
|---|---|---|
| macOS, OrbStack | Tested on a Mac (`tests/run.sh engine`, 12 checks) | `bin/sandbox.sh engine up` |
| macOS, Docker Desktop | Not tested | Same as OrbStack |
| Linux, rootful Docker | Tested in CI (`engine` job on `ubuntu-latest`) | `bin/sandbox.sh engine up` |
| Linux, rootless Docker | Not supported by `engine up`; manual steps below are not tested | dind needs `--privileged`. `engine up` refuses with exit 69 |
| Windows, Docker Desktop + WSL2 (WSL shell) | Not tested | Run `bin/sandbox.sh engine up` in the WSL shell |
| Windows, native PowerShell | Not tested | Steps below |
| CI, GitHub Actions `ubuntu-latest` | Tested (`engine` job in `.github/workflows/ci.yml`) | `./tests/run.sh engine` |
| CI, macOS or Windows runners | Not supported | These runners have no Linux Docker engine |

**Linux rootless (manual, not tested).** Run a second rootless daemon with its
own data and socket. Then point `DOCKER_HOST` at its socket and use a clean
config folder:

```bash
mkdir -p -m 700 "$XDG_RUNTIME_DIR/sandbox-engine" ~/.config/sandbox/engine/rootless
echo '{}' > ~/.config/sandbox/engine/rootless/config.json
XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR/sandbox-engine" \
  dockerd-rootless.sh --data-root ~/.local/share/sandbox-engine &
env DOCKER_HOST="unix://$XDG_RUNTIME_DIR/sandbox-engine/docker.sock" \
    DOCKER_CONFIG=~/.config/sandbox/engine/rootless docker info
```

This daemon runs as your user on the same file system, so a consumer can
still bind-mount your host files into it. It isolates images and
credentials, not files.

**Windows native PowerShell (not tested).** Start the engine from the WSL
shell with the config folder on the Windows disk, so that Windows can read
the certificates:

```bash
SANDBOX_ENGINE_CONFIG_DIR=/mnt/c/Users/<you>/.sandbox-engine bin/sandbox.sh engine up
```

Then, in PowerShell, set the variables for one command and remove them:

```powershell
$env:DOCKER_HOST='tcp://127.0.0.1:23760'; $env:DOCKER_TLS_VERIFY='1'
$env:DOCKER_CERT_PATH="$HOME\.sandbox-engine"; $env:DOCKER_CONFIG="$HOME\.sandbox-engine"
docker info --format '{{.ID}}'
Remove-Item Env:DOCKER_HOST, Env:DOCKER_TLS_VERIFY, Env:DOCKER_CERT_PATH, Env:DOCKER_CONFIG
```

Pass the same `SANDBOX_ENGINE_CONFIG_DIR` to every later `engine` command.
Tools that start with `#!/bin/sh` do not run in PowerShell; run them in WSL.

## Node versions and work repos

The image bakes a default Node major so common JS repo checks do not start
with `sudo apt-get install nodejs npm`. Default is Node 20 for stability, but
some repos now pin `engines: node>=22` or `node>=24`. For those, rebuild the
sandbox image with the repo's required major:

```bash
SANDBOX_NODE_MAJOR=24 bin/sandbox.sh rebuild
bin/sandbox.sh up --no-attach
```

Keep the identity boundary separate from the runtime boundary. Work repos
under `/workspace/projects` are mounted for verify-only runs with the personal
OSS sandbox identity still active. Edit and commit those repos on the host
with the matching parent-tree identity; use the sandbox for dependency/test
execution, or use the repo's own Docker setup when it is the stronger
environment contract.

## Reproducibility (clear + repeat from scratch)

The whole setup is scriptable and idempotent. To verify on your own machine,
or to onboard a fresh box (yours, a fork-owner's, or a CI runner):

```bash
# Fresh setup or first install
bin/setup-from-scratch.sh

# To force-rebuild image:
bin/setup-from-scratch.sh --rebuild

# To also verify your real LLM creds authenticate inside the container:
bin/setup-from-scratch.sh --verify-creds

# Nuke everything and prove the setup script reproduces it:
bin/sandbox.sh nuke --all
bin/setup-from-scratch.sh

# CI runs this same path on every push (job: fresh-machine-emulation),
# proving the "works on a vanilla Linux machine" promise.
```

The setup script's stages are visible at the top of `bin/setup-from-scratch.sh`
— each prints a `=== N/6 ===` header so you can watch the pipeline.

## Multiple instances from one repo (worktree + direnv pattern)

You can manage several concurrent or switchable sandboxes from this
single repo by leaning on `git worktree` + `direnv`. **No code changes**
— the existing `SANDBOX_LOGIN` env override already namespaces the
container, image, and named volumes.

```bash
# Add a worktree per instance. Each worktree is its own working dir.
git worktree add ../sandbox-foo
git worktree add ../sandbox-bar

# Per worktree, set a distinct SANDBOX_LOGIN via direnv:
cd ../sandbox-foo && echo 'export SANDBOX_LOGIN=cheshirecode-foo' > .envrc && direnv allow
cd ../sandbox-bar && echo 'export SANDBOX_LOGIN=cheshirecode-bar' > .envrc && direnv allow

# Now each worktree spins up an isolated sandbox:
cd ../sandbox-foo && bin/sandbox.sh up   # container: cheshirecode-foo-sandbox
cd ../sandbox-bar && bin/sandbox.sh up   # container: cheshirecode-bar-sandbox
```

Each instance gets its own container, image tag, and named volumes
(`<login>-toolchains`, `<login>-gh`, `<login>-claude`, `<login>-codex`).
Workspace bind-mount is the worktree's parent dir, so projects don't
collide.

A worktree in its own folder (for example `sandbox-worktrees/x`) derives
that folder as the workspace, with a new, empty `.sandbox-home`. `doctor`
and `up` warn when the main checkout's workspace has a `.sandbox-home` and
the derived one has none. Set `SANDBOX_WORKSPACE` (and `SANDBOX_LOGIN` for a
separate container) in that worktree's `.envrc`.

To see what's running across all instances: `bin/sandbox.sh status` (alias
for `list`). To list raw Docker volumes: `docker volume ls`. `bin/sandbox.sh nuke` operates on the
**current** `$SANDBOX_LOGIN` only, so one worktree's nuke doesn't
touch the others.

## Installing LLM CLIs inside the sandbox

The auto-pipe lands Anthropic + Codex credentials at the canonical
paths inside the container, but the **CLIs themselves are not in the
image** (image stays small; install-as-needed per the user-choice
principle). After your first `bin/sandbox.sh up`, install them once:

```bash
# Inside the sandbox shell:
node --version && npm --version
npm install -g @anthropic-ai/claude-code @openai/codex
claude auth status      # should show your host's logged-in account
codex login status      # same
```

The `<login>-toolchains` named volume persists the npm cache, so
re-installs after `nuke` (without `--all`) are fast.

To verify the auto-piped credentials actually authenticate the CLIs:

```bash
# From host:
bin/sandbox.sh verify-llm-auth
```

## On Cursor support

Cursor is **not** in the sandbox's BYO-keys-free auto-pipe today.
`cursor-agent` typically logs in against an employer-tied account (the
sandbox's identity-isolation explicitly refuses work credentials). If
your `cursor-agent status` shows a personal-OSS account, this can be
revisited. Otherwise: continue to use Cursor on the host, not inside
the sandbox.

## Not in v1

- **devcontainer Features registry** — would inflate image / build time.
  Revisit when the v1 footprint stabilizes.
- **`--cap-drop=ALL`** — needs `install.sh` to be apt-free at entrypoint
  first. Hardening backlog.
- **Token expiry auto-refuse** — `gh auth token` has no TTL API for
  classic PATs. We warn (not refuse) when the response header is present.
- **Auto-rebuild on Dockerfile hash change** — manual `sandbox.sh rebuild`
  is enough for one user. Reconsider with evidence.
- **Skill-dir RO bind-mount** as a generic "drop tools into the sandbox"
  mechanism — `~/.claude/skills/` style. YAGNI until a real caller.

## OrbStack vs Docker Desktop

`bin/sandbox.sh` works on either. OrbStack is 2-3× faster on macOS (VirtioFS
+ lighter VM) and free for personal use:

```
brew install orbstack
```

`bin/sandbox.sh doctor` prints a tip if it detects Docker Desktop.

**Migration verified (2026-06-07):** sandbox lifecycle works end-to-end on
OrbStack with no script changes — `up --no-attach`, `exec`, `test-repo`,
`down`, and `nuke` behave identically. Named volumes (`<login>-toolchains`,
`-gh`, `-claude`, `-codex`) survive a `tar`-stream copy between Docker
contexts (`docker --context=desktop-linux run ... tar -cf -` →
`docker --context=orbstack run ... tar -xf -`); the migrator's built-in
`orbctl docker migrate` only copies volumes attached to running containers,
so detached named volumes need this manual step.

## Testing

```
./tests/run.sh static      # shellcheck + mounts↔devcontainer sync + JSON parse
./tests/run.sh build       # docker build + image-size budget
./tests/run.sh functional  # 9 image-based behavior tests (identity isolation,
                           # token wipe, HTTPS rewrite, secret-shape filter, etc.)
./tests/run.sh engine      # live isolated-engine smoke (starts a throwaway dind)
./tests/run.sh all         # static → build → functional
```

Tests use literal `fake-token-...` ASCII strings to exercise the entrypoint's
read-and-shred path. No real credentials transit the test boundary.

## License

[Unlicense](./LICENSE).
