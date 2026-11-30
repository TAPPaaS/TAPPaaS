#!/usr/bin/env bash
# stack-deploy.sh — put a Stack manager on its Environment's env-control.
#
# A Stack manager module (kind application, node env-control, stackManager)
# is built on the mothership with tappaas-cicd's TypeScript builder, the same
# one the foundation managers use (build_ts_component), and delivered to
# env-control as a store path, signed with the site's Nix key (ADR-033 D8):
#
#   /var/lib/tappaas/stack/<component>/bin/<component>   → <store path>/bin/<component>
#   /var/lib/tappaas/stack/<component>/descriptor.json   what the Environment Console reads (ADR-054 D7)
#   /var/lib/tappaas/stack/<component>/cmdb-model.json   its classes, when it ships one (D13)
#
# A paid manager comes as a ready binary instead (ADR-054 D8): its own
# release's install.sh fetches it and checks its SHA-256, then hands it to
# stack_binary_deploy, which puts it in a store path of its own and delivers it
# the same way. Before the link moves, env-control checks the checksum again and
# starts the new binary once as the manager's user; if either fails, the link
# stays where it was and the version there keeps running. A ready binary is a
# generic Linux program: env-control's nix-ld lets it start (env-control.nix).
#
# env-control:stackHost has made the folder and the component's user; this
# puts the files in it. The Environment Console's own build goes the same way
# (stack_store_copy, from env-control's update).
#
# Sourced by a Stack manager module's install.sh and update.sh:
#   . "${TAPPAAS_BIN:-/home/tappaas/bin}/stack-deploy.sh"
#   stack_component_deploy "$(pwd)" "$1"      # $1: the module's instance (its config name)
#   stack_binary_deploy "$(pwd)" "$1" <file> <sha256>   # a ready binary, already checked

[[ -n "${_STACK_DEPLOY_LOADED:-}" ]] && return 0 2>/dev/null
_STACK_DEPLOY_LOADED=1

# The instance's env-control host name: its node, in that node's zone.
stack_host_of() {
    local inst="$1" node zone
    node="$(jq -r '.node // ""' "${CONFIG_DIR}/${inst}.json" 2>/dev/null)"
    [[ -n "${node}" ]] || return 1
    zone="$(jq -r '.zone0 // "srv"' "${CONFIG_DIR}/${node}.json" 2>/dev/null)"
    printf '%s.%s.internal\n' "${node}" "${zone:-srv}"
}

# Sign <store path> with the site key and copy it to <host>. Prints why on failure.
stack_store_copy() {
    local host="$1" store="$2" nsk="${TAPPAAS_BIN:-/home/tappaas/bin}/nix-site-key.sh" err
    [[ "${store}" =~ ^/nix/store/[a-z0-9]{32}-[^/]+$ ]] || { echo "not a store path: ${store}" >&2; return 1; }
    [[ -r "${nsk}" ]] && . "${nsk}"
    if ! declare -F nix_site_key_sign >/dev/null 2>&1 || ! nix_site_key_ensure || ! nix_site_key_sign "${store}"; then
        echo "could not sign ${store} with the site's Nix key" >&2
        return 1
    fi
    err="$(nix copy --to "ssh-ng://tappaas@${host}" "${store}" 2>&1 >/dev/null)" \
        || { echo "could not copy ${store} to ${host}: ${err##*$'\n'}" >&2; return 1; }
}

# The module's stackManager facts, from its config: sets _SD_COMP _SD_ROLE
# _SD_STACK _SD_VERSION _SD_REPO _SD_HOST. Arguments: <module dir> <instance>.
_stack_facts() {
    local dir="$1" inst="$2" cfg
    cfg="${CONFIG_DIR}/${inst}.json"
    _SD_COMP="$(jq -r '.stackManager.component // empty' "${cfg}")"
    [[ -n "${_SD_COMP}" ]] || { error "  ${inst} declares no stackManager.component"; return 1; }
    _SD_ROLE="$(jq -r '.stackManager.role // "manager"' "${cfg}")"
    _SD_STACK="$(jq -r '.stack // ""' "${cfg}")"
    _SD_VERSION="$(jq -r '.version // ""' "${cfg}")"
    # The repository the module came from, as the catalogue resolves it.
    _SD_REPO="$("${TAPPAAS_BIN:-/home/tappaas/bin}/resolve-module.sh" "$(basename "${dir}")" --config-dir "${CONFIG_DIR}" --field repo 2>/dev/null || true)"
    _SD_HOST="$(stack_host_of "${inst}")" || { error "  ${inst} names no env-control host"; return 1; }
}

# Link the delivered store path, write the descriptor and model, start the
# sweep. Arguments: <module dir> <store path> [<descriptor additions as JSON>
# [<commands run on env-control first, under set -e>]]. Uses the _SD_* facts.
_stack_place() {
    local dir="$1" store="$2" extra="${3:-}" first="${4:-}" model="" rules="" comp="${_SD_COMP}" host="${_SD_HOST}"
    [[ -n "${extra}" ]] || extra='{}'
    [[ -f "${dir}/cmdb-model.json" ]] && model="cmdb-model.json"
    # Its rule set, data beside its model (ADR-055 D1, D13).
    [[ -f "${dir}/stack-rules.json" ]] && rules="stack-rules.json"
    local d="/var/lib/tappaas/stack/${comp}" desc
    desc="$(jq -cn --arg c "${comp}" --arg r "${_SD_ROLE}" --arg m "$(basename "${dir}")" --arg s "${_SD_STACK}" \
        --arg v "${_SD_VERSION}" --arg repo "${_SD_REPO}" --arg model "${model}" --arg rules "${rules}" --argjson extra "${extra}" \
        '{descriptor: 1, component: $c, role: $r, module: $m, stack: $s, version: $v,
          repository: (if $repo == "" then null else $repo end), bin: ("bin/" + $c)}
         + (if $model == "" then {} else {cmdbModel: $model} end)
         + (if $rules == "" then {} else {rules: $rules} end) + $extra')"
    ssh -o BatchMode=yes "tappaas@${host}" "set -e
