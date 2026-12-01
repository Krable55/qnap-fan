#!/usr/bin/env bash
# Regression check: installing the plugin must not replace Unraid's
# /etc/rc.d -> /usr/local/etc/rc.d symlink with a real directory.
#
# Builds the package with the script from release.yml (stub binary), then runs
# the tar command from qnap-fan.plg against a throwaway root.
#
# Needs GNU tar (what Unraid and the release runner use), xz and xmllint.
# On macOS: nix shell nixpkgs#gnutar nixpkgs#xz -c bash tests/install_symlink.sh
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
tar --version | grep -q 'GNU tar' || { echo "ERROR: GNU tar required" >&2; exit 2; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

failures=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; failures=$((failures + 1)); }

# --- Build the package exactly as the release workflow does ------------------
mkdir -p "$WORK/build/target/x86_64-unknown-linux-musl/release"
echo stub > "$WORK/build/target/x86_64-unknown-linux-musl/release/qfand"
cp -R "$REPO/plugin" "$WORK/build/plugin"
awk '
    /- name: Package \.txz/                  { step = 1; next }
    step && /^      - name:/                 { exit }
    step && /^        run: \|/               { body = 1; next }
    body                                     { sub(/^          /, ""); print }
' "$REPO/.github/workflows/release.yml" \
    | sed 's/\${{ steps\.version\.outputs\.version }}/0.0.0-test/g' > "$WORK/package.sh"
(cd "$WORK/build" && GITHUB_OUTPUT=/dev/null bash -e "$WORK/package.sh")
PKG="$WORK/build/qnap-fan-0.0.0-test.txz"

# --- Take the extraction command from the installer --------------------------
TAR_CMD=$(xmllint --noent --xpath \
    'string(/PLUGIN/FILE[@Run="/bin/bash" and not(@Method)]/INLINE)' \
    "$REPO/plugin/qnap-fan.plg" | grep -E '^[[:space:]]*tar ')
[ "$(echo "$TAR_CMD" | wc -l)" -eq 1 ] && [[ $TAR_CMD == *'-C /' ]] \
    || { echo "ERROR: expected one 'tar ... -C /' line, got: $TAR_CMD" >&2; exit 2; }

# install_into <archive> <root>: fake Unraid root, then the installer's tar.
# The link is relative so that it cannot resolve outside the throwaway root.
install_into() {
    mkdir -p "$2/etc" "$2/usr/local/etc/rc.d"
    ln -s ../usr/local/etc/rc.d "$2/etc/rc.d"
    PKG="$1" ROOT="$2" bash -ec "${TAR_CMD%-C /}"'-C "$ROOT"'
}

check_install() { # <label> <root>
    if [ -L "$2/etc/rc.d" ]; then pass "$1: /etc/rc.d is still a symlink"
    else fail "$1: /etc/rc.d symlink was replaced by a real directory"; fi
    if [ -x "$2/usr/local/etc/rc.d/rc.qfand" ]; then pass "$1: rc.qfand is in /usr/local/etc/rc.d"
    else fail "$1: rc.qfand missing from /usr/local/etc/rc.d"; fi
}

# 1. The package this repo builds, installed by this repo's installer.
install_into "$PKG" "$WORK/root-new"
check_install "current package" "$WORK/root-new"

# 2. The package itself must not carry etc/rc.d (safe even with a plain tar).
if tar -tJf "$PKG" | grep -qE '^(\./)?etc/rc\.d(/|$)'; then
    fail "package contains etc/rc.d entries"
else
    pass "package has no etc/rc.d entries"
fi

# 3. Keep the defensive flag for cached or manually supplied legacy packages.
# Some hardened GNU tar builds refuse to traverse any directory symlink during
# extraction, so this is checked structurally instead of relying on that
# platform-specific behavior in CI.
if [[ $TAR_CMD == *'--keep-directory-symlink'* ]]; then
    pass "installer preserves directory symlinks defensively"
else
    fail "installer is missing --keep-directory-symlink"
fi

[ "$failures" -eq 0 ] || { echo "$failures check(s) failed"; exit 1; }
echo "all checks passed"
