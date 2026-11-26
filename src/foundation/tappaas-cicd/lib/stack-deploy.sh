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
# env-control:stackHost has made the folder and the component's user; this
# puts the files in it. The Environment Console's own build goes the same way
# (stack_store_copy, from env-control's update).
#
# Sourced by a Stack manager module's install.sh and update.sh:
#   . "${TAPPAAS_BIN:-/home/tappaas/bin}/stack-deploy.sh"
#   stack_component_deploy "$(pwd)" "$1"      # $1: the module's instance (its config name)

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

# Build the module's component, deliver it, and write its descriptor and model.
# Arguments: <module dir> <instance>.
stack_component_deploy() {
    local dir="$1" inst="$2" cfg comp role stack version repo host store model=""
    cfg="${CONFIG_DIR}/${inst}.json"
    comp="$(jq -r '.stackManager.component // empty' "${cfg}")"
    [[ -n "${comp}" ]] || { error "  ${inst} declares no stackManager.component"; return 1; }
    role="$(jq -r '.stackManager.role // "manager"' "${cfg}")"
    stack="$(jq -r '.stack // ""' "${cfg}")"
    version="$(jq -r '.version // ""' "${cfg}")"
    # The repository the module came from, as the catalogue resolves it.
    repo="$("${TAPPAAS_BIN:-/home/tappaas/bin}/resolve-module.sh" "$(basename "${dir}")" --config-dir "${CONFIG_DIR}" --field repo 2>/dev/null || true)"
    host="$(stack_host_of "${inst}")" || { error "  ${inst} names no env-control host"; return 1; }

    store="$(build_ts_component "${dir}" "${comp}" "${role}")" || { error "  ${comp} did not build"; return 1; }
    stack_store_copy "${host}" "${store}" || { error "  ${comp} could not be delivered to ${host}"; return 1; }

    [[ -f "${dir}/cmdb-model.json" ]] && model="cmdb-model.json"
    local d="/var/lib/tappaas/stack/${comp}" desc
    desc="$(jq -cn --arg c "${comp}" --arg r "${role}" --arg m "$(basename "${dir}")" --arg s "${stack}" \
        --arg v "${version}" --arg repo "${repo}" --arg model "${model}" \
        '{descriptor: 1, component: $c, role: $r, module: $m, stack: $s, version: $v,
          repository: (if $repo == "" then null else $repo end), bin: ("bin/" + $c)}
         + (if $model == "" then {} else {cmdbModel: $model} end)')"
    ssh -o BatchMode=yes "tappaas@${host}" "set -e
mkdir -p '${d}/bin'
ln -sfn '${store}/bin/${comp}' '${d}/bin/${comp}'
sudo nix-store --add-root '/nix/var/nix/gcroots/stack-${comp}' -r '${store}' >/dev/null
printf '%s\\n' '${desc}' > '${d}/descriptor.json.new' && mv '${d}/descriptor.json.new' '${d}/descriptor.json'" \
        || { error "  could not link ${comp} on ${host}"; return 1; }
    if [[ -n "${model}" ]]; then
        scp -q -o BatchMode=yes "${dir}/cmdb-model.json" "tappaas@${host}:${d}/cmdb-model.json" \
            || { error "  could not put ${comp}'s CMDB model on ${host}"; return 1; }
    fi
    # Discovery from the first install (ADR-054 D13): the Environment's sweep
    # runs now, in the background, not only at night.
    ssh -o BatchMode=yes "tappaas@${host}" "sudo systemctl start --no-block env-stack-sweep.service" 2>/dev/null \
        || warn "  ${host%%.*} has no sweep yet: ${comp} reports to the Environment CMDB after env-control's next update"
    info "  ${GN}✓${CL} ${comp} ${version} is on ${host%%.*}"
}
