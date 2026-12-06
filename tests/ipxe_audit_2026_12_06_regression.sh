#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_DIR=$(mktemp -d)
trap 'rm -rf -- "$TMP_DIR"' EXIT

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

assert_contains() {
    local file=$1 needle=$2
    grep -Fq -- "$needle" "$file" || fail "expected '$needle' in $file"
}

test_syntax_and_py_compile() {
    bash -n \
        "$ROOT_DIR/buildipxe.sh" \
        "$ROOT_DIR/secureboot/stage.sh" \
        "$ROOT_DIR/tools/check-linked-objects.sh" \
        "$ROOT_DIR/contrib/name-constraints/gen-nc-certs.sh" \
        "$ROOT_DIR/tests/ipxe_audit_2026_12_06_regression.sh"
    python3 -B -m py_compile "$ROOT_DIR/contrib/name-constraints/emit-nc-tests.py"
}

test_patches_and_c_constraints() {
    local p1="$ROOT_DIR/patches/0001-x509-enforce-name-constraints.patch"
    local p2="$ROOT_DIR/patches/0002-efi-settings-read-global-variables-directly.patch"
    [[ -r $p1 && -r $p2 ]] || fail 'missing expected iPXE patches'

    # 0001 structural checks: empty constraint / trailing bytes / NUL / CN excluded
    assert_contains "$p1" 'if ( subtrees->len == 0 )'
    assert_contains "$p1" 'if ( ( base.len != 8 ) && ( base.len != 32 ) )'
    assert_contains "$p1" 'if ( ( ! has_permitted && ! has_excluded ) || ( cursor.len != 0 ) )'
    assert_contains "$p1" 'commonName matches excluded'
    assert_contains "$p1" 'memchr ( cert->subject.common_name.data'

    # 0002 structural checks: direct global lookup + bounded store walk
    assert_contains "$p2" '#define EFIVARS_MAX 65536'
    assert_contains "$p2" 'efirc != EFI_BUFFER_TOO_SMALL'
    assert_contains "$p2" 'efirc != EFI_SUCCESS'

    # Extract x509_check_dnsname_constraint and x509_check_ipaddress_constraint
    # directly from 0001 and compile/execute adversarial C unit cases via gcc.
    local c_src="$TMP_DIR/x509_nc_harness.c"
    local c_bin="$TMP_DIR/x509_nc_harness"
    python3 -B - "$p1" "$c_src" <<'PYEOF'
import pathlib, re, sys

patch_text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
added_lines = [line[1:] for line in patch_text.splitlines() if line.startswith("+") and not line.startswith("+++")]
code = "\n".join(added_lines)

m_dns = re.search(r"static int x509_check_dnsname_constraint\s*\(.*?\n\}", code, re.S)
m_ip = re.search(r"static int x509_check_ipaddress_constraint\s*\(.*?\n\}", code, re.S)
assert m_dns and m_ip, "could not extract DNS/IP constraint functions from 0001 patch"

harness = f"""#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <strings.h>

struct asn1_cursor {{ const void *data; size_t len; }};
struct x509_certificate {{ int dummy; }};
static const char *x509_name ( struct x509_certificate *c ) {{ (void)c; return "test"; }}
#define DBGC2(c, ...) do {{ (void)(c); (void)x509_name(c); }} while (0)

{m_dns.group(0)}

{m_ip.group(0)}

static int check_dns(const void *name, size_t nlen, const void *base, size_t blen) {{
    struct x509_certificate cert = {{0}};
    struct asn1_cursor n = {{ name, nlen }}, b = {{ base, blen }};
    return x509_check_dnsname_constraint(&cert, &n, &b);
}}

static int check_ip(const void *addr, size_t alen, const void *base, size_t blen) {{
    struct x509_certificate cert = {{0}};
    struct asn1_cursor n = {{ addr, alen }}, b = {{ base, blen }};
    return x509_check_ipaddress_constraint(&cert, &n, &b);
}}

int main(void) {{
    if (check_dns("host.example.com", 16, "example.com", 11) != 0) return 1;
    if (check_dns("notexample.com", 14, "example.com", 11) != -ENOENT) return 2;
    if (check_dns("evil.com\\0.example.com", 20, "example.com", 11) >= 0) return 3;
    if (check_dns("host.example.com", 16, "ex\\0mple.com", 11) >= 0) return 4;
    if (check_dns("example.com", 11, ".example.com", 12) != -ENOENT) return 5;

    uint8_t ip4_ok[4] = {{10, 1, 2, 3}};
    uint8_t ip4_bad[4] = {{192, 168, 1, 1}};
    uint8_t ip4_c[8] = {{10, 0, 0, 0, 255, 0, 0, 0}};
    if (check_ip(ip4_ok, 4, ip4_c, 8) != 0) return 6;
    if (check_ip(ip4_bad, 4, ip4_c, 8) != -ENOENT) return 7;
    if (check_ip("", 0, "", 0) != -ENOENT) return 8;
    uint8_t bad_len[5] = {{10, 0, 0, 0, 1}}, bad_c[10] = {{10, 0, 0, 0, 1, 255, 0, 0, 0, 0}};
    if (check_ip(bad_len, 5, bad_c, 10) != -ENOENT) return 9;

    uint8_t ip6_ok[16] = {{0xfd, 0x00, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}};
    uint8_t ip6_c[32] = {{0xfd, 0x00, [16]=0xff, 0xff}};
    if (check_ip(ip6_ok, 16, ip6_c, 32) != 0) return 10;
    return 0;
}}
"""
pathlib.Path(sys.argv[2]).write_text(harness, encoding="utf-8")
PYEOF
    gcc -O2 -Wall -Wextra -Werror "$c_src" -o "$c_bin" || fail 'compiling extracted X.509 C test failed'
    "$c_bin" || fail 'extracted X.509 C constraint tests failed'
}

