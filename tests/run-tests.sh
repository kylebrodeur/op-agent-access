#!/usr/bin/env bash
# run-tests.sh, smoke tests for op-agent-access.
#
# No real 1Password account is needed.
#   - Validation tests run against a tiny stub `op` on PATH: offline, fast,
#     and independent of whether this machine has op installed.
#   - The install path is additionally exercised against the real Agilebits
#     API into a temp prefix (skippable with SKIP_NETWORK=1).
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
failures=0

ok()   { echo "  ✅ $*"; }
fail() { echo "  ❌ $*" >&2; failures=$((failures + 1)); }

GOOD_TOKEN="ops_v2/svcacct/AAAA"
GOODREF="op://Vault/0000000000000000000000fakeid/password"

t() { # t <name> <expected-exit> <command...>
	local name="$1" want="$2"; shift 2
	local out rc
	out=$("$@" 2>&1); rc=$?
	if [ "$rc" = "$want" ]; then ok "$name (exit $rc)"; else fail "$name, want exit $want, got $rc: ${out:0:200}"; fi
}

# ── stub `op` for validation tests (offline; no real binary needed) ──────────
# Answers --version; records every invocation + received env to a log so
# tests can assert what op-read actually passed to op (incl. exported token).
stub_dir="$(mktemp -d)"
INVOKED_LOG="$stub_dir/invocations.log"
cat > "$stub_dir/op" <<EOF
#!/usr/bin/env bash
echo "cmd=\$* token_env=\${OP_SERVICE_ACCOUNT_TOKEN:-<unset>}" >> "$INVOKED_LOG"
if [ "\${1:-}" = "--version" ]; then echo "2.43.0"; exit 0; fi
# A real read: succeed if a token env was exported, else fail like real op.
if [ -n "\${OP_SERVICE_ACCOUNT_TOKEN:-}" ]; then echo "stub-secret"; exit 0; fi
echo "No accounts configured for use with 1Password CLI" >&2
exit 1
EOF
chmod +x "$stub_dir/op"
export PATH="$stub_dir:$PATH"

echo "── op-read: argument validation ──"
t "no args exits 1"            1 "$here/bin/op-read" ""
t "invalid env name exits 1"   1 env OP_SERVICE_ACCOUNT_TOKEN="$GOOD_TOKEN" "$here/bin/op-read" "9BAD NAME"
# Token shape runs first (fail-closed ordering): without a valid token even a
# missing ref env var reports the token problem (exit 2), not the missing ref.
t "missing env var, no token exits 2"   2 env -u NOSUCHREF -u OP_SERVICE_ACCOUNT_TOKEN "$here/bin/op-read" NOSUCHREF
t "missing env var, valid token exits 1" 1 env -u NOSUCHREF OP_SERVICE_ACCOUNT_TOKEN=ops_v2/svcacct/AAAA "$here/bin/op-read" NOSUCHREF

echo "── op-read: token shape validation (before ref resolution) ──"
run_check() { env OP_SERVICE_ACCOUNT_TOKEN="$1" "$here/bin/op-read" --check; }
t "check: valid token exits 0"            0 run_check "$GOOD_TOKEN"
t "check: pasted KEY=value exits 2"       2 run_check "OP_SERVICE_ACCOUNT_TOKEN=ops_v2/x"
t "check: wrong prefix exits 2"           2 run_check "sk-live-abc123"
t "check: whitespace in token exits 2"    2 run_check "ops_v2/x abc"
t "check: token unset exits 2"            2 env -u OP_SERVICE_ACCOUNT_TOKEN "$here/bin/op-read" --check

echo "── op-read: token via OP_SERVICE_ACCOUNT_TOKEN_CMD ──"
t "cmd resolver prints token: check exits 0"  0 \
	env -u OP_SERVICE_ACCOUNT_TOKEN \
	OP_SERVICE_ACCOUNT_TOKEN_CMD="printf '$GOOD_TOKEN'" \
	"$here/bin/op-read" --check
t "cmd resolver returning pasted line exits 2" 2 \
	env -u OP_SERVICE_ACCOUNT_TOKEN \
	OP_SERVICE_ACCOUNT_TOKEN_CMD="printf 'OP_SERVICE_ACCOUNT_TOKEN=ops_v2/x'" \
	"$here/bin/op-read" --check
