# shellcheck shell=bash
# TAPPaaS Vikunja — what vikunja's services share (sourced, not run)
#
#   vsvc_init <consuming-module>   CONSUMING_*, PROVIDER_*, VIKUNJA_HOST, VIKUNJA_API
#   vsvc_wait                      Vikunja's API answers (180 s)
#   vikunja_run / consumer_run     bash -s on Vikunja's / the consumer's VM
#
# Expects common-install-routines.sh to be sourced first.

# shellcheck disable=SC2034 # read by the service scripts that source this
VSVC_USER="tasks-reader"
VSVC_SSH_OPTS=(-o StrictHostKeyChecking=accept-new -o LogLevel=ERROR -o ConnectTimeout=10 -o BatchMode=yes)

vsvc_init() {
    CONSUMING_MODULE="$1"
    CONSUMING_JSON="${CONFIG_DIR}/${CONSUMING_MODULE}.json"
    [[ -f "${CONSUMING_JSON}" ]] || die "consuming module config not found: ${CONSUMING_JSON}"
    CONSUMING_VMNAME="$(jq -r '.vmname' "${CONSUMING_JSON}")"
    CONSUMING_ZONE="$(jq -r '.zone0' "${CONSUMING_JSON}")"
    CONSUMING_ENV="$(jq -r '.environment // ""' "${CONSUMING_JSON}")"
    CONSUMING_HOST="${CONSUMING_VMNAME}.${CONSUMING_ZONE}.internal"
    PROVIDER_MODULE="$(resolve_provider_module "vikunja" "${CONSUMING_ENV}")"
    PROVIDER_JSON="${CONFIG_DIR}/${PROVIDER_MODULE}.json"
    [[ -f "${PROVIDER_JSON}" ]] || die "vikunja provider config not found: ${PROVIDER_JSON} (is ${PROVIDER_MODULE} installed?)"
    VIKUNJA_HOST="$(jq -r '.vmname' "${PROVIDER_JSON}").$(jq -r '.zone0' "${PROVIDER_JSON}").internal"
    VIKUNJA_API="http://${VIKUNJA_HOST}:3456/api/v1"
}

vikunja_run() { ssh "${VSVC_SSH_OPTS[@]}" "tappaas@${VIKUNJA_HOST}" 'bash -s' "$@"; }
consumer_run() { ssh "${VSVC_SSH_OPTS[@]}" "tappaas@${CONSUMING_HOST}" 'bash -s' "$@"; }

vsvc_wait() {
    local _i
    for _i in $(seq 1 36); do
        curl -sf --max-time 5 "${VIKUNJA_API}/info" >/dev/null && return 0
        sleep 5
    done
    die "Vikunja's API at ${VIKUNJA_API} did not answer within 180s"
}
