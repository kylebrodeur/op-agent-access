#!/usr/bin/env bash
# Tests scripts/op-copies.sh against fake-op. Run: bash scripts/tests/op-copies.test.sh
#
# Fixtures here are deliberately independent of any team's real vault layout:
# fresh vault names, titles, and values, to prove the script has no hidden
# coupling to a particular organization's conventions.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../op-copies.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/op-copies-test.XXXXXX")"; trap 'rm -rf "$TMP"' EXIT
# Vault roles in these fixtures:
#   team-core  , primaries live here (the shared team vault)
#   agent-desk , the consumer vault the script targets by default
#   field-desk , a second consumer vault, name with a space
#   back-office, a third vault holding unmarked look-alikes
#   personal   , for the promote scenario
mkdir -p "$TMP/bin" "$TMP/store/team-core" "$TMP/store/agent-desk" "$TMP/store/field desk" "$TMP/store/back-office" "$TMP/store/personal"
cp "$HERE/fake-op" "$TMP/bin/op"; chmod +x "$TMP/bin/op"
export PATH="$TMP/bin:$PATH" FAKE_OP_STORE="$TMP/store" FAKE_OP_ENV_LOG="$TMP/env.log"
export OP_COPIES_DEFAULT_VAULT="agent-desk" OP_COPIES_DEFAULT_TARGET="agent-desk"
unset OP_BIOMETRIC_UNLOCK_ENABLED
SECRET="test-value-not-a-real-secret-1"

fails=0; LOG="$TMP/all-output.log"; : > "$LOG"
run() { "$SCRIPT" "$@" 2>&1 | tee -a "$LOG"; return "${PIPESTATUS[0]}"; }
expect() { if eval "$2"; then echo "ok   - $1"; else echo "FAIL - $1"; fails=$((fails+1)); fi; }

# prim-a: the all-singing primary, value fields incl. an OTP (stored setup only compares).
cat > "$TMP/store/team-core/prim-a.json" <<JSON
{"id":"prim-a","title":"Billing portal","category":"LOGIN","tags":["ops"],"vault":{"name":"team-core"},
 "urls":[{"href":"https://billing.example.net/login"}],
 "fields":[{"id":"username","label":"username","type":"STRING","value":"ops@billing.example.net"},
           {"id":"password","label":"password","type":"CONCEALED","value":"$SECRET"},
           {"id":"otp","label":"one-time password","type":"OTP","value":"otpauth://totp/x?secret=WALLETWALLET","totp":"111222"}]}
JSON

# ── doctor ──
out=$(run doctor);                               expect "doctor passes and detects --reveal need" '[[ "$out" == *"reveal flag: used"* ]]'
expect "doctor signs in via vault list, not whoami" '[[ "$out" == *"signed in: yes"* ]]'
expect "every op call carries the unlock env" '[ -s "$TMP/env.log" ] && ! grep -qv "OP_BIOMETRIC_UNLOCK_ENABLED=true" "$TMP/env.log"'

# ── copy: plan gate, happy path, refusals ──
out=$(run copy --primary prim-a --from team-core); expect "copy without --yes changes nothing" '[[ "$out" == *"Nothing was changed"* ]] && [ -z "$(ls "$TMP/store/agent-desk")" ]'
out=$(run copy --primary prim-a --from team-core --yes); expect "copy with --yes makes a matching copy" '[[ "$out" == *"matches the primary"* ]]'
COPYA=$(ls "$TMP/store/agent-desk" | sed "s/.json//")
expect "copy keeps the primary's title (no suffix) and gets the tag" 'jq -e ".title==\"Billing portal\" and (.tags|index(\"copy\"))" "$TMP/store/agent-desk/$COPYA.json" >/dev/null'
expect "the copy title carries no (copy) suffix" 'jq -e ".title | contains(\"(copy)\") | not" "$TMP/store/agent-desk/$COPYA.json" >/dev/null'
expect "copy holds the real value, not a placeholder" 'jq -e --arg s "$SECRET" ".fields[]|select(.label==\"password\")|.value==\$s" "$TMP/store/agent-desk/$COPYA.json" >/dev/null'
expect "copy records primary_id, primary_vault, synced_at" 'jq -e "[.fields[]|select(.section.label==\"Sync\")|.label]|(index(\"primary_id\") and index(\"primary_vault\") and index(\"synced_at\"))" "$TMP/store/agent-desk/$COPYA.json" >/dev/null'
expect "primary keeps its tag and gains has-copies" 'jq -e ".tags|(index(\"ops\") and index(\"has-copies\"))" "$TMP/store/team-core/prim-a.json" >/dev/null'
out=$(run copy --primary prim-a --from team-core --yes); expect "second copy of the same primary is refused" '[[ "$out" == *"already has a copy"* ]]'
out=$(run copy --primary "$COPYA" --from agent-desk --to team-core --yes); expect "copying a copy is refused" '[[ "$out" == *"itself a copy"* ]]'

