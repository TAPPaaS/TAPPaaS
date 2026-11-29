#!/usr/bin/env bash
#
# test-env-control-ready-binary.sh — env-control can start a paid Stack
# manager's ready binary (ADR-054 D8), as a contract on env-control.nix.
#
# A ready binary is a generic x86_64 Linux program: it asks for the standard
# loader /lib64/ld-linux-x86-64.so.2, which NixOS does not have. env-control.nix
# turns on nix-ld, which puts a shim there that starts such a program with the
# system's own loader and libraries, without the environment variables sudo
# would drop (the console and the sweep run a manager through sudo). This
# evaluates env-control.nix as update-os.sh builds it (the nixpkgs pinned in
# templates/flake.lock, the baseline beside it, empty site fragments) and checks:
#
#   - programs.nix-ld is on, the standard loader path is nix-ld's shim;
#   - the libraries a ready binary needs are in nix-ld's set (glibc's loader as
#     ld.so, libstdc++ and libgcc_s from the compiler's runtime);
#   - the whole system still evaluates.
#
# Needs nix-instantiate and jq; exits 77 ("cannot run here") without them, as
# the tabletop sweep expects.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "${HERE}/../../../.." && pwd)"
EC="${SRC}/foundation/env-control"
[[ -f "${EC}/env-control.nix" ]] || { echo "env-control.nix not found — cannot run here."; exit 77; }
command -v nix-instantiate >/dev/null 2>&1 || { echo "nix-instantiate not found — this suite evaluates env-control.nix and cannot run here."; exit 77; }
command -v jq >/dev/null 2>&1 || { echo "jq not found — cannot run here."; exit 77; }

PASS=0; FAIL=0
ok()  { echo "  ok: $*"; PASS=$((PASS + 1)); }
bad() { echo "  FAIL: $*"; FAIL=$((FAIL + 1)); }

pin="$(jq -r '.nodes.nixpkgs.locked | "builtins.fetchTarball { url = \"https://github.com/\(.owner)/\(.repo)/archive/\(.rev).tar.gz\"; sha256 = \"\(.narHash)\"; }"' \
    "${SRC}/foundation/templates/flake.lock")"
NIXPKGS="$(nix-instantiate --eval --read-write-mode --expr "${pin}" 2>/dev/null | tr -d '"')"
[[ -d "${NIXPKGS}" ]] || { echo "the pinned nixpkgs could not be fetched — cannot run here."; exit 77; }

W="$(mktemp -d "${TMPDIR:-/tmp}/env-control-ready-binary.XXXXXX")"; trap 'rm -rf -- "${W}"' EXIT
mkdir -p "${W}/etc"
cp "${EC}"/*.nix "${W}/"; cp "${EC}/env-control.json" "${W}/" 2>/dev/null || true
cp "${SRC}/foundation/templates/tappaas-common.nix" "${W}/etc/tappaas-common.nix"
printf '{ }\n' > "${W}/etc/tappaas-site.nix"; printf '{ }\n' > "${W}/etc/tappaas-backup.nix"
printf '{ ... }: { fileSystems."/" = { device = "/dev/disk/by-label/nixos"; fsType = "ext4"; }; }\n' > "${W}/etc/hardware-configuration.nix"
sed -i.orig -e "s#/etc/nixos/#${W}/etc/#g" "${W}"/*.nix "${W}/etc/tappaas-common.nix" && rm -f "${W}"/*.orig "${W}"/etc/*.orig
printf '{ imports = [ ./env-control.nix ]; }\n' > "${W}/wrapper.nix"

echo "== env-control takes a ready binary (ADR-054 D8) =="
out="$(nix-instantiate --eval --strict --json --quiet -I "nixpkgs=${NIXPKGS}" -I "nixos-config=${W}/wrapper.nix" --expr '
  let s = import <nixpkgs/nixos> { system = "x86_64-linux"; }; c = s.config; lib = s.pkgs.lib;
      libs = map (p: (lib.getLib p).outPath) c.programs.nix-ld.libraries;
  in { enable = c.programs.nix-ld.enable;
       ldso = c.environment.ldso;
       nixld = "${c.programs.nix-ld.package}";
       loader = s.pkgs.stdenv.cc.bintools.dynamicLinker;
       cclib = (lib.getLib s.pkgs.stdenv.cc.cc).outPath;
       inherit libs;
       env = c.environment.sessionVariables.NIX_LD or null;
       system = c.system.build.toplevel.drvPath; }' 2>"${W}/err")" || { bad "env-control.nix does not evaluate: $(grep -m3 -E '^error|error:' "${W}/err")"; echo "Results: ${PASS} passed, ${FAIL} failed"; exit 1; }

[[ "$(jq -r .enable <<<"${out}")" == true ]] && ok "programs.nix-ld is on" || bad "programs.nix-ld is off: a ready binary does not start"
[[ "$(jq -r .ldso <<<"${out}")" == "$(jq -r .nixld <<<"${out}")/libexec/nix-ld" ]] \
    && ok "the standard loader path is nix-ld's shim" || bad "environment.ldso is '$(jq -r .ldso <<<"${out}")'"
[[ "$(jq -r .loader <<<"${out}")" == */lib/ld-linux-x86-64.so.2 ]] \
    && ok "…which starts it with this system's own loader ($(basename "$(jq -r .loader <<<"${out}")"))" || bad "nix-ld's ld.so is '$(jq -r .loader <<<"${out}")'"
jq -e --arg c "$(jq -r .cclib <<<"${out}")" '.libs | index($c)' <<<"${out}" >/dev/null \
    && ok "…and libstdc++ and libgcc_s are in its libraries" || bad "the compiler runtime is not in nix-ld's libraries"
[[ "$(jq -r .env <<<"${out}")" == /run/current-system/sw/share/nix-ld/lib/ld.so ]] \
    && ok "nix-ld's defaults are the system's own (nothing to pass through sudo)" || bad "NIX_LD is '$(jq -r .env <<<"${out}")'"
[[ "$(jq -r .system <<<"${out}")" == /nix/store/*.drv ]] && ok "the whole env-control system evaluates" || bad "the system did not evaluate"

echo "Results: ${PASS} passed, ${FAIL} failed"
[[ ${FAIL} -eq 0 ]]
