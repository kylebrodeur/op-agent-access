# Changelog

All notable changes to this project are documented in this file.
Format loosely follows [Keep a Changelog](https://keepachangelog.com/); versions are MAJOR.MINOR.PATCH.

## [1.6.0] (2026-12-27)

### Added

- **`bin/op-run`**: run any command under service-account mode with zero
  authorization prompts. Token sources, in precedence order: the ambient
  `OP_SERVICE_ACCOUNT_TOKEN`, the `OP_SERVICE_ACCOUNT_TOKEN_CMD` resolver
  (same as op-read), or `--profile <name>`, a mode-0600 file under
  `~/.config/op-run/profiles.d/` (name-checked, perms-checked) so one host
  can hold several audited identities and pick one per command line
  without leaking any of them into the calling shell (`set -a; source` in
  a persistent session exports the token to every later command: seen
  live). `--envfile <file>` resolves an `op://`-reference env file first
  (same shape as op run). `--check` validates the token shape and that op
  authenticates as a service account.
- Live on this host with profile `omarchy-agent` (FinOps-Ops +
  Omarchy-Dev): full copy check + stack env resolution with zero prompts.

### Fixed

- **op-read's bounded read no longer trusts a pretender `timeout`.** The
  omp/pi shell ships a `timeout` builtin whose semantics differ from GNU
  coreutils (kills on expiry but exits 0, not 124): op-read ran unbounded
  reads through it and reported success. The timeout path now requires
  the binary to identify as GNU coreutils; everything else is treated as
  absent (documented unbounded behavior on dev hosts; installer-built
  images always carry GNU coreutils). Detected live on this host.

## [1.5.0] (2026-12-27)

### Changed

- **Copies keep the primary's title: no " (copy)" suffix.**
  - `copy`/`resync` title the copy exactly like the primary (lineage lives
    in the copy tag + Sync section; refs are by item ID, so a same-title
    item is unambiguous).
  - `mark` now strips a trailing " (copy)" (and `--keep-title` strips it
    too), covering the suffix 1Password's app adds automatically on
    Duplicate - the suffix never survives a scripted workflow.
  - `scan` already grouped by title ignoring the suffix, so doubled-up
    titles from older tooling still cluster correctly.
- Fixture set extended: suffixless copy title, keep-title strip, plus the
  existing keep-the-ID assertions.

## [1.4.1] (2026-12-26)

### Fixed

- **Corrected the service-account vault-reach claims.** Live testing plus
  1Password's docs ([limitations](https://www.1password.dev/service-accounts/get-started#limitations)):
  the account's built-in `Personal` vault **can** be granted at SA creation
  (contradicting the docs' own limitation list; treat as a bonus, not
  load-bearing), while `Employee`, `Private` and the default `Shared` vault
  are hard-blocked by the platform, not a team setting. The earlier
  "service accounts cannot open built-in vaults" wording in `identity`,
  `check` and `AGENT_SETUP.md` said Personal alongside the blocked set;
  every place now separates the two.
- `AGENT_SETUP.md` notes the blocked-vault workflow: an operator copies any
  needed Employee/Shared value into a created vault; agents read it there.

## [1.4.0] (2026-12-26)

### Added

- **`op-copies.sh identity`**: read-only report of which identity op is
  running as (desktop user vs service account), the identity type from
  `op whoami`, and the reachable vault list. Exists so agents can tell
  "the copy's primary is unreadable (SA scope)" apart from "the primary
  is gone" before running check/resync.
- Service-account-aware diagnostics: `check` and `resync` now say
  `PRIMARY UNREADABLE HERE` (SA cannot open a built-in vault) instead of
  `PRIMARY MISSING` when `OP_SERVICE_ACCOUNT_TOKEN` is set, with the
  desktop-mode remedy in the message.
- `AGENT_SETUP.md`: a "Which identity am I running as" section with the
  desktop/SA comparison table and the one-SA-per-reach rule.

### Tests

- identity fixtures: desktop mode reports desktop + reachable vaults;
  SA mode reports the SA line and the built-in-vault warning.

## [1.3.0] (2026-12-26)

### Changed

- **`resync` updates the copy in place (merge) instead of rebuilding it.**
  A value-rotation sync now edits the copy's fields in one `op item edit`,
  so the copy's **item ID survives** and every `op://<vault>/<item-id>/<field>`
  ref pointing at the copy keeps working. Previously every resync archived the
  old copy and minted a new item ID, silently breaking all item-ID refs (and
  costing each consumer a manual ref rewrite).
  - Merge refuses and falls back to the old rebuild path when the structural
    shapes differ (the copy holds a field the primary no longer has, or the
    primary has a field kind `op` cannot write): an intentional-rotation
    divergence is possible there, so a human decides.
  - OTP fields keep their existing behavior (excluded from merge and from
    drift hash: the stored setup value only).
- `synced_at` now records full precision (`date +%FT%T%z`) instead of
  date-only, so two syncs in one day are distinguishable in audit.

### Tests

- fake-op `item edit` parses bare `<label>[<kind>]` assignments (no section)
  and hits sectionless fields; the resync fixtures now assert the item ID is
  kept, the rotated value lands, and the rebuild fallback fires for a copy
  with an extra field the primary lacks.
- Removed a pre-existing em dash from a doctor error message (prose gate).

## [1.2.0] (2026-12-11)

### Added

- **macOS/Linux dev-host support (`--local`)**: agents running on your own
  machine can read the **desktop app's signed-in account** (same `op://`
  refs, no service-account token, no orchestrator, approvals governed by the
  desktop app's own security settings rather than ad-hoc prompts.
  - `install-op.sh --local` installs the native CLI (macOS universal / Linux
    binary) to `~/.local/bin` by default (user-writable; no sudo), with the
    `op --version` gate running locally.
  - `op-read --local` skips service-account token resolution entirely and
    invokes the desktop-backed `op`. Both modes share timeout policy
    (`OP_READ_TIMEOUT`) and ref validation.
  - Combines with other flags: `op-read --local --check`,
    `op-read --local --print …`.
- Live-verified on a macOS host: `--local --check` reports desktop-account
  mode; `--local --print <ref>` reaches the desktop app's account.

## [1.1.2] (2026-12-11)

### Added

- **`--arch universal`** (previously documented but unimplemented): fetches
  BOTH arch zips and installs the one matching the runtime's `uname -m`,
  for multi-arch images built on one host. Decision happens at install time,
  not build time. Signature verification and the sha256 pin apply to the
  selected binary.
- **Time-bounded reads in `op-read`**: `op` gets `OP_READ_TIMEOUT` seconds
  (default 30) before it is killed, with a distinct exit code 6. One
  attempt, no retries; a failed secret read should be loud, not silently
  retried into a possible stale value. Graceful fallback to unbounded reads
  on hosts without GNU `timeout` (macOS dev hosts; image targets always
  have it).
- Tests: universal-arch install, timeout policy (non-numeric refusal, empty
  = documented default, short-timeout kill → exit 6 on GNU-timeout hosts).

## [1.1.1] (2026-12-10)

### Fixed

- **`OP_SERVICE_ACCOUNT_TOKEN_CMD` delivered no token to op**: the resolved
  token lived in a plain shell variable and `exec op` starts with the
  untouched environ, so command-supplied tokens failed with "No accounts
  configured for use with 1Password CLI". The validated token is now
  `export`ed before `exec` (regression-tested: a stub `op` asserts it
  receives the variable).
- **Signature verification blocked on HTTPS-only proxies**:
  `gpg --keyserver --receive-keys` uses HKP (port 11371), usually blocked in
  agent sandboxes. The AgileBits signing key is now **committed** at
  `keys/agilebits-cli.asc` and imported locally with a fingerprint check, so
  no keyserver access needed. HTTPS keyserver lookup remains a fallback, and
  `OP_SIGNING_KEY_FILE` supports air-gapped builds.
- **`--sha256` ambiguity**: docs/usage now state the digest is of the
  **extracted `op` binary, not the zip**. A successful signature verify
  prints the binary's sha256 for reuse as a gpg-less pin. Example pins
  updated to op 2.43.0 linux/amd64
  (`146b8df0456c97298137…84b76a2`).

## [1.1.0] (2026-12-10)

### Fixed

- **Dash/Debian install failure**: `install-op.sh` is now documented as
  bash-only and every curl-pipe example uses `| bash -s --`. On Debian/Ubuntu,
  `/bin/sh` is dash and rejected `set -o pipefail`, breaking the README's
  `| sh` one-liner.
- **`op-read` refused vault/item names with spaces**: refs reach `op read` as
  a single quoted argv element (no shell evaluates them), so spaces are safe
  and common. Validation now rejects only control characters; the `op://`
  prefix check and 512-char cap remain.
- **`--prefix ""` installed to `/`**: empty and relative prefixes are refused;
  the prefix directory is created (`mkdir -p`) before install instead of
  failing when absent.
- **Tests failed on machines without `op`**: the validation suite now runs
  against a stub `op` on a temp PATH (offline, host-independent); the
  real-network install suite runs after and remains skippable.

### Added

- **Authenticity verification before install**: `gpg --verify op.sig op`
  against AgileBits' published PGP key
  (`3FEF9748469ADBE15DA7CA80AC2D62742012EA22`, keyserver.ubuntu.com), per the
  official CLI verification docs. When gpg is unavailable in the build
  environment, an explicit `--sha256 <digest>` pin is the fail-closed
  override. Without either, install refuses (exit 3); nothing installs
  unverified.
- **`OP_SERVICE_ACCOUNT_TOKEN_CMD`**: name a command that *prints* the token
  (e.g. a secret-manager CLI) and `op-read` fetches it at call time, so the
  raw token never sits in plain-text environment variables. An already-set
  `OP_SERVICE_ACCOUNT_TOKEN` takes precedence. Documented as a third
  secret-injection pattern alongside Modal / Docker / CI.
- **Tests**: token-cmd resolver (print / pasted-line / empty), space-containing
  refs, fail-closed verification (no-gpg-no-pin and wrong-digest), prefix
  sanity.

## [1.0.0] (2026-12-10)

### Added

- `bin/install-op.sh`: image-build installer; resolves the latest op 2.x from
  Agilebits' update-check API, downloads `op_linux_{amd64,arm64}` from
  `cache.agilebits.com`, installs to a configurable prefix, and gates the
  build on `op --version` (with a zip-integrity fallback when cross-targeting
  from a non-Linux host).
- `bin/op-read`: fail-closed runtime wrapper for cloud agents; validates the
  raw `ops_…` service-account token shape (early, readable errors for the
  pasted-`KEY=value` mistake that otherwise surfaces as op's cryptic
  `failed to DecodeSACredentials`), validates `op://` refs before use,
  resolves by env-var name (ref stays out of argv) or literal `--print`,
  passes `--no-newline`, never echoes or persists secret values.
- `docs/AGENT_SETUP.md`: the agent contract with service-account provisioning
  (least-privilege vault, `read_items` only), injection recipes for Modal,
  Docker/Compose, and GitHub Actions CI, and hardened runtime hygiene
  (ephemeral `$HOME`, post-run scrub, nothing at rest).
- `tests/run-tests.sh`: smoke suite covering argument validation, token-shape
  rejection paths, ref validation, real installer runs (temp prefix, version
  pinning), and failure modes.