# ── check: sync + drift + OTP handling ──
out=$(run check); rc=$?;                          expect "check reports in sync and exits 0" '[ $rc -eq 0 ] && [[ "$out" == *"in sync: Billing portal"* ]]'
jq '(.fields[]|select(.label=="one-time password")|.totp)="999888"' "$TMP/store/team-core/prim-a.json" > "$TMP/p" && mv "$TMP/p" "$TMP/store/team-core/prim-a.json"
out=$(run check); rc=$?;                          expect "a fresh OTP code is not drift" '[ $rc -eq 0 ]'
jq '(.fields[]|select(.label=="password")|.value)="test-value-rotated-2"' "$TMP/store/team-core/prim-a.json" > "$TMP/p" && mv "$TMP/p" "$TMP/store/team-core/prim-a.json"
out=$(run check); rc=$?;                          expect "a rotated password is DRIFT and exits 1" '[ $rc -ne 0 ] && [[ "$out" == *"DRIFT: Billing portal"* ]]'

# ── resync: plan gate, in-place merge keeps the item ID, rebuild fallback ──
out=$(run resync --copy "$COPYA");                expect "resync without --yes changes nothing" '[[ "$out" == *"Nothing was changed"* ]] && [ -f "$TMP/store/agent-desk/$COPYA.json" ]'
out=$(run resync --copy "$COPYA" --yes);          expect "resync merges in place and keeps the item ID" '[[ "$out" == *"Re-synced in place"* ]] && [ -f "$TMP/store/agent-desk/$COPYA.json" ]'
expect "the copy's values match the primary after merge" '[ "$(bash "$SCRIPT" check >/dev/null 2>&1; echo $?)" -eq 0 ]'
expect "the rotated value reached the copy" 'jq -e --arg s "test-value-rotated-2" ".fields[]|select(.label==\"password\")|.value==\$s" "$TMP/store/agent-desk/$COPYA.json" >/dev/null'
out=$(run check); rc=$?;                          expect "check is clean after resync" '[ $rc -eq 0 ]'
out=$(run list);                                  expect "list shows the copy and its primary" '[[ "$out" == *"prim-a"* && "$out" == *"team-core"* ]]'

# ── missing primary: delete it behind the copy's back ──
COPYA_NEW=$(ls "$TMP/store/agent-desk" | sed "s/.json//")
mv "$TMP/store/team-core/prim-a.json" "$TMP/gone.json"
out=$(run check); rc=$?;                          expect "a missing primary is reported" '[ $rc -ne 0 ] && [[ "$out" == *"PRIMARY MISSING"* ]]'
rm -f "$TMP/store/agent-desk/"*.json && mv "$TMP/gone.json" "$TMP/store/team-core/prim-a.json"

# ── resync falls back to rebuild when the copy holds a field the primary lacks ──
rm -f "$TMP/store/agent-desk/"*.json
jq '.id="prim-d" | .title="Divergent portal" | .tags=["ops"] | .vault={name:"team-core"} |
    .fields=([.fields[] | select(.label=="username" or .label=="password")])' \
  "$TMP/store/team-core/prim-a.json" > "$TMP/store/team-core/prim-d.json"
out=$(run copy --primary prim-d --from team-core --yes) >/dev/null
COPYD=$(ls "$TMP/store/agent-desk" | sed "s/.json//")
# the copy grows an extra field behind the primary's back
jq '.fields += [{"label":"legacy_pin","type":"STRING","value":"0007"}]' \
  "$TMP/store/agent-desk/$COPYD.json" > "$TMP/c" && mv "$TMP/c" "$TMP/store/agent-desk/$COPYD.json"
out=$(run resync --copy "$COPYD" --yes); rc=$?
COPYD2=$(ls "$TMP/store/agent-desk" | sed "s/.json//")
expect "resync with an extra field falls back to rebuild (new ID)" '[ $rc -eq 0 ] && [[ "$out" == *"Re-synced. New copy"* ]] && [ "$COPYD" != "$COPYD2" ]'
expect "rebuild archived the stale copy" '[ -f "$TMP/store/_archive/$COPYD.json" ]'
rm -f "$TMP/store/agent-desk/"*.json "$TMP/store/team-core/prim-d.json"

