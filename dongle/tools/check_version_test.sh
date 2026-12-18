#!/usr/bin/env bash
# Tests check_version.sh in a throwaway repository.
set -euo pipefail
CHECK="$(cd "$(dirname "$0")" && pwd)/check_version.sh"
DIR="$(mktemp -d)"
trap 'rm -rf "$DIR"' EXIT
cd "$DIR"
git init -q
git config user.name test
git config user.email test@example.com
V=dongle/lib/firmware_update/firmware_version.h
mkdir -p dongle/src dongle/lib/firmware_update dongle/test firmware/lib/send firmware/lib/panel_only
commit() { git add -A && git commit -qm "$1"; }
expect() {  # expect <ok|fail> <what>
    local got=ok
    "$CHECK" >/dev/null 2>&1 || got=fail
    [ "$got" = "$1" ] || { echo "FAILED: $2: expected $1, was $got"; exit 1; }
    echo "ok: $2"
}
echo a > dongle/src/main.cpp; echo a > firmware/lib/send/send.h; commit one
expect ok "no release yet"
git tag v0.9.0
echo '#define PHRASEDECK_DONGLE_FIRMWARE 1' > $V; commit two
expect ok "the last release had no version"
git tag v0.10.0   # newer than v0.9.0, though not by the alphabet
expect ok "nothing changed"
echo b > dongle/README.md; echo b > dongle/test/t.cpp; echo b > firmware/lib/panel_only/x.h; commit docs
expect ok "only docs, tests and the panel's libraries changed"
echo b > dongle/src/main.cpp; commit three
expect fail "the source changed and the version didn't"
echo '#define PHRASEDECK_DONGLE_FIRMWARE 2' > $V; commit four
expect ok "the version was raised"
git tag v0.10.1
echo b > firmware/lib/send/send.h; commit five
expect fail "a shared library changed and the version didn't"
echo '#define PHRASEDECK_DONGLE_FIRMWARE 1' > $V; commit six
expect fail "the version went down"
