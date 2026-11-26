#!/usr/bin/env bash
# component-install-lib.sh — shared helpers for component verb scripts
# (ADR-007 post-implementation refactor, Phase 3.8 — F8: the nix-build/link
# scaffolding used to be pasted verbatim into every component's install.sh;
# per the lib/ doctrine it lives here ONCE and is sourced, never copied).
#
# Source it repo-relative from a component's install.sh (works on a virgin
# checkout, before anything is linked into ~/bin):
#
#   here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   . "${here}/../../lib/component-install-lib.sh"
#
# Deliberately tiny and side-effect free (unlike common-install-routines.sh,
# which initialises module context when sourced).

# Per-component build/link progress is DETAIL, not news: a routine update run
# should show the dot-per-line build progress and nothing else, so the [Info]
# lines that remain are the ones an operator acts on. These lines are therefore
# emitted only under TAPPAAS_DEBUG=1. Defined locally (not taken from
# common-install-routines.sh) to keep this lib side-effect free and usable on a
# virgin checkout, before anything is linked into ~/bin.
_cil_debug() {
    [ "${TAPPAAS_DEBUG:-0}" = "1" ] || return 0
    echo -e "\033[34m[Debug]\033[m $*"
}

# build_and_link_nix_component <component-dir> <name> [tool ...]
#
# Build the component as a flake package (<flake-root>#<name>) with a GC-rooted
# --out-link under ${TAPPAAS_GCROOTS:-~/.tappaas-gcroots}/<name> — the root
# keeps nix-collect-garbage from deleting the build out from under the ~/bin
# symlinks — then link each <tool> (default: just <name>) from the build's
# bin/ into ${TAPPAAS_BIN:-/home/tappaas/bin}. Idempotent; returns non-zero
# on build failure or a missing tool.
build_and_link_nix_component() {
    local dir="$1" name="$2"; shift 2
    local tools=("$@")
    [ "${#tools[@]}" -eq 0 ] && tools=("${name}")
    local bin="${TAPPAAS_BIN:-/home/tappaas/bin}"
    local gcroots="${TAPPAAS_GCROOTS:-${HOME}/.tappaas-gcroots}"
    mkdir -p "${bin}" "${gcroots}"
    _cil_debug "  building ${name} (nix build, flake-pinned)..."
    # nix build --print-out-paths writes the store path to stdout (captured into
    # $out) and the
    # BUILD LOG on stderr — dot-per-line it to the terminal (house style) and
    # keep the full log for post-mortem. The dot filter writes to fd 2 so the
    # captured stdout stays exactly the store path.
    # The terminating newline belongs to the filter, and is emitted ONLY when a
    # dot was actually printed: an already-built component logs nothing, and an
    # unconditional newline left a stray blank line per cached component.
    # Build through the flake, not `nix-build default.nix`, so pkgs comes from
    # the nixpkgs pinned in flake.lock instead of the ambient <nixpkgs> search
    # path. That path is unset under systemd — so the nightly never built these
    # at all, logging only a warning — and interactively it resolves via the
    # network flake registry, which hangs on HTTP 429 once the registry cache
    # goes stale. Same revision as the system closure, and no network. (#467)
    local flake_root="${dir}"
    while [ ! -f "${flake_root}/flake.nix" ]; do
        [ "${flake_root}" = "/" ] && { echo "  ERROR: no flake.nix above ${dir}" >&2; return 1; }
        flake_root="$(dirname "${flake_root}")"
    done

    local out log="/tmp/tappaas-build-${name}.log"
    out="$(
        nix build "${flake_root}#${name}" --print-out-paths --out-link "${gcroots}/${name}" \
            2> >(tee "${log}" | { _dots=0
                    # dots only for someone at a terminal, not into a journal
                    while IFS= read -r _; do [ -t 2 ] && printf '.' >&2 && _dots=1; done
                    [ "${_dots}" -eq 1 ] && printf '\n' >&2; } )
    )" || {
        echo "  ERROR: nix build failed for ${name} — log tail (full log: ${log}):" >&2
        tail -8 "${log}" >&2 2>/dev/null || true
        return 1
    }
    local t
    for t in "${tools[@]}"; do
        if [ -e "${out}/bin/${t}" ]; then
            ln -sfn "${out}/bin/${t}" "${bin}/${t}"
            _cil_debug "  linked ${bin}/${t} -> ${out}/bin/${t}"
        else
            echo "  ERROR: build did not produce ${t}" >&2
            return 1
        fi
    done
}