# ── items op cannot fully see: UNKNOWN field, attached file ──
cat > "$TMP/store/team-core/prim-b.json" <<JSON
{"id":"prim-b","title":"Sso console","category":"LOGIN","tags":["ops"],"vault":{"name":"team-core"},
 "fields":[{"id":"username","label":"username","type":"STRING","value":"ops@sso.example.net"},
           {"id":"password","label":"password","type":"CONCEALED","value":"$SECRET"},
           {"id":"signin","label":"sign in with","type":"UNKNOWN","value":""}]}
JSON
jq '.id="prim-c" | .title="Cert portal" | .fields=(.fields|map(select(.type!="UNKNOWN"))) | .files=[{"id":"f1","name":"backup.dat"}]' \
  "$TMP/store/team-core/prim-b.json" > "$TMP/store/team-core/prim-c.json"
out=$(run copy --primary prim-b --from team-core --yes); rc=$?; expect "copy refuses a field of type UNKNOWN" '[ $rc -ne 0 ] && [[ "$out" == *"type UNKNOWN"* ]] && [ -z "$(ls "$TMP/store/agent-desk")" ]'
out=$(run copy --primary prim-c --from team-core --yes); rc=$?; expect "copy refuses attached files" '[ $rc -ne 0 ] && [[ "$out" == *"attached file"* ]] && [ -z "$(ls "$TMP/store/agent-desk")" ]'

# ── mark: an app-made duplicate ──
jq '.id="dup-b" | .title="Sso console copy" | .vault={name:"agent-desk"}' "$TMP/store/team-core/prim-b.json" > "$TMP/store/agent-desk/dup-b.json"
out=$(run mark --copy dup-b --primary prim-b --from team-core); expect "mark without --yes changes nothing" '[[ "$out" == *"MARK IN APP"* ]] && jq -e ".title==\"Sso console copy\"" "$TMP/store/agent-desk/dup-b.json" >/dev/null'
out=$(run mark --copy dup-b --primary prim-b --from team-core --yes); rc=$?
expect "mark routes a sign-in-with item to the app, unchanged" '[ $rc -ne 0 ] && [[ "$out" == *"MARK IN APP"*"primary_id = prim-b"* ]] && jq -e "(.title==\"Sso console copy\") and ((.tags|index(\"copy\"))|not)" "$TMP/store/agent-desk/dup-b.json" >/dev/null'
# The operator does it in the app: title, tag, Sync section; has-copies on primary.
jq '.title="Sso console (copy)" | .tags=["ops","copy"] | .fields += [{label:"primary_id",type:"STRING",value:"prim-b",section:{label:"Sync"}},{label:"primary_vault",type:"STRING",value:"team-core",section:{label:"Sync"}}]' \
  "$TMP/store/agent-desk/dup-b.json" > "$TMP/d" && mv "$TMP/d" "$TMP/store/agent-desk/dup-b.json"
jq '.tags=["ops","has-copies"]' "$TMP/store/team-core/prim-b.json" > "$TMP/p" && mv "$TMP/p" "$TMP/store/team-core/prim-b.json"
out=$(run check); rc=$?;                          expect "check notes what op cannot compare" '[ $rc -eq 0 ] && [[ "$out" == *"in sync: Sso console (copy) (op cannot read 1 field"* ]]'
out=$(run mark --copy dup-b --primary prim-b --from team-core --yes); expect "marking twice is refused" '[[ "$out" == *"already marked"* ]]'
jq '.id="dup-c" | .title="Cert portal dup" | .vault={name:"agent-desk"} | (.fields[]|select(.label=="password")|.value)="test-value-mismatch-3"' \
  "$TMP/store/team-core/prim-c.json" > "$TMP/store/agent-desk/dup-c.json"
out=$(run mark --copy dup-c --primary prim-c --from team-core --yes); rc=$?; expect "mark refuses a duplicate that does not match" '[ $rc -ne 0 ] && [[ "$out" == *"does not match"* ]] && jq -e ".title==\"Cert portal dup\"" "$TMP/store/agent-desk/dup-c.json" >/dev/null'
rm -f "$TMP/store/agent-desk/dup-c.json"

# ── second consumer vault with a space in its name; resync keeps titles ──
jq '.id="dup-c2" | .title="Cert portal (copy)" | .category="LOGIN" | .tags=[] | .vault={name:"field desk"} | .fields=(.fields|map(select(.type!="UNKNOWN")))' \
  "$TMP/store/team-core/prim-c.json" > "$TMP/store/field desk/dup-c2.json"
