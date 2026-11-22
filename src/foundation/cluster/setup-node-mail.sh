#!/usr/bin/env bash
#
# setup-node-mail.sh — a Proxmox node's Postfix can read its alias database (#946).
#
# Runs ON the node, as root. cluster/update.sh feeds it over the key login:
#
#     ssh root@<node> 'bash -s -- apply' < setup-node-mail.sh
#
# Every site notice leaves through a node's Postfix (site-notify.sh). Mail to a
# local name (root, the bounce of a notice) goes through the alias database, and
# when Postfix cannot read it every such message is deferred with "alias
# database unavailable" — seen on a site with 1522 of them. Two causes:
#
#   the map type    the Postfix of Debian 13 (Proxmox VE 9) no longer reads
#                   hash: or btree: (Berkeley DB); a main.cf from an older
#                   install still names it. The alias map is moved to the
#                   type this Postfix uses by default (lmdb), with the same file.
#   the database    the .db/.lmdb/.cdb next to /etc/aliases is missing, or older
#                   than /etc/aliases: newaliases builds it.
#
# Only the alias map and its database: relay, interfaces and the rest of main.cf
# stay as they are. After a change Postfix is reloaded and its queue flushed, so
# what was deferred for it goes out now.
#
# Usage: setup-node-mail.sh check|apply
#   check   print what is wrong, exit 1 if anything is; change nothing
#   apply   fix it; print one line per change; exit 1 if a fix failed
# A node without Postfix has nothing to check (exit 0).
#
# Environment (tests): TAPPAAS_POSTFIX_RELOAD (default: postfix reload + postqueue -f)

set -uo pipefail

MODE="${1:-check}"
[[ "${MODE}" == check || "${MODE}" == apply ]] || { echo "usage: $0 check|apply" >&2; exit 2; }
command -v postconf >/dev/null 2>&1 || exit 0

types="$(postconf -m 2>/dev/null)"
deftype="$(postconf -h default_database_type 2>/dev/null)"
[[ -n "${deftype}" ]] || deftype="hash"
supported() { grep -qx -- "$1" <<<"${types}"; }

# db file of a map: the suffix Postfix gives each file-based type.
dbfile() {
    case "$1" in
        hash|btree) echo "$2.db" ;;
        lmdb) echo "$2.lmdb" ;;
        cdb) echo "$2.cdb" ;;
        *) echo "" ;;
    esac
}

problems=0; changed=0; failed=0
say() { echo "$*"; }

# ── 1. the alias map's type ────────────────────────────────────────────
for param in alias_maps alias_database; do
    value="$(postconf -h "${param}" 2>/dev/null)"
    [[ -n "${value}" ]] || continue
    new=""; bad=""
    for item in ${value//,/ }; do
        t="${item%%:*}"
        # Berkeley DB only: another type it cannot read is not ours to move.
        if [[ "${item}" == *:/* && ( "${t}" == hash || "${t}" == btree ) ]] && ! supported "${t}"; then
            bad+="${bad:+, }${item}"
            item="${deftype}:${item#*:}"
        fi
        new+="${new:+, }${item}"
    done
    [[ -n "${bad}" ]] || continue
    problems=1
    if [[ "${MODE}" == check ]]; then
        say "${param} names a map type this Postfix cannot read: ${bad} (use ${deftype})"
    elif postconf -e "${param}=${new}"; then
        say "${param}: ${bad} → ${new}"
        changed=1
    else
        say "could not set ${param}=${new}"
        failed=1
    fi
done

# ── 2. the database itself ─────────────────────────────────────────────
# After step 1 in apply mode alias_database names readable types; in check mode
# an unreadable type was reported above and its file is judged as it will be.
stale=""
for item in $(postconf -h alias_database 2>/dev/null | tr ',' ' '); do
    [[ "${item}" == *:/* ]] || continue
    t="${item%%:*}"; f="${item#*:}"
    [[ ( "${t}" == hash || "${t}" == btree ) ]] && ! supported "${t}" && t="${deftype}"
    [[ -f "${f}" ]] || continue
    db="$(dbfile "${t}" "${f}")"
    [[ -n "${db}" ]] || continue
    if [[ ! -f "${db}" || "${f}" -nt "${db}" ]]; then stale+="${stale:+ }${db}"; fi
done
if [[ -n "${stale}" ]]; then
    problems=1
    if [[ "${MODE}" == check ]]; then
        say "the alias database is missing or older than its source: ${stale}"
    elif newaliases; then
        say "alias database rebuilt (${stale})"
        changed=1
    else
        say "newaliases failed — the alias database stays unreadable"
        failed=1
    fi
fi

if [[ "${MODE}" == apply && "${changed}" -eq 1 ]]; then
    if [[ -n "${TAPPAAS_POSTFIX_RELOAD:-}" ]]; then
        ${TAPPAAS_POSTFIX_RELOAD}
    else
        postfix reload >/dev/null 2>&1 || true
        postqueue -f >/dev/null 2>&1 || true
    fi
    say "Postfix reloaded; its queue is tried again"
fi

if [[ "${MODE}" == check ]]; then exit "${problems}"; fi
exit "${failed}"
