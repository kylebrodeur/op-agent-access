---
name: op-vault-share
description: Share 1Password items across multiple vaults securely by creating item copies, using shared vaults with grants, or moving items between vaults with the 1Password CLI (op). Use when an agent needs to distribute credentials to team vaults, duplicate items between vaults, or reorganize vault layout.
license: MIT
metadata:
  origin: op-agent-access
  version: "1.0.0"
---

# Sharing 1Password items across vaults

There are three ways to make the same credential usable from more than one
vault. They differ in isolation, blast radius, and who can see the item.
Pick deliberately: "copy everything everywhere" is how secrets sprawl.

## Decision table

| Goal | Use | Why |
|---|---|---|
| One vault is the source of truth; others need read access | **Shared vault + user/service-account grants** | One item, one lifecycle. Revoke = remove the grant. |
| Independent copies with separate lifecycles (e.g. per-project keys that rotate on different schedules) | **Item duplication** | Each copy rotates independently; intentional, not accidental. |
| Permanent reorganization | **Move (move-item)** | Deduplicates by construction |

## 1. Shared vault + grants (preferred)

1. Create (or pick) the shared vault holding the items:
   `op vault create agent-shared --description "Shared with agents"`
2. Grant access: `op user grant` (for people) or attach a
   **service account** with `read_items` scope on that vault only.
3. Agents read via item-ID refs (`op://agent-shared/<item-id>/<field>`), never
   by name (renames break name refs).
4. Revoke = remove the grant. The item never had to be duplicated.

**Cost check:** every member of a granted vault can read every item in it.
Split vaults by sensitivity, not by team.

## 2. Item duplication (when copies are intentional)

`op item create` with `--vault` and an `assign`/template flow, or simplest:
read the original's details and re-create into the target vault:

```bash
op item get <item-id> --vault <source> --format json > /tmp/item.json
op item create --category <category> --vault <target-vault> \
  --title <new-title> ...   # fields as needed from the JSON
rm -f /tmp/item.json   # careful: the JSON holds field values; shred or pipe without disk
```

Prefer `--template` piping to avoid writing plaintext to disk:

```bash
op item get <item-id> --vault <source> --format json \
  | op item create --vault <target> -
```

Track the copies: `op item list --vault <target> | grep <source-id-tag>`. A
tag or naming convention (`key/<project>/<env>`) helps. Duplicates are
*intentional* when each rotates separately; otherwise they rot toward
staleness and nobody can tell which copy is live.

## 3. Moving items (deduplicate by construction)

`op item move <item-id> --vault <target-vault>` moves without copying; the
original is gone. Use this when an item was simply filed in the wrong
vault. After moving, update every `op://<old-vault>/<id>/...` ref that pointed
at the old vault (refs embed the vault name; item ID stays stable).

## Duplication hygiene

- **Item-ID refs, always, in both vaults**: name-based refs break on rename,
  and duplicates frequently get renamed.
- **Fingerprint field:** add a one-line text field like `source-copy-of:<item-id>@<vault>`
  to each duplicate. It lets agents (and you) trace a copy back to its origin.
- **Rotation cadence:** if the original rotates and the duplicate doesn't,
  the duplicate is a liability. Share one rotation schedule, or don't share.
- **Ref-sync check:** `op whoami` + `op item list --vault <v>` per vault
  confirms each consumer sees what it should. The `op-read` tool in this repo
  validates shape and resolves item-ID refs; run its `--check` mode after
  restructuring.

## Never do

- Export to CSV or plain text "to share"; that's a leak, not a share.
- Reuse one item across vaults by symlink-like tricks; 1Password items don't
  symlink; any pattern that claims to is actually a copy.
- Copy into a vault with broader membership than the item's sensitivity
  supports. Blast radius = members of the target vault.
