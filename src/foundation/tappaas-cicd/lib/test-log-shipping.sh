#!/usr/bin/env bash
#
# test-log-shipping.sh — unit tests for the journal client renderers
# (lib/log-shipping.sh, #770 / #903). Offline: no guest, no logging VM.
#
#   - the NixOS fragment and the Debian config.alloy carry the same pipeline;
#   - a module's dropUnits reach the drop selector of both;
#   - the Debian client's guest script parses, decodes to the files it names,
#     and never carries the push secret in clear;
#   - bad hosts, zones and transports are refused.
#
# Usage: test-log-shipping.sh   (prints "Results: N passed, M failed"; exit 1 on fail)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
info(){ :; }; warn(){ :; }; error(){ :; }; debug(){ :; }
# shellcheck source=log-shipping.sh
. "${HERE}/log-shipping.sh"

pass=0; fail=0
ok(){ pass=$((pass+1)); }
no(){ fail=$((fail+1)); echo "FAIL: $1"; }
T="$(mktemp -d)"; trap 'rm -rf "${T}"' EXIT

# ── security monitoring (ADR-050 P2) ─────────────────────────────────
render_logging_nix web dmz "x" > "${T}/plain.nix"
grep -q 'security.audit' "${T}/plain.nix" && no "off: the fragment carries audit" || ok
render_logging_nix web dmz "x" on "/var/lib/web/config" > "${T}/sec.nix" || no "render with security on failed"
grep -q 'services.journald.audit = true;' "${T}/sec.nix" && ok || no "on: journald does not take the audit records"
grep -q '"-w /etc/secrets -p wa -k tappaas-secrets"' "${T}/sec.nix" && ok || no "on: secrets are not watched"
grep -q '"-w /var/lib/web/config -p wa -k tappaas-module-path"' "${T}/sec.nix" && ok || no "on: the module's path is not watched"
grep -q '"d /var/lib/web/config' "${T}/sec.nix" && no "a module's path is never created" || ok
grep -q 'audit-rules-nixos.after = \[ "systemd-tmpfiles-setup.service" \]' "${T}/sec.nix" && ok || no "the rules do not wait for tmpfiles"
grep -q 'source_labels = \["__journal__transport"\]' "${T}/sec.nix" && ok || no "the audit transport is not labelled"
grep -q '"-w /home/tappaas/.ssh -p wa -k tappaas-ssh"' "${T}/sec.nix" && grep -q 'path=/etc/ld.so.preload -F perm=wa' "${T}/sec.nix" && ok || no "on: tappaas's keys or ld.so.preload are not watched"
grep -q 'systemd.timers.tappaas-store-verify' "${T}/sec.nix" && grep -q 'nix-store --verify-path' "${T}/sec.nix" && grep -q 'echo "tappaas-store-verify: FAILED' "${T}/sec.nix" && ok || no "on: no weekly store check"
grep -q 'tappaas-store-verify' "${T}/plain.nix" && no "off: the fragment carries the store check" || ok
command -v nix-instantiate >/dev/null && { nix-instantiate --parse "${T}/sec.nix" >/dev/null 2>&1 && ok || no "the fragment does not parse"; }
CONFIG_DIR="${T}/cfg"; export CONFIG_DIR; mkdir -p "${CONFIG_DIR}"
echo '{"size":"small"}' > "${CONFIG_DIR}/site.json"
[[ "$(security_monitoring)" == off ]] && ok || no "small: security monitoring is not off"
echo '{"size":"small","security":{"monitoring":"on"}}' > "${CONFIG_DIR}/site.json"
[[ "$(security_monitoring)" == on ]] && ok || no "site.json on is not taken"
echo '{"config":{"logging:logs":{"securityPaths":["/var/lib/web","relative/path","/etc/../shadow","/etc/web conf"]}}}' > "${CONFIG_DIR}/web.json"
[[ "$(log_shipping_security_paths web 2>/dev/null)" == "/var/lib/web" ]] && ok || no "securityPaths: only absolute plain paths are kept ($(log_shipping_security_paths web 2>/dev/null))"
unset CONFIG_DIR