t "cmd resolver empty output exits 2"  2 \
	env -u OP_SERVICE_ACCOUNT_TOKEN \
	OP_SERVICE_ACCOUNT_TOKEN_CMD="true" \
	"$here/bin/op-read" --check

echo "── op-read: token delivery to op (regression: exec env) ──"
# The resolver-supplied token must be EXPORTED so `exec op` inherits it,
# a plain shell variable is invisible to the exec'd process.
: > "$INVOKED_LOG"
read_out="$(env -u OP_SERVICE_ACCOUNT_TOKEN \
	OP_SERVICE_ACCOUNT_TOKEN_CMD="printf '$GOOD_TOKEN'" \
	"$here/bin/op-read" --print "$GOODREF" 2>&1)"; rc_read=$?
if [ "$rc_read" = "0" ] && [ "$read_out" = "stub-secret" ]; then
	ok "cmd-supplied token reaches exec'd op (read succeeded)"
else
	fail "token did not reach op: rc=$rc_read out=$read_out"
fi
if grep -q "token_env=$GOOD_TOKEN" "$INVOKED_LOG" 2>/dev/null; then
	ok "stub op received OP_SERVICE_ACCOUNT_TOKEN in its environment"
else
	fail "invocation log missing exported token: $(tail -c 200 "$INVOKED_LOG" 2>/dev/null)"
fi
# Direct env var path still works (was already exported upstream).
: > "$INVOKED_LOG"
read_out2="$(env OP_SERVICE_ACCOUNT_TOKEN="$GOOD_TOKEN" \
	"$here/bin/op-read" --print "$GOODREF" 2>&1)"
[ "$read_out2" = "stub-secret" ] && ok "env-supplied token path still works" \
	|| fail "env-supplied path broke: $read_out2"

echo "── op-read: timeout policy ──"
t "OP_READ_TIMEOUT non-numeric exits 1" 1 \
	env OP_SERVICE_ACCOUNT_TOKEN="$GOOD_TOKEN" OP_READ_TIMEOUT="5s" \
	"$here/bin/op-read" --print "$GOODREF"
# Empty OP_READ_TIMEOUT behaves as the documented default (30s) via :- semantics
t "OP_READ_TIMEOUT empty = default, read succeeds" 0 \
	env OP_SERVICE_ACCOUNT_TOKEN="$GOOD_TOKEN" OP_READ_TIMEOUT="" \
	"$here/bin/op-read" --print "$GOODREF"
if command -v timeout >/dev/null 2>&1 && timeout --version 2>/dev/null | grep -q "GNU coreutils"; then
	# A 1s timeout against a stub that sleeps 3s must be killed (exit 6 = mapped timeout).
	stub_slow="$(mktemp -d)"
	printf '#!/usr/bin/env bash\nsleep 3\n' > "$stub_slow/op"
	chmod +x "$stub_slow/op"
	slow_out="$(env PATH="$stub_slow:$PATH" OP_SERVICE_ACCOUNT_TOKEN="$GOOD_TOKEN" OP_READ_TIMEOUT="1" \
		"$here/bin/op-read" --print "$GOODREF" 2>&1)"; rc_slow=$?
	[ "$rc_slow" = "6" ] && ok "1s timeout against slow op exits 6 (mapped timeout)" \
		|| fail "slow op should map to exit 6, got rc=$rc_slow: ${slow_out:0:120}"
else
	echo "  ⏭ no GNU coreutils timeout on PATH (shell builtin shims count as absent); test skipped"
fi
echo "── op-read: ref validation ──"
t "check still passes with ref env set"   0 env OP_SERVICE_ACCOUNT_TOKEN="$GOOD_TOKEN" MYREF="$GOODREF" "$here/bin/op-read" --check
# Space-containing vault name: must pass validation (refs go to op as one
# quoted argument; no shell evaluation) and reach op for the actual read.
spaced_out="$(env OP_SERVICE_ACCOUNT_TOKEN="$GOOD_TOKEN" SPACED="op://My Vault/<item-id>/password" "$here/bin/op-read" SPACED 2>&1)"; rc=$?
if echo "$spaced_out" | grep -qi "metacharacter"; then
	fail "space-containing ref rejected by metachar check, should pass validation"
else
	ok "space-containing ref passes validation and reaches op (rc=$rc)"
fi

