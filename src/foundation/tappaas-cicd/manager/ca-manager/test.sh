#!/usr/bin/env bash
# test.sh — ca-manager offline test suite (ADR-043).
#
# Compiles the sources and unit tests, runs the unit suite (ADR-043's rules), then
# drives the compiled CLI with real openssl against a temp config dir and key
# dir: it makes the internal CA and two domain CAs, signs certificates, and asks
# openssl itself whether each verifies — never the live config or keys.
set -uo pipefail
# A run leaves nothing in /tmp: the suite runs once more inside a TMPDIR of
# its own, which this outer run removes when it ends (whatever traps the
# inner run sets, and however it ends). The temp files its tests make go there.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/ca-manager-test.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi
export TAPPAAS_CMDB=off
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pass=0; fail=0
ok()   { echo "  ok: $1"; pass=$((pass + 1)); }
bad()  { echo "  FAIL: $1" >&2; fail=$((fail + 1)); }

mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }   # GNU first: BSD's -f is a filesystem query there
for f in "${HERE}"/*.sh; do bash -n "$f" && ok "$(basename "$f") parses" || bad "$(basename "$f") syntax"; done

run_ts() {
    if command -v tsc >/dev/null 2>&1 && command -v node >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1; then bash -c "$1"
    elif command -v nix-shell >/dev/null 2>&1; then nix-shell -p typescript nodejs_22 openssl --run "$1"
    else return 127; fi
}
DIST="${HERE}/dist-test"
rm -rf -- "${DIST}"
run_ts "tsc --noEmit -p '${HERE}/tsconfig.json'" >/dev/null 2>&1 && ok "tsc --noEmit clean (src)" || bad "tsc --noEmit reported type errors (src)"
if run_ts "tsc -p '${HERE}/test/unit/tsconfig.json'" >/dev/null 2>&1; then ok "sources + unit tests compile"
else bad "unit tests do not compile"; echo "ca-manager test: ${pass} passed, ${fail} failed"; exit 1; fi
for unit in $(cd "${HERE}/test/unit" && ls *.test.ts | sed 's/\.test\.ts$//'); do
    run_ts "node '${DIST}/manager/ca-manager/test/unit/${unit}.test.js'" >/dev/null 2>&1 \
        && ok "unit: ${unit}" || bad "unit: ${unit} (rerun: node ${DIST}/manager/ca-manager/test/unit/${unit}.test.js)"
done

# ── the CLI with real openssl ────────────────────────────────────────
FIX="$(mktemp -d "${TMPDIR:-/tmp}/ca-fix.XXXXXX")"
trap 'rm -rf "${FIX}" "${DIST}"' EXIT
mkdir -p "${FIX}/cfg"
echo '{"name":"lab9"}' > "${FIX}/cfg/site.json"
K="${FIX}/keys"
mkdir -p "${FIX}/bin"; printf '#!/bin/sh\necho "$*" >> "%s/rebuilds"\n' "${FIX}" > "${FIX}/bin/rebuild"; chmod +x "${FIX}/bin/rebuild"
CA() { TAPPAAS_CONFIG="${FIX}/cfg" CONFIG_DIR="${FIX}/cfg" TAPPAAS_CA_DIR="${K}" CA_MANAGER_REBUILD="${FIX}/bin/rebuild" run_ts "node '${DIST}/manager/ca-manager/src/main.js' $*"; }
rebuilds() { grep -c . "${FIX}/rebuilds" 2>/dev/null || echo 0; }
vfy() { run_ts "openssl verify -CAfile '$1' -verify_hostname '$3' '$2'" >/dev/null 2>&1; }

# A bundle with a CA put there by hand is not taken from the guests.
mkdir -p "${FIX}/hand"; run_ts "openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout '${FIX}/hand/k' -out '${FIX}/cfg/site-ca.pem' -days 5 -subj '/CN=hand CA'" >/dev/null 2>&1
CA init >/dev/null 2>&1 && bad "init: a hand-made CA in the bundle refused" || ok "init: a hand-made CA in the bundle refused"
[[ ! -e "${K}" && "$(grep -c BEGIN "${FIX}/cfg/site-ca.pem")" == "1" ]] && ok "…before anything is made" || bad "…something was made"
CA init --replace-bundle >/dev/null 2>&1 && ! grep -q 'hand CA' <(run_ts "openssl crl2pkcs7 -nocrl -certfile '${FIX}/cfg/site-ca.pem' | openssl pkcs7 -print_certs -noout") \
    && [[ "$(grep -c BEGIN "${FIX}/cfg/site-ca.pem")" == "1" ]] && ok "init --replace-bundle takes it over" || bad "init --replace-bundle"
rm -rf "${K}" "${FIX}/cfg/certificates.json" "${FIX}/cfg/site-ca.pem" "${FIX}/rebuilds"

CA init --check >/dev/null 2>&1; [[ ! -e "${K}" && ! -e "${FIX}/cfg/certificates.json" ]] && ok "init --check makes nothing" || bad "init --check made something"
CA init >/dev/null 2>&1 && ok "init: the internal CA" || bad "init"
[[ "$(rebuilds)" == "1" ]] && grep -q 'start --wait tappaas-rebuild@' "${FIX}/rebuilds" && ok "init: the mothership rebuilt to trust it" || bad "init: no rebuild"
[[ "$(mode "${K}")" == "700" ]] && ok "init: the key dir is 700" || bad "init: key dir mode"
[[ "$(mode "${K}/ca/internal.key")" == "600" ]] && ok "init: the CA key is 600" || bad "init: CA key mode"
run_ts "openssl x509 -in '${K}/ca/internal.pem' -noout -subject -ext nameConstraints" 2>/dev/null | grep -c 'DNS:internal' >/dev/null && ok "init: constrained to internal" || bad "init: constraint"
run_ts "openssl x509 -in '${K}/ca/internal.pem' -noout -subject" 2>/dev/null | grep -c 'TAPPaaS lab9 internal CA' >/dev/null && ok "init: named after the site" || bad "init: CA name"
fp="$(jq -r '.cas.internal.fingerprint' "${FIX}/cfg/certificates.json")"
CA init >/dev/null 2>&1; [[ "$(jq -r '.cas.internal.fingerprint' "${FIX}/cfg/certificates.json")" == "${fp}" ]] && ok "init again changes nothing" || bad "init again replaced the CA"
[[ "$(rebuilds)" == "1" ]] && ok "…and rebuilds nothing" || bad "…rebuilt for nothing"

CA domain add my-org.tld --no-rebuild >/dev/null 2>&1 && ok "domain add: the first domain" || bad "domain add"
[[ "$(rebuilds)" == "1" ]] && ok "…--no-rebuild leaves the mothership alone" || bad "…--no-rebuild rebuilt"
CA domain add test.my-org.tld 2>&1 | grep -c 'needs no CA of its own' >/dev/null && ok "domain add: a subdomain is covered" || bad "domain add: subdomain"
CA domain add other-org.tld >/dev/null 2>&1 && ok "domain add: an unrelated domain" || bad "domain add: unrelated"
[[ "$(jq -r '.cas | keys | join(",")' "${FIX}/cfg/certificates.json")" == "domain-my-org.tld,domain-other-org.tld,internal" ]] && ok "three CAs recorded" || bad "CAs recorded"
CA domain add x.internal >/dev/null 2>&1 && bad "domain add: under internal refused" || ok "domain add: under internal refused"
[[ "$(grep -c 'BEGIN CERTIFICATE' "${FIX}/cfg/site-ca.pem")" == "3" ]] && ok "the bundle holds all three CAs" || bad "bundle"

CA cert issue logging --dns logging.mgmt.internal >/dev/null 2>&1 && ok "cert issue: an internal name" || bad "cert issue: internal"
vfy "${K}/ca/internal.pem" "${K}/certs/logging.pem" logging.mgmt.internal && ok "…verifies against the internal CA" || bad "…verify internal"
vfy "${K}/ca/domain-my-org.tld.pem" "${K}/certs/logging.pem" logging.mgmt.internal && bad "…not against a domain CA" || ok "…not against a domain CA"
CA cert issue wild --dns '*.my-org.tld,*.test.my-org.tld' >/dev/null 2>&1 && ok "cert issue: wildcards of one tree" || bad "cert issue: wildcards"
vfy "${FIX}/cfg/site-ca.pem" "${K}/certs/wild.pem" a.test.my-org.tld && ok "…a subdomain environment verifies against the bundle" || bad "…subdomain verify"
CA cert issue bad --dns x.hrossen.dk >/dev/null 2>&1 && bad "cert issue: an uncovered name refused" || ok "cert issue: an uncovered name refused"
CA cert issue mix --dns a.mgmt.internal,a.my-org.tld >/dev/null 2>&1 && bad "cert issue: a mix refused" || ok "cert issue: a mix refused"
CA cert issue logging --dns logging.mgmt.internal >/dev/null 2>&1 && bad "cert issue: an existing name refused" || ok "cert issue: an existing name refused"
[[ ! -e "${K}/certs/bad.key" && ! -e "${K}/certs/mix.key" ]] && ok "a refused issue leaves no key" || bad "a refused issue left a key"

CA cert renew 2>&1 | grep -c 'nothing to renew' >/dev/null && ok "cert renew: nothing due" || bad "cert renew: nothing due"
CA_MANAGER_NOW=2027-10-15T00:00:00Z CA cert renew --check 2>&1 | grep -c 'would renew' | grep -c '^2$' >/dev/null && ok "cert renew --check: both due 60 days ahead" || bad "cert renew --check"
fp="$(jq -r '.certificates.logging.fingerprint' "${FIX}/cfg/certificates.json")"
CA cert renew logging --force >/dev/null 2>&1 && [[ "$(jq -r '.certificates.logging.fingerprint' "${FIX}/cfg/certificates.json")" != "${fp}" ]] && ok "cert renew --force: a new certificate" || bad "cert renew --force"
vfy "${K}/ca/internal.pem" "${K}/certs/logging.pem" logging.mgmt.internal && ok "…which verifies" || bad "…renewed verify"

# A short-lived client certificate (ADR-054 D14): its lifetime recorded, kept by a renewal.
CA cert issue env-control-lab --dns env-control-lab.lab.internal --days 30 >/dev/null 2>&1 && [[ "$(jq -r '.certificates["env-control-lab"].days' "${FIX}/cfg/certificates.json")" == 30 ]] \
    && ok "cert issue --days 30: the lifetime is recorded" || bad "cert issue --days"
end="$(run_ts "openssl x509 -in '${K}/certs/env-control-lab.pem' -noout -enddate" 2>/dev/null | cut -d= -f2)"
left=$(( ( $(date -d "${end}" +%s 2>/dev/null || date -j -f '%b %e %T %Y %Z' "${end}" +%s) - $(date +%s) ) / 86400 ))
[[ ${left} -ge 29 && ${left} -le 30 ]] && ok "…and the certificate lasts 30 days (${left} left)" || bad "…it lasts ${left} days, not 30"
run_ts "openssl x509 -in '${K}/certs/env-control-lab.pem' -noout -ext extendedKeyUsage" 2>/dev/null | grep -c 'TLS Web Client Authentication' >/dev/null && ok "…and is good for client authentication" || bad "…no clientAuth"
CA_MANAGER_NOW="$(date -u -d '+15 days' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v+15d +%Y-%m-%dT%H:%M:%SZ)" CA cert renew env-control-lab --check 2>&1 | grep -c 'would renew' >/dev/null \
    && bad "cert renew: a 30-day certificate is not due with 15 days left" || ok "cert renew: a 30-day certificate is not due with 15 days left"
CA_MANAGER_NOW="$(date -u -d '+21 days' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v+21d +%Y-%m-%dT%H:%M:%SZ)" CA cert renew env-control-lab 2>&1 | grep -c 'renewed env-control-lab' >/dev/null \
    && [[ "$(jq -r '.certificates["env-control-lab"].days' "${FIX}/cfg/certificates.json")" == 30 ]] && ok "…with 9 left it is, and the renewal keeps its 30 days" || bad "…not renewed at 9 days left, or the lifetime was lost"
CA cert issue x2 --dns x2.mgmt.internal --days 400 >/dev/null 2>&1 && bad "cert issue --days: more than the default refused" || ok "cert issue --days: more than the default refused"
CA cert remove env-control-lab --check 2>&1 | grep -c 'would forget env-control-lab' >/dev/null && [[ -f "${K}/certs/env-control-lab.key" ]] && ok "cert remove --check: says so, keeps it" || bad "cert remove --check"
CA cert remove env-control-lab >/dev/null 2>&1 && [[ "$(jq -r '.certificates["env-control-lab"] // "gone"' "${FIX}/cfg/certificates.json")" == gone && ! -e "${K}/certs/env-control-lab.key" && ! -e "${K}/certs/env-control-lab.pem" ]] \
    && ok "cert remove: the record and its key are gone, so no renewal makes it again" || bad "cert remove: something left"
CA cert remove env-control-lab 2>&1 | grep -c 'nothing to remove' >/dev/null && ok "cert remove: a second time is nothing to do" || bad "cert remove: not idempotent"

# ── wildcard: an environment's domain CA and wildcard, onto the firewall ──
# trust-manager and ssh are stand-ins: the store is a directory of files.
mkdir -p "${FIX}/bin" "${FIX}/fw"
cat > "${FIX}/bin/trust-manager" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "${FIX}/fw/calls"
[[ \$1 == --no-ssl-verify ]] && shift
v=\$1; name=""; pem=""
[[ \$v == cert-retire ]] && { echo "removed: TAPPaaS: old"; exit 0; }
while [[ \$# -gt 0 ]]; do case \$1 in --name) name=\$2; shift;; --pem-file) pem=\$2; shift;; esac; shift; done
f="${FIX}/fw/\$(printf %s "\${name}" | tr -c 'a-zA-Z0-9' _)"
[[ \$v == cert-ensure ]] && cat > /dev/null
id="\$(printf %s "\${name}" | cksum | cut -d' ' -f1)abcdef"
if [[ -f "\$f" ]] && cmp -s "\$f" "\$pem"; then echo "present: \$name" >&2; else cp "\$pem" "\$f"; echo "updated: \$name" >&2; fi
echo "\${id}"
STUB
printf '#!/bin/sh\necho "$*" >> "%s/fw/ssh"\n' "${FIX}" > "${FIX}/bin/ssh"; chmod +x "${FIX}/bin/trust-manager" "${FIX}/bin/ssh"
printf '#!/bin/sh\necho "$*" >> "%s/fw/caddy"\necho "moved: console.lab9.example.org"\n' "${FIX}" > "${FIX}/bin/caddy-manager"; chmod +x "${FIX}/bin/caddy-manager"
W() { PATH="${FIX}/bin:${PATH}" CA "$@"; }
W wildcard mgmt --domain lab9.example.org --check >/dev/null 2>&1; [[ ! -e "${FIX}/fw/calls" ]] && ok "wildcard --check touches nothing" || bad "wildcard --check touched the firewall"
W wildcard mgmt --domain lab9.example.org >/dev/null 2>&1 && ok "wildcard: an environment's CA and wildcard" || bad "wildcard"
[[ "$(jq -r '.cas["domain-lab9.example.org"].scope' "${FIX}/cfg/certificates.json")" == "domain" ]] && ok "…its domain got a CA" || bad "…no domain CA"
vfy "${FIX}/cfg/site-ca.pem" "${K}/certs/wildcard-mgmt.pem" console.lab9.example.org && ok "…the wildcard verifies for console.<domain>" || bad "…wildcard verify"
r="$(jq -r '.mgmt' "${FIX}/cfg/cert-refids.json")"; [[ -n "${r}" && "${r}" == "$(jq -r '.certificates["wildcard-mgmt"].refid' "${FIX}/cfg/certificates.json")" ]] && ok "…its refid recorded for Caddy" || bad "…refid not recorded"
grep -q -- '--name TAPPaaS: domain-lab9.example.org' "${FIX}/fw/calls" && ! grep -q 'key-stdin' <(grep 'ca-ensure' "${FIX}/fw/calls") && ok "…the CA imported without its key" || bad "…CA import"
W wildcard lab9 --domain test.lab9.example.org >/dev/null 2>&1 && [[ "$(jq -r '.cas | keys | length' "${FIX}/cfg/certificates.json")" == "4" ]] && ok "a subdomain environment: no new CA" || bad "subdomain environment"
: > "${FIX}/fw/calls"; W wildcard mgmt --domain lab9.example.org 2>&1 | grep -c 'refid' >/dev/null && ! grep -q 'updated' <(W wildcard mgmt --domain lab9.example.org 2>&1) && ok "wildcard again: nothing re-signed" || bad "wildcard again"
[[ ! -e "${FIX}/fw/ssh" ]] && ok "…and Caddy not reloaded" || bad "…Caddy reloaded for nothing"
CA_MANAGER_NOW=2027-10-15T00:00:00Z W cert renew wildcard-mgmt >/dev/null 2>&1 && grep -q 'configctl caddy reload' "${FIX}/fw/ssh" && ok "a renewed wildcard is replaced on the firewall and Caddy reloaded" || bad "renewal onto the firewall"
[[ "$(jq -r '.mgmt' "${FIX}/cfg/cert-refids.json")" == "${r}" ]] && ok "…its refid unchanged" || bad "…refid changed"
W wildcard x --domain lab9.internal >/dev/null 2>&1 && bad "wildcard: an internal domain refused" || ok "wildcard: an internal domain refused"
grep -q . "${FIX}/rebuilds" && [[ "$(grep -c . "${FIX}/rebuilds")" -ge 2 ]] && ok "wildcard: a new domain CA rebuilt the mothership" || bad "wildcard: no rebuild for its new CA"

# An environment that had another certificate (ACME's, or a hand-made one): its
# routes move to the new one, Caddy reloads, and the old one is retired.
jq '. + {"moved": "0ld0ld0ld"}' "${FIX}/cfg/cert-refids.json" > "${FIX}/t" && mv "${FIX}/t" "${FIX}/cfg/cert-refids.json"
: > "${FIX}/fw/ssh"; W wildcard moved --domain lab9.example.org >/dev/null 2>&1
grep -q -- '--from 0ld0ld0ld --to' "${FIX}/fw/caddy" && ok "the old certificate's routes move to the new one" || bad "no rebind"
grep -q 'configctl caddy reload' "${FIX}/fw/ssh" && ok "…Caddy reloads" || bad "…no Caddy reload"
grep -q -- 'cert-retire --refid 0ld0ld0ld' "${FIX}/fw/calls" && ok "…and the old one is retired" || bad "…old certificate not retired"

# ── D6: DNS providers, and ACME through them (acme-manager and ssh are stand-ins) ──
P() { printf '%b' "$1" | PATH="${FIX}/bin:${PATH}" TAPPAAS_CONFIG="${FIX}/cfg" CONFIG_DIR="${FIX}/cfg" TAPPAAS_CA_DIR="${K}" CA_MANAGER_REBUILD="${FIX}/bin/rebuild" run_ts "node '${DIST}/manager/ca-manager/src/main.js' ${*:2}"; }
P 'dns_cf_token=s3cr3t-value\n' provider add cf --type cloudflare --domain acme9.org >/dev/null 2>&1 && ok "provider add: the credential on stdin" || bad "provider add"
[[ "$(mode "${K}/providers/cf.env")" == "600" ]] && grep -q 's3cr3t-value' "${K}/providers/cf.env" && ok "…kept in the key dir, mode 600" || bad "…secret file"
! grep -q 's3cr3t-value' "${FIX}/cfg/certificates.json" && [[ "$(jq -r '.providers.cf.keys | join(",")' "${FIX}/cfg/certificates.json")" == "dns_cf_token" ]] && ok "…the record names its fields, never their values" || bad "…record holds a secret"
P 'token=x\n' provider add bad --type cloudflare >/dev/null 2>&1 && bad "provider add: a field not named dns_… refused" || ok "provider add: a field not named dns_… refused"
out="$(P 'dns_cf_token=x\n' provider add typo --type cloudflair 2>&1)"; [[ $? -ne 0 ]] && grep -q 'did you mean cloudflare' <<<"${out}" && [[ "$(jq -r '.providers.typo // "none"' "${FIX}/cfg/certificates.json")" == "none" ]] && ok "provider add: a type the firewall does not know (cloudflair) refused, nothing kept" || bad "provider add: unknown type kept (${out})"
[[ "$(P '' provider for sub.acme9.org 2>/dev/null)" == "cf" ]] && ok "provider for: a subdomain's provider" || bad "provider for"
P '' provider for nowhere.tld >/dev/null 2>&1 && bad "provider for: none is exit 1" || ok "provider for: none is exit 1"
echo '{"name":"lab9","email":"ops@acme9.org"}' > "${FIX}/cfg/site.json"
cat > "${FIX}/bin/acme-manager" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "${FIX}/fw/acme"; cat > "${FIX}/fw/acme-stdin"
echo "  status: 200"; echo "  refid: acme0newref1"
STUB
chmod +x "${FIX}/bin/acme-manager"
jq '. + {"pub": "0ldacme0ld"}' "${FIX}/cfg/cert-refids.json" > "${FIX}/t" && mv "${FIX}/t" "${FIX}/cfg/cert-refids.json"
: > "${FIX}/fw/caddy"; P '' acme pub --domain acme9.org --dns-sleep 5 >/dev/null 2>&1 && ok "acme: issued through the domain's provider" || bad "acme"
grep -q -- '--provider cloudflare' "${FIX}/fw/acme" && grep -q -- '--provider-fields-stdin' "${FIX}/fw/acme" && ! grep -q 's3cr3t' "${FIX}/fw/acme" && ok "…the credential on its stdin, not its arguments" || bad "…credential in arguments"
grep -q 's3cr3t-value' "${FIX}/fw/acme-stdin" && ok "…which got it" || bad "…credential not passed"
[[ "$(jq -r .pub "${FIX}/cfg/cert-refids.json")" == "acme0newref1" ]] && ok "…its refid recorded" || bad "…refid not recorded"
grep -q -- '--from 0ldacme0ld --to acme0newref1' "${FIX}/fw/caddy" && ok "…and the routes on the old certificate moved to it" || bad "…routes not moved"
P '' acme nope --domain other.tld >/dev/null 2>&1 && bad "acme: a domain with no provider refused" || ok "acme: a domain with no provider refused"
P '' provider remove cf >/dev/null 2>&1 && [[ ! -e "${K}/providers/cf.env" ]] && ok "provider remove: record and secret gone" || bad "provider remove"

# ── D5: a certificate onto a guest (ssh is a stand-in that keeps what it got) ──
cat > "${FIX}/bin/fake-ssh" <<STUB
#!/usr/bin/env bash
echo "\$*" >> "${FIX}/fw/deliver-args"; cat > "${FIX}/fw/deliver-stdin"; echo changed
STUB
chmod +x "${FIX}/bin/fake-ssh"
D() { CA_MANAGER_SSH="${FIX}/bin/fake-ssh" CA "$@"; }
CA cert issue logging9 --dns logging.mgmt.internal --if-absent >/dev/null 2>&1 && CA cert issue logging9 --dns logging.mgmt.internal --if-absent 2>&1 | grep -c 'exists' >/dev/null && ok "cert issue --if-absent: a second call leaves it" || bad "cert issue --if-absent"
D cert deliver logging9 --host logging.mgmt.internal --dir /etc/tappaas-tls --as logging --group tappaas-tls --reload nginx,alloy >/dev/null 2>&1 && ok "cert deliver" || bad "cert deliver"
grep -q 'tappaas@logging.mgmt.internal sudo sh -s' "${FIX}/fw/deliver-args" && ! grep -q 'PRIVATE' "${FIX}/fw/deliver-args" && grep -q 'PRIVATE KEY' "${FIX}/fw/deliver-stdin" && ok "…the key on ssh's stdin, never its arguments" || bad "…key handling"
[[ "$(jq -r '.certificates.logging9.deliveries[0] | "\(.host) \(.dir) \(.group) \(.reload|join(","))"' "${FIX}/cfg/certificates.json")" == "logging.mgmt.internal /etc/tappaas-tls tappaas-tls nginx,alloy" ]] && ok "…and where recorded" || bad "…not recorded"
D cert deliver logging9 --host 'x;id' --dir /etc/t --as l --group g >/dev/null 2>&1 && bad "cert deliver: a host that is a shell word refused" || ok "cert deliver: a host that is a shell word refused"
: > "${FIX}/fw/deliver-args"; D cert renew logging9 --force >/dev/null 2>&1 && grep -q 'tappaas@logging.mgmt.internal' "${FIX}/fw/deliver-args" && ok "a renewal puts it on the guest again" || bad "renewal not re-delivered"
[[ "$(jq -r '.certificates.logging9.deliveries | length' "${FIX}/cfg/certificates.json")" == "1" ]] && ok "…and keeps its delivery" || bad "…delivery lost on renewal"

r="$(PATH="${FIX}/bin:${PATH}" CA cert to-firewall logging9 2>/dev/null | tail -1)"; [[ "${r}" =~ ^[0-9a-f]{8,}$ && "$(jq -r '.certificates.logging9.refid' "${FIX}/cfg/certificates.json")" == "${r}" ]] && grep -q -- '--name TAPPaaS: internal' "${FIX}/fw/calls" && ok "cert to-firewall: the certificate and its CA imported, the refid printed and recorded" || bad "cert to-firewall"

CA validate >/dev/null 2>&1 && ok "validate: all consistent" || bad "validate"
chmod 644 "${K}/certs/wild.key"; CA validate >/dev/null 2>&1 && bad "validate: a readable key is a finding" || ok "validate: a readable key is a finding"; chmod 600 "${K}/certs/wild.key"
echo "# x" >> "${FIX}/cfg/site-ca.pem"; CA validate >/dev/null 2>&1 && bad "validate: a changed bundle is a finding" || ok "validate: a changed bundle is a finding"
CA init >/dev/null 2>&1; CA validate >/dev/null 2>&1 && ok "init rewrites the bundle" || bad "init did not repair the bundle"
[[ "$(CA status --json 2>/dev/null | jq -r '.certificates.logging.daysLeft')" -ge 364 ]] && ok "status --json: days left" || bad "status --json"
CA --help --json >/dev/null 2>&1 && ok "--help --json: the verb manifest" || bad "--help --json"
[[ "$(CA report --json 2>/dev/null | jq -r '[.objects[] | select(.class == "certificate-authority")] | length')" -ge 3 ]] && ok "report --json: every CA a certificate-authority CI" || bad "report --json"
CA report --json 2>/dev/null | grep -c 'PRIVATE KEY' >/dev/null && bad "report: a key in it" || ok "report: never a key"
CA cert issue x --bogus y >/dev/null 2>&1 && bad "an undeclared option refused" || ok "an undeclared option refused"
TAPPAAS_SIMULATE=1 CA domain add sim.tld >/dev/null 2>&1; [[ ! -e "${K}/ca/domain-sim.tld.key" ]] && ok "simulate: nothing made" || bad "simulate made a CA"

# ── public records (experimental): a provider in a file stands in for the API ──
FAKE="${FIX}/fake-dns.json"; WANF="${FIX}/wan-address.json"
R() { printf '%b' "$1" | TAPPAAS_DNS_FAKE="${FAKE}" TAPPAAS_WAN_ADDRESS_FILE="${WANF}" TAPPAAS_CONFIG="${FIX}/cfg" CONFIG_DIR="${FIX}/cfg" TAPPAAS_CA_DIR="${K}" run_ts "node '${DIST}/manager/ca-manager/src/main.js' ${*:2}"; }
fake() { jq -r "$1" "${FAKE}"; }
owned() { jq -r "$1" "${FIX}/cfg/public-dns.json"; }
echo '{"name":"lab9","email":"ops@acme9.org","ipv6":true,"network":{"publicIp":"auto","wan":{"ipv6":{"mode":"static","address":"2001:db8:9::2/64"}}}}' > "${FIX}/cfg/site.json"
echo '{"ipv4":"203.0.113.10","ipv6":[],"private":false}' > "${WANF}"
cat > "${FAKE}" <<'JSON'
{"pub9.org":[{"id":"1","name":"pub9.org","type":"A","data":"198.51.100.1","ttl":300,"comment":null},
             {"id":"2","name":"www.pub9.org","type":"CNAME","data":"pub9.org","ttl":300,"comment":null},
             {"id":"3","name":"pub9.org","type":"MX","data":"mx.pub9.org","ttl":300,"comment":null}],"next":100}
JSON
R 'dns_simply_account_name=S1\ndns_simply_api_key=pub-s3cr3t\n' provider add simply --type dns_simply --domain pub9.org >/dev/null 2>&1 && ok "record: a Simply provider registered" || bad "record: provider add simply"
before="$(cat "${FAKE}")"
out="$(R '' record converge --owner vw vw.pub9.org www.pub9.org --check 2>&1)"
[[ "$(cat "${FAKE}")" == "${before}" && ! -e "${FIX}/cfg/public-dns.json" ]] && grep -q 'would create vw.pub9.org A 203.0.113.10' <<<"${out}" && grep -q 'would create vw.pub9.org AAAA 2001:db8:9::2' <<<"${out}" \
    && ok "record converge --check: plans A and AAAA, writes nothing" || bad "record converge --check"
out="$(R '' record converge --owner vw vw.pub9.org www.pub9.org 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(fake '[."pub9.org"[] | select(.name=="vw.pub9.org") | "\(.type) \(.data) \(.ttl) \(.comment)"] | sort | join(";")')" == "A 203.0.113.10 300 TAPPaaS lab9: vw;AAAA 2001:db8:9::2 300 TAPPaaS lab9: vw" ]] \
    && ok "record converge: A and AAAA made, TTL 300, with the comment" || bad "record converge: records made (rc ${rc}): ${out}"
[[ "$(owned '[.records[] | "\(.name) \(.type) \(.owner)"] | join(";")')" == "vw.pub9.org A vw;vw.pub9.org AAAA vw" ]] && ok "…and listed as TAPPaaS's" || bad "…ownership list"
[[ "$(fake '[."pub9.org"[] | select(.name=="www.pub9.org")] | length')" == "1" ]] && grep -q 'www.pub9.org A: a hand-made CNAME' <<<"${out}" && ok "…the hand-made www CNAME left as it is" || bad "…www CNAME"
grep -q 'pub-s3cr3t' <<<"${out}" && bad "…the key printed" || ok "…the key never printed"
before="$(cat "${FAKE}")"; R '' record converge --owner vw vw.pub9.org www.pub9.org >/dev/null 2>&1
[[ "$(cat "${FAKE}")" == "${before}" ]] && ok "record converge again: nothing changes" || bad "record converge again changed the provider"
echo '{"ipv4":"203.0.113.77","ipv6":[],"private":false}' > "${WANF}"
R '' record sync >/dev/null 2>&1; [[ "$(fake '."pub9.org"[] | select(.name=="vw.pub9.org" and .type=="A") | .data')" == "203.0.113.77" ]] && ok "record sync: the WAN moved, the record follows" || bad "record sync"
jq '(."pub9.org"[] | select(.name=="vw.pub9.org" and .type=="A") | .data) = "192.0.2.5"' "${FAKE}" > "${FIX}/t" && mv "${FIX}/t" "${FAKE}"
out="$(R '' record converge --owner vw vw.pub9.org 2>&1)"
[[ "$(fake '."pub9.org"[] | select(.name=="vw.pub9.org" and .type=="A") | .data')" == "192.0.2.5" ]] && grep -q 'changed by hand' <<<"${out}" && ok "record converge: a record changed by hand is left, warned" || bad "record converge: hand change"
[[ "$(R '' record list --json 2>/dev/null | jq -r '.[] | select(.type=="A") | .state')" == "changed by hand" ]] && ok "record list: shows it changed by hand" || bad "record list state"
R '' record converge --owner vw >/dev/null 2>&1
[[ "$(fake '[."pub9.org"[] | select(.name=="vw.pub9.org") | .type] | join(",")')" == "A" && "$(owned '.records | length')" == "0" ]] && ok "record converge without names: the AAAA removed, the hand-changed A forgotten and left" || bad "record converge: removal"
[[ "$(fake '[."pub9.org"[] | select(.name=="pub9.org")] | length')" == "2" ]] && ok "…the domain's other records untouched" || bad "…other records touched"
R '' record converge --owner x x.elsewhere.tld >/dev/null 2>&1; [[ $? -eq 3 ]] && ok "record converge: no provider for the domain is exit 3" || bad "record converge: no provider exit"
R 'dns_hetzner_token=x\n' provider add hz9 --type dns_hetzner --domain hz9.org >/dev/null 2>&1
out="$(R '' record converge --owner y y.hz9.org 2>&1)"; rc=$?
[[ ${rc} -eq 3 ]] && grep -q 'no record driver' <<<"${out}" && ok "record converge: a provider without a driver is exit 3, said once" || bad "record converge: no driver (rc ${rc})"
jq '. + {"cf9.org":[{"id":"c1","name":"cf9.org","type":"CNAME","data":"pages.example.net","ttl":1,"comment":null},{"id":"c2","name":"cf9.org","type":"MX","data":"mx.example.net","ttl":1,"comment":null}]}' "${FAKE}" > "${FIX}/t" && mv "${FIX}/t" "${FAKE}"
R 'dns_cf_token=cf-s3cr3t\n' provider add cf9 --type cloudflare --domain cf9.org >/dev/null 2>&1 && ok "record: a Cloudflare provider registered" || bad "record: provider add cloudflare"
out="$(R '' record converge --owner web cf9.org app.cf9.org 2>&1)"; rc=$?
[[ ${rc} -eq 0 && "$(fake '[."cf9.org"[] | select(.name=="app.cf9.org") | .type] | sort | join(",")')" == "A,AAAA" ]] && ok "record converge (Cloudflare): the new name gets A and AAAA" || bad "record converge cloudflare (rc ${rc}): ${out}"
[[ "$(fake '[."cf9.org"[] | select(.name=="cf9.org")] | length')" == "2" ]] && grep -q 'cf9.org A: a hand-made CNAME' <<<"${out}" && ok "…the flattened apex CNAME and the MX left as they are" || bad "…cloudflare apex touched"
grep -q 'cf-s3cr3t' <<<"${out}" && bad "…the token printed" || ok "…the token never printed"
R '' record adopt pub9.org --owner apex >/dev/null 2>&1 && [[ "$(owned '.records[] | select(.name=="pub9.org") | "\(.type) \(.data) \(.owner)"')" == "A 198.51.100.1 apex" ]] && ok "record adopt: the hand-made apex A taken over" || bad "record adopt"
R '' record converge --owner apex pub9.org >/dev/null 2>&1
[[ "$(fake '."pub9.org"[] | select(.name=="pub9.org" and .type=="A") | .data')" == "203.0.113.77" && "$(fake '[."pub9.org"[] | select(.name=="pub9.org" and .type=="MX")] | length')" == "1" ]] && ok "…then converged to the site's address; its MX untouched" || bad "…adopted converge"
before="$(cat "${FAKE}")"; TAPPAAS_SIMULATE=1 R '' record converge --owner sim sim.pub9.org >/dev/null 2>&1
[[ "$(cat "${FAKE}")" == "${before}" ]] && ok "record converge simulated: nothing made" || bad "record converge simulated made a record"
CA record converge --help 2>&1 | grep -c 'Experimental' >/dev/null && ok "record converge --help says experimental" || bad "record help"

rm -rf -- "${DIST}"
echo ""
echo "ca-manager test: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