out=$(run mark --copy dup-c2 --primary prim-c --from team-core --vault "field desk" --keep-title --yes); rc=$?


expect "mark --keep-title strips the app suffix and records lineage" '[ $rc -eq 0 ] && jq -e "(.title==\"Cert portal\") and (.tags|index(\"copy\")) and ([.fields[]|select(.section.label==\"Sync\")|.label]|index(\"primary_id\"))" "$TMP/store/field desk/dup-c2.json" >/dev/null'
out=$(run list --all);                            expect "list --all shows copies in every vault" '[[ "$out" == *"dup-b"*"agent-desk"* && "$out" == *"dup-c2"*"field desk"* ]]'
out=$(run list);                                  expect "list without --all stays in the default vault" '[[ "$out" == *"dup-b"* && "$out" != *"dup-c2"* ]]'
out=$(run check --all); rc=$?;                    expect "check --all checks every vault" '[ $rc -eq 0 ] && [[ "$out" == *"checked 2 copies in every vault"* ]]'
out=$(run resync --copy dup-c2 --vault "field desk" --yes); rc=$?
NEWC2=$(ls "$TMP/store/field desk" | sed "s/.json//")
expect "resync keeps a kept title" '[ $rc -eq 0 ] && jq -e ".title==\"Cert portal\"" "$TMP/store/field desk/$NEWC2.json" >/dev/null'
out=$(run list --all);                            expect "list prints a vault-ID reference" '[[ "$out" == *"op://id-field desk/$NEWC2/<field>"* ]]'

# ── link: builds the private link from IDs; sign-in-with items go to the app ──
LINK="https://start.1password.com/open/i?a=ACCTFAKE&v=id-team-core&i=prim-c&h=example.1password.com"
out=$(run link --all); rc=$?;                     expect "link without --yes changes nothing" '[ $rc -eq 0 ] && [[ "$out" == *"2 link(s) to set"* ]] && ! grep -q "start.1password" "$TMP/store/field desk/$NEWC2.json"'
out=$(run link --all --yes); rc=$?;               expect "link --yes sets the private link" '[ $rc -eq 0 ] && jq -e --arg l "$LINK" "[.fields[]|select(.section.label==\"Sync\" and .label==\"primary_link\")|.value]==[\$l]" "$TMP/store/field desk/$NEWC2.json" >/dev/null'
out=$(run link --all);                            expect "link is idempotent and routes unreadable items to the app" '[[ "$out" == *"1 link(s) to set"* && "$out" == *"linked: Cert portal"* && "$out" == *"SET IN APP: Sso console (copy)"* ]]'
out=$(run check --all); rc=$?;                    expect "a link does not count as drift" '[ $rc -eq 0 ]'

# ── scan: unmarked look-alikes, same/different content, in-vault duplicate ──
jq '.id="clon-b" | .vault={name:"back-office"} | .tags=[]' "$TMP/store/team-core/prim-b.json" > "$TMP/store/back-office/clon-b.json"
jq '.id="clon-b2" | .vault={name:"back-office"} | .tags=[] | (.fields[]|select(.label=="password")|.value)="test-value-mismatch-4"' "$TMP/store/team-core/prim-b.json" > "$TMP/store/back-office/clon-b2.json"
out=$(run scan); rc=$?
expect "scan exits 0 and groups by title across vaults" '[ $rc -eq 0 ] && [[ "$out" == *"== Sso console"* && "$out" == *"clon-b"* && "$out" == *"dup-b"* ]]'
expect "scan gives matching items the same letter" '[ "$(printf "%s\n" "$out" | grep -E "(prim-b|clon-b|dup-b)" | grep -c "content A")" -eq 3 ]'
expect "scan gives a changed item another letter" '[[ "$(printf "%s\n" "$out" | grep clon-b2)" == *"content B"* ]]'
expect "scan names roles" '[[ "$(printf "%s\n" "$out" | grep prim-b)" == *"primary"* && "$(printf "%s\n" "$out" | grep clon-b)" == *"unmarked"* && "$(printf "%s\n" "$out" | grep dup-b)" == *"copy"* ]]'
expect "scan flags two in one vault" '[[ "$out" == *"in the same vault"* ]]'
expect "scan prints no hash" '! printf "%s\n" "$out" | grep -qE "[0-9a-f]{40}"'