# ── one pipeline, two wrappers ───────────────────────────────────────
drop="generate-.*-secrets.*|secretd.service"
render_logging_nix web dmz "${drop}" > "${T}/frag.nix" || no "render_logging_nix failed"
render_logging_alloy web dmz "${drop}" > "${T}/config.alloy" || no "render_logging_alloy failed"
# The pipeline inside the fragment's '' string, Nix's common indentation removed.
sed -n '/config.alloy".text = '"''"'$/,/^  '"''"';$/p' "${T}/frag.nix" | sed '1d;$d' | sed 's/^    //' > "${T}/nix-pipeline"
sed '1,3d' "${T}/config.alloy" > "${T}/deb-pipeline"
if [[ -s "${T}/nix-pipeline" ]] && cmp -s "${T}/nix-pipeline" "${T}/deb-pipeline"; then ok; else
    no "the NixOS and Debian pipelines differ"; diff "${T}/nix-pipeline" "${T}/deb-pipeline" | head -20; fi
grep -q 'secretd.service' "${T}/config.alloy" && ok || no "dropUnits missing from config.alloy"
grep -q 'host = "web"' "${T}/config.alloy" && grep -q 'zone = "dmz"' "${T}/config.alloy" && ok || no "host/zone labels missing"
grep -q 'CREDENTIALS_DIRECTORY' "${T}/config.alloy" && ok || no "the push secret is not read from the systemd credential"
# The pipeline goes into a Nix '' string: it must not carry an interpolation or
# the string's own terminator.
if _ls_alloy_pipeline web dmz "${drop}" | grep -cE "\\\$\\{|''" >/dev/null; then no "pipeline carries \${ or '' (breaks the Nix string)"; else ok; fi

# ── transient units collapse to one stream per kind ──────────────────
# The unit rules applied in order (Alloy relabel: anchored, $1 expanded) to
# real names: a login, a systemd-run call or a container is no new stream.
unit_rules() { awk '/^ *rule \{/{b="";r=1} r{l=$0; sub(/^ +/, "", l); b=b l "\n"} r&&/^ *\}/{r=0; if (b ~ /source_labels = \["unit"\]/) printf "%s", b}' "$1"; }
unit_rules "${T}/config.alloy" > "${T}/unit-rules"
want=(session-4711.scope=session.scope session-c2.scope=session.scope run-u815.service=run.service run-r3f9a0c.scope=run.scope run-p1234-i5678.service=run.service sshd@7-10.0.0.5:22-10.0.0.9:50122.service=sshd@.service libpod-0a1b2c3d4e5f.scope=libpod.scope libpod-conmon-0a1b2c3d.scope=libpod-conmon.scope sshd.service=sshd.service user@1000.service=user@1000.service caddy-access=caddy-access)
if command -v python3 >/dev/null; then
    got="$(python3 - "${T}/unit-rules" "${want[@]}" <<'PY2'
import re, sys
rules = re.findall(r'regex\s*=\s*"((?:[^"\\]|\\.)*)"\s*replacement\s*=\s*"([^"]*)"', open(sys.argv[1]).read())
bad = []
for pair in sys.argv[2:]:
    unit, exp = pair.split("=", 1)
    for rx, rep in rules:
        m = re.fullmatch(rx.replace("\\\\", "\\"), unit)
        if m: unit = re.sub(r"\$(\d)", lambda g: m.group(int(g.group(1))) or "", rep)
    if unit != exp: bad.append(f"{pair.split('=')[0]} -> {unit}")
print(len(rules), "; ".join(bad))
PY2
)"
    [[ "${got}" == "4 " ]] && ok || no "transient units do not collapse (${got})"
