#!/usr/bin/env bash
# stack-credentials.sh — hand Stack managers their modules' credentials.
#
# A Stack manager (a module with `stackManager`) runs on its Environment's
# env-control and reaches the modules it manages with a credential each module
# issues for it (a module with `stackCredential` and a stack-credential.sh
# hook). module-manager runs the hook here, on the mothership, and passes the
# credential straight to env-control:
#
#   /var/lib/tappaas/stack/<component>/credentials/<instance>.json   (0700 dir, 0600 file)
#
# owned by the manager's own user (<component>, made by env-control:stackHost),
# so no other manager on the same env-control can read it. Managers never run
# as tappaas, which has sudo there.
#
# The mothership keeps no copy: the credential lives in a shell variable for as
# long as the copy takes. Deleting the manager revokes its credential at every
# module; deleting a module revokes its credential at every manager and removes
# the file. A manager manages exactly the modules it holds a file for.
#
# The hook's contract (a module's stack-credential.sh, run from its directory):
#   stack-credential.sh issue  <instance> <component>   prints the credential as JSON on stdout:
#       {"credential": 1, "instance": "...", "kind": "api-key"|"ssh-user", ...}
#   stack-credential.sh revoke <instance> <component>   removes it at the module; idempotent
#
# A credential may carry parts the manager reads as files of their own:
#   "parts": {"write": {"credential": 1, "instance": "...", "purpose": "write", ...}}
# goes to credentials/<instance>-write.json beside <instance>.json (only the
# part names in _SC_PARTS); a part no longer issued has its file removed.
# A module whose stackCredential says "replaces": true makes its issue replace
# an earlier credential itself, new before old: reissue then skips the revoke.
#
# Sourced by install-module.sh and delete-module.sh; also a CLI:
#   stack-credentials.sh reissue <env-control-instance>   revoke and issue every
#       credential of every manager on that host (after env-control is rebuilt)
#
# Environment: CONFIG_DIR; STACK_CRED_SSH replaces ssh (tests).

[[ -n "${_STACK_CREDENTIALS_LOADED:-}" ]] && return 0 2>/dev/null
_STACK_CREDENTIALS_LOADED=1

# The parts a credential may carry, each handed over as <instance>-<part>.json.
_SC_PARTS="write"

# The module an instance is of: the last part of its moduleSource, else its name.
_sc_module_name() {
    local n
    n="$(jq -r '(.moduleSource // .location // "") | rtrimstr("/") | split("/") | last // ""' \
        "${CONFIG_DIR}/$1.json" 2>/dev/null || true)"
    printf '%s\n' "${n:-$1}"
}

_sc_env() { jq -r '.environment // ""' "${CONFIG_DIR}/$1.json" 2>/dev/null || true; }

