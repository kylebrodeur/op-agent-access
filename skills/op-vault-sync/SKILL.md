---
name: op-vault-sync
description: Track and reconcile duplicated 1Password items across vaults: detect duplicates, compare field values and rotation status, keep item-ID refs in sync, and flag drift. Use when duplicated items must stay in lockstep, when auditing credential sprawl, or when refs break after vault reorganization.
license: MIT
metadata:
  origin: op-agent-access
  version: "1.0.0"
---

# Tracking and syncing duplicated 1Password items

Duplicates drift. This skill covers how to detect, compare, and reconcile
them, and how to keep the `op://` refs pointing at them working.

## Detecting duplicates

List every vault you (or the service account) can see and collect item IDs
by a shared tag or field:

```bash
for v in $(op vault list --format json | jq -r '.[].id'); do
  op item list --vault "$v" --format json | jq -r --arg v "$v" \
    '.[] | "\($v)\t\(.id)\t\(.title)"'
done
```

Duplicates tend to share: the same username field, the same URL, the same
`source-copy-of` lineage tag (see op-vault-share). Group by those field
values rather than by title (titles get renamed).

## Comparing duplicates

For each duplicate cluster, compare the fields that matter:

```bash
op item get <item-id> --vault <vault> --fields label=password --reveal
```

- **Password/secret value differs** → rotation drift. The *newer* `updated`
  timestamp (from `op item get --format json` → `.updated_at`) usually marks
  the live one; verify rather than assume.
- **Value identical, `updated` differs** → likely just a metadata edit. Safe.
- **Same value in many vaults, none newer** → dormant duplication. Candidate
  for consolidation: keep the source, delete the stray, update its refs.

## Ref-sync (after any vault reorganization)

`op://<vault-name>/<item-id>/<field>` embeds the vault NAME; renaming a vault
breaks every ref pointing into it (the item ID stays valid, the path doesn't).

1. Inventory refs: `grep -rn "op://"` across every consumer's env files,
   config, and scripts.
2. For each ref whose vault was renamed/merged, rewrite the vault segment;
   keep the item ID.
3. Validate: `op item get <item-id> --vault <new-vault>` per rewritten ref,
   or run `op-read --check` from this repo (validates shape and reachability
   without printing values).

## Tracking lineage

Two mechanisms that work together:

- **`source-copy-of` field** on each duplicate: `<source-item-id>@<source-vault-id>`.
  Machine-readable, survives `op item get`, makes clusters findable by
  `jq`/`grep`.
- **A tracking file** in the repo that owns the credential (e.g.
  `docs/credential-ledger.md`): one row per item (item ID, vault, purpose,
  rotation cadence, consumers). A duplicate missing from the ledger is
  untracked sprawl: investigate or delete.

## Drift audit (scheduled)

Add this to an agent's periodic checklist:

1. Enumerate duplicate clusters (lineage field or matching values)
2. Flag any cluster where values differ and `updated` timestamps are > N days
   apart → human review
3. Flag any item referenced by a consumer but missing from the ledger
4. Flag any ledger row whose item no longer resolves (`op item get` fails →
   deleted/moved; update or retire the row)

## Reconciliation rules

- Prefer **deleting a stray duplicate + sharing the original via grants**
  over syncing values between copies (one item, one lifecycle, no drift).
- When deletion is wrong (independent rotation is intentional), rename
  duplicates to encode their difference (`api-key-prod` vs
  `api-key-sandbox`). Indistinguishable names start live/stale confusion.
- When in doubt about which copy is live: the consumer's working ref wins.
  Update the ledger to match reality, then clean up the losers.
