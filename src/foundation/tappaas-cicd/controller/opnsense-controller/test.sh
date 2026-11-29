#!/usr/bin/env bash
# opnsense-controller/test.sh — build the package env (nix), then run the
# co-located Python unit tests (stdlib `unittest`) against it. Mirrors
# authentik-controller/test.sh.
#
# These are OFFLINE unit tests (mocked OPNsense API) for the zone / rules / dhcp /
# caddy / acme / dns managers. The LIVE opnsense plane (real rules, NAT, split-
# horizon, connectivity) is exercised by network/test.sh — this wrapper closes the
# gap where these unit tests were not run by the component contract at all.
#
# Exit non-zero on any failure.
set -euo pipefail

# Accept --deep as well as TAPPAAS_TEST_DEEP=1. Every gate below reads the
# variable, so exporting it here is all a flag needs to do — and exporting (not
# just setting) is what carries it into any suite this one dispatches. Without
# this, `test.sh --deep` silently ran the fast path.
for _a in "$@"; do [[ "${_a}" == "--deep" ]] && export TAPPAAS_TEST_DEEP=1; done

# The unit tests leave temporary files behind: run in a TMPDIR of our own, removed after.
if [[ -z "${_TAPPAAS_TEST_TMP:-}" ]]; then
    _TAPPAAS_TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/opnsense-controller-test.XXXXXX")" || exit 1
    _rc=0; _TAPPAAS_TEST_TMP="${_TAPPAAS_TEST_TMP}" TMPDIR="${_TAPPAAS_TEST_TMP}" bash "${BASH_SOURCE[0]}" "$@" || _rc=$?
    rm -rf "${_TAPPAAS_TEST_TMP}"; exit "${_rc}"
fi


here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "== building opnsense-controller (nix) =="
# The package is a nix build: without nix there is nothing to test here.
command -v nix-build >/dev/null 2>&1 || { echo "nix-build not found — opnsense-controller is a nix package; cannot run here."; exit 77; }
# --no-out-link: no result symlink left in the source tree.
out="$(cd "${here}" && nix-build --no-out-link -A default default.nix)"

py="${out}/bin/python"
if [ ! -x "${py}" ]; then
    echo "[Error] python not found in build result: ${py}" >&2
    exit 1
fi

echo "== unit tests (python -m unittest discover src/test) =="
# Offline: a throwaway HOME (never the operator's credentials file) and stand-in
# credentials, which the mocked API never sends anywhere.
_uh="$(mktemp -d)"
HOME="${_uh}" OPNSENSE_TOKEN=offline-test OPNSENSE_SECRET=offline-test \
    PYTHONPATH="${here}/src" "${py}" -m unittest discover -s "${here}/src/test" -v
rm -rf "${_uh}"

# ── opnsense-ensure-patches arguments (#644) ─────────────────────────────
# --help used to be ignored and the converge ran. A throwaway HOME shows whether
# step 1 (the credentials skeleton) ran.
echo "== opnsense-ensure-patches: --help and unknown arguments run nothing =="
_eh="$(mktemp -d)"
if HOME="${_eh}" "${here}/opnsense-ensure-patches" --help | grep -c 'Usage: opnsense-ensure-patches' >/dev/null \
   && [ ! -e "${_eh}/.opnsense-credentials.txt" ]; then
    echo "  ok: --help prints usage and changes nothing"
else
    echo "  FAIL: --help did not print usage, or ran the converge" >&2; exit 1
fi
if HOME="${_eh}" "${here}/opnsense-ensure-patches" --frewall x >/dev/null 2>&1 \
   || [ -e "${_eh}/.opnsense-credentials.txt" ]; then
    echo "  FAIL: an unknown argument was accepted, or the converge ran" >&2; exit 1
fi
echo "  ok: an unknown argument is refused before anything runs"
rm -rf "${_eh}"

