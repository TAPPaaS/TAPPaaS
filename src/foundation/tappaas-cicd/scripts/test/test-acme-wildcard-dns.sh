#!/usr/bin/env bash
#
# test-acme-wildcard-dns.sh — acme-setup.sh issues the wildcard certificate and
# writes no DNS.
#
# Inside DNS is one Unbound record per published name, written by network:proxy;
# every other name and record type of the domain resolves publicly. A '*' record
# would answer every name below the domain with the reverse proxy and hide the
# domain's MX, TXT and SOA records from inside clients, so the certificate step
# must not create one. Checked against the script itself (it otherwise needs a
# firewall, an ACME account and a live Unbound).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${HERE}/../acme-setup.sh"
[[ -f "${SRC}" ]] || { echo "acme-setup.sh not found beside this suite — cannot run here."; exit 77; }

PASS=0; FAIL=0
ckin() { if [[ "$3" == *"$2"* ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (no '$2')"; FAIL=$((FAIL+1)); fi; }
cknot(){ if [[ "$3" != *"$2"* ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 ('$2' should not appear)"; FAIL=$((FAIL+1)); fi; }

# Code only: comments may describe what the script does not do.
code="$(grep -v '^[[:space:]]*#' "${SRC}")"

bash -n "${SRC}" 2>/dev/null && { echo "  ok: acme-setup.sh parses"; PASS=$((PASS+1)); } \
    || { echo "  FAIL: acme-setup.sh does not parse"; FAIL=$((FAIL+1)); }
cknot "it calls no unbound-manager"               "unbound-manager"        "${code}"
cknot "…and asks the resolver for no DNS target"  "split-horizon-target"   "${code}"
cknot "…so it registers no '*' record"            'add "*"'                "${code}"
ckin  "the certificate is still issued by ca-manager" 'ca-manager "${ACME_ARGS[@]}"' "${code}"
ckin  "…and its refid read back"                  'cert_refids_path'       "${code}"
ckin  "the operator is told where the DNS comes from" "its own inside DNS record" "${code}"

echo "── ${PASS} passed, ${FAIL} failed ──"
[[ "${FAIL}" -eq 0 ]]
