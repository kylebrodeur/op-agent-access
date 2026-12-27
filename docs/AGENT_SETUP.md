# AGENT_SETUP (1Password agent access: cloud images and local dev hosts)

This is the contract an agent (or the platform running it) must satisfy to
resolve secrets from 1Password at runtime. The pattern was proven in a
production cloud host before being extracted into this repo.

## Local dev hosts (macOS/Linux desktop)

Agents on your own machine (Claude Code, editor agents, local scripts) can
read the **desktop app's signed-in account**. Same refs, no service-account
token, no orchestrator:

```bash
bin/install-op.sh --local                  # one-time; installs the native CLI (default prefix ~/.local/bin)
bin/op-read --local --check                # sanity: desktop mode active
bin/op-read --local MY_DB_PASSWORD_REF     # env var name holding the ref
bin/op-read --local --print "op://My Vault/<item-id>/password"   # literal ref
```

Prerequisite: the 1Password **desktop app** installed and
**Settings → Developer → "Integrate with 1Password CLI"** enabled (or an
account added via `op account add`). Unlock behavior follows the app's
security settings; on macOS a biometric/TIME-based unlock may be required
once per session. That is the desktop app's own policy, not a prompt injected
by agents.

For unattended/agent contexts where even desktop unlocks are unwanted, prefer
the `read_items`-scoped **service-account** path (the rest of this document).

---

## Which identity am I running as (and what can it open)?

`op` has two auth modes with different reach, and confusing them causes
false "missing item"/"missing vault" errors:

