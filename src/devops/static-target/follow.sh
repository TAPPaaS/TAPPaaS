#!/usr/bin/env bash
# follow.sh — static-target's one pass: take the newest build of the line it
# follows from the project's builds repository, install it, test it, and say
# so on the commit. Run by static-target-follow.service (a timer, and at once
# after the Stack manager configures it), as root; the build's own test runs
# as static-target-test, which cannot read the tokens.
#
# The builds repository (Artifact Keeper, generic) holds, per line:
#   <line>/latest            the newest build's commit (hex), one line
#   <line>/<commit>.tar.gz   that build: the site's files; test/staging, if the
#                            build has one, is run against the installed site
#
# settings.json (written by configure.sh, 0600): repository, line, store,
# artifactUrl, artifactToken, forgeUrl, forgeToken, hold, siteUrl.
# state.json: what runs, what was tested and how it went (read by configure.sh show).
set -uo pipefail
STATE="${STATIC_TARGET_STATE:-/var/lib/static-target}"
S="${STATE}/settings.json"
RUNAS="${STATIC_TARGET_TEST_USER:-static-target-test}"
log() { echo "static-target: $*"; }
[[ -r "${S}" ]] || { log "not configured yet: the Stack manager's target add gives it what to follow"; exit 0; }
get() { jq -r "$1 // empty" "${S}"; }
repo="$(get .repository)" line="$(get .line)" store="$(get .store)" ak="$(get .artifactUrl)" akt="$(get .artifactToken)"
forge="$(get .forgeUrl)" ft="$(get .forgeToken)" hold="$(get .hold)" site="$(get .siteUrl)"
site="${site:-http://127.0.0.1:8080}"
current="$(cat "${STATE}/current-commit" 2>/dev/null || true)"
previous="$(cat "${STATE}/previous-commit" 2>/dev/null || true)"

state() { # state <newest> <waiting> <result> <note>
  jq -n --arg l "${line}" --arg r "$(cat "${STATE}/current-commit" 2>/dev/null || true)" --arg p "$(cat "${STATE}/previous-commit" 2>/dev/null || true)" \
    --arg n "$1" --argjson w "$2" --arg res "$3" --arg note "$4" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    'def v: if . == "" then null else . end; {line: $l, running: ($r | v), previous: ($p | v), newest: ($n | v), waiting: $w, result: ($res | v), note: $note, at: $at}' \
    > "${STATE}/state.json.new" && mv "${STATE}/state.json.new" "${STATE}/state.json"
}
status() { # status <commit> <pending|success|failure|error> <description>
  [[ -n "${forge}" && -n "${ft}" && -n "${repo}" ]] || return 0
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 30 -X POST -H "Authorization: token ${ft}" -H 'Content-Type: application/json' \
    --data "$(jq -cn --arg s "$2" --arg d "$3" --arg t "${site}" '{state: $s, context: "staging", description: $d, target_url: $t}')" \
    "${forge%/}/api/v1/repos/${repo}/statuses/$1")" || code=000
  [[ "${code}" == 2* ]] || log "the forge did not take the status of $1 (HTTP ${code})"
}

newest="$(curl -fsS --max-time 30 -H "Authorization: Bearer ${akt}" "${ak%/}/general/${store}/${line}/latest" 2>/dev/null | tr -d '[:space:]')" || newest=""
if [[ ! "${newest}" =~ ^[0-9a-f]{7,64}$ ]]; then
  log "no build of ${line} in ${store} yet"
  state "" false "" "no build of ${line} in ${store} yet"
  exit 0
fi
[[ "${newest}" == "${current}" ]] && exit 0
if [[ "${hold}" == true && "$(cat "${STATE}/approved" 2>/dev/null)" != "${newest}" ]]; then
  log "${newest} waits for an operator"
  state "${newest}" true "" "a newer build waits for an operator"
  exit 0
fi

# Install: unpack beside the others, then switch the link in one rename.
tmp="$(mktemp -d "${STATE}/tmp.XXXXXX")"
trap 'rm -rf "${tmp}"' EXIT
if ! curl -fsS --max-time 600 -H "Authorization: Bearer ${akt}" -o "${tmp}/build.tar.gz" "${ak%/}/general/${store}/${line}/${newest}.tar.gz"; then
  log "could not download ${newest}"
  state "${newest}" false "error" "could not download ${newest}"
  exit 1
fi
rel="${STATE}/releases/${newest}"
rm -rf "${rel}"; mkdir -p "${rel}"
if ! tar -xzf "${tmp}/build.tar.gz" -C "${rel}" --no-same-owner --no-same-permissions 2>"${tmp}/tar.err"; then
  rm -rf "${rel}"
  log "${newest} is not a build: $(head -c 200 "${tmp}/tar.err")"
  status "${newest}" error "the build could not be unpacked"
  state "${newest}" false "error" "the build could not be unpacked"
  exit 1
fi
chmod -R a+rX "${rel}"
ln -sfn "releases/${newest}" "${STATE}/current.new" && mv -T "${STATE}/current.new" "${STATE}/current"
[[ -n "${current}" ]] && echo "${current}" > "${STATE}/previous-commit"
echo "${newest}" > "${STATE}/current-commit"
log "installed ${newest} of ${line}"

# Test it against itself, as a user that cannot read the tokens.
status "${newest}" pending "installed; testing"
result=success desc="installed; the build has no test/staging"
if [[ -f "${rel}/test/staging" ]]; then
  if [[ "${RUNAS}" == "-" ]]; then run=(env); else run=(runuser -u "${RUNAS}" -- env); fi
  if (cd "${rel}" && timeout 600 "${run[@]}" SITE_URL="${site}" bash ./test/staging) > "${tmp}/test.out" 2>&1; then desc="installed and tested"
  else result=failure desc="installed; its tests failed"; fi
  tail -20 "${tmp}/test.out" | sed 's/^/  test: /'
fi
status "${newest}" "${result}" "${desc}"
state "${newest}" false "${result}" "${desc}"

# Keep what runs and the one before it, to go back to.
keep="$(cat "${STATE}/previous-commit" 2>/dev/null || true)"
for d in "${STATE}"/releases/*; do
  b="$(basename "${d}")"; [[ "${b}" == "${newest}" || "${b}" == "${keep}" ]] || rm -rf "${d}"
done
[[ "${result}" == success ]]
