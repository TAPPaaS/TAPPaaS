#!/usr/bin/env bash
# 0030-subscription-credentials-per-repository.sh — the subscription's git helper answers per repository, not per host
#
# Introduced: 2.4.  Required by: ADR-002 D7, P2 (subscriptions repository).
# Touches: the tappaas account's global git config (~/.gitconfig) and
#          ~/secrets/subscription.json (its `repos`). Not config/.
# Reversible: yes — restore config/.migrations/backup/0030/gitconfig over the
#          global git config, and ~/secrets/.subscription.json.pre-0030 over
#          ~/secrets/subscription.json.
#
# WHY. Until now subscription.sh registered its credential helper for the whole
# forge host (credential.https://<host>.helper), so it answered for every
# repository there — including one that should have been read with another
# account, which broke once on hrossen. It now registers for exact repository
# URLs (credential.https://<host>/<org>/<name>[.git]), resetting the helper
# list first so nothing wider answers, with useHttpPath so it sees the path.
#
# WHAT IT DOES, for each host-wide registration of subscription.sh's helper: the
# repositories that registration answered for are the subscription's line and
# every repository in config/site.json on that host; each URL spelling of them
# that has no helper of its own (an operator's `store`, say) gets the
# per-repository entries, and the others are added to subscription.json's
# `repos`, so the helper keeps answering exactly what worked before. Then the
# host-wide registration is removed: a repository the site does not know is
# answered by no helper. Written as subscription.sh writes it, not through it:
# a migration runs right after the pull, before the managers are rebuilt.
#
# WHAT IT REFUSES, rather than guessing (ADR-025 D3): a subscription.json or
# site.json that is not JSON.
#
# Usage: 0030-subscription-credentials-per-repository.sh [--check]
# Exit:  0 applied, or nothing to do · 1 a state it will not guess at

set -euo pipefail

CONFIG_DIR="${CONFIG_DIR:-${TAPPAAS_CONFIG_DIR:-/home/tappaas/config}}"
BACKUP_DIR="${TAPPAAS_MIGRATION_BACKUP_DIR:-${CONFIG_DIR}/.migrations/backup/0030}"
SECRETS_DIR="${TAPPAAS_SECRETS_DIR:-/home/tappaas/secrets}"
SUB_FILE="${SECRETS_DIR}/subscription.json"
SITE="${CONFIG_DIR}/site.json"
CHECK=0
[[ "${1:-}" == "--check" ]] && CHECK=1

say()  { echo -e "\033[1;92m[Info]\033[m   0030: $*"; }
stop() { echo -e "\033[01;31m[Error]\033[m 0030: $*" >&2; exit 1; }

command -v git >/dev/null || { say "no git — nothing to migrate"; exit 0; }
[[ ! -f "${SUB_FILE}" ]] || jq empty "${SUB_FILE}" 2>/dev/null || stop "${SUB_FILE} is not valid JSON — refusing to touch it"
[[ ! -f "${SITE}" ]] || jq empty "${SITE}" 2>/dev/null || stop "${SITE} is not valid JSON — refusing to touch it"

# Host-wide registrations of the helper: "<host> <helper command>" per line.
# `--get-regexp` names the key in lower case; the host part of a URL is not
# case-sensitive, so that is the host as git compares it.
host_wide() {
    git config --global --get-regexp '^credential\.https://[^/]+/?\.helper$' 2>/dev/null \
        | while read -r key value; do
            [[ "${value}" == */subscription.sh\ credential ]] || continue
            key="${key#credential.https://}"; key="${key%.helper}"; key="${key%/}"
            printf '%s %s\n' "${key}" "${value}"
        done | sort -u
}