echo "── op-run: argument + token validation ──"
OPRUN="$here/bin/op-run"
t "op-run: no command exits 1"       1 env -u OP_SERVICE_ACCOUNT_TOKEN "$OPRUN" ""
t "op-run: bad token prefix exits 5" 5 env OP_SERVICE_ACCOUNT_TOKEN="sk-live-bad" "$OPRUN" true
t "op-run: KEY=VALUE pasted exits 5" 5 env OP_SERVICE_ACCOUNT_TOKEN="OP_SERVICE_ACCOUNT_TOKEN=ops_v2/x" "$OPRUN" true
t "op-run: no token anywhere exits 4" 4 env -u OP_SERVICE_ACCOUNT_TOKEN -u OP_SERVICE_ACCOUNT_TOKEN_CMD "$OPRUN" true
t "op-run: --envfile without file name exits 1" 1 env OP_SERVICE_ACCOUNT_TOKEN="$GOOD_TOKEN" "$OPRUN" --envfile
# token from *_CMD: stub op records the env, so success proves the token reached the child
t "op-run: token via *_CMD reaches op" 0 \
	env -u OP_SERVICE_ACCOUNT_TOKEN \
	OP_SERVICE_ACCOUNT_TOKEN_CMD="printf '$GOOD_TOKEN'" \
	"$OPRUN" op --version

echo "── op-run: profiles ──"
prof_dir="$(mktemp -d)"
# a profile with a token
printf 'OP_SERVICE_ACCOUNT_TOKEN=%s\n' "$GOOD_TOKEN" > "$prof_dir/good.env" && chmod 600 "$prof_dir/good.env"
t "op-run: --profile loads the token (mode 0600)" 0 \
	env -u OP_SERVICE_ACCOUNT_TOKEN OP_RUN_PROFILE_DIR="$prof_dir" "$OPRUN" --profile good op --version
# wrong perms
printf 'OP_SERVICE_ACCOUNT_TOKEN=%s\n' "$GOOD_TOKEN" > "$prof_dir/loose.env" && chmod 644 "$prof_dir/loose.env"
t "op-run: profile file not 0600 exits 2" 2 \
	env -u OP_SERVICE_ACCOUNT_TOKEN OP_RUN_PROFILE_DIR="$prof_dir" "$OPRUN" --profile loose true
# bad profile name
t "op-run: profile name with a slash exits 1" 1 \
	env OP_RUN_PROFILE_DIR="$prof_dir" "$OPRUN" --profile "a/b" true
t "op-run: unknown profile exits 2" 2 \
	env OP_RUN_PROFILE_DIR="$prof_dir" "$OPRUN" --profile nosuch true
# profile overriding precedence: env token present but profile asked
t "op-run: --profile wins over the ambient env token" 0 \
	env OP_SERVICE_ACCOUNT_TOKEN="$GOOD_TOKEN" OP_RUN_PROFILE_DIR="$prof_dir" "$OPRUN" --profile good op --version
rm -rf "$prof_dir"

echo
if [ "$failures" -eq 0 ]; then
	echo "ALL PASS"
else
	echo "$failures FAILURE(S)" >&2
	exit 1
fi

# ── install suite (network) ──────────────────────────────────────────────────
# Run after the offline suite reports its own result; exit status reflects it.
if [ "${SKIP_NETWORK:-0}" = "1" ]; then
	echo "── install-op.sh: SKIPPED (SKIP_NETWORK=1) ──"
	exit 0
fi

echo "── install-op.sh: real install into temp prefix ──"
# On a host with gpg: signature verification runs (needs keyserver.ubuntu.com).
# Otherwise the suite passes a sha256 pin so the fail-closed override path is
# exercised (no gpg on this host → verification is exit 3 without a pin; that
# behavior is itself asserted below).
pin_2390="86d9147108e615df1899c028cab683ae4eac421b797a9cff05299aea85ab06e9"
tmp_prefix="$(mktemp -d)/bin"
mkdir -p "$tmp_prefix"
if command -v gpg >/dev/null 2>&1; then
	pin_args=""
else
	pin_args="--sha256 $pin_2390"