# ── DEEP: dhcp-manager pxe enable/disable round-trip (live firewall) ────
# Self-cleaning regression guard for the N3 PXE DHCP verbs (node-provisioning
# design): enable writes the TAPPaaS-tagged dnsmasq boot entry, status must
# see it (rc 0), disable must remove it (status rc 1). Never touches an
# operator-enabled PXE setup (skips if already enabled).
if [ "${TAPPAAS_TEST_DEEP:-0}" = "1" ]; then
    echo "== DEEP: dhcp-manager pxe round-trip (live firewall, self-cleaning) =="
    if command -v dhcp-manager >/dev/null 2>&1 \
       && ping -c 1 -W 1 "${TAPPAAS_FIREWALL_FQDN:-firewall.mgmt.internal}" >/dev/null 2>&1; then
        if dhcp-manager --no-ssl-verify pxe status >/dev/null 2>&1; then
            echo "  SKIP: PXE already enabled (operator/provisioner owns it) — not touching"
        else
            _pxe_ok=1
            _fw="${TAPPAAS_FIREWALL_FQDN:-firewall.mgmt.internal}"
            dhcp-manager --no-ssl-verify pxe enable --next-server 10.0.0.250 --bootfile zztest.efi --zone mgmt --ipxe-script-url http://10.0.0.250:8090/boot.ipxe >/dev/null 2>&1 || _pxe_ok=0
            if [ "${_pxe_ok}" = "1" ] && dhcp-manager --no-ssl-verify pxe status >/dev/null 2>&1; then
                echo "  ok: pxe enable → status sees the boot entry"
            else
                echo "[Error]   pxe enable/status failed" >&2; _pxe_ok=0
            fi
            # The drop-in must carry the negated iPXE tag (breaks the
            # stock-iPXE self-download loop — inexpressible via the API,
            # stage-1 finding).
            if printf 'grep -q "tag:!tappaas-ipxe" /usr/local/etc/dnsmasq.conf.d/tappaas-pxe.conf && echo NEGATED\n' \
                 | ssh -o BatchMode=yes "root@${_fw}" 'sh -s' 2>/dev/null | grep -c NEGATED >/dev/null; then
                echo "  ok: drop-in carries the negated iPXE tag"
            else
                echo "[Error]   drop-in lacks the negated tag (or is missing)" >&2; _pxe_ok=0
            fi
            # host set/del round-trip — AND its reconfigure must not wipe
            # the PXE drop-in (that is the whole point of conf.d).
            # Guard: skip if tappaas9 is a REAL pinned node on this site.
            if printf 'grep -E "dhcp-host=.*tappaas9" /usr/local/etc/dnsmasq.conf && echo REAL\n' \
                 | ssh -o BatchMode=yes "root@${_fw}" 'sh -s' 2>/dev/null | grep -c REAL >/dev/null; then
                echo "  SKIP: tappaas9 has a live MAC pinning — not touching it"
            else
                if dhcp-manager --no-ssl-verify host set tappaas9 --ip 10.0.0.18 --mac de:ad:be:ef:99:99 >/dev/null 2>&1 \
                   && printf 'grep -q "de:ad:be:ef:99:99" /usr/local/etc/dnsmasq.conf && echo PINNED\n' \
                        | ssh -o BatchMode=yes "root@${_fw}" 'sh -s' 2>/dev/null | grep -c PINNED >/dev/null; then
                    echo "  ok: host set renders a dhcp-host reservation"
                else
                    echo "[Error]   host set did not render a reservation" >&2; _pxe_ok=0
                fi
                dhcp-manager --no-ssl-verify host del tappaas9 >/dev/null 2>&1 || _pxe_ok=0
                if printf 'grep -q "de:ad:be:ef:99:99" /usr/local/etc/dnsmasq.conf || echo CLEARED\n' \
                     | ssh -o BatchMode=yes "root@${_fw}" 'sh -s' 2>/dev/null | grep -c CLEARED >/dev/null; then
                    echo "  ok: host del clears the pinning again"
                else
                    echo "[Error]   host del left the reservation behind" >&2; _pxe_ok=0
                fi
                if dhcp-manager --no-ssl-verify pxe status >/dev/null 2>&1; then
                    echo "  ok: PXE drop-in survived the host reconfigures"
                else
                    echo "[Error]   a reconfigure wiped the PXE drop-in" >&2; _pxe_ok=0
                fi
            fi
            dhcp-manager --no-ssl-verify pxe disable >/dev/null 2>&1 || _pxe_ok=0
            if dhcp-manager --no-ssl-verify pxe status >/dev/null 2>&1; then
                echo "[Error]   pxe disable left the boot entry behind" >&2; _pxe_ok=0
            else
                echo "  ok: pxe disable cleans up (status reports disabled)"
            fi
            [ "${_pxe_ok}" = "1" ] || exit 1
        fi
    else
        echo "  SKIP: firewall unreachable or dhcp-manager not installed"
    fi
fi
