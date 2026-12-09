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

    # 0001 structural checks: empty constraint / trailing bytes / NUL / CN excluded / validated_issuer / wildcard excluded
    assert_contains "$p1" 'if ( subtrees->len == 0 )'
    assert_contains "$p1" 'if ( ( base.len != 8 ) && ( base.len != 32 ) )'
    assert_contains "$p1" 'if ( ( ! has_permitted && ! has_excluded ) || ( cursor.len != 0 ) )'
    assert_contains "$p1" 'commonName matches excluded'
    assert_contains "$p1" 'memchr ( cert->subject.common_name.data'
    assert_contains "$p1" 'struct x509_certificate *validated_issuer;'
    assert_contains "$p1" 'for ( struct x509_certificate *ancestor = issuer ; ancestor != NULL ;'

    # 0002 structural checks: direct global lookup + bounded store walk + empty-variable guard
    assert_contains "$p2" '#define EFIVARS_MAX 65536'
    assert_contains "$p2" 'efirc != EFI_BUFFER_TOO_SMALL'
    assert_contains "$p2" 'efirc != EFI_SUCCESS'
    assert_contains "$p2" 'if ( size ) {'
    assert_contains "$p2" 'if ( len )'
    ! grep -Eq '^\+.*NULL \) != EFI_BUFFER_TOO_SMALL' "$p2" || fail '0002 retained buggy unparenthesized GetVariable assignment comparison'

    # Extract x509_check_dnsname_constraint, x509_check_ipaddress_constraint, and
    # validation-cache ancestor-walk logic from 0001 and run adversarial C tests.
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
struct x509_root {{ int id; }};
struct x509_certificate {{
    struct x509_root *root;
    struct x509_certificate *validated_issuer;
    int refcnt;
    int nc_violation;
}};
static struct x509_root default_root = {{ 1 }};
static struct x509_root alt_root = {{ 2 }};
static const char *x509_name ( struct x509_certificate *c ) {{ (void)c; return "test"; }}
#define DBGC2(c, ...) do {{ (void)(c); (void)x509_name(c); }} while (0)
static struct x509_certificate *x509_get(struct x509_certificate *c) {{ if (c) c->refcnt++; return c; }}
static void x509_put(struct x509_certificate *c) {{ if (c) c->refcnt--; }}

{m_dns.group(0)}

{m_ip.group(0)}

static int check_dns(const void *name, size_t nlen, const void *base, size_t blen, int is_excluded) {{
    struct x509_certificate cert = {{0}};
    struct asn1_cursor n = {{ name, nlen }}, b = {{ base, blen }};
    return x509_check_dnsname_constraint(&cert, &n, &b, is_excluded);
}}

static int check_ip(const void *addr, size_t alen, const void *base, size_t blen) {{
    struct x509_certificate cert = {{0}};
    struct asn1_cursor n = {{ addr, alen }}, b = {{ base, blen }};
    return x509_check_ipaddress_constraint(&cert, &n, &b);
}}

/* Mirror of patched x509_is_valid / x509_set_valid / ancestor-walk validation */
static int sim_is_valid(struct x509_certificate *cert, struct x509_root *root) {{
    unsigned int depth = 0;
    if (!root) root = &default_root;
    if (!cert) return 0;
    for (; cert != NULL; cert = cert->validated_issuer) {{
        if (cert->root != root) return 0;
        if (++depth > 64) return 0;
    }}
    return 1;
}}

static void sim_set_valid(struct x509_certificate *cert, struct x509_certificate *issuer, struct x509_root *root) {{
    struct x509_certificate *old_issuer = cert->validated_issuer;
    cert->root = root;
    cert->validated_issuer = issuer ? x509_get(issuer) : NULL;
    if (old_issuer) x509_put(old_issuer);
}}

static int sim_validate(struct x509_certificate *cert, struct x509_certificate *issuer, struct x509_root *root) {{
    if (sim_is_valid(cert, root)) return 0;
    if (!issuer) {{
        sim_set_valid(cert, NULL, root);
        return 0;
    }}
    if (!sim_is_valid(issuer, root)) return -EACCES;
    for (struct x509_certificate *ancestor = issuer; ancestor != NULL; ancestor = ancestor->validated_issuer) {{
        if (ancestor == cert) return -EINVAL;
        if (cert->nc_violation && ancestor->nc_violation) return -EACCES;
    }}
    sim_set_valid(cert, issuer, root);
    return 0;
}}

int main(void) {{
    if (check_dns("host.example.com", 16, "example.com", 11, 0) != 0) return 1;
    if (check_dns("notexample.com", 14, "example.com", 11, 0) != -ENOENT) return 2;
    if (check_dns("evil.com\\0.example.com", 20, "example.com", 11, 0) >= 0) return 3;
    if (check_dns("host.example.com", 16, "ex\\0mple.com", 11, 0) >= 0) return 4;
    if (check_dns("example.com", 11, ".example.com", 12, 0) != -ENOENT) return 5;

    /* Wildcard permitted vs excluded checks */
    if (check_dns("*.example.com", 13, "example.com", 11, 0) != 0) return 11;
    if (check_dns("*.example.com", 13, "bad.example.com", 15, 1) != 0) return 12;
    if (check_dns("*.example.com", 13, ".bad.example.com", 16, 1) != 0) return 13;
    if (check_dns("*.example.com", 13, ".example.com", 12, 1) != 0) return 14;
    if (check_dns("*.example.com", 13, "notexample.com", 14, 1) != -ENOENT) return 15;
    if (check_dns("*.good.example.com", 18, "bad.example.com", 15, 1) != -ENOENT) return 16;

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

    /* Ancestor walk and validation cache safety */
    struct x509_certificate root_c = {{ .refcnt = 1 }};
    struct x509_certificate ca_c = {{ .refcnt = 1, .nc_violation = 1 }};
    struct x509_certificate subca_c = {{ .refcnt = 1 }};
    struct x509_certificate good_leaf = {{ .refcnt = 1 }};
    struct x509_certificate bad_leaf = {{ .refcnt = 1, .nc_violation = 1 }};

    if (sim_validate(&root_c, NULL, &default_root) != 0) return 20;
    if (sim_validate(&ca_c, &root_c, &default_root) != 0) return 21;
    if (sim_validate(&subca_c, &ca_c, &default_root) != 0) return 22;
    if (sim_validate(&good_leaf, &subca_c, &default_root) != 0) return 23;
    if (!sim_is_valid(&subca_c, &default_root)) return 24;

    /* Second connection reuses cached subca_c: ancestor walk must still reject bad_leaf and not cache it */
    if (sim_validate(&bad_leaf, &subca_c, &default_root) == 0) return 25;
    if (sim_is_valid(&bad_leaf, &default_root)) return 26;

    /* Switching ca_c to alt_root must invalidate subca_c under default_root */
    if (sim_validate(&ca_c, NULL, &alt_root) != 0) return 27;
    if (sim_is_valid(&subca_c, &default_root)) return 28;

    /* Cycle detection */
    subca_c.validated_issuer = &bad_leaf;
    bad_leaf.validated_issuer = &subca_c;
    if (sim_is_valid(&bad_leaf, &default_root) != 0) return 29;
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

    mkdir -p "$TMP_DIR/cert-dir"
    rc=0
    bash "$build" "$TMP_DIR/cert-dir" >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || fail "buildipxe.sh with directory cert expected exit 2, got $rc"

    ! grep -Fq '. /etc/fog/fog.conf' "$build" || fail 'buildipxe.sh must not implicitly source /etc/fog/fog.conf'
    assert_contains "$build" 'IPXE_AUTO_FOG_CA'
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
