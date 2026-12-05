#!/usr/bin/env bash
#
# Unit tests for the pure CSV helpers in pbs-job.sh (issue #200).
# No cluster access — exercises the vmid-list add/remove/has logic only.
#
# Usage: ./test-pbs-job.sh   (exit 0 = all passed)
#

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Logging stubs + CONFIG_DIR so the lib sources standalone.
info() { :; }; warn() { :; }; error() { echo "ERR: $*" >&2; }; debug() { :; }
# shellcheck disable=SC2034  # read by the sourced pbs-job.sh (PBS_CONFIG_DIR)
CONFIG_DIR="/tmp/nonexistent-$$"
get_node_hostname() { echo "tappaas1"; }

# shellcheck source=pbs-job.sh disable=SC1091
. "${SCRIPT_DIR}/pbs-job.sh"

PASS=0; FAIL=0
ck() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (exp '$2' got '$3')"; FAIL=$((FAIL+1)); fi; }
ck_rc() { if [[ "$2" == "$3" ]]; then echo "  ok: $1"; PASS=$((PASS+1)); else echo "  FAIL: $1 (exp rc $2 got $3)"; FAIL=$((FAIL+1)); fi; }

# ── _pbs_csv_has ─────────────────────────────────────────────────────
_pbs_csv_has "140,150,310" 150 && r=0 || r=1; ck_rc "has present"        0 "$r"
_pbs_csv_has "140,150,310" 311 && r=0 || r=1; ck_rc "has absent"         1 "$r"
_pbs_csv_has "140,150,310" 14  && r=0 || r=1; ck_rc "has no substr match" 1 "$r"   # 14 must not match 140
_pbs_csv_has "" 140               && r=0 || r=1; ck_rc "has on empty"      1 "$r"
_pbs_csv_has "140" 140            && r=0 || r=1; ck_rc "has single"        0 "$r"

# ── _pbs_csv_add (dedup + numeric sort) ──────────────────────────────
ck "add to empty"      "140"             "$(_pbs_csv_add "" 140)"
ck "add new (sorted)"  "140,150,310"     "$(_pbs_csv_add "150,310" 140)"
ck "add duplicate"     "140,150,310"     "$(_pbs_csv_add "140,150,310" 150)"
ck "add numeric order" "90,140,1000"     "$(_pbs_csv_add "140,1000" 90)"

# ── _pbs_csv_remove ──────────────────────────────────────────────────
ck "remove middle"     "140,310"         "$(_pbs_csv_remove "140,150,310" 150)"
ck "remove last→empty" ""                "$(_pbs_csv_remove "140" 140)"
ck "remove absent"     "140,150"         "$(_pbs_csv_remove "140,150" 999)"
ck "remove no substr"  "140"             "$(_pbs_csv_remove "140" 14)"   # 14 must not remove 140

# ── #457: one Host, one address; no guessing ─────────────────────────
PJ="$(mktemp -d)"; export PBS_CONFIG_DIR="${PJ}"   # read by pbs_node/pbs_node_addr
echo '{"placementState":"node","node":"tappaas3"}'      > "${PJ}/backup.json"
ck "pbs_node: the Host in .node"            "tappaas3" "$(pbs_node)"
echo '{"placementState":"node:tappaas2","node":""}'     > "${PJ}/backup.json"
ck "pbs_node: the pre-#600 form"             "tappaas2" "$(pbs_node)"
echo '{"placementState":"shim"}'                        > "${PJ}/backup.json"
pbs_node >/dev/null 2>&1 && ck "pbs_node: no Host → fails, never the first node" 1 0 \
                          || ck "pbs_node: no Host → fails, never the first node" 1 1
echo '{"kind":"machine","address":"10.0.0.90"}'         > "${PJ}/dh-test1.json"
ck "addr: a machine → its address"          "10.0.0.90"              "$(pbs_node_addr dh-test1)"
ck "addr: a node → <node>.mgmt.internal"    "tappaas3.mgmt.internal" "$(pbs_node_addr tappaas3)"
ck "addr: a DNS name (--pbs) → as is"       "sat.example.org"        "$(pbs_node_addr sat.example.org)"
rm -rf "${PJ}"

