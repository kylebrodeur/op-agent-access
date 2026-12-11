# Why op-agent-access exists (vs 1Password's official agent flows)

1Password ships several official integrations for AI agents. This document
surveys them from their published docs (read in full, links inline), notes
what each does well, and explains, using their own words, why none solves
**giving a CLI `op` binary to an agent in a cloud environment**. That gap is
op-agent-access.

The practical proof: a working Claude instance, given only the official
docs, concluded it could not run `op` or receive a service account in a
Claude cloud environment. That conclusion was correct against the official
flows. With this toolset, it is not.

---

## Survey of the official flows

### 1. 1Password for Agents (desktop autofill)

[Support article](https://support.1password.com/1password-for-agents/) ·
[Security model](https://support.1password.com/1password-claude-security/)

**What it is:** the agent asks 1Password to sign in; 1Password fills the
form in the agent's browser outside the agent's view. The agent never sees
secrets. Supported agents are partner apps (ChatGPT Work, Dots,
Grok Bot, Instinct, Muse, Town).

**Strengths:** cleanest agent-context isolation; per-request human approval;
30-day approval windows.

**Does not apply to cloud agents:**

- It works through **the 1Password desktop app on the same machine** as the
  agent ("The 1Password app installed on the same computer or mobile device
  as your agent app"). A cloud sandbox has no desktop app, and your Mac's
  autofill can't fill a form in a browser inside Modal.
- Only **individual/family accounts** ("Team accounts, business accounts ...
  aren't currently supported"), and only the partner-app list.

### 2. Environments MCP Server + the Claude Code plugin

[MCP server](https://www.1password.dev/environments/mcp-server.md) ·
[Claude plugin](https://www.1password.dev/environments/claude-plugin.md) ·
[Secure AI access workflow](https://www.1password.dev/get-started/secure-ai-access.md)

**What it is:** a local MCP server (part of the desktop app) that lets Claude
Code manage Environments (list, mount, local `.env`) while "the server can
only see the names of your secrets ... and never returns the actual secret
values stored in your Environments."

**Strengths:** zero-secret-context management. The `op run --environment
<id> -- <command>` pattern is elegant for MCP configs: secrets injected at
process spawn, nothing in `mcp.json`.

**Does not apply to cloud agents.** Their own words, per doc:

- "The 1Password Environments MCP Server **runs locally on your computer as
  part of the 1Password desktop app**." The plugin requirement list starts
  with "1Password for Mac, Windows, or Linux".
- "Remote-only MCP clients aren't currently supported" (stdio only).
- Locally mounted `.env` files: "only supported in 1Password for Mac and
  Linux" desktop.
- Enterprise admins can policy the whole feature off ("Policies >
  Agentic permissions").

A cloud environment has no desktop app to run `1password-mcp` from, no GUI
authorization prompts, and no local `.env` mount. Claude's own conclusion
("couldn't be done without a lot of env var copying ... no way to run op")
follows directly from these requirements.

### 3. NVIDIA OpenShell integration (beta)

[Doc](https://www.1password.dev/environments/nvidia-openshell.md)

**What it is:** architecturally the most interesting one. The agent works
with placeholders; an OpenShell gateway swaps in real values at the network
boundary for approved hosts, TTL-limited, secrets never in agent context.

**Assessment:** a better end-state than raw secret resolution for
host-allowlisted workflows. But it is a **beta, gated stack**: it needs a
running OpenShell gateway, 1Password desktop (Mac/Linux) to configure, and
enforcement is per-host network policy. Aimed at coding-agent sandbox
egress, not at tools that must place a value into an auth header, a DB
connection string, or a CLI subprocess environment.

### 4. The SDK tutorial (AI agents + `secrets.resolve()`)

[Tutorial](https://developer.1password.com/docs/sdks/ai-agent/)

Notable: 1Password attaches a **security notice** to it: "It is not our
recommended integration approach. Exposing raw credentials directly to an AI
model carries significant risks." The tutorial's pattern resolves secrets
into a Python dict passed to the agent, so the values **are** in the agent
process; the model sees them via `sensitive_data` plumbing. It also
requires writing bespoke integration code per agent framework, with no
install-verification story, no shape validation, no timeout policy.

### 5. Service accounts (the headless-capable primitive)

[Service accounts](https://www.1password.dev/service-accounts.md) ·
[Credential Broker](https://www.1password.dev/brokered-access.md)

Service accounts are the one auth method 1Password markets for "scripts,
CI/CD pipelines, and servers ... without a person signing in": the only
official building block that can run in a cloud environment at all.
But that page hands you a token and stops there. Nothing official covers:

- installing and authenticating the `op` binary in the image (their CI/CD
  guidance assumes op is already present);
- token delivery without plaintext env vars (their tutorial's answer is
  `export OP_SERVICE_ACCOUNT_TOKEN=<your-token>`: exactly the leak vector
  platforms like Claude cloud warn about for approval-prompted env);
- read-time hygiene: ref validation, timeouts, no-echo guarantees;
- the multi-vault duplication problem (one item, N consumers); no official
  flow addresses sharing copies of vault-scoped items,
- Credential Broker could remove the token entirely, but it's
  **Business-plan public preview**, and only GitHub Actions/AWS OIDC.

So the state of the art, inside one official doc: "here is a token; good
luck wiring the rest."

---

## Why op-agent-access wins for cloud agents

| Requirement | Official flows | op-agent-access |
|---|---|---|
| Agent in a cloud image (Modal / Docker / Claude cloud) | ✗ every flow needs a desktop app beside the agent, or bespoke SDK code, or a Business-plan broker | ✓ image-build installer + runtime wrapper, no desktop dependency |
| `op` binary installed + **verified** before use | not addressed (CI docs assume it exists) | ✓ `op.sig` verified against a key committed to your repo; `--sha256` pin escape hatch; `op --version` build gate; **never installs unverified (exit 3)** |
| Token never in plain-text env | ✗ tutorial: `export OP_SERVICE_ACCOUNT_TOKEN=...` | ✓ direct env, **or** `OP_SERVICE_ACCOUNT_TOKEN_CMD` escrow (fetch from GCP SM/Secrets Manager at call time) |
| Least privilege | ✓ service accounts (you must wire it) | ✓ same primitive, packaged: `read_items`-scoped SA, dedicated vault, fail-closed reads |
| Token shape errors | op's cryptic `DecodeSACredentials` | ✓ caught with a human-readable error before op runs |
| Read hygiene | not addressed | ✓ ref validation (ID-pref only, cap, control-char refusal), `--no-newline`, nothing logged, `OP_READ_TIMEOUT` bounded reads with distinct exit codes, no silent retries |
| Item-ID refs (survive renames) | documented as syntax, not policy | ✓ enforced convention; the copies tooling stores vault IDs in lineage fields |
| Multi-vault sharing of the same credential | ✗ not covered anywhere official | ✓ `scripts/op-copies.sh`: copy/mark/link/resync/promote/find/scan + `op-vault-share` and `op-vault-sync` skills |
| Works with the desktop app when available | the only supported path | yes: `--local` mode, desktop-account reads for dev hosts, zero orchestration |

### The three things official flows can't do that this repo does

1. **Headless op for agents in cloud images.** Every official UX assumes an
   app window, a GUI approval, or a local socket. The only officially
   headless primitive (service accounts) arrives with zero packaging. This
   repo packages it: verified binary in the image, escrowed token, bounded
   fail-closed reads.

2. **Reproducible provenance.** Official docs never speak to *how* op landed
   in the image. Here, every install is signature-verified against a
   fingerprint-pinned key committed to the consuming repo, so the
   supply-chain check survives HTTPS-only proxies and never phones a
   keyserver.

3. **Duplicated-credential lifecycle.** Sharing the same credential to
   several agent vaults is where duplicates drift (the failure mode 1Password
   pricing makes likely: guests each see one vault). Official flows have no
   mechanism; `op-copies.sh` + the two skills make copies **marked, tracked,
   synced, and ref-stable**, with lineage fields preferring item and vault
   IDs.

### What the official flows still do better (and when to use them)

- **Desktop personal agents** (a human-driven GUI agent browsing): "1Password
  for Agents" is the right product; nothing here should replace it.
- **Local MCP-configured CLIs** (Claude Code on your Mac): `op run
  --environment` in `mcp.json` is a superb zero-plaintext pattern for
  desktop-resident processes; use it there. This repo's `--local` mode
  complements it for the read-a-secret-as-a-value case that MCP tool
  semantics deliberately avoid.
- **Zero-secret-context management**: the Environments MCP server's
  never-returns-values design is a stronger context guarantee than a wrapper
  that resolves values into a subprocess. Where a desktop app exists, their
  isolation is better. Where one can't exist (cloud), this repo is better.
- **Business-scale tokenless access**: Credential Broker's OIDC trust model
  (no token at all) is the right long-term direction; when it ships GA and
  covers generic platforms, re-evaluate.

---

## The one-sentence position

1Password's official flows secure the *desktop-resident* agent; this repo is
the packaged, verified, escrowed, multi-vault missing piece for the
*headless/cloud* agent that 1Password's own docs leave to you with a token
and good luck.

---

## Sources read (2026-12-11)

- Secure secrets for AI agents and tools: `1password.dev/get-started/secure-ai-access.md`
- Tutorial: Integrate 1Password SDKs with AI agents: `1password.dev/sdks/ai-agent.md`
- Use Claude Code with 1Password Environments: `1password.dev/environments/claude-plugin.md`
- 1Password Environments MCP Server: `1password.dev/environments/mcp-server.md`
- 1Password for NVIDIA OpenShell: `1password.dev/environments/nvidia-openshell.md`
- 1Password Service Accounts: `1password.dev/service-accounts.md`
- 1Password Credential Broker: `1password.dev/brokered-access.md`
- Use 1Password to sign in to sites with supported agents: `support.1password.com/1password-for-agents/`
- About the security of 1Password for Claude: `support.1password.com/1password-claude-security/`
