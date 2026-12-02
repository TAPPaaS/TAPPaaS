#!/usr/bin/env bash
# The commands a mothership has outside any dev shell, for module hooks that
# run there (stack-credential.sh and the like). A hook may use only these.
# Hook tests run the hook with mothership_path as its PATH, so a tool that
# only a dev shell has (node, openssl, sqlite3) fails offline; test.sh checks
# on the mothership that every one is there.
MOTHERSHIP_TOOLS=(
    bash sh env cat cp mv rm mkdir mktemp chmod chown ln ls touch tr head tail
    cut sort uniq wc od sed grep awk date sleep seq stat tee basename dirname
    id timeout xargs jq curl python3 ssh ssh-keygen ssh-keyscan base64 basenc git
)

# mothership_path <dir>: link each tool found on this PATH into <dir> and
# print <dir>, to use as a hook's whole PATH.
mothership_path() {
    local d="$1" t p
    mkdir -p "${d}"
    for t in "${MOTHERSHIP_TOOLS[@]}"; do
        p="$(command -v "${t}" 2>/dev/null)" || continue
        [[ "${p}" == /* ]] && ln -sf "${p}" "${d}/${t}"
    done
    printf '%s\n' "${d}"
}
