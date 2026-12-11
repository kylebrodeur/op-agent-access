# AGENTS.md (op-agent-access)

## What this repo is

A small, standalone tooling repo: install the 1Password CLI (`op`) into cloud
images and let agents resolve secrets at runtime through a **service account
token** + `op://` refs. Bash only, no runtime deps beyond curl/unzip. It is
deliberately standalone; the pattern was extracted from a proven production
implementation.

## The two scripts (all the code there is)

- `bin/install-op.sh`: image build time. Resolves latest op 2.x from
  `app-updates.agilebits.com`, downloads from `cache.agilebits.com`, installs,
  and gates on `op --version` (a broken install must fail the image build).
- `bin/op-read`: runtime. Args are env-var names (or a literal ref with
  `--print`). Validates token shape + ref shape, shells to
  `op read --no-newline`, never logs or echoes secret values. Fail-closed.

## Hard rules (learned from real production failures)

1. **Token shape:** `OP_SERVICE_ACCOUNT_TOKEN` must contain ONLY the raw
   `ops_...` string. A pasted `KEY=value` line or stray whitespace produces
   op's cryptic `failed to DecodeSACredentials`. `op-read` must catch this
   shape early and say so plainly.
2. **Refs are validated before use:** must start with `op://`, bounded length,
   no shell metacharacters: the fail-closed checks `op-read` implements.
3. **Nothing at rest:** no writing credentials to disk, no config files
   containing tokens. Orchestrator-injected env vars only.
4. **No echo:** stdout of `op-read` IS the secret (that's the contract);
   diagnostics go to stderr, and secrets must never appear in either log line.

## Conventions (follow the agent-tools family)

- No build step, no lockfile, no dependencies beyond coreutils + curl + unzip.
- Scripts run under `set -euo pipefail`; POSIX-ish bash, no bashisms beyond
  the ones install-op.sh already uses deliberately.
- Every behavior change ships with a smoke test in `tests/`.
- Keep README.md accurate with any CLI surface change.

## Verification (run before declaring done)

```bash
tests/run-tests.sh        # smoke: install to temp prefix, failure modes
```

## Out of scope

- npm publishing, CI setup, wiring into any consuming app.
- Anything beyond `read_items` (no `op item create/edit`, no write scope).
