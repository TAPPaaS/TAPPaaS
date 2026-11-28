# shellcheck shell=bash
#
# release/image-hosts.sh — the two places an image release lives, for the
# release scripts (publish-image-release.sh, mirror-image-release.sh,
# sign-image-release.sh). Sourced after lib.sh.
#
#   the artifact repository (Artifact Keeper): uploads through its API, from
#   inside the site, with a token; downloads anonymously from /general/<repo>/
#     AK_URL (https://artifacts.tappaas.org)  AK_REPO (tappaas-images)
#     AK_TOKEN, or AK_TOKEN_FILE
#
#   the GitHub backup: a release per tag in an unmirrored repository
#     GITHUB_REPO (TAPPaaS/images)  GITHUB_TOKEN, or GITHUB_TOKEN_FILE
#     GITHUB_API, GITHUB_UPLOADS, GITHUB_DOWNLOAD (overridable for tests)
#
# Every function says what failed on stderr and returns non-zero; the caller dies.
# Needs curl and jq; H_WORK, a scratch directory, set by the caller.

AK_URL="${AK_URL:-https://artifacts.tappaas.org}"; AK_URL="${AK_URL%/}"
AK_REPO="${AK_REPO:-tappaas-images}"
GITHUB_REPO="${GITHUB_REPO:-TAPPaaS/images}"
GITHUB_API="${GITHUB_API:-https://api.github.com}"
GITHUB_UPLOADS="${GITHUB_UPLOADS:-https://uploads.github.com}"
GITHUB_DOWNLOAD="${GITHUB_DOWNLOAD:-https://github.com}"

# token_from <VAR> — the value of VAR, or of the file VAR_FILE names.
token_from() {
    local v="$1" f="${1}_FILE"
    if [[ -n "${!v:-}" ]]; then printf '%s' "${!v}"
    elif [[ -n "${!f:-}" && -r "${!f}" ]]; then tr -d '\r\n' <"${!f}"
    fi
}

h_sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }

# sums_entries <SHA256SUMS> — "<hash> <file>" lines, lower-case hash, no '*'.
sums_entries() {
    awk 'NF >= 2 && $1 ~ /^[0-9a-fA-F]{64}$/ {n=$2; sub(/^\*/, "", n); print tolower($1) " " n}' "$1"
}

# ── Artifact Keeper ──────────────────────────────────────────────────

# ak_put <file> <tag> <name> — upload (streamed) to <repo>/<tag>/<name>.
ak_put() {
    local code tok
    tok="$(token_from AK_TOKEN)"
    [[ -n "${tok}" ]] || { error "no Artifact Keeper token (AK_TOKEN or AK_TOKEN_FILE)"; return 1; }
    code="$(curl -s -o "${H_WORK}/ak.resp" -w '%{http_code}' -T "$1" -H "Authorization: Bearer ${tok}" \
            "${AK_URL}/api/v1/repositories/${AK_REPO}/artifacts/$2/$3")" || code=000
    [[ "${code}" == 2* ]] || { error "upload of $3 to ${AK_URL} answered HTTP ${code}: $(head -c 300 "${H_WORK}/ak.resp" 2>/dev/null)"; return 1; }
}

# ak_get <tag> <name> <out> — the anonymous download, as an install does it.
ak_get() {
    curl -fsSL "${AK_URL}/general/${AK_REPO}/$1/$2" -o "$3" 2>/dev/null \
        || { error "$2 cannot be downloaded anonymously from ${AK_URL}/general/${AK_REPO}/$1/ (is the repository public?)"; return 1; }
}

# ak_delete <tag> <name>
ak_delete() {
    local code tok
    tok="$(token_from AK_TOKEN)"
    code="$(curl -s -o /dev/null -w '%{http_code}' -X DELETE -H "Authorization: Bearer ${tok}" \
            "${AK_URL}/api/v1/repositories/${AK_REPO}/artifacts/$1/$2")" || code=000
    [[ "${code}" == 2* || "${code}" == 404 ]] || { error "delete of $1/$2 answered HTTP ${code}"; return 1; }
}

# ── GitHub ───────────────────────────────────────────────────────────

# gh_call <method> <url> [curl args...] — the API with the token; body in
# ${H_WORK}/gh.json, the status on stdout.
gh_call() {
    local m="$1" u="$2" tok; shift 2
    tok="$(token_from GITHUB_TOKEN)"
    # Always returns 0 with the status on stdout, so `code="$(gh_call …)"` holds under set -e.
    [[ -n "${tok}" ]] || { error "no GitHub token (GITHUB_TOKEN or GITHUB_TOKEN_FILE)"; echo 000; return 0; }
    curl -s -o "${H_WORK}/gh.json" -w '%{http_code}' -X "${m}" -H "Authorization: Bearer ${tok}" \
        -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' "$@" "${u}" || echo 000
}