# ── promote: a newer look-alike becomes the primary's content ──
cat > "$TMP/store/personal/old-p.json" <<JSON
{"id":"old-p","title":"Mail key","category":"LOGIN","tags":["mail"],"vault":{"name":"personal"},
 "fields":[{"id":"password","label":"password","type":"CONCEALED","value":"test-value-old-5"}]}
JSON
jq '.id="newer-p" | .title="Mail key v2" | .tags=[] | .vault={name:"back-office"} | (.fields[0].value)="test-value-new-6"' \
  "$TMP/store/personal/old-p.json" > "$TMP/store/back-office/newer-p.json"
out=$(run promote --item newer-p --vault "back-office" --primary old-p --from personal); expect "promote without --yes changes nothing" '[[ "$out" == *"Nothing was changed"* ]] && [ -f "$TMP/store/personal/old-p.json" ]'
out=$(run promote --item newer-p --vault "back-office" --primary old-p --from personal --yes); rc=$?
NEWP=$(ls "$TMP/store/personal" | grep -v old-p | sed "s/.json//")
expect "promote archives the old primary" '[ $rc -eq 0 ] && [ -f "$TMP/store/_archive/old-p.json" ]'
expect "the new primary carries the newer value, old title and tags" 'jq -e "(.title==\"Mail key\") and (.tags|index(\"mail\") and index(\"has-copies\")) and (.fields[0].value==\"test-value-new-6\")" "$TMP/store/personal/$NEWP.json" >/dev/null'
expect "the newer item is now a copy of it, title kept" 'jq -e --arg p "$NEWP" "(.title==\"Mail key v2\") and (.tags|index(\"copy\")) and ([.fields[]|select(.label==\"primary_id\")|.value]==[\$p])" "$TMP/store/back-office/newer-p.json" >/dev/null'

# ── find: step one when someone needs an item ──
out=$(run find cert portal); rc=$?
# After the resync above the only copy lives in "field desk", not the default
# target, find says so, prints the vault-ID ref, and offers the copy command
# for the default target (agent-desk), which has none.
expect "find gives the copy command for one that is missing" '[[ "$out" == *"Next: copy --primary prim-c --from \"team-core\" --to \"agent-desk\""* ]]'
expect "find flags a copy in another vault as such" '[[ "$out" == *"field desk"*"this is a copy"* ]]'
out=$(run find mail key)
expect "find gives the copy command for one that is missing" '[[ "$out" == *"Next: copy --primary $NEWP --from \"personal\" --to \"agent-desk\""* && "$out" == *"this is a copy"* ]]'
out=$(run find sso console)
expect "find sends a sign-in-with item to the app" '[[ "$out" == *"prim-b in team-core"* && "$out" == *"duplicate it in the app"* ]]'
out=$(run find no such thing);                    expect "find says when nothing matches" '[[ "$out" == *"nothing matches"* ]]'

# ── doctor failure surface ──
out=$(FAKE_OP_VAULT_ERROR="couldn't connect to the 1Password desktop app" run doctor); rc=$?
expect "doctor surfaces op's own error" '[ $rc -ne 0 ] && [[ "$out" == *"couldn"*"connect to the 1Password desktop app"* ]]'

# ── hygiene ──
expect "no secret value appears in any output" '! grep -q -e "$SECRET" -e "test-value-rotated-2" -e "WALLETWALLET" -e "test-value-mismatch-3" -e "test-value-mismatch-4" -e "test-value-old-5" -e "test-value-new-6" "$LOG"'
echo; if [ "$fails" -eq 0 ]; then echo "all passed"; else echo "$fails failed"; exit 1; fi

# ── copy titles carry no " (copy)" suffix (the app adds it on Duplicate; keep-title strips it) ──
# Covered above by the suffixless make fixture and below by dup-c2: an
# app-styled duplicate named "Cert portal (copy)" marked with --keep-title
# must end up titled "Cert portal".

# ── identity: mode + scope are distinguishable (desktop / SA) ──
out=$(run identity);              expect "desktop identity says desktop" '[[ "$out" == *"identity: desktop user"* ]]'
expect "desktop identity lists reachable vaults" '[[ "$out" == *"agent-desk"* ]]'
out=$(run env OP_SERVICE_ACCOUNT_TOKEN=ops_fake_sa identity 2>/dev/null || env OP_SERVICE_ACCOUNT_TOKEN=ops_fake_sa "$SCRIPT" identity)
expect "SA identity says service account" '[[ "$out" == *"identity: service account"* ]]'
expect "SA identity warns about blocked built-in vaults" '[[ "$out" == *"cannot open the built-in Employee, Private and"* ]]'