fi
# The logging VM ships its own journal with the same rules.
LNIX="${HERE}/../../logging/logging.nix"
if [[ -f "${LNIX}" ]]; then
    unit_rules "${LNIX}" | cmp -s - "${T}/unit-rules" && ok || no "logging.nix and log-shipping.sh collapse units differently"
fi

render_logging_alloy 'bad host' dmz >/dev/null 2>&1 && no "a bad host was accepted" || ok
render_logging_alloy web 'bad;zone' >/dev/null 2>&1 && no "a bad zone was accepted" || ok

# ── the Debian client's guest script ─────────────────────────────────
mkdir -p "${T}/config" "${T}/cred"
echo '{}' > "${T}/config/logging.json"
echo '{"vmname":"site1","kind":"lxc","vmid":631,"zone0":"dmz","integratesWith":["logging:logs"]}' > "${T}/config/site1.json"
echo '{"vmname":"quiet","kind":"lxc","vmid":632}' > "${T}/config/quiet.json"
(
    export CONFIG_DIR="${T}/config" LOG_SHIPPING_CRED_DIR="${T}/cred"
    log_shipping_sync_logging() { :; }
    _ls_guest_root() { cat > "${T}/script-$1.sh"; }
    apply_log_shipping_debian lxc:tappaas2:631 site1
    apply_log_shipping_debian lxc:tappaas2:632 quiet
)
S="${T}/script-lxc:tappaas2:631.sh"
[[ -s "${S}" ]] && bash -n "${S}" && ok || no "the install script is missing or does not parse"
pw="$(cat "${T}/cred/site1" 2>/dev/null)"
[[ ${#pw} -eq 32 ]] && ok || no "no 32-character push secret was made"
grep -qF "${pw}" "${S}" && no "the push secret is in the script in clear" || ok
dec() { grep "^put $1 " "${S}" | sed "s/^put [^ ]* [0-7]* '//; s/'\$//" | base64 -d; }
[[ "$(dec /etc/secrets/tappaas-logging-push)" == "${pw}" ]] && ok || no "the secret file does not decode to the secret"
dec /etc/alloy/config.alloy | grep -c 'host = "site1"' >/dev/null && ok || no "config.alloy is not site1's"
dec /etc/apt/keyrings/tappaas-grafana.asc | head -1 | grep -c 'BEGIN PGP PUBLIC KEY BLOCK' >/dev/null && ok || no "the Grafana key is not shipped"
grep -q "alloy=${LOG_SHIPPING_ALLOY_DEB}" "${S}" && grep -q 'apt-mark hold alloy' "${S}" && ok || no "Alloy is not pinned and held"
grep -q '\.tappaas-managed' "${S}" && ok || no "the install does not mark what it owns"
# A module that does not declare logging:logs gets the removal, and only of
# what TAPPaaS installed.
R="${T}/script-lxc:tappaas2:632.sh"
grep -q 'apt-get purge' "${R}" && grep -q '\[ -f /etc/alloy/.tappaas-managed \] || exit 0' "${R}" && ok \
    || no "an undeclared module does not get the guarded removal"

# ── syslog senders (ADR-039 D9) ──────────────────────────────────────
echo '{"moduleSource":"/x/src/foundation/pvehost"}' > "${T}/config/tappaas1.json"
echo '{"vmname":"network","moduleSource":"/x/src/foundation/network/"}' > "${T}/config/network.json"
echo '{"vmname":"network","location":"/x/src/foundation/network","firewallType":"pfsense"}' > "${T}/config/pf.json"
echo '{"vmname":"logging","zone0":"mgmt"}' > "${T}/config/logging.json"
kinds="$(CONFIG_DIR="${T}/config"; for m in tappaas1 network pf site1; do printf '%s=%s ' "$m" "$(CONFIG_DIR="${T}/config" log_shipping_syslog_kind "$m")"; done)"
[[ "${kinds}" == "tappaas1=node network=opnsense pf= site1= " ]] && ok || no "syslog kinds: ${kinds}"
conf="$(CONFIG_DIR="${T}/config" _ls_rsyslog_conf "$(CONFIG_DIR="${T}/config" _ls_syslog_target)")"
grep -q 'target="logging.mgmt.internal"' <<<"${conf}" && grep -q 'port="1515"' <<<"${conf}" && ok || no "the rsyslog forwarder does not name logging:1515"
apply_log_shipping_node 'bad;node' >/dev/null 2>&1 && no "a bad node name was accepted" || ok

_ls_guest_root 'lxc:tappaas2:63x;rm' </dev/null >/dev/null 2>&1 && no "a bad transport was accepted" || ok
_ls_guest_root 'ftp:host' </dev/null >/dev/null 2>&1 && no "an unknown transport was accepted" || ok

# ── TLS (#787): the TLS ports once logging serves them, the plain ones until then ──
[[ "$(_LS_TLS=1 log_shipping_push_url)" == "https://logging.mgmt.internal:3111/loki/api/v1/push" ]] && ok || no "TLS ready: push to :3111"
[[ "$(_LS_TLS=1 log_shipping_query_url)" == "https://logging.mgmt.internal:3110" ]] && ok || no "TLS ready: query :3110"
[[ "$(_LS_TLS=0 log_shipping_push_url)" == "http://logging.mgmt.internal:3101/loki/api/v1/push" ]] && ok || no "TLS not ready: push stays on :3101"
[[ "$(_LS_TLS=1 LOG_SHIPPING_PUSH_URL=http://x:1/p log_shipping_push_url)" == "http://x:1/p" ]] && ok || no "an override wins"
_ls_rsyslog_conf logging.mgmt.internal tls | grep -c 'port="6515"' >/dev/null && _ls_rsyslog_conf logging.mgmt.internal tls | grep -c 'StreamDriverPermittedPeers="logging.mgmt.internal"' >/dev/null && ok || no "a node's TLS forwarder: :6515, logging's name checked"
_ls_rsyslog_conf logging.mgmt.internal | grep -c 'port="1515"' >/dev/null && ! _ls_rsyslog_conf logging.mgmt.internal | grep -c StreamDriver >/dev/null && ok || no "…and the plain one unchanged"
_LS_TLS=1 render_logging_alloy web dmz "x" | grep -c 'url = "https://logging.mgmt.internal:3111/loki/api/v1/push"' >/dev/null && ok || no "the rendered client pushes over TLS once it is ready"

# ── the firewall's security log sources (ADR-050 D2) ──────────────────
R="$(render_opnsense_security_syslog)"
grep -q 'base-dir("/var/log/caddy/access")' <<<"${R}" && grep -q 'program-override("caddy-access")' <<<"${R}" && ok || no "Caddy's access logs are not read"
grep -q 'file("/var/log/crowdsec/crowdsec.log"' <<<"${R}" && grep -q 'program-override("crowdsec")' <<<"${R}" && ok || no "CrowdSec's log is not read"
[[ "$(grep -c 'read-old-records(no)' <<<"${R}")" -eq 2 ]] && ok || no "old lines would be read again at a start"
grep -q 'unix-dgram("/var/run/log"' <<<"${R}" && ! grep -q 'destination(d_[0-9a-f]' <<<"${R}" && ok || no "the lines do not go back to the syslog socket, or name OPNsense's destination"
[[ "$(grep -c 'default-priority(info)' <<<"${R}")" -eq 2 ]] && ok || no "the lines are not info (the firewall's own system log would keep them)"
[[ "$(tr -cd '{' <<<"${R}" | wc -c)" -eq "$(tr -cd '}' <<<"${R}" | wc -c)" ]] && ok || no "the syslog-ng file's braces do not balance"
# What goes to the firewall: a script for sh, the file checked before it is installed.
cat > "${T}/fwssh" <<'SSH'
#!/usr/bin/env bash
cat > "${FWSSH_OUT}"
SSH
chmod +x "${T}/fwssh"
FWSSH_OUT="${T}/fw-on.sh" LOG_SHIPPING_FIREWALL_SSH="${T}/fwssh" _ls_opnsense_security_files on && ok || no "on: the firewall call failed"
grep -q "^cat > \"\$t\" <<'TAPPAAS_CONF'" "${T}/fw-on.sh" && grep -q 'syslog-ng --syntax-only' "${T}/fw-on.sh" && ok || no "on: the file is not checked before it is installed"
[[ "$(grep -n 'syntax-only' "${T}/fw-on.sh" | cut -d: -f1)" -lt "$(grep -n 'install -m 0644' "${T}/fw-on.sh" | cut -d: -f1)" ]] && ok || no "on: installed before the check"
FWSSH_OUT="${T}/fw-off.sh" LOG_SHIPPING_FIREWALL_SSH="${T}/fwssh" _ls_opnsense_security_files off && grep -q 'rm -f "$f"' "${T}/fw-off.sh" \
    && grep -q '^f=/usr/local/etc/syslog-ng.conf.d/tappaas-security.conf$' "${T}/fw-off.sh" && ok || no "off: the file is not removed"
# The script runs as written under sh (a stand-in for syslog-ng that accepts).
mkdir -p "${T}/fwbin" "${T}/fwroot"
printf '#!/bin/sh\nexit 0\n' > "${T}/fwbin/syslog-ng"; chmod +x "${T}/fwbin/syslog-ng"
sed -e "s#^f=.*#f=${T}/fwroot/tappaas-security.conf#" -e "s#/usr/local/etc/syslog-ng.conf#${T}/fwroot/main.conf#" "${T}/fw-on.sh" > "${T}/fw-run.sh"
echo '@version:4.12' > "${T}/fwroot/main.conf"
PATH="${T}/fwbin:${PATH}" sh "${T}/fw-run.sh" && cmp -s <(render_opnsense_security_syslog) "${T}/fwroot/tappaas-security.conf" && ok || no "the script does not install the file"
printf '#!/bin/sh\nexit 1\n' > "${T}/fwbin/syslog-ng"; rm -f "${T}/fwroot/tappaas-security.conf"
PATH="${T}/fwbin:${PATH}" sh "${T}/fw-run.sh"; [[ $? -eq 3 && ! -e "${T}/fwroot/tappaas-security.conf" ]] && ok || no "a file syslog-ng refuses is installed"

# ── the hardening of a built NixOS system (ADR-050 D6) ────────────────
S="${T}/sys"; mkdir -p "${S}/etc/ssh" "${S}/etc/systemd/system"
printf 'UsePAM yes\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin no\n' > "${S}/etc/ssh/sshd_config"
touch "${S}/etc/systemd/system/firewall.service"
[[ -z "$(nixos_hardening_findings "${S}")" ]] && ok || no "a hardened system has findings: $(nixos_hardening_findings "${S}")"
printf 'PasswordAuthentication yes\nKbdInteractiveAuthentication yes\nPermitRootLogin yes\n' > "${S}/etc/ssh/sshd_config"
[[ "$(nixos_hardening_findings "${S}" | wc -l)" -eq 3 ]] && ok || no "password, keyboard-interactive and root logins are not all found"
printf 'PermitRootLogin prohibit-password\n' > "${S}/etc/ssh/sshd_config"
[[ -z "$(nixos_hardening_findings "${S}")" ]] && ok || no "root by key only is a finding"
rm "${S}/etc/systemd/system/firewall.service"
nixos_hardening_findings "${S}" | grep -c 'firewall is off' >/dev/null && ok || no "a system without a firewall is not found"
touch "${S}/etc/systemd/system/nftables.service"
[[ -z "$(nixos_hardening_findings "${S}")" ]] && ok || no "the nftables firewall is not taken as a firewall"

echo "Results: ${pass} passed, ${fail} failed"
[[ "${fail}" -eq 0 ]]
