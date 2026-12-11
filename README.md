# op-agent-access

**Set up 1Password for AI agents**, in cloud images and on local dev hosts,
and give agents scoped, read-only secret resolution that **fails closed**.
Includes a verified `op` CLI installer, a strict secret-read wrapper, and
tooling + agent skills for **sharing the same credential across multiple
1Password vaults** without drift.

Works with agent runtimes that execute CLIs, including Claude Code (local and
cloud environments), Cursor Agent, Codex CLI, Modal containers, Docker, and
CI runners.

> Looking for what makes this different from 1Password's own agent
> integrations? See [docs/WHY_NOT_OFFICIAL_FLOWS.md](docs/WHY_NOT_OFFICIAL_FLOWS.md).

| Where the agent runs | How it authenticates | How it reads |
|---|---|---|
| **Cloud image** (Modal, Docker, CI, agent sandboxes) | 1Password **service account** token (injected env, or `OP_SERVICE_ACCOUNT_TOKEN_CMD` escrow, never plain-text) | `op-read` wrapper, time-bounded, fail-closed |
| **Local dev host** (macOS/Linux desktop with the 1Password app) | the **desktop app's signed-in account** (`--local` mode), no token, no orchestrator | same `op-read` wrapper, desktop-backed reads |

The pattern was proven in production in a cloud image (2026) and then
hardened through two rounds of feedback from a live agent deployment.

**Contents:** [What is here](#what-is-here) · [Cloud quick start](#quick-start--cloud-image) ·
[Local quick start](#quick-start--local-dev-host-macoslinux-desktop) ·
[Agent contract](#the-agent-contract) · [Security notes](#security-notes) ·
[Sharing credentials across vaults](#sharing-credentials-across-vaults) ·
[Compared with official 1Password flows](docs/WHY_NOT_OFFICIAL_FLOWS.md)

## What is here

| Path | What it is |
|---|---|
| `bin/install-op.sh` | Installs the op CLI. Downloads from Agilebits' CDN (Linux amd64/arm64, `--arch universal`, or `--local` for macOS/Linux hosts), verifies the `op.sig` signature against the committed PGP key (or a `--sha256` pin), and gates on `op --version`. Requires bash; pipe to `| bash -s --`, never `| sh` (dash on Debian rejects `pipefail`) |
| `bin/op-read` | The agent-facing reader. Validates the token shape (catches the pasted `KEY=value` mistake that op reports as `DecodeSACredentials`) and `op://` refs, times out reads (`OP_READ_TIMEOUT`, default 30s), and never echoes secret values. Modes: service account (env or escrow command) and `--local` (desktop app) |
| `scripts/op-copies.sh` | Multi-vault credential sharing: copy, mark, link, resync, promote, find, scan. Lineage prefers item and vault IDs. Never prints secret values |
| `skills/` | Agent skills ([agentskills.io](https://agentskills.io) spec): `op-vault-share` (decide how to share across vaults) and `op-vault-sync` (track, compare, reconcile duplicates) |
| `docs/AGENT_SETUP.md` | The agent contract: provisioning and per-platform injection recipes |
| `docs/WHY_NOT_OFFICIAL_FLOWS.md` | How this differs from 1Password's official agent integrations |
| `keys/agilebits-cli.asc` | The AgileBits signing key, committed and fingerprint-checked on import |

## Quick start (cloud image)

```dockerfile
FROM node:24-bookworm-slim
RUN apt-get update && apt-get install -y ca-certificates curl unzip bash gpg \
    && curl -fsSL https://raw.githubusercontent.com/kylebrodeur/op-agent-access/main/bin/install-op.sh | bash -s -- --prefix /usr/local/bin
```

Or pinned + digest-verified (digest is of the **extracted `op` binary**, not
the zip (op 2.43.0 linux/amd64 shown):

```bash
curl -fsSL https://raw.githubusercontent.com/kylebrodeur/op-agent-access/main/bin/install-op.sh \
  | bash -s -- --prefix /usr/local/bin \
   --version 2.43.0 --sha256 146b8df0456c97298137edbb15cde30ab84f7aec8aac3ba18dfb0b23184b76a2
```

The AgileBits PGP signing key is committed at `keys/agilebits-cli.asc`, imported
and fingerprint-checked automatically. No keyserver access, so the signature
path works behind HTTPS-only proxies.

At container start the orchestrator injects:

```bash
OP_SERVICE_ACCOUNT_TOKEN=ops_...          # raw token, no key= prefix, no whitespace
MY_DB_PASSWORD_REF=op://vault/item/field  # item-ID-based refs are most stable
```

Or keep the token out of env entirely:
`OP_SERVICE_ACCOUNT_TOKEN_CMD="gcloud secrets versions access latest --secret=OP_SERVICE_ACCOUNT_TOKEN"`.

The agent reads on demand:

```bash
op-read MY_DB_PASSWORD_REF        # by env-var name (preferred — ref never in argv)
op-read --print op://vault/item/field   # direct ref (leaks the ref, not the secret)
```

## Quick start (local dev host, macOS/Linux desktop)

For agents on your own machine (Claude Code, editor agents, local scripts).
Same refs, no token, no orchestrator. Approvals follow the desktop app's own
security settings:

```bash
bin/install-op.sh --local                          # native install, default ~/.local/bin
bin/op-read --local --check                        # sanity: desktop-account mode active
bin/op-read --local MY_DB_PASSWORD_REF             # read via the desktop account
```

Prerequisite: the 1Password desktop app installed with
**Settings → Developer → "Integrate with 1Password CLI"** enabled.

## The agent contract

1. In cloud mode, `op` authenticates **implicitly** from
   `OP_SERVICE_ACCOUNT_TOKEN` (or the escrow command): no `op login`, no
   biometrics, no interactive path. Failures fail closed.
2. The token must be the **raw `ops_…` string**; `op-read` catches the
   pasted-assignment shape early with a readable error.
3. Service accounts see only the vaults you granted (`read_items` only).
   Give the agent a dedicated vault holding only the items it should read.
4. Prefer **item-ID refs** (`op://<vault>/<item-id>/<field>`) over names:
   renaming an item silently breaks name-based refs. Vault IDs outlive vault
   renames too; the copies tooling stores vault IDs in lineage.

## Security notes

- `op-read` validates refs (`op://` prefix, 512-char cap, control-char
  refusal) and passes `--no-newline`; stdout is the raw secret, nothing is
  logged.
- Nothing is persisted: orchestrator-injected env only, or escrow fetched at
  call time.
- Reads are bounded by `OP_READ_TIMEOUT` (default 30 seconds), killed with a
  distinct exit code. One attempt, no silent retries.
- Workspace hygiene (ephemeral `$HOME`, post-run scrub) is the caller's
  concern. `docs/AGENT_SETUP.md` has the hardened runtime pattern.

## Sharing credentials across vaults

When several agent vaults need the same credential, use
`scripts/op-copies.sh` with the two skills:

```bash
op-copies.sh find <words> [--for "<agent vault>"]     # does it need copying?
op-copies.sh copy --primary <id> --from "<vault>" --to "<agent vault>" --yes
op-copies.sh check --all                             # drift audit
op-copies.sh resync --copy <id> --vault "<vault>" --yes
```

Copies are marked (tag + lineage section storing the primary's **item and
vault IDs**), the primary is tagged `has-copies`, and `check` never calls a
fresh one-time code drift. See `skills/op-vault-share/SKILL.md` and
`skills/op-vault-sync/SKILL.md`.

## Status

Standalone, extracted from a proven production implementation. Not wired
into any consuming app. No npm dependency; curl-installable.

## License

MIT. See `LICENSE`.
