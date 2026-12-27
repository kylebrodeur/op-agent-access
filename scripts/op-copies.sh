#!/usr/bin/env bash
# op-copies.sh: make and check marked copies of 1Password items across vaults.
#
# A 1Password item lives in one vault and a guest account can open only one vault; a service
# account reads only the vaults it is granted. When a consumer (person, guest, or service
# account) needs an item from a shared team vault, keep the primary where it is and put a marked
# copy in the consumer's vault. This script makes that copy, marks it, and checks copies for drift.
#
# It never prints a secret value. Item JSON goes from one command straight into the next, or into
# a hash. The only things printed are item IDs, titles, vault names, dates and a status word.
#
# Needs: the `op` command signed in (1Password desktop app integration, or a service-account
# token in OP_SERVICE_ACCOUNT_TOKEN) as an identity that can open both vaults, and `jq`. Works
# with the bash that ships with macOS.
#
# Configuration (environment):
#   OP_COPIES_DEFAULT_VAULT   default copy vault (default: "copied-items")
#   OP_COPIES_DEFAULT_TARGET  default --for target for `find` (same default as above)
#
# Usage:
#   op-copies.sh doctor
#   op-copies.sh list   [--vault <copy vault> | --all]
#   op-copies.sh check  [--vault <copy vault> | --all]
#   op-copies.sh scan
#   op-copies.sh copy   --primary <item id> --from <vault> [--to <copy vault>] [--yes]
#   op-copies.sh resync --copy <item id> [--vault <copy vault>] [--yes]
#   op-copies.sh mark   --copy <item id> --primary <item id> --from <vault> [--vault <copy vault>] [--keep-title] [--yes]
#   op-copies.sh link   [--vault <copy vault> | --all] [--yes]
#   op-copies.sh find   <words> [--for "<target vault>"]
#   op-copies.sh promote --item <newer id> --vault <its vault> --primary <old primary id> --from <vault> [--yes]
#
# `copy`, `resync`, `mark`, `link` and `promote` only print what they would do unless you add --yes.
# `mark` is for a copy made some other way: Duplicate in the 1Password app, or an earlier script.
# `mark --keep-title` leaves the title alone, for items that something reads by title (op:// paths).
# `find` is read-only: step one when someone needs an item (default target: the default copy vault).
# `scan` is read-only: it finds items with the same title in more than one place, marked or not,
# and says which ones hold the same content.
# `link` fills each copy's Sync > primary_link with the primary's private link, built from the
# account, vault and item IDs (the same link as Copy Private Link in the app).
# Read items by ID, never by title: op://<vault id>/<item id>/<field>. Titles are for people; op
# rejects "(" in a reference, so a title ending in " (copy)" cannot be used there. `list` prints
# the ID reference for each copy.
# The convention is documented in skills/op-vault-copies/SKILL.md.

set -euo pipefail

# Unlock with Touch ID through the desktop app every time. op has no --biometric flag; this
# environment variable is the documented switch.
export OP_BIOMETRIC_UNLOCK_ENABLED=true

DEFAULT_VAULT="${OP_COPIES_DEFAULT_VAULT:-copied-items}"
DEFAULT_TARGET="${OP_COPIES_DEFAULT_TARGET:-$DEFAULT_VAULT}"
COPY_TAG="copy"
PRIMARY_TAG="has-copies"
SYNC_SECTION="Sync"

die() { echo "op-copies: $*" >&2; exit 2; }

need_tools() {
  command -v op >/dev/null 2>&1 || die "the op command is not installed"
  command -v jq >/dev/null 2>&1 || die "jq is not installed (macOS: brew install jq)"
  command -v shasum >/dev/null 2>&1 || die "shasum is not installed"
}

# Newer op versions hide secret values in output unless --reveal is given; older ones have no such flag.
REVEAL=""
detect_reveal() {
  if op item get --help 2>/dev/null | grep -q -- '--reveal'; then REVEAL="--reveal"; fi
}

# Full item JSON, with real values. Only ever piped, never printed.
item_json() { # <item> <vault>
  if [ -n "$REVEAL" ]; then
    op item get "$1" --vault "$2" --format json --reveal
  else
    op item get "$1" --vault "$2" --format json
  fi
}

