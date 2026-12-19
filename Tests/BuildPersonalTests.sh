#!/bin/bash
# Exercise the personal build script without accessing Keychain or running Xcode.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
fixture="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/InputFlow-build-test.XXXXXXXX")"
trap '/bin/rm -rf -- "$fixture"' EXIT
export TMPDIR="$fixture/temp" PATH="$fixture/bin:/usr/bin:/bin"
export certificates="$fixture/not-ours" directory="$fixture/not-ours"
export TEST_HASH=ABCDEF0123456789ABCDEF0123456789ABCDEF01
mkdir -p "$TMPDIR" "$fixture/bin" "$fixture/not-ours" "$fixture/scripts"
touch "$certificates/keep" "$certificates/cert0"
# Redirect only fixed system locations in the disposable copy.
sed -e "s|/Applications/InputFlow.app|$fixture/InputFlow.app|g" \
    -e 's|/usr/bin/codesign|codesign|g;s|/usr/bin/openssl|openssl|g' \
    "$root/scripts/build-personal.sh" > "$fixture/scripts/build-personal.sh"
cat > "$fixture/bin/security" <<'SH'
#!/bin/bash
echo "  1) $TEST_HASH \"Apple Development: Test\""
SH
cat > "$fixture/bin/codesign" <<'SH'
#!/bin/bash
set -eu
touch "${2#*=}0"
exit "${FAIL_EXTRACTION:-0}"
SH
cat > "$fixture/bin/openssl" <<'SH'
#!/bin/bash
echo "SHA1 Fingerprint=$TEST_HASH"
SH
cat > "$fixture/bin/xcodebuild" <<'SH'
#!/bin/bash
set -eu
[[ " $* " = *" CODE_SIGN_IDENTITY=$TEST_HASH "* ]]
[[ " $* " = *" -skipPackageUpdates "* ]]
echo "build invoked"
SH
chmod +x "$fixture/bin/"*
run_build() { /bin/bash "$fixture/scripts/build-personal.sh" "$@"; }
assert_clean() {
    [[ -f "$certificates/keep" && -f "$certificates/cert0" ]]
    [[ -z "$(find "$TMPDIR" -mindepth 1 -maxdepth 1 -print -quit)" ]]
}
unset INPUTFLOW_SIGNING_IDENTITY
run_build Debug test | grep -q 'build invoked'
assert_clean
mkdir "$fixture/InputFlow.app"
run_build Release | grep -q 'build invoked'
assert_clean
INPUTFLOW_SIGNING_IDENTITY="$TEST_HASH" FAIL_EXTRACTION=1 run_build Release | grep -q 'build invoked'
assert_clean
if FAIL_EXTRACTION=1 run_build Release; then exit 1; fi
assert_clean
if INPUTFLOW_SIGNING_IDENTITY=- run_build Release 2>/dev/null; then exit 1; fi
assert_clean
if run_build Release test 2>/dev/null; then exit 1; fi
echo "PASS build configuration, installed identity, override, failed extraction, invalid identity and cleanup"