test_boot_scripts() {
    for script in \
        "$ROOT_DIR/autoexec.ipxe" \
        "$ROOT_DIR/src/ipxescript" \
        "$ROOT_DIR/src/ipxescript10sec"; do
        assert_contains "$script" 'clear rootpxe-linux-local'
        assert_contains "$script" 'isset ${rootpxe-linux-local} && goto linux_local || goto chainloadprompt'
    done
    assert_contains "$ROOT_DIR/src/ipxescript10sec" 'sleep 10'
}

test_check_linked_objects() {
    local sandbox="$TMP_DIR/linked-sandbox"
    mkdir -p "$sandbox/tools/linked-objects" \
        "$sandbox/build/ipxe/src/bin" \
        "$sandbox/build/ipxe-efi/src/bin-x86_64-efi" \
        "$sandbox/build/ipxe-efi/src/bin-arm64-efi"
    cp "$ROOT_DIR/tools/check-linked-objects.sh" "$sandbox/tools/check-linked-objects.sh"
    cp "$ROOT_DIR/tools/linked-objects/"*.txt "$sandbox/tools/linked-objects/"

    for pair in \
        "undionly.kkpxe.txt:$sandbox/build/ipxe/src/bin/undionly.kkpxe.tmp.map" \
        "x86_64-efi-snponly.efi.txt:$sandbox/build/ipxe-efi/src/bin-x86_64-efi/snponly.efi.tmp.map" \
        "arm64-efi-snponly.efi.txt:$sandbox/build/ipxe-efi/src/bin-arm64-efi/snponly.efi.tmp.map"; do
        local base="${pair%%:*}" map="${pair#*:}"
        awk '{printf "blib.a(%s)\n", $0}' "$sandbox/tools/linked-objects/$base" >"$map"
    done

    local tdir="$TMP_DIR/chk-tmp"
    mkdir -p "$tdir"

    # 1. Exact baseline match succeeds
    TMPDIR="$tdir" bash "$sandbox/tools/check-linked-objects.sh" >"$TMP_DIR/chk-ok.out" 2>&1 || fail 'check-linked-objects baseline pass failed'
    [[ -z $(ls -A "$tdir") ]] || fail 'check-linked-objects leaked temp files on pass'

    # 2. Drift in first target does not abort pipefail prematurely: prints diff, all targets, guidance, and cleans tmp
    printf 'blib.a(extra_drift.o)\n' >>"$sandbox/build/ipxe/src/bin/undionly.kkpxe.tmp.map"
    local rc=0
    TMPDIR="$tdir" bash "$sandbox/tools/check-linked-objects.sh" >"$TMP_DIR/chk-drift.out" 2>&1 || rc=$?
    [[ $rc -eq 1 ]] || fail "check-linked-objects drift expected exit 1, got $rc"
    assert_contains "$TMP_DIR/chk-drift.out" '  + added:    extra_drift.o'
    assert_contains "$TMP_DIR/chk-drift.out" 'OK       arm64-efi-snponly.efi'
    assert_contains "$TMP_DIR/chk-drift.out" 'The feature set of at least one shipped binary changed.'
    [[ -z $(ls -A "$tdir") ]] || fail 'check-linked-objects leaked temp files on drift'

    # 3. Missing httpblock.o must be rejected even with --update
    grep -v 'httpblock\.o' "$sandbox/build/ipxe/src/bin/undionly.kkpxe.tmp.map" >"$sandbox/build/ipxe/src/bin/undionly.kkpxe.tmp.map.new"
    mv "$sandbox/build/ipxe/src/bin/undionly.kkpxe.tmp.map.new" "$sandbox/build/ipxe/src/bin/undionly.kkpxe.tmp.map"
    rc=0
    TMPDIR="$tdir" bash "$sandbox/tools/check-linked-objects.sh" --update >"$TMP_DIR/chk-nohttp.out" 2>&1 || rc=$?
    [[ $rc -eq 1 ]] || fail "missing httpblock.o in --update expected exit 1, got $rc"
    assert_contains "$sandbox/tools/linked-objects/undionly.kkpxe.txt" 'httpblock.o'

    # 4. Unknown CLI flag fails with exit 2
    rc=0
    bash "$sandbox/tools/check-linked-objects.sh" --bogus >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || fail "unknown arg expected exit 2, got $rc"
}

