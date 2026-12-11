#!/usr/bin/env bash
# install-op.sh — install the 1Password CLI (op) into a cloud image / container.
#
# NOTE: this script requires bash (it uses `set -o pipefail`). Pipe it to bash,
# not sh — on Debian/Ubuntu /bin/sh is dash and rejects -o pipefail:
#   curl -fsSL <url> | bash -s -- [--prefix DIR] [--version vX.Y.Z]

#
# Proven recipe (exercised in a production cloud image, 2026):
#   - resolves the latest op 2.x version from Agilebits' update-check API
#   - downloads the platform zip from cache.agilebits.com
#   - installs to /usr/local/bin (or $prefix)
#   - verifies with `op --version` — install fails loudly if the binary is broken
#
# Usage:
#   install-op.sh [--prefix DIR] [--version vX.Y.Z] [--arch amd64|arm64|universal] [--sha256 <digest>]
#
# Examples:
#   curl -fsSL https://raw.githubusercontent.com/kylebrodeur/op-agent-access/main/bin/install-op.sh | bash -s --
#   ./install-op.sh                          # latest 2.x, native arch, /usr/local/bin
#   ./install-op.sh --prefix /opt/op --version v2.39.0 --sha256 86d9147108e615df1899c028cab683ae4eac421b797a9cff05299aea85ab06e9
#
# Requires bash (dash/POSIX sh rejects -o pipefail). When gpg is available the
# downloaded binary's op.sig is verified against AgileBits' committed PGP key;
# otherwise pass --sha256 to pin the exact digest. Unverified installs refuse.
# Note: --sha256 pins the sha256 of the EXTRACTED op binary, not the zip.
#
# Exit codes: 0 ok · 1 usage · 2 network · 3 verify · 4 unsupported platform
set -euo pipefail

prefix="/usr/local/bin"
want_version=""
want_arch="$(uname -m 2>/dev/null || echo x86_64)"

# ── args ─────────────────────────────────────────────────────────────────────
want_sha256=""
local_mode=0
while [ $# -gt 0 ]; do
	case "$1" in
	--prefix) prefix="$2"; shift 2 ;;
	--version) want_version="$2"; shift 2 ;;
	--arch) want_arch="$2"; shift 2 ;;
	--sha256) want_sha256="$2"; shift 2 ;;
	--local) local_mode=1; shift ;;
	*) echo "install-op.sh: unknown option: $1" >&2; exit 1 ;;
	esac
done