${first}mkdir -p '${d}/bin'
ln -sfn '${store}/bin/${comp}' '${d}/bin/${comp}'
sudo nix-store --add-root '/nix/var/nix/gcroots/stack-${comp}' -r '${store}' >/dev/null
printf '%s\\n' '${desc}' > '${d}/descriptor.json.new' && mv '${d}/descriptor.json.new' '${d}/descriptor.json'" \
        || { [[ -n "${first}" ]] || error "  could not link ${comp} on ${host}"; return 1; }
    if [[ -n "${model}" ]]; then
        scp -q -o BatchMode=yes "${dir}/cmdb-model.json" "tappaas@${host}:${d}/cmdb-model.json" \
            || { error "  could not put ${comp}'s CMDB model on ${host}"; return 1; }
    fi
    if [[ -n "${rules}" ]]; then
        scp -q -o BatchMode=yes "${dir}/stack-rules.json" "tappaas@${host}:${d}/stack-rules.json" \
            || { error "  could not put ${comp}'s rules on ${host}"; return 1; }
    else
        ssh -o BatchMode=yes "tappaas@${host}" "rm -f '${d}/stack-rules.json'" 2>/dev/null || true
    fi
    # Discovery from the first install (ADR-054 D13): the Environment's sweep
    # runs now, in the background, not only at night.
    ssh -o BatchMode=yes "tappaas@${host}" "sudo systemctl start --no-block env-stack-sweep.service" 2>/dev/null \
        || warn "  ${host%%.*} has no sweep yet: ${comp} reports to the Environment CMDB after env-control's next update"
    info "  ${GN}✓${CL} ${comp} ${_SD_VERSION} is on ${host%%.*}"
}

# Build the module's component, deliver it, and write its descriptor and model.
# Arguments: <module dir> <instance>.
stack_component_deploy() {
    local dir="$1" inst="$2" store
    _stack_facts "${dir}" "${inst}" || return 1
    store="$(build_ts_component "${dir}" "${_SD_COMP}" "${_SD_ROLE}")" || { error "  ${_SD_COMP} did not build"; return 1; }
    stack_store_copy "${_SD_HOST}" "${store}" || { error "  ${_SD_COMP} could not be delivered to ${_SD_HOST}"; return 1; }
    _stack_place "${dir}" "${store}"
}

# Deliver a ready binary as the module's component (ADR-054 D8): the module's
# own install.sh has fetched it and checked it against its release. Arguments:
# <module dir> <instance> <file> <sha256>. The file goes into a store path
# <component>-<version> (bin/<component>), is copied to env-control as a built
# manager is, and replaces the one there only once env-control has found the
# same SHA-256 and the manager's user has started it (--help --json). A
# failure leaves the version there running.
stack_binary_deploy() {
    local dir="$1" inst="$2" file="$3" sha="$4" got tmp store
    [[ "${sha}" =~ ^[0-9a-f]{64}$ ]] || { error "  no SHA-256 given for the binary"; return 1; }
    [[ -f "${file}" ]] || { error "  ${file} is not there"; return 1; }
    got="$(sha256sum "${file}" | cut -d' ' -f1)"
    [[ "${got}" == "${sha}" ]] || { error "  the binary does not match its SHA-256: nothing was delivered"; return 1; }
    _stack_facts "${dir}" "${inst}" || return 1
    # The version is the one the release names beside the binary, not what the
    # site's config said before this install.
    local v; v="$(jq -r '.stackManager.binary.version // .version // empty' "${dir}/$(basename "${dir}").json" 2>/dev/null || true)"
    [[ -n "${v}" ]] && _SD_VERSION="${v}"
    local comp="${_SD_COMP}" name="${_SD_COMP}-${_SD_VERSION:-binary}"
    [[ "${name}" =~ ^[A-Za-z0-9+._-]+$ ]] || { error "  ${name} cannot name a store path"; return 1; }
    tmp="$(mktemp -d)"
    mkdir -p "${tmp}/${name}/bin"
    cp "${file}" "${tmp}/${name}/bin/${comp}" && chmod 0555 "${tmp}/${name}/bin/${comp}"
    store="$(nix-store --add "${tmp}/${name}" 2>/dev/null)" || store=""
    rm -rf -- "${tmp}"
    [[ -n "${store}" ]] || { error "  the binary could not be put in the mothership's Nix store"; return 1; }
    nix-store --add-root "${TAPPAAS_GCROOTS:-${HOME}/.tappaas-gcroots}/${comp}" -r "${store}" >/dev/null 2>&1 || true
    stack_store_copy "${_SD_HOST}" "${store}" || { error "  ${comp} could not be delivered to ${_SD_HOST}"; return 1; }
    local new="${store}/bin/${comp}"
    _stack_place "${dir}" "${store}" "$(jq -cn --arg s "${sha}" '{delivery: "binary", sha256: $s}')" \
"[ \"\$(sha256sum '${new}' | cut -d' ' -f1)\" = '${sha}' ] || { echo 'the binary on env-control does not match its SHA-256' >&2; exit 3; }
sudo -n -u '${comp}' -- '${new}' --help --json >/dev/null 2>&1 || { echo 'the new binary does not start on env-control as ${comp} (does env-control take ready binaries?)' >&2; exit 4; }
" || { error "  ${comp} ${_SD_VERSION} was not switched in on ${_SD_HOST%%.*}: the version there keeps running"; return 1; }
}