test_build_and_stage_and_ci() {
    local build="$ROOT_DIR/buildipxe.sh"
    local stage="$ROOT_DIR/secureboot/stage.sh"
    local lock="$ROOT_DIR/secureboot/upstream.lock"
    local wf="$ROOT_DIR/.github/workflows/build.yml"

    local rc=0
    bash "$build" "$TMP_DIR/nonexistent-ca.pem" >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || fail "buildipxe.sh with unreadable cert expected exit 2, got $rc"

    assert_contains "$build" 'set -euo pipefail'
    assert_contains "$build" 'IPXE_FORCE_FETCH'
    assert_contains "$build" 'BUILDOPTS=("CERT=${cert}" "TRUST=${cert}" "NO_WERROR=1")'
    assert_contains "$build" 'IPXEVER="${IPXEVER:-v2.0.0}"'

    assert_contains "$lock" 'MM_SIGNER_SUBJECT='
    assert_contains "$stage" '--proto =https --tlsv1.2'
    assert_contains "$stage" 'assert_signer "$work/mmx64.efi"'
    assert_contains "$stage" 'extracted member is missing or not a regular file'

    assert_contains "$wf" 'branches: [main, master]'
    assert_contains "$wf" 'contents: read'
    assert_contains "$wf" 'RELEASE_TAG: ${{ github.ref_name }}'
}

test_name_constraint_generators() {
    local gen="$ROOT_DIR/contrib/name-constraints/gen-nc-certs.sh"
    local emit="$ROOT_DIR/contrib/name-constraints/emit-nc-tests.py"
    local rc=0
    bash "$gen" / >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || fail "gen-nc-certs.sh refused '/' expected exit 2, got $rc"

    rc=0
    HOME="$TMP_DIR" bash "$gen" "$TMP_DIR" >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || fail "gen-nc-certs.sh refused HOME expected exit 2, got $rc"

    local cert_out="$TMP_DIR/nc-out" cwd_dir="$TMP_DIR/nc-cwd"
    mkdir -p "$cwd_dir"
    bash "$gen" "$cert_out" >/dev/null
    (
        cd "$cwd_dir"
        python3 -B "$emit" "$cert_out" >/dev/null
    )
    [[ -s "$cert_out/nc_defs.c.inc" && -s "$cert_out/nc_exec.c.inc" && -s "$cert_out/nc_puts.c.inc" ]] || fail 'emit-nc-tests.py did not write into OUT'
    [[ ! -e "$cwd_dir/nc_defs.c.inc" ]] || fail 'emit-nc-tests.py polluted CWD instead of OUT'
}

test_syntax_and_py_compile
test_patches_and_c_constraints
test_boot_scripts
test_check_linked_objects
test_build_and_stage_and_ci
test_name_constraint_generators

echo "PASS: ipxe_audit_2026_12_06_regression"