# ── #554: coverage across EVERY cluster job ──────────────────────────
JOBS='[
 {"id":"backup-mine","comment":"TAPPaaS-backup-vm-managed","vmid":"110,130","storage":"tappaas_backup","schedule":"21:00"},
 {"id":"backup-wk","comment":"TAPPaaS-backup-vm-managed-weekly","vmid":"340","storage":"tappaas_backup","schedule":"sat 21:00"},
 {"id":"backup-ops","comment":"ops nightly","vmid":"340,500","storage":"nfs","schedule":"02:00"},
 {"id":"backup-all","all":1,"exclude":"600","storage":"local","schedule":"sun 01:00"},
 {"id":"backup-off","comment":"old","vmid":"700","enabled":0,"storage":"nfs"},
 {"id":"backup-pool","pool":"lab","storage":"nfs","schedule":"03:00"}]'
cov() { pbs_jobs_covering "${JOBS}" "$1" | jq -r 'map("\(.jobId):\(.how):\(if .managed then "m" else "f" end):\(if .enabled then "on" else "off" end)") | join(" ")'; }
ck "coverage: managed + foreign explicit + all + pool" \
   "backup-wk:explicit:m:on backup-ops:explicit:f:on backup-all:all:f:on backup-pool:pool:f:on" "$(cov 340)"
ck "coverage: an --all exclude is honoured"  "backup-pool:pool:f:on" "$(cov 600)"
ck "coverage: a disabled job is marked off"  "backup-all:all:f:on backup-off:explicit:f:off backup-pool:pool:f:on" "$(cov 700)"
ck "coverage: 34 is not 340"                 "backup-all:all:f:on backup-pool:pool:f:on" "$(cov 34)"
ck "coverage: unparseable input → []"        "[]" "$(pbs_jobs_covering 'not json' 1)"

_pbs_ssh() { printf '%s\n' "${JOBS}"; }   # the cluster answers with JOBS
_pbs_foreign_guard 500 2>/dev/null && ck "guard: a foreign job naming the VM → leave it alone" 1 0 \
                                  || ck "guard: a foreign job naming the VM → leave it alone" 1 1
_pbs_foreign_guard 800 >/dev/null 2>&1 && ck "guard: only an --all / pool job → add anyway" 0 0 \
                                        || ck "guard: only an --all / pool job → add anyway" 0 1
_pbs_foreign_guard 700 >/dev/null 2>&1 && ck "guard: a DISABLED foreign job does not block" 0 0 \
                                        || ck "guard: a DISABLED foreign job does not block" 0 1
_pbs_ssh() { return 255; }                 # the cluster is silent
_pbs_foreign_guard 500 >/dev/null 2>&1 && ck "guard: cluster silent → proceed, never skip on a guess" 0 0 \
                                        || ck "guard: cluster silent → proceed, never skip on a guess" 0 1

# ── backup:vm verify: placement as pbs_place_vmid leaves it ──────────
ck "placement: in its bucket only → ok"            "ok"           "$(pbs_placement_verdict "${JOBS}" 110 daily)"
ck "placement: in the weekly job, expected weekly" "ok"           "$(pbs_placement_verdict "${JOBS}" 340 weekly)"
ck "placement: schedule moved, still in the old"   "also:weekly"  "$(pbs_placement_verdict "${JOBS}" 340 daily)"
ck "placement: in no job, nothing names it"        "missing"      "$(pbs_placement_verdict "${JOBS}" 999 daily)"
ck "placement: --all/pool coverage is not placement" "missing"    "$(pbs_placement_verdict "${JOBS}" 600 daily)"
ck "placement: a foreign job names it → left alone" "foreign"     "$(pbs_placement_verdict "${JOBS}" 500 daily)"
ck "placement: a disabled foreign job does not count" "missing"   "$(pbs_placement_verdict "${JOBS}" 700 daily)"
ck "placement: 13 is not 130"                      "missing"      "$(pbs_placement_verdict "${JOBS}" 13 daily)"
ck "placement: unreadable job list → unknown"      "unknown"      "$(pbs_placement_verdict 'not json' 110 daily)"
ck "placement: an object, not a list → unknown"    "unknown"      "$(pbs_placement_verdict '{}' 110 daily)"