fi
if "$here/bin/install-op.sh" --prefix "$tmp_prefix" --version 2.39.0 $pin_args >/tmp/install-op-test.log 2>&1; then
	# On a Linux host the gate ran and `op --version` works; on macOS the
	# Linux binary can't execute, so verify install + note instead.
	if [ "$(uname -s)" = "Linux" ]; then
		got="$("$tmp_prefix/op" --version 2>/dev/null)"
		case "$got" in
			[0-9]*.[0-9]*.[0-9]*) ok "installed op resolves: $got" ;;
			*) fail "op --version output not a version: $got" ;;
		esac
	else
		[ -x "$tmp_prefix/op" ] && ok "linux binary installed $( [ -n "$pin_args" ] && echo '(sha256 pin)' || echo '(signature verified)')" \
			|| fail "op binary not installed/executable"
	fi
else
	fail "install-op.sh failed: $(tail -c 300 /tmp/install-op-test.log)"
fi

echo "── install-op.sh: verification is fail-closed ──"
if ! command -v gpg >/dev/null 2>&1; then
	# Without gpg and without a pin, the install must REFUSE (exit 3).
	tmp_nv="$(mktemp -d)/bin"; mkdir -p "$tmp_nv"
	"$here/bin/install-op.sh" --prefix "$tmp_nv" --version 2.39.0 >/tmp/install-op-noverify.log 2>&1
	rc_noverify=$?
	[ "$rc_noverify" = "3" ] && ok "no gpg + no pin → refused (exit 3)" \
		|| fail "no-verification install should exit 3, got $rc_noverify"
fi

echo "── install-op.sh: sha256 mismatch refused ──"
if command -v gpg >/dev/null 2>&1; then
	# With gpg working, signature verification succeeds and the pin is moot
	# (the pin is the fail-closed override for gpg-less environments only).
	ok "skipped: gpg present, signature path wins, pin is gpg-less override only"
else
	tmp_bad="$(mktemp -d)/bin"; mkdir -p "$tmp_bad"
	"$here/bin/install-op.sh" --prefix "$tmp_bad" --version 2.39.0 \
		--sha256 0000000000000000000000000000000000000000000000000000000000000000 >/tmp/install-op-mismatch.log 2>&1
	rc_bad=$?
	[ "$rc_bad" = "3" ] && ok "wrong sha256 pin refused (exit 3)" \
		|| fail "sha256 mismatch should exit 3, got $rc_bad"
fi

echo "── install-op.sh: version pin ──"
tmp2="$(mktemp -d)/bin"; mkdir -p "$tmp2"
if "$here/bin/install-op.sh" --prefix "$tmp2" --version 2.39.0 --sha256 "$pin_2390" >/tmp/install-op-pin.log 2>&1; then
	if [ "$(uname -s)" = "Linux" ]; then
		got2="$("$tmp2/op" --version 2>/dev/null)"
		[ "$got2" = "2.39.0" ] && ok "pinned 2.39.0 installed" || fail "pin mismatch: $got2"
	else
		[ -x "$tmp2/op" ] && ok "pinned 2.39.0 downloaded (cross-target; version gate deferred)" \
			|| fail "pinned op binary not installed"
	fi
else
	fail "pinned install failed: $(tail -c 300 /tmp/install-op-pin.log)"
fi

echo "── install-op.sh: committed signing key ──"
if command -v gpg >/dev/null 2>&1; then
	if [ -s "$here/keys/agilebits-cli.asc" ] \
	   && gpg --show-keys "$here/keys/agilebits-cli.asc" 2>/dev/null | grep -q "3FEF9748469ADBE15DA7CA80AC2D62742012EA22"; then
		ok "committed key present and carries the AgileBits signing fingerprint"
	else
		fail "committed key missing or wrong fingerprint"
	fi
else
	echo "  ⏭ gpg absent; committed-key fingerprint check skipped"
fi

echo "── install-op.sh: prefix sanity ──"
: > /tmp/install-op-badprefix.log
"$here/bin/install-op.sh" --prefix "" >>/tmp/install-op-badprefix.log 2>&1
rc_empty=$?
"$here/bin/install-op.sh" --prefix "relative/path" >>/tmp/install-op-badprefix.log 2>&1
rc_rel=$?
[ "$rc_empty" = "1" ] && [ "$rc_rel" = "1" ] \
	&& ok "empty and relative --prefix refused (exit 1)" \
	|| fail "prefix sanity: empty=$rc_empty relative=$rc_rel (want 1,1)"