# build_ts_component <component-dir> <name> [kind]
#
# Build an out-of-tree TypeScript component with tappaas-cicd's builder
# (lib.tsComponent, flake-pinned nixpkgs), GC-rooted under
# ${TAPPAAS_GCROOTS:-~/.tappaas-gcroots}/<name>, and print its store path.
# build_and_link_ts_component links it into ~/bin; a Stack manager is deployed
# to env-control instead (stack-deploy.sh).
build_ts_component() {
    local dir="$1" name="$2" kind="${3:-manager}"
    local gcroots="${TAPPAAS_GCROOTS:-${HOME}/.tappaas-gcroots}"
    local flake="${TAPPAAS_CICD_FLAKE:-/home/tappaas/TAPPaaS/src/foundation/tappaas-cicd}"
    local src out log="/tmp/tappaas-build-${name}.log"
    src="$(cd "${dir}" && pwd)" || return 1
    [ -f "${flake}/flake.nix" ] || { echo "  ERROR: no tappaas-cicd flake at ${flake}" >&2; return 1; }
    case "${kind}" in manager|controller) ;; *) echo "  ERROR: kind '${kind}' is not manager or controller" >&2; return 1 ;; esac
    mkdir -p "${gcroots}"
    _cil_debug "  building ${name} (tappaas-cicd's TypeScript builder, flake-pinned)..."
    out="$(
        nix --extra-experimental-features 'nix-command flakes' build --impure --print-out-paths \
            --out-link "${gcroots}/${name}" --expr "
              (builtins.getFlake \"${flake}\").lib.tsComponent {
                name = \"${name}\"; kind = \"${kind}\"; src = /. + \"${src}\";
              }" \
            2> >(tee "${log}" | { _dots=0
                    # dots only for someone at a terminal, not into a journal
                    while IFS= read -r _; do [ -t 2 ] && printf '.' >&2 && _dots=1; done
                    [ "${_dots}" -eq 1 ] && printf '\n' >&2; } )
    )" || {
        echo "  ERROR: nix build failed for ${name} — log tail (full log: ${log}):" >&2
        tail -8 "${log}" >&2 2>/dev/null || true
        return 1
    }
    [ -e "${out}/bin/${name}" ] || { echo "  ERROR: build did not produce ${name}" >&2; return 1; }
    printf '%s\n' "${out}"
}

# build_and_link_ts_component <component-dir> <name> [manager|controller]
#
# Build a TypeScript component that lives in a module, outside tappaas-cicd
# (ADR-035 D2), with tappaas-cicd's own builder and lib/ts: the flake's
# lib.tsComponent, so pkgs is the nixpkgs pinned in its flake.lock (#467), not
# the ambient one. GC-rooted and linked into ~/bin as <name>, like
# build_and_link_nix_component. The component is written as a standard one is
# (tsconfig extends ../../lib/ts/tsconfig.base.json). TAPPAAS_CICD_FLAKE
# overrides where tappaas-cicd's flake is.
build_and_link_ts_component() {
    local dir="$1" name="$2" kind="${3:-manager}"
    local bin="${TAPPAAS_BIN:-/home/tappaas/bin}" out
    out="$(build_ts_component "${dir}" "${name}" "${kind}")" || return 1
    mkdir -p "${bin}"
    ln -sfn "${out}/bin/${name}" "${bin}/${name}"
    _cil_debug "  linked ${bin}/${name} -> ${out}/bin/${name}"
}

# link_component_executables <component-dir>
#
# Link every regular file in <component-dir> into ~/bin, skipping the verb
# scripts (install/update/test/validate.sh), *.md docs and test-*. The
# bash-component half of the install contract (controllers + the bash entry
# points TS managers still carry).
link_component_executables() {
    local dir="$1"
    local bin="${TAPPAAS_BIN:-/home/tappaas/bin}"
    mkdir -p "${bin}"
    local f b
    for f in "${dir}"/*; do
        [ -f "${f}" ] || continue
        b="$(basename "${f}")"
        case "${b}" in install.sh|update.sh|test.sh|validate.sh|*.md|*.jq) continue ;; esac
        case "${b}" in test-*) continue ;; esac
        [ -x "${f}" ] || chmod +x "${f}"
        ln -sfn "${f}" "${bin}/${b}"
        echo "  linked ${bin}/${b}"
    done
}

# run_component_test_scripts <component-dir>
#
# Run every co-located test-*.sh in <component-dir>; return non-zero if any
# fails (the standard bash-component test.sh body). A script gets
# TAPPAAS_COMPONENT_TEST_TIMEOUT seconds (default 1200): a hang is a failure, not
# a suite that never ends.
run_component_test_scripts() {
    local dir="$1" rc=0 t t_rc limit="${TAPPAAS_COMPONENT_TEST_TIMEOUT:-1200}"
    shopt -s nullglob
    for t in "${dir}"/test-*.sh; do
        echo "== $(basename "${t}") =="
        t_rc=0
        timeout -k 30 "${limit}" bash "${t}" || t_rc=$?
        if [ "${t_rc}" = 124 ] || [ "${t_rc}" = 137 ]; then
            echo "FAIL: $(basename "${t}") did not finish in ${limit}s"
        fi
        [ "${t_rc}" = 0 ] || rc=1
    done
    return "${rc}"
}