| | Desktop user | Service account |
|---|---|---|
| Auth | pairing with the 1Password app ("Allow <app> CLI access"; may prompt per vault after a relock) | `OP_SERVICE_ACCOUNT_TOKEN=ops_…` in the environment; zero prompts |
| Can open | every vault the signed-in user can, including built-in `Personal` | only the vaults granted to that SA at creation: created vaults, plus the account's `Personal` vault (works in practice; 1Password's docs list it as unsupported, so treat it as a bonus, never load-bearing). `Employee`, `Private` and the default `Shared` vault are **hard-blocked by the platform, not a setting** ([docs](https://www.1password.dev/service-accounts/get-started#limitations)); the CLI error labels them "Private/Personal" and "Team/Shared" |
| Typical use | operator work: creating vaults, minting keys, verifying copy primaries | agent runtime: resolving refs, `op-copies check` on agent vaults |

Probe either mode with `op-copies.sh identity`: it prints the mode, the
identity type from `op whoami`, and the reachable vault list. Two
operational rules follow from this:

1. A **user** identity and the copy primaries live in `Personal`: only a
   desktop identity can verify or resync those. A service account will
   report `PRIMARY UNREADABLE HERE` (not `PRIMARY MISSING`; both tools
   distinguish the cases), meaning "cannot open", not "does not exist".
2. **One SA per reach.** A scoped SA (`omarchy-agent`: FinOps-Ops +
   Omarchy-Dev) resolves the agent-vault side; a broad SA (e.g.
   `daedalus`, which also reaches `Personal`) can verify primaries.
   Whichever runs `op-copies copy/resync`, its identity needs to open BOTH
   vaults in the pair; grant it in 1Password.com → Developer → Service
   Accounts, or run the pairing steps in desktop mode.

---

## The model

```
orchestrator (Modal secret / Docker env / CI secret store)
  │  injects at container start
  ▼
OP_SERVICE_ACCOUNT_TOKEN=ops_…          ← service-account credential
MY_DB_PASSWORD_REF=op://Vault/<item-id>/password
MY_API_KEY_REF=op://Vault/<item-id>/credential
  │
  ▼  agent, on demand:
  op-read MY_DB_PASSWORD_REF            ← stdout = secret value, nothing logged
```

Key property: the orchestrator stores **pointers, not secrets**. Credentials
live in 1Password only; the runtime resolves each ref at call time and
nothing is persisted.

## Step 1: install op into the image (build time)

```dockerfile
# apt curl + unzip are needed; everything else is the script
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl unzip bash gpg \
 && curl -fsSL https://raw.githubusercontent.com/kylebrodeur/op-agent-access/main/bin/install-op.sh \
      | bash -s -- --prefix /usr/local/bin
```

The installer:

- resolves the latest op 2.x from Agilebits' update-check API
  (`app-updates.agilebits.com/check/1/0/CLI2/en/2.0.0/N`)
- downloads `op_linux_<arch>` from `cache.agilebits.com` (amd64/arm64, or
  **universal** for multi-arch builds: fetches both and installs the one
  matching the runtime's `uname -m`)
- **verifies authenticity before installing**: `gpg --verify op.sig op`
  against the AgileBits key committed at `keys/agilebits-cli.asc`
  (fingerprint-checked on import:
  `3FEF9748469ADBE15DA7CA80AC2D62742012EA22`). No keyserver access, so this
  works behind HTTPS-only proxies. If the committed key is unusable, it
  falls back to an HTTPS keyserver lookup. Without either, pass an explicit
  `--sha256 <digest>` pin. The digest is of the extracted `op` **binary**,
  not the zip. Unverified installs refuse (exit 3).
- installs to `/usr/local/bin` (override with `--prefix`; the prefix must be
  absolute and is created if missing)
- **gates the build on `op --version`**: a broken install fails the image
  build rather than the running container
- on a successful gpg verification, prints the binary's sha256 so operators
  can copy it as their gpg-less pin

Reproducible pin (op 2.43.0 linux/amd64 binary):
`install-op.sh --version 2.43.0 --sha256 146b8df0456c97298137edbb15cde30ab84f7aec8aac3ba18dfb0b23184b76a2`.
The script requires **bash**; pipe it to `bash -s --`, never `sh` (Debian's
dash rejects `set -o pipefail`).

## Step 2: provision the 1Password side (operator, once)

1. Create a **dedicated vault** holding only the items the agent may read
   (e.g. a vault named `agent-secrets`). Least privilege: the service account
   can only ever see what its vault grant covers.
2. Create a **service account** with `read_items` access to that vault only
   (1Password → Service Accounts). Copy the raw `ops_…` token.
3. Note the **item IDs** (1Password web/desktop → item → "Copy item
   identifier"). Item-ID refs survive item renames; name-based refs do not.

## Step 3: inject env vars (per platform)

### Modal

```
modal secret create agent-1password --force \
  OP_SERVICE_ACCOUNT_TOKEN="<raw-ops-token>" \
  MY_DB_PASSWORD_REF="op://agent-secrets/<item-id>/password"
```

then in the app: `secrets=[modal.Secret.from_name("agent-1password")]`.
Gotcha (real debugging session, once): the token must be the **bare**
`ops_…` string. Pasting the `OP_SERVICE_ACCOUNT_TOKEN=…` assignment makes op
fail with `failed to DecodeSACredentials`.

### Docker / Compose

```yaml
services:
  agent:
    image: your-agent:latest
    environment:
      - OP_SERVICE_ACCOUNT_TOKEN=${OP_SERVICE_ACCOUNT_TOKEN}   # from host env / .env (gitignored)
      - MY_DB_PASSWORD_REF=op://agent-secrets/<item-id>/password
```

### Secret-manager escrow (no token in env at all)

Some platforms store env vars in plain text or surface them in approval
prompts. `OP_SERVICE_ACCOUNT_TOKEN_CMD` names a command that prints the
token; `op-read` fetches it at call time, validates it, and exports it to
the exec'd `op` process (never persisted to disk):

```bash
# e.g. GCP Secret Manager
export OP_SERVICE_ACCOUNT_TOKEN_CMD="gcloud secrets versions access latest --secret=OP_SERVICE_ACCOUNT_TOKEN --project=<p>"
op-read MY_DB_PASSWORD_REF
```

Precedence: an already-set `OP_SERVICE_ACCOUNT_TOKEN` wins; the `*_CMD`
fallback runs only when the variable is unset.

### CI (GitHub Actions)

```yaml
env:
  OP_SERVICE_ACCOUNT_TOKEN: ${{ secrets.OP_SERVICE_ACCOUNT_TOKEN }}
  MY_DB_PASSWORD_REF: op://agent-secrets/<item-id>/password
```

## Step 4: agent reads secrets

```bash
op-read --check                 # sanity: op present + token shape valid
op-read MY_DB_PASSWORD_REF      # by env-var name (preferred): ref stays out of argv
op-read --print op://agent-secrets/<item-id>/password   # literal ref (ref visible in argv)
```

Reads are **time-bounded**: `op` gets `OP_READ_TIMEOUT` seconds (default 30)
before it is killed with exit code 6. No retries; a failed secret read should
be loud. `export OP_READ_TIMEOUT=60` to raise it.

CLI tools that read from a file arg can often take a process substitution:

```bash
gh auth login --with-token < <(op-read GH_TOKEN_REF)
```

## Hardened runtime hygiene

For long-lived agent processes handling real vault content:

- Run the agent with `$HOME` pointed at an ephemeral dir (`mkdir -m 0700`,
  fresh per run) so op's session cache and any downloaded state die with the
  container, not with a volume.
- Scrub the working workspace in a `finally`-style cleanup before committing
  any volume/persistent store.
- Never echo secret values into logs; the only intentional output is the
  stdout of `op-read` itself.

## Failure modes (all fail-closed, messages on stderr)

| Symptom | Cause | Fix |
|---|---|---|
| `OP_SERVICE_ACCOUNT_TOKEN is not set` | orchestrator didn't inject | check secret wiring |
| `…contains '='` / `…does not start with ops_` | pasted assignment line, wrong token type | store raw `ops_…` only |
| `ref must start with op://` | malformed env var | fix the ref |
| `op read` itself fails after checks | service account lacks vault/item, expired token | re-grant/re-issue |
| `op CLI not found` | install step skipped | run `install-op.sh` in the image |

## What this does not do

- No `op login`, no biometrics, no desktop integration. Service accounts only.
- No secret writing (`read_items` scope only).
- No disk persistence or caching of secrets anywhere.
- No npm publishing or external services.