# Every deployed manager in <instance>'s Environment that manages its module.
stack_managers_of() {
    local inst="$1" mod env f
    mod="$(_sc_module_name "${inst}")"; env="$(_sc_env "${inst}")"
    for f in "${CONFIG_DIR}"/*.json; do
        [[ -f "${f}" ]] || continue
        jq -e --arg m "${mod}" --arg e "${env}" \
            '(.environment // "") == $e and ((.stackManager.manages // []) | index($m) != null)' \
            "${f}" >/dev/null 2>&1 && basename "${f}" .json
    done
    return 0
}

# Every deployed module in <manager>'s Environment that it manages and that
# offers a credential.
stack_managed_by() {
    local mgr="$1" env f m
    env="$(_sc_env "${mgr}")"
    local manages
    manages="$(jq -r '(.stackManager.manages // [])[]' "${CONFIG_DIR}/${mgr}.json" 2>/dev/null || true)"
    [[ -n "${manages}" ]] || return 0
    for f in "${CONFIG_DIR}"/*.json; do
        [[ -f "${f}" ]] || continue
        jq -e --arg e "${env}" '(.environment // "") == $e and (.stackCredential | type) == "object"' \
            "${f}" >/dev/null 2>&1 || continue
        m="$(_sc_module_name "$(basename "${f}" .json)")"
        grep -qxF -- "${m}" <<<"${manages}" && basename "${f}" .json
    done
    return 0
}

# ssh to a manager's env-control host, and the directory its credentials go in.
_sc_host() {
    local host zone
    host="$(jq -r '.node // ""' "${CONFIG_DIR}/$1.json" 2>/dev/null)"
    zone="$(jq -r '.zone0 // "srv"' "${CONFIG_DIR}/${host}.json" 2>/dev/null)"
    printf '%s.%s.internal\n' "${host}" "${zone:-srv}"
}
_sc_component() {
    local c
    c="$(jq -r '.stackManager.component // ""' "${CONFIG_DIR}/$1.json" 2>/dev/null)"
    printf '%s\n' "${c:-$(_sc_module_name "$1")}"
}
_sc_ssh() {
    local host="$1"; shift
    ${STACK_CRED_SSH:-ssh} -o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o BatchMode=yes \
        "tappaas@${host}" "$@"
}

# The module's hook, run from its directory. Arguments: <instance> issue|revoke <component>.
_sc_hook() {
    local inst="$1" verb="$2" comp="$3" dir
    dir="$(get_module_dir "${inst}" 2>/dev/null)" || { error "  ${inst}: its module directory is not found — no credential"; return 1; }
    [[ -x "${dir}/stack-credential.sh" ]] \
        || { error "  ${inst} declares stackCredential but has no stack-credential.sh"; return 1; }
    # stdin is the caller's module list: a hook's ssh must not read it
    ( cd "${dir}" && ./stack-credential.sh "${verb}" "${inst}" "${comp}" ) </dev/null
}

# One file into the manager's credentials/ on env-control, from stdin, written
# as the manager's user; <extra> is more shell run after it (stale parts removed).
_sc_put() {
    local host="$1" comp="$2" dir="$3" file="$4" extra="${5:-}"
    _sc_ssh "${host}" \
        "id -u '${comp}' >/dev/null && sudo install -d -m 0700 -o '${comp}' -g '${comp}' '${dir}' && sudo -u '${comp}' sh -c \"umask 077 && cat > '${dir}/${file}.new' && mv '${dir}/${file}.new' '${dir}/${file}'\"${extra}"
}

# Issue <instance>'s credential for <manager> and put it on env-control.
stack_credential_issue() {
    local inst="$1" mgr="$2" comp host cred dir p part names="" stale=""
    comp="$(_sc_component "${mgr}")"; host="$(_sc_host "${mgr}")"
    dir="/var/lib/tappaas/stack/${comp}/credentials"
    cred="$(_sc_hook "${inst}" issue "${comp}")" || { error "  ${inst}: issuing a credential for ${comp} failed"; return 1; }
    if ! jq -e --arg i "${inst}" '.credential == 1 and .instance == $i and (.kind | type) == "string"' <<<"${cred}" >/dev/null 2>&1; then
        cred=""
        error "  ${inst}: stack-credential.sh issue did not print a credential for ${inst}"
        return 1
    fi
    # Its parts: only known names, each a credential of this instance with a purpose.
    names="$(jq -r '(.parts // {}) | if type == "object" then keys[] else "(not an object)" end' <<<"${cred}" | tr -c 'a-z\n' '_')"
    for p in ${names}; do
        if ! grep -qxF -- "${p}" <<<"${_SC_PARTS// /$'\n'}" \
            || ! jq -e --arg p "${p}" --arg i "${inst}" '.parts[$p] | .credential == 1 and .instance == $i and (.kind | type) == "string" and (.purpose | type) == "string"' <<<"${cred}" >/dev/null 2>&1; then
            cred=""
            error "  ${inst}: stack-credential.sh issue printed a part '${p}' that is not one — revoking it"
            _sc_hook "${inst}" revoke "${comp}" >/dev/null 2>&1 || true
            return 1
        fi
    done
    for p in ${_SC_PARTS}; do grep -qxF -- "${p}" <<<"${names}" || stale+=" '${dir}/${inst}-${p}.json'"; done
    if jq -c 'del(.parts)' <<<"${cred}" | _sc_put "${host}" "${comp}" "${dir}" "${inst}.json" "${stale:+ && sudo rm -f${stale}}"; then
        info "  ${GN}✓${CL} ${comp} holds a credential for ${inst}"
    else
        cred=""
        error "  ${inst}: the credential could not be put on ${host} — revoking it"
        _sc_hook "${inst}" revoke "${comp}" >/dev/null 2>&1 || true
        return 1
    fi
    for p in ${names}; do
        if jq -c --arg p "${p}" '.parts[$p]' <<<"${cred}" | _sc_put "${host}" "${comp}" "${dir}" "${inst}-${p}.json"; then
            info "  ${GN}✓${CL} ${comp} holds the ${p} part of ${inst}'s credential"
        else
            cred=""
            error "  ${inst}: the ${p} part could not be put on ${host} — revoking the credential"
            _sc_hook "${inst}" revoke "${comp}" >/dev/null 2>&1 || true
            _sc_ssh "${host}" "sudo rm -f '${dir}/${inst}.json'$(for part in ${_SC_PARTS}; do printf " '%s'" "${dir}/${inst}-${part}.json"; done)" </dev/null >/dev/null 2>&1 || true
            return 1
        fi
    done
    cred=""
}

# Revoke <instance>'s credential for <manager> and remove the file on env-control.
stack_credential_revoke() {
    local inst="$1" mgr="$2" comp host rc=0
    comp="$(_sc_component "${mgr}")"; host="$(_sc_host "${mgr}")"
    _sc_hook "${inst}" revoke "${comp}" >/dev/null || { warn "  ${inst}: revoking ${comp}'s credential failed — revoke it at the module"; rc=1; }
    _sc_ssh "${host}" "sudo rm -f '/var/lib/tappaas/stack/${comp}/credentials/${inst}.json'$(for p in ${_SC_PARTS}; do printf " '%s'" "/var/lib/tappaas/stack/${comp}/credentials/${inst}-${p}.json"; done)" </dev/null \
        || { warn "  ${comp}'s credential file for ${inst} could not be removed on ${host}"; rc=1; }
    [[ "${rc}" -eq 0 ]] && info "  ${GN}✓${CL} ${comp} no longer holds a credential for ${inst}"
    return "${rc}"
}

# After <instance> is installed: hand out what it issues, or what it is owed.
# Failures warn; the install stands, and `stack-credentials.sh reissue` retries.
stack_credentials_after_install() {
    local inst="$1" cfg="${CONFIG_DIR}/$1.json" other failed=0
    [[ -f "${cfg}" ]] || return 0
    if jq -e '(.stackManager | type) == "object"' "${cfg}" >/dev/null 2>&1; then
        while IFS= read -r other; do
            [[ -n "${other}" ]] || continue
            stack_credential_issue "${other}" "${inst}" || failed=$((failed + 1))
        done < <(stack_managed_by "${inst}")
    fi
    if jq -e '(.stackCredential | type) == "object"' "${cfg}" >/dev/null 2>&1; then
        while IFS= read -r other; do
            [[ -n "${other}" ]] || continue
            stack_credential_issue "${inst}" "${other}" || failed=$((failed + 1))
        done < <(stack_managers_of "${inst}")
    fi
    [[ "${failed}" -eq 0 ]] || warn "  ${failed} credential(s) not handed over — retry: stack-credentials.sh reissue <env-control instance>"
    return 0
}

# Before <instance> is deleted: take back what it holds, or what it issued.
stack_credentials_before_delete() {
    local inst="$1" cfg="${CONFIG_DIR}/$1.json" other
    [[ -f "${cfg}" ]] || return 0
    if jq -e '(.stackManager | type) == "object"' "${cfg}" >/dev/null 2>&1; then
        while IFS= read -r other; do
            [[ -n "${other}" ]] || continue
            stack_credential_revoke "${other}" "${inst}" || true
        done < <(stack_managed_by "${inst}")
    fi
    if jq -e '(.stackCredential | type) == "object"' "${cfg}" >/dev/null 2>&1; then
        while IFS= read -r other; do
            [[ -n "${other}" ]] || continue
            stack_credential_revoke "${inst}" "${other}" || true
        done < <(stack_managers_of "${inst}")
    fi
    return 0
}

# Every manager on <host>: revoke and issue each credential again.
stack_credentials_reissue() {
    local host="$1" f mgr other failed=0
    for f in "${CONFIG_DIR}"/*.json; do
        [[ -f "${f}" ]] || continue
        jq -e --arg h "${host}" '(.node // "") == $h and (.stackManager | type) == "object"' "${f}" >/dev/null 2>&1 || continue
        mgr="$(basename "${f}" .json)"
        while IFS= read -r other; do
            [[ -n "${other}" ]] || continue
            # A hook whose issue replaces the old credential itself (new first) is not revoked first.
            jq -e '.stackCredential.replaces == true' "${CONFIG_DIR}/${other}.json" >/dev/null 2>&1 \
                || _sc_hook "${other}" revoke "$(_sc_component "${mgr}")" >/dev/null 2>&1 || true
            stack_credential_issue "${other}" "${mgr}" || failed=$((failed + 1))
        done < <(stack_managed_by "${mgr}")
    done
    [[ "${failed}" -eq 0 ]]
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -euo pipefail
    . "${TAPPAAS_BIN:-/home/tappaas/bin}/common-install-routines.sh"
    case "${1:-}" in
        reissue) [[ -n "${2:-}" ]] || die "Usage: stack-credentials.sh reissue <env-control-instance>"
                 stack_credentials_reissue "$2" ;;
        -h|--help|"") sed -n '2,37p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
        *) die "unknown verb: $1 (reissue)" ;;
    esac
fi