mapfile -t found < <(host_wide)
(( ${#found[@]} )) || { say "no host-wide subscription credential helper — nothing to migrate"; exit 0; }

# The global git config file, as `git config --global` writes it.
if [[ -n "${GIT_CONFIG_GLOBAL:-}" ]]; then GCF="${GIT_CONFIG_GLOBAL}"
elif [[ -f "${HOME}/.gitconfig" || ! -f "${XDG_CONFIG_HOME:-${HOME}/.config}/git/config" ]]; then GCF="${HOME}/.gitconfig"
else GCF="${XDG_CONFIG_HOME:-${HOME}/.config}/git/config"; fi

if (( ! CHECK )); then
    mkdir -p "${BACKUP_DIR}"
    if [[ ! -e "${BACKUP_DIR}/gitconfig" && -f "${GCF}" ]]; then
        (umask 077; cp -p "${GCF}" "${BACKUP_DIR}/gitconfig")
    fi
    if [[ -f "${SUB_FILE}" && ! -e "${SECRETS_DIR}/.subscription.json.pre-0030" ]]; then
        (umask 077; cp -p "${SUB_FILE}" "${SECRETS_DIR}/.subscription.json.pre-0030")
    fi
fi

# Does this URL have a helper other than ours (an operator's own)?
foreign() {
    local v
    while IFS= read -r v; do
        [[ -z "${v}" || "${v}" == "$2" ]] && continue
        return 0
    done < <(git config --global --get-all "credential.$1.helper" 2>/dev/null)
    return 1
}

sub_host="$(jq -r '.host // empty' "${SUB_FILE}" 2>/dev/null || true)"
add_repos=()
for line in "${found[@]}"; do
    host="${line%% *}"; helper="${line#* }"
    # What the host-wide helper answered for: the line, and what the site reads
    # there. A host that is not the subscription's was answered for nothing.
    repos=()
    if [[ "${sub_host,,}" == "${host,,}" ]]; then
        mapfile -t repos < <(jq -r '([.repo // empty] + (.repos // []))[]' "${SUB_FILE}")
        if [[ -f "${SITE}" ]]; then
            mapfile -t -O "${#repos[@]}" repos < <(jq -r '(.repositories // [])[] | .url // empty' "${SITE}" \
                | sed -E 's#^[a-z]+://##; s#/+$##; s#\.git$##' \
                | awk -F/ -v h="${host}" 'tolower($1) == tolower(h) && NF == 3 { print $2 "/" $3 }')
        fi
    fi
    mapfile -t repos < <(printf '%s\n' "${repos[@]}" | grep -E '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' | sort -u)
    for r in "${repos[@]}"; do
        for u in "https://${host}/${r}" "https://${host}/${r}.git"; do
            if foreign "${u}" "${helper}"; then
                say "${u}: has a helper of its own — kept"
                continue
            fi
            if (( CHECK )); then say "would register the helper for ${u}"; continue; fi
            git config --global --unset-all "credential.${u}.helper" 2>/dev/null || true
            git config --global --add "credential.${u}.helper" ""
            git config --global --add "credential.${u}.helper" "${helper}"
            git config --global "credential.${u}.useHttpPath" true
            say "registered the helper for ${u}"
            add_repos+=("${r}")
        done
    done
    if (( CHECK )); then
        say "would remove the helper registered for all of https://${host}"
    else
        for k in "credential.https://${host}.helper" "credential.https://${host}/.helper"; do
            git config --global --fixed-value --unset-all "${k}" "${helper}" 2>/dev/null || true
        done
        say "removed the helper registered for all of https://${host}"
    fi
done

if (( ! CHECK )) && (( ${#add_repos[@]} )) && [[ -f "${SUB_FILE}" ]]; then
    tmp="$(mktemp "${SECRETS_DIR}/.subscription.XXXXXX")"
    chmod 600 "${tmp}"
    printf '%s\n' "${add_repos[@]}" | jq -R . | jq -s --slurpfile s "${SUB_FILE}" \
        '$s[0] as $o | ((($o.repos // []) + .) | unique) - [$o.repo] as $r
         | $o + (if ($r | length) > 0 then {repos: $r} else {} end)' > "${tmp}" \
        && mv -f "${tmp}" "${SUB_FILE}" || { rm -f "${tmp}"; stop "could not update ${SUB_FILE}"; }
    say "the subscription token reads: $(jq -r '([.repo] + (.repos // [])) | join(", ")' "${SUB_FILE}")"
fi
exit 0