# ── prefix sanity (refuse empty or relative; mkdir before install) ──────────
case "$prefix" in
	"") echo "install-op.sh: --prefix must not be empty" >&2; exit 1 ;;
	/*) ;;  # absolute — fine
	*) echo "install-op.sh: --prefix must be an absolute path (got: $prefix)" >&2; exit 1 ;;
esac
mkdir -p "$prefix" || { echo "install-op.sh: cannot create prefix directory: $prefix" >&2; exit 1; }

# ── platform mapping ─────────────────────────────────────────────────────────
# "universal" downloads BOTH binaries and installs the one matching the Linux
# runtime's uname -m — useful for multi-arch images built on one host. The
# decision happens at install time, not build time.
arch=""          # set below; empty = universal
case "$want_arch" in
	x86_64|amd64|*x86_64) arch="amd64" ;;
	aarch64|arm64|*aarch64) arch="arm64" ;;
	universal) arch="" ;;
	*) echo "install-op.sh: unsupported arch: $want_arch (want amd64|arm64|universal)" >&2; exit 4 ;;
esac

os_target="linux"
host_is_linux=true
if [ "$(uname -s 2>/dev/null || echo Linux)" != "Linux" ]; then
	host_is_linux=false
	if [ "$local_mode" != "1" ]; then
		# Image targets are Linux; allow forced Linux install from macOS for cross-builds
		echo "install-op.sh: note: host is not Linux; installing Linux binary (image target)" >&2
	fi
fi

if [ "$local_mode" = "1" ]; then
	host_os="$(uname -s | tr '[:upper:]' '[:lower:]')"
	case "$host_os" in
		darwin) os_target="darwin" ;;
		linux) os_target="linux" ;;
		*) echo "install-op.sh: --local unsupported on host OS: $host_os" >&2; exit 4 ;;
	esac
	# Local install default: ~/.local/bin (user-writable, commonly on PATH) —
	# /usr/local/bin needs sudo on modern macOS.
	if [ "$prefix" = "/usr/local/bin" ]; then
		prefix="${HOME:-$PWD}/.local/bin"
	fi
fi

# ── resolve version ──────────────────────────────────────────────────────────
# Agilebits update-check: returns the latest 2.x version string, e.g. "2.42.1"
if [ -z "$want_version" ]; then
	want_version="$(curl -fsSL --max-time 30 \
		"https://app-updates.agilebits.com/check/1/0/CLI2/en/2.0.0/N" -o - 2>/dev/null | \
		grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -1)" || true
	if [ -z "$want_version" ]; then
		echo "install-op.sh: could not resolve latest op version (network?)" >&2
		exit 2
	fi
fi
# normalize: accept "2.39.0" or "v2.39.0"
want_version="${want_version#v}"

if [ -n "$arch" ]; then
	if [ "$os_target" = "darwin" ]; then
		# macOS zips: op_darwin_{arm64,amd64}; the default --arch matches the
		# host (arm64 on Apple silicon), each zip runs on its arch only.
		url="https://cache.agilebits.com/dist/1P/op2/pkg/v${want_version}/op_darwin_${arch}_v${want_version}.zip"
	else
		url="https://cache.agilebits.com/dist/1P/op2/pkg/v${want_version}/op_linux_${arch}_v${want_version}.zip"
	fi
	echo "install-op.sh: installing op ${want_version} (${os_target}/${arch}) → ${prefix}"
else
	# universal: fetch both; the install step picks the binary matching the
	# runtime's uname -m (or arm64 fallback if uname is unavailable).
	echo "install-op.sh: universal install of op ${want_version} → ${prefix}"
fi

# ── download + unzip ─────────────────────────────────────────────────────────
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

download_unzip() { # download_unzip <arch> → unzip op into $tmp/bin-<arch>
	local a="$1" u
	if [ "$os_target" = "darwin" ]; then
		u="https://cache.agilebits.com/dist/1P/op2/pkg/v${want_version}/op_darwin_${a}_v${want_version}.zip"
	else
		u="https://cache.agilebits.com/dist/1P/op2/pkg/v${want_version}/op_linux_${a}_v${want_version}.zip"
	fi
	curl -fsSL --max-time 120 -o "$tmp/op-${a}.zip" "$u" || {
		echo "install-op.sh: download failed: $u" >&2
		exit 2
	}
	mkdir -p "$tmp/bin-$a"
	unzip -od "$tmp/bin-$a" "$tmp/op-${a}.zip" >/dev/null || {
		echo "install-op.sh: unzip failed (corrupt download?)" >&2
		exit 3
	}
	[ -x "$tmp/bin-$a/op" ] || { echo "install-op.sh: op binary missing from $a zip" >&2; exit 3; }
}

if [ -n "$arch" ]; then
	download_unzip "$arch"
	bin_dir="$tmp/bin-$arch"
else
	download_unzip arm64
	download_unzip amd64
	# Pick the binary for the Linux runtime this script is running inside.
	case "$(uname -m 2>/dev/null || echo x86_64)" in
		aarch64|arm64|*aarch64) install_arch="arm64" ;;
		*) install_arch="amd64" ;;
	esac
	bin_dir="$tmp/bin-$install_arch"
	arch="$install_arch"
	echo "install-op.sh: universal — runtime uname -m selected ${install_arch}"
fi

# ── verify authenticity (signature) BEFORE install ───────────────────────────
# Official docs (developer.1password.com/docs/cli/verify): the zip ships
# `op.sig`; verify against AgileBits' PGP key. The armored key is COMMITTED to
# this repo (keys/agilebits-cli.asc) so no keyserver network lookup is needed
# — important behind HTTPS-only proxies where HKP (port 11371) is blocked.
# The import verifies the key's fingerprint matches the published one before
# any trust is placed in it.
OP_SIGNING_KEY_FPR="3FEF9748469ADBE15DA7CA80AC2D62742012EA22"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KEY_FILE="${OP_SIGNING_KEY_FILE:-$SCRIPT_DIR/../keys/agilebits-cli.asc}"
op_bin="$bin_dir/op"
op_sig="$bin_dir/op.sig"
verified=0
if command -v gpg >/dev/null 2>&1; then
	# Import from the committed key file, then verify the fingerprint of what
	# we actually imported (defense against a tampered repo copy).
	if gpg --batch --import "$KEY_FILE" >/dev/null 2>&1 \
	   && gpg --list-keys --with-colons "$OP_SIGNING_KEY_FPR" >/dev/null 2>&1; then
		if gpg --verify "$op_sig" "$op_bin" >/dev/null 2>&1; then
			echo "install-op.sh: ✅ signature verified (AgileBits key ${OP_SIGNING_KEY_FPR})"
			# Print the binary's digest so operators can copy it as their
			# --sha256 pin for gpg-less environments.
			bin_digest="$(sha256sum "$op_bin" 2>/dev/null | awk '{print $1}' \
				|| shasum -a 256 "$op_bin" 2>/dev/null | awk '{print $1}')"
			echo "install-op.sh:    binary sha256 (--sha256 pin): $bin_digest"
			verified=1
		else
			echo "install-op.sh: signature verification FAILED (bad signature)" >&2
			echo "  pass --sha256 <digest> to pin explicitly if this is intentional" >&2
			[ -n "$want_sha256" ] || exit 3
		fi
	else
		# Committed key unusable — last resort: HTTPS keyserver lookup (HKP is
		# often blocked by outbound proxies; this HTTPS endpoint usually works).
		echo "install-op.sh: note: local key unavailable; fetching over HTTPS" >&2
		if gpg --list-keys --with-colons "$OP_SIGNING_KEY_FPR" >/dev/null 2>&1 \
		   || { curl -fsSL --max-time 30 \
				"https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x${OP_SIGNING_KEY_FPR}" \
				| gpg --batch --import >/dev/null 2>&1 \
				&& gpg --list-keys --with-colons "$OP_SIGNING_KEY_FPR" >/dev/null 2>&1; }; then
			if gpg --verify "$op_sig" "$op_bin" >/dev/null 2>&1; then
				echo "install-op.sh: ✅ signature verified (AgileBits key fetched over HTTPS)"
				verified=1
			else
				echo "install-op.sh: signature verification FAILED (bad signature)" >&2
				[ -n "$want_sha256" ] || exit 3
			fi
		else
			echo "install-op.sh: could not fetch key (neither committed copy nor HTTPS keyserver)" >&2
			[ -n "$want_sha256" ] || exit 3
		fi
	fi
fi

if [ "$verified" != "1" ]; then
	if [ -z "$want_sha256" ]; then
		echo "install-op.sh: cannot verify — gpg unavailable and no --sha256 pin given" >&2
		echo "  install gpg, or pass --sha256 <digest> for the pinned version" >&2
		exit 3
	fi
	actual="$(sha256sum "$op_bin" 2>/dev/null | awk '{print $1}' \
		|| shasum -a 256 "$op_bin" 2>/dev/null | awk '{print $1}')"
	if [ "$actual" != "$want_sha256" ]; then
		echo "install-op.sh: sha256 mismatch: got=$actual want=$want_sha256" >&2
		exit 3
	fi
	echo "install-op.sh: ✅ sha256 pin matched"
	verified=1
fi

# ── verify + install ─────────────────────────────────────────────────────────
if [ ! -x "$op_bin" ]; then
	echo "install-op.sh: op binary missing from zip" >&2
	exit 3
fi

install -m 0755 "$op_bin" "$prefix/op"

if [ "$host_is_linux" = true ] || [ "$local_mode" = "1" ]; then
	# Build gate: the image (or local install) must fail if the binary is
	# broken — verified at install time via `op --version`.
	installed_version="$("$prefix/op" --version 2>/dev/null)" || {
		echo "install-op.sh: op --version failed after install" >&2
		exit 3
	}
	if [ "$installed_version" != "$want_version" ]; then
		echo "install-op.sh: version mismatch: installed=$installed_version want=$want_version" >&2
		exit 3
	fi
	echo "install-op.sh: ✅ op ${installed_version} installed at ${prefix}/op"
else
	# Cross-targeting (e.g. Linux binary from a Mac): the binary can't execute
	# here, so verify the zip contents landed instead of running it.
	[ -x "$prefix/op" ] || { echo "install-op.sh: installed binary not executable" >&2; exit 3; }
	echo "install-op.sh: ✅ op ${want_version} (linux/${arch}) installed at ${prefix}/op — version gate deferred to the Linux runtime"
fi
echo "install-op.sh: next: export OP_SERVICE_ACCOUNT_TOKEN=ops_... (raw token — no 'OP_SERVICE_ACCOUNT_TOKEN=' prefix, no whitespace)"