# gh_release <tag> <title> <notes-file> <draft:true|false> — the release's id
# (made when missing). An existing release keeps its state.
gh_release() {
    local code body
    code="$(gh_call GET "${GITHUB_API}/repos/${GITHUB_REPO}/releases/tags/$1")"
    if [[ "${code}" != 200 && "$4" == true ]]; then
        # A draft has no tag yet, so it is not found by tag: look in the list.
        code="$(gh_call GET "${GITHUB_API}/repos/${GITHUB_REPO}/releases?per_page=100")"
        if [[ "${code}" == 200 ]] && jq -e --arg t "$1" 'any(.[]; .tag_name == $t)' "${H_WORK}/gh.json" >/dev/null 2>&1; then
            jq -r --arg t "$1" '[.[] | select(.tag_name == $t)][0].id' "${H_WORK}/gh.json"; return 0
        fi
        code=404
    fi
    if [[ "${code}" == 200 ]]; then jq -r .id "${H_WORK}/gh.json"; return 0; fi
    [[ "${code}" == 404 ]] || { error "GitHub answered HTTP ${code} for release $1 in ${GITHUB_REPO}"; return 1; }
    body="$(jq -n --arg t "$1" --arg n "$2" --rawfile b "$3" --argjson d "$4" '{tag_name: $t, name: $n, body: $b, draft: $d}')"
    code="$(gh_call POST "${GITHUB_API}/repos/${GITHUB_REPO}/releases" -d "${body}")"
    [[ "${code}" == 201 ]] || { error "creating release $1 in ${GITHUB_REPO} answered HTTP ${code}: $(jq -r '.message // empty' "${H_WORK}/gh.json" 2>/dev/null)"; return 1; }
    jq -r .id "${H_WORK}/gh.json"
}

# gh_upload <release-id> <file> <name> — replaces an asset of that name.
gh_upload() {
    local code aid
    code="$(gh_call GET "${GITHUB_API}/repos/${GITHUB_REPO}/releases/$1")"
    [[ "${code}" == 200 ]] || { error "release $1 not readable (HTTP ${code})"; return 1; }
    aid="$(jq -r --arg n "$3" '.assets[]? | select(.name == $n) | .id' "${H_WORK}/gh.json" | head -1)"
    if [[ -n "${aid}" ]]; then
        code="$(gh_call DELETE "${GITHUB_API}/repos/${GITHUB_REPO}/releases/assets/${aid}")"
        [[ "${code}" == 204 ]] || { error "replacing $3 on GitHub: delete answered HTTP ${code}"; return 1; }
    fi
    code="$(gh_call POST "${GITHUB_UPLOADS}/repos/${GITHUB_REPO}/releases/$1/assets?name=$3" \
            -H 'Content-Type: application/octet-stream' -T "$2")"
    [[ "${code}" == 201 ]] || { error "upload of $3 to GitHub answered HTTP ${code}: $(jq -r '.message // empty' "${H_WORK}/gh.json" 2>/dev/null)"; return 1; }
}

# gh_get <release-id> <tag> <name> <out> — read an asset back: a published
# release anonymously from its download URL (what a fallback install fetches),
# a draft through the API with the token.
gh_get() {
    local code aid tok
    code="$(gh_call GET "${GITHUB_API}/repos/${GITHUB_REPO}/releases/$1")"
    [[ "${code}" == 200 ]] || { error "release $1 not readable (HTTP ${code})"; return 1; }
    if [[ "$(jq -r .draft "${H_WORK}/gh.json")" == false ]]; then
        curl -fsSL "${GITHUB_DOWNLOAD}/${GITHUB_REPO}/releases/download/$2/$3" -o "$4" 2>/dev/null \
            || { error "$3 cannot be downloaded from ${GITHUB_DOWNLOAD}/${GITHUB_REPO}/releases/download/$2/"; return 1; }
        return 0
    fi
    aid="$(jq -r --arg n "$3" '.assets[]? | select(.name == $n) | .id' "${H_WORK}/gh.json" | head -1)"
    [[ -n "${aid}" ]] || { error "$3 is not on the draft release"; return 1; }
    tok="$(token_from GITHUB_TOKEN)"
    curl -fsSL -H "Authorization: Bearer ${tok}" -H 'Accept: application/octet-stream' \
        "${GITHUB_API}/repos/${GITHUB_REPO}/releases/assets/${aid}" -o "$4" 2>/dev/null \
        || { error "$3 cannot be read back from the draft release"; return 1; }
}

# gh_delete_draft <release-id> — removes a draft release (never a published one).
gh_delete_draft() {
    local code
    code="$(gh_call GET "${GITHUB_API}/repos/${GITHUB_REPO}/releases/$1")"
    [[ "${code}" == 200 ]] || { [[ "${code}" == 404 ]] && return 0; error "release $1: HTTP ${code}"; return 1; }
    [[ "$(jq -r .draft "${H_WORK}/gh.json")" == true ]] || { error "release $1 is published: not deleting it"; return 1; }
    code="$(gh_call DELETE "${GITHUB_API}/repos/${GITHUB_REPO}/releases/$1")"
    [[ "${code}" == 204 ]] || { error "deleting draft release $1 answered HTTP ${code}"; return 1; }
}
