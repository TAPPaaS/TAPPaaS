#!/usr/bin/env bash
#
# ci/commit-status.sh — is a commit green on the forge?
#
# Reads the combined commit status Forgejo keeps for <ref> (a sha, a branch, a
# tag), which Woodpecker sets for each pipeline (ci/woodpecker/push/test-fast,
# …/test-slow), prints each context and its state, and exits by the result. The
# rule for landing: fast-forward main only to a commit this says is green.
#
# Usage: ci/commit-status.sh <ref> [--wait] [--require CONTEXT]...
#   --wait              poll every 30 s while a status is pending (at most 20 min)
#   --require CONTEXT   this context must be present (and green); repeatable.
#                       Default: ci/woodpecker/push/test-fast
#
# Environment: FORGE_URL (default https://forgejo.tappaas.org), FORGE_REPO
# (default tappaas/TAPPaaS), FORGE_TOKEN or FORGE_TOKEN_FILE (read access; a
# public repository needs none).
#
# Exit: 0 green · 1 failed or erred · 2 pending (no --wait, or the wait ran out)
#       3 no status for a required context · 4 usage or the forge did not answer

set -uo pipefail

REF=""; WAIT=0; REQUIRE=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --wait) WAIT=1; shift ;;
        --require) REQUIRE+=("${2:?--require needs a context}"); shift 2 ;;
        -h|--help) sed -n '2,/^set -uo/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//; $d'; exit 0 ;;
        -*) echo "commit-status: unknown option $1" >&2; exit 4 ;;
        *) [[ -z "${REF}" ]] || { echo "commit-status: one ref only" >&2; exit 4; }; REF="$1"; shift ;;
    esac
done
[[ -n "${REF}" ]] || { echo "usage: ci/commit-status.sh <ref> [--wait] [--require CONTEXT]..." >&2; exit 4; }
[[ ${#REQUIRE[@]} -gt 0 ]] || REQUIRE=("ci/woodpecker/push/test-fast")
FORGE_URL="${FORGE_URL:-https://forgejo.tappaas.org}"; FORGE_URL="${FORGE_URL%/}"
FORGE_REPO="${FORGE_REPO:-tappaas/TAPPaaS}"
TOKEN="${FORGE_TOKEN:-}"
[[ -z "${TOKEN}" && -n "${FORGE_TOKEN_FILE:-}" && -r "${FORGE_TOKEN_FILE}" ]] && TOKEN="$(tr -d '\r\n' < "${FORGE_TOKEN_FILE}")"

fetch() {
    local auth=()
    [[ -n "${TOKEN}" ]] && auth=(-H "Authorization: token ${TOKEN}")
    curl -fsS --max-time 20 "${auth[@]}" "${FORGE_URL}/api/v1/repos/${FORGE_REPO}/commits/${REF}/status"
}

deadline=$(( $(date +%s) + 1200 ))
while :; do
    if ! j="$(fetch 2>/dev/null)"; then
        echo "commit-status: ${FORGE_URL} did not answer for ${FORGE_REPO}@${REF}" >&2
        exit 4
    fi
    sha="$(jq -r '.sha // empty' <<<"${j}")"
    verdict=green
    for ctx in "${REQUIRE[@]}"; do
        # Forgejo names the field `status` (Gitea's API); `state` read as well.
        st="$(jq -r --arg c "${ctx}" '[.statuses[]? | select(.context == $c)][0] | (.status // .state // "") ' <<<"${j}")"
        case "${st}" in
            success) ;;
            pending|"warning") [[ "${verdict}" == green ]] && verdict=pending ;;
            "") verdict=missing; break ;;
            *) verdict=failed; break ;;
        esac
    done
    if [[ "${verdict}" != pending || ${WAIT} -eq 0 || $(date +%s) -ge ${deadline} ]]; then break; fi
    sleep 30
done

echo "${FORGE_REPO}@${REF} (${sha:0:9}):"
jq -r '.statuses[]? | "  \(.status // .state)\t\(.context)\t\(.target_url // "")"' <<<"${j}"
case "${verdict}" in
    green)   echo "green"; exit 0 ;;
    pending) echo "pending"; exit 2 ;;
    missing) echo "no status for a required context (${REQUIRE[*]}) — has the pipeline run?"; exit 3 ;;
    *)       echo "NOT green"; exit 1 ;;
esac
