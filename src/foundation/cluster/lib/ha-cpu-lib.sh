#!/usr/bin/env bash
#
# ha-cpu-lib.sh — the CPU model an HA guest runs (haCpu, #827). Pure: every
# function reads the cluster's CPU inventory (config/cluster-cpu.json, written
# by `proxmox-controller cpu-inventory`) as an argument and prints an answer.
#
#   hacpu_level <inventory> <node>              the node's x86-64 level
#   hacpu_common <inventory> <node>...          the richest level all of them offer
#   hacpu_rank <inventory> <level>              how many flags the level requires
#   hacpu_matching <inventory> <level> <node>...  nodes offering at least <level>,
#                                               the named ones excluded
#   hacpu_alike <inventory> <a> <b>             rc 0 when a live move is safe BOTH
#                                               ways: then `host` is what they share
#   hacpu_same_vendor <inventory> <a> <b>       rc 1 only when both vendors are known
#                                               and differ
#   cpu_phys_bits_line <cpu-line> <min-bits>    the cpu line a guest should have for
#                                               the cluster's smallest address width
#   pending_field_keys < qm-pending             keys a field change is held for (a
#                                               held cpu change keeping the model is not)
#
# Levels are Proxmox's x86-64-v* models, each a superset of the one below, so
# the common level of a set of nodes is the lowest of their levels — ranked by
# the number of flags each requires, never by name.

hacpu_level() {
    jq -r --arg n "$2" '.nodes[] | select(.node == $n) | .level // empty' <<< "$1"
}

hacpu_rank() {
    jq -r --arg l "$2" '.levels[$l] // empty' <<< "$1"
}

hacpu_common() {
    local inv="$1"; shift
    jq -r --args '
        . as $i
        | [ $ARGS.positional[] as $n | $i.nodes[] | select(.node == $n) | .level ] as $ls
        | if ($ls | length) != ($ARGS.positional | length)
             or any($ls[]; . == null or ($i.levels // {})[.] == null) then empty
          else $ls | min_by($i.levels[.]) end' "$@" <<< "${inv}"
}

hacpu_matching() {
    local inv="$1" level="$2"; shift 2
    jq -r --arg l "${level}" --args '
        . as $i | ($i.levels[$l] // 0) as $want
        | [ $i.nodes[] | select(.level != null and ($i.levels[.level] // 0) >= $want)
                       | .node | select(. as $x | $ARGS.positional | index($x) | not) ]
        | join(" ")' "$@" <<< "${inv}"
}

hacpu_alike() {
    jq -e --arg a "$2" --arg b "$3" '
        [ .matrix[]? | select((.from == $a and .to == $b) or (.from == $b and .to == $a)) | .liveSafe ]
        | length == 2 and all' <<< "$1" >/dev/null
}

# A Linux guest patches its hypercalls for the vendor it booted on, so no move
# between vendors is live: such a pair moves its guests by stop and start.
hacpu_same_vendor() {
    jq -e --arg a "$2" --arg b "$3" '
        [ .nodes[]? | select(.node == $a or .node == $b) | .vendor // "" | select(. != "") ] as $v
        | ($v | length) < 2 or ($v | unique | length) == 1' <<< "$1" >/dev/null
}

# QEMU gives a guest with a named CPU model 40 physical address bits unless
# phys-bits says otherwise, and OVMF puts the 64-bit PCI window near the top of
# that space — where a CPU with fewer bits takes a reserved-bit fault. On a
# cluster whose smallest node has fewer than 40, the guest gets that many.
# Pure: prints the cpu line the guest should have, the same line when nothing
# is to change — `host` (QEMU gives it its node's own bits), a cluster of
# ≥40-bit nodes or an unknown minimum, or an explicit phys-bits at or below the
# minimum. Other options on the line are kept.
cpu_phys_bits_line() {
    local line="$1" min="${2:-}" model opts="" o cur="" out
    model="${line%%,*}"
    [[ "${line}" == *,* ]] && opts="${line#*,}"
    if [[ -z "${model}" || "${model}" == host || ! "${min}" =~ ^[0-9]+$ ]] || (( min >= 40 )); then
        printf '%s\n' "${line}"; return 0
    fi
    out="${model}"
    if [[ -n "${opts}" ]]; then
        while IFS= read -r o; do
            case "${o}" in
                phys-bits=*) cur="${o#phys-bits=}" ;;
                "") ;;
                *) out+=",${o}" ;;
            esac
        done < <(tr ',' '\n' <<< "${opts}")
    fi
    if [[ "${cur}" =~ ^[0-9]+$ ]] && (( cur <= min )); then
        printf '%s\n' "${line}"; return 0
    fi
    printf '%s,phys-bits=%s\n' "${out}" "${min}"
}

# `qm pending` → the keys a field change is held for. A held cpu change that
# keeps the model only changes its options (the phys-bits above). Pure.
pending_field_keys() {
    awk '/^cur cpu:/ { cur = $3 }
         /^new [^:]*:/ { k = $2; sub(/:$/, "", k); nv[k] = $3; order[++n] = k }
         END { for (i = 1; i <= n; i++) { k = order[i]
                 if (k == "cpu") { a = nv[k]; b = cur; sub(/,.*/, "", a); sub(/,.*/, "", b); if (a == b) continue }
                 print k } }'
}