# Title, tags and Sync fields only. Safe to print.
item_meta() { # <item> <vault> -> title <TAB> primary_id <TAB> primary_vault <TAB> synced_at <TAB> tags
  op item get "$1" --vault "$2" --format json | jq -r --arg s "$SYNC_SECTION" '
    def sync(l): ([.fields[]? | select(((.section // {}) | .label // "") == $s and .label == l) | .value] | first) // "";
    [.title, sync("primary_id"), sync("primary_vault"), sync("synced_at"), ((.tags // []) | join(","))] | @tsv'
}

# Copies keep the primary's title: the trailing " (copy)" that 1Password's
# app adds on Duplicate (and that earlier versions of this script appended)
# is stripped everywhere a copy title is derived. Lineage lives in the copy
# tag and the Sync section, not the title.
strip_copy_suffix() { # <title> -> title without a trailing " (copy)" (repeatable: "x (copy) (copy)" -> "x")
  printf '%s' "$1" | sed -e 's/ *([Cc][Oo][Pp][Yy])$//' -e 's/ *([Cc][Oo][Pp][Yy])$//'
}

# A hash of what must match between a primary and its copy: the website addresses, every field
# that has a value (except the Sync section), and the names of attached files. The one-time code
# changes every 30 seconds, so this reads the stored setup value (.value) and never the current
# code (.totp). Attached-file names (op cannot read their contents) are included: a copy that
# dropped a file the primary has is drift, even though check cannot compare file contents.
item_hash() { # <item> <vault>
  item_json "$1" "$2" | jq -S -c --arg s "$SYNC_SECTION" '{
      category: .category,
      urls: ([.urls[]?.href] | sort),
      fields: ([.fields[]?
        | select((.section.label // "") != $s)
        | select((.value // "") != "")
        | {label: (.label // ""), type: (.type // ""), value}] | sort_by(.label, .type, .value)),
      files: ([.files[]?.name] | sort)
    }' | shasum -a 256 | cut -d' ' -f1
}

# How many fields op reports with type UNKNOWN. op cannot write these back, so a command-line copy
# would lose them, and check cannot compare them.
unknown_fields() { # <item> <vault>
  op item get "$1" --vault "$2" --format json | jq '[.fields[]? | select(.type == "UNKNOWN")] | length'
}

copy_ids() { # <vault>
  op item list --vault "$1" --tags "$COPY_TAG" --format json | jq -r '.[].id'
}

# Copies as "<id> TAB <vault>" lines: in one vault, or in every vault when the vault is empty.
# Vault names can hold spaces, so read these with `while IFS=$'\t' read -r`.
copy_refs() { # [<vault>]
  if [ -n "${1:-}" ]; then
    op item list --vault "$1" --tags "$COPY_TAG" --format json | jq -r --arg v "$1" '.[] | [.id, $v] | @tsv'
  else
    op item list --tags "$COPY_TAG" --format json | jq -r '.[] | [.id, .vault.name] | @tsv'
  fi
}

# Parses --vault <v> or --all for list and check. Sets SCOPE to the vault, or empty for all.
parse_scope() {
  SCOPE="$DEFAULT_VAULT"
  while [ $# -gt 0 ]; do
    case "$1" in
      --vault) SCOPE="$2"; shift 2 ;;
      --all) SCOPE=""; shift ;;
      *) die "unknown option $1" ;;
    esac
  done
}

# Prints one status line for a copy. Returns 0 when in sync, 1 otherwise.
check_one() { # <copy id> <vault>
  local copy="$1" vault="$2" meta title primary src
  meta=$(item_meta "$copy" "$vault")
  title=$(printf '%s' "$meta" | cut -f1)
  primary=$(printf '%s' "$meta" | cut -f2)
  src=$(printf '%s' "$meta" | cut -f3)
  if [ -z "$primary" ] || [ -z "$src" ]; then
    echo "NOT MARKED: $title ($copy) has the tag $COPY_TAG but no primary_id or primary_vault"
    return 1
  fi
  if ! op item get "$primary" --vault "$src" --format json >/dev/null 2>&1; then
    # A service account cannot read the built-in Employee, Private and default
    # Shared vaults (platform limit); primaries there show as "missing" in SA
    # mode even when alive. Name both causes in the message.
    if [ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]; then
      echo "PRIMARY UNREADABLE HERE: $title ($copy) points to $primary in $src, which this service account cannot open. Verify it with desktop mode (no OP_SERVICE_ACCOUNT_TOKEN)."
    else
      echo "PRIMARY MISSING: $title ($copy) points to $primary in $src"
    fi
    return 1
  fi
  if [ "$(item_hash "$copy" "$vault")" = "$(item_hash "$primary" "$src")" ]; then
    local hidden
    hidden=$(unknown_fields "$primary" "$src")
    if [ "$hidden" = "0" ]; then
      echo "in sync: $title"
    else
      echo "in sync: $title (op cannot read $hidden field(s), any passkey or attached files; compare those in the app)"
    fi
    return 0
  fi
  echo "DRIFT: $title ($copy) differs from $primary in $src"
  return 1
}

cmd_doctor() {
  need_tools
  echo "op version: $(op --version)"
  echo "jq version: $(jq --version)"
  # `op whoami` never asks for Touch ID, so it says "not signed in" even when the app integration
  # works. Listing vaults does ask.
  # Show op's own error: inside a sandbox the cause is usually that op cannot reach the desktop app,
  # which looks like "not signed in" otherwise.
  local err
  if err=$(op vault list --format json 2>&1 >/dev/null); then
    echo "signed in: yes"
  else
    die "op cannot list vaults. op said: ${err:-nothing}. Unlock the 1Password app (or check the service-account token); restricted sandboxes may block op's access to the desktop app entirely, so run outside the sandbox."
  fi
  detect_reveal
  if [ -n "$REVEAL" ]; then echo "reveal flag: used"; else echo "reveal flag: not needed by this op version"; fi
}

cmd_list() {
  parse_scope "$@"
  need_tools
  printf 'copy id\tcopy vault\ttitle\tprimary id\tprimary vault\tsynced at\tread it by ID\n'
  local id vault meta vid
  while IFS=$'\t' read -r id vault <&3; do
    [ -n "$id" ] || continue
    meta=$(item_meta "$id" "$vault")
    vid=$(op item get "$id" --vault "$vault" --format json | jq -r '.vault.id // .vault.name')
    printf '%s\t%s\t%s\t%s\t%s\t%s\top://%s/%s/<field>\n' "$id" "$vault" "$(printf '%s' "$meta" | cut -f1)" "$(printf '%s' "$meta" | cut -f2)" \
      "$(printf '%s' "$meta" | cut -f3)" "$(printf '%s' "$meta" | cut -f4)" "$vid" "$id"
  done 3<<EOF
$(copy_refs "$SCOPE")
EOF
}

cmd_check() {
  parse_scope "$@"
  need_tools; detect_reveal
  local id vault bad=0 n=0
  while IFS=$'\t' read -r id vault <&3; do
    [ -n "$id" ] || continue
    n=$((n + 1))
    check_one "$id" "$vault" || bad=$((bad + 1))
  done 3<<EOF
$(copy_refs "$SCOPE")
EOF
  echo "checked $n copies in ${SCOPE:-every vault}: $bad need attention"
  [ "$bad" -eq 0 ]
}

# The primary's private link, as Copy Private Link in the app makes it:
# https://start.1password.com/open/i?a=<account id>&v=<vault id>&i=<item id>&h=<sign-in address>
# op 2.41: `account get` gives the account ID but `url` is null (it has only the short `domain`);
# `account list` gives the sign-in address as `url` next to `account_uuid`.
ACCT_ID=""; ACCT_HOST=""
load_account() {
  [ -n "$ACCT_ID" ] && return 0
  ACCT_ID=$(op account get --format json | jq -r '.id // empty')
  ACCT_HOST=$(op account list --format json | jq -r --arg a "$ACCT_ID" '.[] | select(.account_uuid == $a) | .url' | head -n 1)
  [ -n "$ACCT_ID" ] && [ -n "$ACCT_HOST" ] || die "cannot read the 1Password account ID and sign-in address"
}

private_link() { # <item> <vault>
  local vid
  load_account
  vid=$(op item get "$1" --vault "$2" --format json | jq -r '.vault.id // empty')
  [ -n "$vid" ] || die "cannot read the vault ID of $1 in $2"
  printf 'https://start.1password.com/open/i?a=%s&v=%s&i=%s&h=%s\n' "$ACCT_ID" "$vid" "$1" "$ACCT_HOST"
}

sync_field() { # <item> <vault> <label>
  op item get "$1" --vault "$2" --format json | jq -r --arg s "$SYNC_SECTION" --arg l "$3" \
    '([.fields[]? | select((.section.label // "") == $s and .label == $l) | .value] | first) // ""'
}

# Fills Sync > primary_link on each copy. The link holds only IDs and the sign-in address, no secret.
cmd_link() {
  local yes=0 args=()
  while [ $# -gt 0 ]; do case "$1" in --yes) yes=1; shift ;; *) args+=("$1"); shift ;; esac; done
  parse_scope ${args[@]+"${args[@]}"}
  need_tools
  local id vault meta title primary src want have todo=0 n=0
  while IFS=$'\t' read -r id vault <&3; do
    [ -n "$id" ] || continue
    n=$((n + 1))
    meta=$(item_meta "$id" "$vault")
    title=$(printf '%s' "$meta" | cut -f1); primary=$(printf '%s' "$meta" | cut -f2); src=$(printf '%s' "$meta" | cut -f3)
    if [ -z "$primary" ] || [ -z "$src" ]; then echo "NOT MARKED: $title ($id)"; continue; fi
    want=$(private_link "$primary" "$src")
    have=$(sync_field "$id" "$vault" primary_link)
    if [ "$have" = "$want" ]; then echo "linked: $title"; continue; fi
    todo=$((todo + 1))
    if [ "$(unknown_fields "$id" "$vault")" != "0" ]; then
      echo "SET IN APP: $title. op cannot edit items with a \"sign in with\" field; paste primary_link by hand: $want"
    elif [ "$yes" -eq 1 ]; then
      op item edit "$id" --vault "$vault" "$SYNC_SECTION.primary_link[url]=$want" >/dev/null
      echo "set link: $title -> $primary in $src"
    else
      echo "would set link: $title -> $primary in $src"
    fi
  done 3<<EOF
$(copy_refs "$SCOPE")
EOF
  echo "$n copies in ${SCOPE:-every vault}: $todo link(s) to set"
  if [ "$yes" -ne 1 ] && [ "$todo" -gt 0 ]; then echo "Nothing was changed. Add --yes to set them."; fi
}

# Read-only. Groups every item you can see by title (ignoring case and a trailing " (copy)"), keeps
# the groups found in more than one place, and labels each item's content A, B, C... so items with
# the same letter hold the same values. Hashes and values are never printed.
cmd_scan() {
  [ $# -eq 0 ] || die "scan takes no options"
  need_tools; detect_reveal
  local groups=0 differ=0 group id vault title tags role h letter seen key
  local list
  list=$(op item list --format json | jq -c '
    [.[] | {id, title, vault: .vault.name, tags: ((.tags // []) | join(",")),
            key: (.title | ascii_downcase | sub(" \\(copy\\)$"; ""))}]
    | group_by(.key) | map(select(length > 1)) | .[]')
  while IFS= read -r group <&3; do
    [ -n "$group" ] || continue
    groups=$((groups + 1))
    key=$(printf '%s' "$group" | jq -r '.[0].title | sub(" \\(copy\\)$"; "")')
    echo "== $key"
    seen=""  # "hash=letter" pairs, one per line
    local letters="ABCDEFGHIJKLMNOPQRSTUVWXYZ" next=0 distinct=0
    while IFS=$'\t' read -r id vault title tags <&3; do
      case ",$tags," in
        *",$COPY_TAG,"*) role="copy" ;;
        *",$PRIMARY_TAG,"*) role="primary" ;;
        *) role="unmarked" ;;
      esac
      h=$(item_hash "$id" "$vault")
      letter=$(printf '%s\n' "$seen" | grep "^$h=" | cut -d= -f2 || true)
      if [ -z "$letter" ]; then
        letter=${letters:$next:1}; next=$((next + 1)); distinct=$((distinct + 1))
        seen=$(printf '%s\n%s=%s' "$seen" "$h" "$letter")
      fi
      printf '  %s\t%-22s\t%-8s\tcontent %s\t%s\n' "$id" "$vault" "$role" "$letter" "$title"
    done 3<<EOF
$(printf '%s' "$group" | jq -r '.[] | [.id, .vault, .title, .tags] | @tsv')
EOF
    if [ "$(printf '%s' "$group" | jq '[.[].vault] | unique | length')" -lt "$(printf '%s' "$group" | jq 'length')" ]; then
      echo "  note: more than one of these is in the same vault, so at least one is a duplicate, not a copy"
    fi
    [ "$distinct" -eq 1 ] || differ=$((differ + 1))
  done 3<<EOF
$list
EOF
  echo "found $groups title(s) in more than one place: $differ hold different content"
}

# Creates the copy and marks it. Prints the new copy's ID on stdout and nothing else.
make_copy() { # <primary id> <source vault> <destination vault> [<title>]
  local primary="$1" src="$2" dst="$3" title="${4:-}" copy
  if [ -z "$title" ]; then
    # The copy keeps the primary's title: no " (copy)" suffix. Lineage lives
    # in the copy tag and the Sync section, and refs are by item ID, so a
    # same-title item is unambiguous. (The 1Password app still adds "(copy)"
    # itself when a human duplicates; that stays, and mark handles it.)
    title=$(strip_copy_suffix "$(op item get "$primary" --vault "$src" --format json | jq -r '.title')")
  fi
  copy=$(item_json "$primary" "$src" \
    | op item create --vault "$dst" --title "$title" --tags "$COPY_TAG" --format json - \
    | jq -r '.id')
  [ -n "$copy" ] && [ "$copy" != "null" ] || die "1Password did not return an ID for the new copy"
  write_sync "$copy" "$dst" "$primary" "$src"
  printf '%s\n' "$copy"
}

# Classifies an item field into the assignment kind op item edit understands.
# OTP fields are skipped by callers: their stored value is a setup secret that
# never changes, and .totp (the live code) must never be copied.
field_assign() { # <field json object> -> "<section>.<label>[<kind>]=<value>" on stdout, empty if unsupported
  jq -r --arg s "$SYNC_SECTION" '
    def sec: (.section // {}) | (.label // "");
    def kind_of: {"STRING": "text", "CONCEALED": "password", "EMAIL": "email",
      "URL": "url", "DATE": "date", "MENU": "menu", "MONTH_YEAR": "monthYear"} as $m
      | $m[.type] // empty;
    select(sec != $s)
    | select(.type != "OTP")
    | select((.label // "") != "")
    | select(.value != null)
    | select(.value != "")
    | (if sec != "" then (sec + ".") else "" end)
      + (.label | gsub("\\."; "_")) + "[" + kind_of + "]=" + .value' <<<"$1"
}

# Updates an existing copy in place so every non-Sync field matches the primary.
# The copy's item ID survives, so every op://<vault>/<item-id>/<field> ref
# pointing at the copy keeps working (a rebuild would break all of them).
# Prints nothing; returns 0 when merged, 1 when merge cannot mirror the
# primary faithfully (caller falls back to make_copy + archive).
merge_copy() { # <copy id> <copy vault> <primary id> <primary vault>
  local copy="$1" vault="$2" primary="$3" src="$4" assignments=() a f
  local primary_fields copy_fields
  primary_fields=$(item_json "$primary" "$src")
  copy_fields=$(item_json "$copy" "$vault")
  # Every primary field must be assignable: a type we cannot write out (OTP is
  # skipped by design; anything of an unmapped kind or UNKNOWN makes the merge
  # unfaithful), so the caller rebuilds instead.
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    a=$(field_assign "$f")
    if [ -z "$a" ] && [ "$(printf '%s' "$f" | jq -r '.type')" != "OTP" ]; then
      return 1
    fi
    [ -n "$a" ] && assignments+=("$a")
  done < <(jq -c '.fields[]? | select((.section // {}) | (.label // "") != $s)' --arg s "$SYNC_SECTION" <<<"$primary_fields")
  # Also refuse when the copy has fields the primary lacks: removing fields is
  # a structural change (possible intentional rotation divergence), not a sync.
  local extra
  extra=$(jq -r -n --arg s "$SYNC_SECTION" \
    --argjson p "$primary_fields" --argjson c "$copy_fields" '
      def labels(o): [o.fields[]?
        | select((.section // {}) | (.label // "") != $s)
        | select((.type // "") != "OTP" and (.type // "") != "UNKNOWN")
        | select((.label // "") != "") | .label] | unique;
      (labels($c) - labels($p))[]' )
  [ -z "$extra" ] || return 1
  # op item edit applies all assignments in a single invocation.
  if [ "${#assignments[@]}" -gt 0 ]; then
    op item edit "$copy" --vault "$vault" "${assignments[@]}" >/dev/null || return 1
  fi
  write_sync "$copy" "$vault" "$primary" "$src"
}

vault_id_of() { # <vault name-or-id> → canonical vault ID (IDs survive renames; names don't)
  op vault get "$1" --format json 2>/dev/null | jq -r '.id // empty'
}

write_sync() { # <copy id> <copy vault> <primary id> <primary vault>
  # Prefer the primary's vault ID in the Sync section: IDs survive renames,
  # names don't (op reads both for --vault, so this stays backward-compatible).
  local primary_vault_id
  primary_vault_id=$(vault_id_of "$4")
  [ -n "$primary_vault_id" ] || primary_vault_id="$4"  # fall back to the name supplied
  op item edit "$1" --vault "$2" \
    "$SYNC_SECTION.primary_id[text]=$3" \
    "$SYNC_SECTION.primary_vault[text]=$primary_vault_id" \
    "$SYNC_SECTION.synced_at[text]=$(date +%FT%T%z)" >/dev/null
}

tag_primary() { # <primary id> <source vault>
  local tags
  tags=$(op item get "$1" --vault "$2" --format json | jq -r --arg t "$PRIMARY_TAG" '((.tags // []) + [$t]) | unique | join(",")')
  op item edit "$1" --vault "$2" --tags "$tags" >/dev/null
}

cmd_copy() {
  local primary="" src="" dst="$DEFAULT_VAULT" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --primary) primary="$2"; shift 2 ;;
      --from) src="$2"; shift 2 ;;
      --to) dst="$2"; shift 2 ;;
      --yes) yes=1; shift ;;
      *) die "unknown option $1" ;;
    esac
  done
  [ -n "$primary" ] && [ -n "$src" ] || die "copy needs --primary <item id> and --from <vault>"
  [ "$src" != "$dst" ] || die "the primary's vault and the copy's vault are the same"
  need_tools; detect_reveal

  local meta title tags files hidden existing id
  meta=$(item_meta "$primary" "$src") || die "cannot read $primary in $src"
  title=$(printf '%s' "$meta" | cut -f1)
  tags=$(printf '%s' "$meta" | cut -f5)
  case ",$tags," in *",$COPY_TAG,"*) die "$title is itself a copy; copy its primary instead" ;; esac
  for id in $(copy_ids "$dst"); do
    existing=$(item_meta "$id" "$dst" | cut -f2)
    [ "$existing" != "$primary" ] || die "$dst already has a copy of this item ($id); use resync"
  done
  files=$(op item get "$primary" --vault "$src" --format json | jq -r '(.files // []) | length')
  hidden=$(unknown_fields "$primary" "$src")
  # A command-line copy would silently drop these, and check would still call it in sync.
  [ "$files" = "0" ] || die "$title has $files attached file(s), which a command-line copy drops. Duplicate it in the app, then run mark."
  [ "$hidden" = "0" ] || die "$title has $hidden field(s) op cannot read (type UNKNOWN), which a command-line copy drops. Duplicate it in the app, then run mark."

  echo "Primary: $title ($primary) in $src"
  echo "Copy:    same title, in $dst, tagged $COPY_TAG, with a $SYNC_SECTION section"
  echo "Primary gets the tag $PRIMARY_TAG; its other tags are kept"
  echo "WARNING: op does not show passkeys or attached files, so this script cannot see them."
  echo "         If this item has either in the app, stop: duplicate it in the app, then run mark."
  if [ "$yes" -ne 1 ]; then echo "Nothing was changed. Add --yes to make the copy."; return 0; fi

  local copy
  copy=$(make_copy "$primary" "$src" "$dst")
  if check_one "$copy" "$dst" >/dev/null; then
    tag_primary "$primary" "$src"
    echo "Made copy $copy and it matches the primary."
    echo "Still by hand: paste the primary's private link into the copy's $SYNC_SECTION section as primary_link."
  else
    op item delete "$copy" --vault "$dst" --archive >/dev/null
    die "the new copy did not match the primary, so it was archived. The primary was not changed."
  fi
}

cmd_resync() {
  local copy="" vault="$DEFAULT_VAULT" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --copy) copy="$2"; shift 2 ;;
      --vault) vault="$2"; shift 2 ;;
      --yes) yes=1; shift ;;
      *) die "unknown option $1" ;;
    esac
  done
  [ -n "$copy" ] || die "resync needs --copy <item id>"
  need_tools; detect_reveal

  local meta title primary src
  meta=$(item_meta "$copy" "$vault") || die "cannot read $copy in $vault"
  title=$(printf '%s' "$meta" | cut -f1)
  primary=$(printf '%s' "$meta" | cut -f2)
  src=$(printf '%s' "$meta" | cut -f3)
  [ -n "$primary" ] && [ -n "$src" ] || die "$title has no primary_id or primary_vault, so it cannot be re-synced"
  if ! op item get "$primary" --vault "$src" --format json >/dev/null 2>&1; then
    if [ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]; then
      die "the primary $primary is not readable from this vault: with a service account, Personal primaries cannot be opened (desktop mode required). Re-run resync in desktop mode."
    fi
    die "the primary $primary is not in $src"
  fi

  echo "Primary: $primary in $src. The copy $title ($copy) will be updated in place."
  echo "Its item ID is kept, so op:// refs pointing at it keep working."
  if [ "$yes" -ne 1 ]; then echo "Nothing was changed. Add --yes to re-sync."; return 0; fi

  if merge_copy "$copy" "$vault" "$primary" "$src"; then
    echo "Re-synced in place: $copy matches the primary and keeps its item ID."
  else
    # Structurally incompatible (a field the primary removed, or a kind op
    # cannot write): fall back to the rebuild path, at the cost of the ID.
    echo "In-place merge is not possible for this pair; rebuilding the copy."
    echo "Archive: $title ($copy) in $vault"
    echo "Re-make it from: $primary in $src. The copy gets a new item ID."
    echo "It keeps the title \"$title\". Anything that reads it by item ID must be updated."
    local fresh
    fresh=$(make_copy "$primary" "$src" "$vault" "$title")
    if check_one "$fresh" "$vault" >/dev/null; then
      op item delete "$copy" --vault "$vault" --archive >/dev/null
      echo "Re-synced. New copy $fresh matches the primary; old copy $copy was archived."
      echo "Still by hand: paste the primary's private link into the new copy as primary_link."
    else
      op item delete "$fresh" --vault "$vault" --archive >/dev/null
      die "the new copy did not match the primary, so it was archived. The old copy $copy was left as it was."
    fi
  fi
}

# Read-only. Step one of "someone needs a key": finds items whose title or tags hold every search
# word, and says for each whether the target vault already has it and what the next step is.
cmd_find() {
  local target="$DEFAULT_TARGET" words=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --for) target="$2"; shift ;;
      *) words+=("$1"); shift ;;
    esac
  done
  [ "${#words[@]}" -gt 0 ] || die "find needs search words, for example: find stripe live"
  need_tools
  local q tvid copies hits id vault cat title tags hidden have
  q=$(printf '%s\n' "${words[@]}" | jq -R . | jq -s -c 'map(ascii_downcase)')
  # Copies already in the target vault, as "primary_id copy_id" lines.
  # A target vault that doesn't exist yet is normal (nothing copied to it);
  # degrade to an empty copy set instead of failing.
  copies=""
  while IFS=$'\t' read -r id vault <&3; do
    [ -n "$id" ] || continue
    copies=$(printf '%s\n%s %s' "$copies" "$(item_meta "$id" "$vault" | cut -f2)" "$id")
  done 3<<EOF
$(op vault list --format json 2>/dev/null | jq -r --arg t "$target" '.[] | select(.name == $t) | .name' | while IFS= read -r v; do copy_refs "$v"; done)
EOF
  tvid=$(op vault get "$target" --format json 2>/dev/null | jq -r '.id // empty') || tvid=""
  hits=$(op item list --format json | jq -r --argjson q "$q" '.[]
    | select(((.title + " " + ((.tags // []) | join(" "))) | ascii_downcase) as $t | all($q[]; . as $w | $t | contains($w)))
    | [.id, .vault.name, (.category // "-"), .title, (((.tags // []) | join(",")) | if . == "" then "-" else . end)] | @tsv')
  [ -n "$hits" ] || { echo "nothing matches: ${words[*]}"; return 0; }
  while IFS=$'\t' read -r id vault cat title tags <&3; do
    echo "$title"
    echo "  $id in $vault ($cat)"
    if [ "$vault" = "$target" ]; then
      echo "  already in $target. Read it as op://${tvid:-$target}/$id/<field>"
      continue
    fi
    case ",$tags," in *",$COPY_TAG,"*) echo "  this is a copy; use its primary instead"; continue ;; esac
    have=$(printf '%s\n' "$copies" | awk -v p="$id" '$1 == p {print $2}' | head -n 1)
    if [ -n "$have" ]; then
      echo "  already copied to $target as $have. Read it as op://${tvid:-$target}/$have/<field>"
      continue
    fi
    hidden=$(unknown_fields "$id" "$vault")
    if [ "$hidden" != "0" ]; then
      echo "  not in $target. op cannot copy it (a \"sign in with\" field): duplicate it in the app, move it to $target, then mark."
    else
      echo "  not in $target. Next: copy --primary $id --from \"$vault\" --to \"$target\", then link --vault \"$target\""
    fi
  done 3<<EOF
$hits
EOF
}

# For a look-alike whose content is newer than the primary's. Rule: the newest value wins.
# Makes a new primary from the newer item, with the old primary's title and tags, in the old
# primary's vault; archives the old primary; then marks the newer item as a copy of the new primary,
# keeping its title. The primary gets a new item ID.
cmd_promote() {
  local item="" vault="" old="" src="" yes=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --item) item="$2"; shift 2 ;;
      --vault) vault="$2"; shift 2 ;;
      --primary) old="$2"; shift 2 ;;
      --from) src="$2"; shift 2 ;;
      --yes) yes=1; shift ;;
      *) die "unknown option $1" ;;
    esac
  done
  [ -n "$item" ] && [ -n "$vault" ] && [ -n "$old" ] && [ -n "$src" ] \
    || die "promote needs --item <newer id> --vault <its vault> --primary <old primary id> --from <primary vault>"
  [ "$vault" != "$src" ] || die "the newer item and the primary are in the same vault; archive the older one instead"
  need_tools; detect_reveal

  local imeta ometa ititle otitle otags files hidden
  imeta=$(item_meta "$item" "$vault") || die "cannot read $item in $vault"
  ometa=$(item_meta "$old" "$src") || die "cannot read $old in $src"
  ititle=$(printf '%s' "$imeta" | cut -f1); otitle=$(printf '%s' "$ometa" | cut -f1)
  otags=$(printf '%s\n' "$(printf '%s' "$ometa" | cut -f5)" | jq -R -r --arg c "$COPY_TAG" \
    'split(",") | map(select(. != "" and . != $c)) | join(",")')
  [ -z "$(printf '%s' "$imeta" | cut -f2)" ] || die "$ititle is already marked as a copy"
  files=$(op item get "$item" --vault "$vault" --format json | jq -r '(.files // []) | length')
  hidden=$(unknown_fields "$item" "$vault")
  [ "$files" = "0" ] && [ "$hidden" = "0" ] || die "$ititle has attached files or a field op cannot read, so op cannot copy it whole. Do this in the app."
  if [ "$(item_hash "$item" "$vault")" = "$(item_hash "$old" "$src")" ]; then
    die "$ititle already matches $otitle; use mark instead"
  fi

  echo "New primary: \"$otitle\" in $src, made from $ititle ($item) in $vault, tags: ${otags:-none}"
  echo "Archive:     old primary $otitle ($old) in $src (it stays in Archive and can be restored)"
  echo "Then:        $ititle ($item) is marked as a copy of the new primary, keeping its title"
  if [ "$yes" -ne 1 ]; then echo "Nothing was changed. Add --yes to promote it."; return 0; fi

  local new
  new=$(item_json "$item" "$vault" \
    | op item create --vault "$src" --title "$otitle" ${otags:+--tags "$otags"} --format json - \
    | jq -r '.id')
  [ -n "$new" ] && [ "$new" != "null" ] || die "1Password did not return an ID for the new primary"
  if [ "$(item_hash "$new" "$src")" != "$(item_hash "$item" "$vault")" ]; then
    op item delete "$new" --vault "$src" --archive >/dev/null
    die "the new primary did not match $ititle, so it was archived. Nothing else was changed."
  fi
  op item delete "$old" --vault "$src" --archive >/dev/null
  echo "New primary $new in $src; old primary $old archived."
  cmd_mark --copy "$item" --vault "$vault" --primary "$new" --from "$src" --keep-title --yes
}

# Marks a copy that was made some other way: Duplicate in the 1Password app (which keeps passkeys and
# attached files that op cannot see), or an earlier script. Gives it the copy title, tag and Sync
# section, and tags the primary. --keep-title keeps its title, for items read by title (op:// paths).
cmd_mark() {
  local copy="" primary="" src="" vault="$DEFAULT_VAULT" yes=0 keep=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --copy) copy="$2"; shift 2 ;;
      --primary) primary="$2"; shift 2 ;;
      --from) src="$2"; shift 2 ;;
      --keep-title) keep=1; shift ;;
      --vault) vault="$2"; shift 2 ;;
      --yes) yes=1; shift ;;
      *) die "unknown option $1" ;;
    esac
  done
  [ -n "$copy" ] && [ -n "$primary" ] && [ -n "$src" ] || die "mark needs --copy <item id>, --primary <item id> and --from <vault>"
  [ "$src" != "$vault" ] || die "the primary's vault and the copy's vault are the same"
  need_tools; detect_reveal

  local cmeta pmeta ctitle ptitle ctags ptags marked id existing newtags
  cmeta=$(item_meta "$copy" "$vault") || die "cannot read $copy in $vault"
  pmeta=$(item_meta "$primary" "$src") || die "cannot read $primary in $src"
  ctitle=$(printf '%s' "$cmeta" | cut -f1); marked=$(printf '%s' "$cmeta" | cut -f2); ctags=$(printf '%s' "$cmeta" | cut -f5)
  ptitle=$(printf '%s' "$pmeta" | cut -f1); ptags=$(printf '%s' "$pmeta" | cut -f5)
  [ -z "$marked" ] || die "$ctitle is already marked as a copy of $marked"
  case ",$ptags," in *",$COPY_TAG,"*) die "$ptitle is itself a copy; mark against its primary instead" ;; esac
  for id in $(copy_ids "$vault"); do
    existing=$(item_meta "$id" "$vault" | cut -f2)
    [ "$existing" != "$primary" ] || die "$vault already has a copy of this item ($id)"
  done
  [ "$(item_hash "$copy" "$vault")" = "$(item_hash "$primary" "$src")" ] \
    || die "$ctitle does not match $ptitle field for field, so it was not marked"
  # op 2.41 refuses to edit an item with a field it cannot read, such as "sign in with" (a Google
  # sign-in): "unsupported field type: ssoLogin". That blocks even a tag change, so mark by hand.
  if [ "$(unknown_fields "$copy" "$vault")" != "0" ] || [ "$(unknown_fields "$primary" "$src")" != "0" ]; then
    echo "MARK IN APP: $ctitle ($copy) in $vault. op cannot edit items with a \"sign in with\" field."
    echo "  In the 1Password app: on the copy add the tag $COPY_TAG and a section $SYNC_SECTION with text fields"
    echo "  primary_id = $primary, primary_vault = $src, synced_at = $(date +%F); on the primary add the tag $PRIMARY_TAG."
    echo "  Then check sees it like any other copy."
    exit 1
  fi
  # The duplicate carries the primary's tags. Keep them, minus has-copies, plus copy.
  newtags=$(printf '%s\n' "$ctags" | jq -R -r --arg c "$COPY_TAG" --arg p "$PRIMARY_TAG" \
    '(split(",") | map(select(. != "" and . != $p)) + [$c]) | unique | join(",")')

  # Default: the copy is titled like the primary, without the " (copy)"
  # suffix 1Password's app adds on Duplicate (and that older versions of
  # this script appended). --keep-title keeps the duplicate's own title,
  # also stripped of the suffix.
  local newtitle
  if [ "$keep" -eq 0 ]; then
    newtitle=$(strip_copy_suffix "$ptitle")
  else
    newtitle=$(strip_copy_suffix "$ctitle")
  fi
  echo "Copy:    $ctitle ($copy) in $vault becomes \"$newtitle\", tags: $newtags, with a $SYNC_SECTION section"
  echo "Primary: $ptitle ($primary) in $src gets the tag $PRIMARY_TAG; its other tags are kept"
  if [ "$yes" -ne 1 ]; then echo "Nothing was changed. Add --yes to mark it."; return 0; fi

  op item edit "$copy" --vault "$vault" --title "$newtitle" --tags "$newtags" >/dev/null
  write_sync "$copy" "$vault" "$primary" "$src"
  tag_primary "$primary" "$src"
  check_one "$copy" "$vault"
  echo "Still by hand: paste the primary's private link into the copy's $SYNC_SECTION section as primary_link."
}

# Read-only. Reports which identity op is running as and what it can open:
# USER (desktop pairing, prompts per vault), SERVICE_ACCOUNT (no prompts),
# and the vault list the identity can actually read. Exists so agents and
# operators can tell "the copy's primary is unreadable" apart from "the
# primary is gone" before running check/resync.
cmd_identity() {
  need_tools
  echo "op version: $(op --version)"
  if [ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]; then
    echo "identity: service account (OP_SERVICE_ACCOUNT_TOKEN set; no desktop prompts)"
  else
    echo "identity: desktop user (pairing with the 1Password app; may prompt per vault)"
  fi
  local whoami
  whoami=$(op whoami --format json 2>/dev/null | jq -r '.type // .user_type // empty') || whoami=""
  [ -n "$whoami" ] && echo "op whoami type: $whoami"
  echo "reachable vaults (this identity can open):"
  op vault list --format json 2>/dev/null | jq -r '.[] | "  \(.name)  (\(.id))"'
  if [ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]; then
    echo "note: a service account cannot open the built-in Employee, Private and"
    echo "default Shared vaults: platform limit, not a setting. The account's"
    echo "built-in Personal vault CAN be granted at SA creation (works in practice"
    echo "though 1Password's docs list it as unsupported). Copies of primaries in"
    echo "blocked vaults will show PRIMARY UNREADABLE HERE; verify with desktop mode."
  fi
}

main() {
  local cmd="${1:-}"
  [ $# -gt 0 ] && shift
  case "$cmd" in
    doctor) cmd_doctor "$@" ;;
    identity) cmd_identity "$@" ;;
    list) cmd_list "$@" ;;
    check) cmd_check "$@" ;;
    scan) cmd_scan "$@" ;;
    link) cmd_link "$@" ;;
    copy) cmd_copy "$@" ;;
    resync) cmd_resync "$@" ;;
    mark) cmd_mark "$@" ;;
    promote) cmd_promote "$@" ;;
    find) cmd_find "$@" ;;
    *) sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
}

main "$@"