# ── pbs_ensure_declared reads the job list once, again only after a write ──
GN=""; CL=""; BL=""; YW=""; : "${GN}${CL}${BL}${YW}"
_FAKE="$(mktemp -d)"
printf '%s' '[{"id":"backup-d","comment":"TAPPaaS-backup-vm-managed","vmid":"110,120","storage":"tappaas_backup","enabled":1}]' > "${_FAKE}/jobs"
: > "${_FAKE}/calls"
_pbs_ssh() {   # a cluster: lists jobs, sets a job's vmid list, counts each call
    echo "$*" >> "${_FAKE}/calls"
    case "$*" in
        "pvesh get /cluster/backup --output-format json") cat "${_FAKE}/jobs" ;;
        pvesh\ set\ /cluster/backup/*--vmid*)
            local v; v="$(sed -E "s/.*--vmid '([^']*)'.*/\1/" <<<"$*")"
            jq -c --arg v "$v" '.[0].vmid = $v' "${_FAKE}/jobs" > "${_FAKE}/jobs.new" && mv "${_FAKE}/jobs.new" "${_FAKE}/jobs" ;;
        *) return 1 ;;
    esac
}
pbs_storage_name() { echo tappaas_backup; }
pbs_always_vmids() { :; }
pbs_optin_vmids() { printf '110\n120\n'; }
pbs_ensure_declared; rc=$?
ck "declared: all in the job → succeeds" "0" "${rc}"
ck "declared: the job list is read once" "1" "$(grep -c '^pvesh get /cluster/backup --output-format json$' "${_FAKE}/calls")"
ck "declared: no per-job reads" "0" "$(grep -c '^pvesh get /cluster/backup/' "${_FAKE}/calls")"
ck "declared: nothing written" "0" "$(grep -c '^pvesh set' "${_FAKE}/calls")"
ck "declared: the cache is gone afterwards" "" "${PBS_JOBS_CACHE}"
: > "${_FAKE}/calls"
pbs_optin_vmids() { printf '110\n120\n130\n140\n'; }
pbs_ensure_declared >/dev/null 2>&1; rc=$?
ck "declared: missing VMs are added" "110,120,130,140" "$(jq -r '.[0].vmid' "${_FAKE}/jobs")"
ck "declared: one read, one more after each of the 2 writes" "3" "$(grep -c '^pvesh get /cluster/backup --output-format json$' "${_FAKE}/calls")"
ck "declared: the second add saw the first (no lost write)" "2" "$(grep -c '^pvesh set' "${_FAKE}/calls")"
ck "outside the loop: no cache, asks the cluster" "backup-d" "$(pbs_managed_job_id)"
rm -rf "${_FAKE}"

# ── #987: garbage collection weekly; an operator's own schedule kept ──
ck "gc: the old daily 03:00 moves to weekly" "sun 08:00" "$(_pbs_gc_wanted '03:00')"
ck "gc: no schedule gets the weekly one" "sun 08:00" "$(_pbs_gc_wanted '')"
ck "gc: 'daily' moves to weekly" "sun 08:00" "$(_pbs_gc_wanted 'daily')"
ck "gc: the weekly one is left alone" "" "$(_pbs_gc_wanted 'sun 08:00')"
ck "gc: an operator's schedule is left alone" "" "$(_pbs_gc_wanted 'sat 23:00')"

echo "RESULT: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
