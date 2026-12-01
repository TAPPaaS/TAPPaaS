# Sourced by the forge pipelines (ADR-048 D10): tools, identity and credentials.
# ssh-keygen verifies the release signatures (git tag -v, gpg.format=ssh).
# Credentials come from Woodpecker secrets and reach git through its credential
# helper, never through a URL, so no log line and no remote config holds one.
set -eu
apk add --no-cache -q bash git jq coreutils python3 curl openssh-keygen >/dev/null
# Forgejo takes a token as the password only with its owner's login as the user
# name: ask each forge who owns the token instead of naming an account here.
if [ -n "${FORGE_TOKEN:-}" ] && [ -z "${FORGE_USER:-}" ]; then
  FORGE_USER="$(curl -fsS -H "Authorization: token ${FORGE_TOKEN}" "${CI_FORGE_URL}/api/v1/user" | jq -r .login)"
fi
if [ -n "${CODEBERG_TOKEN:-}" ] && [ -z "${CODEBERG_USER:-}" ]; then
  CODEBERG_USER="$(curl -fsS -H "Authorization: token ${CODEBERG_TOKEN}" https://codeberg.org/api/v1/user | jq -r .login)"
fi
export FORGE_USER CODEBERG_USER
git config --global user.name "tappaas-forge"
git config --global user.email "forge@tappaas.invalid"
git config --global --add safe.directory "${CI_WORKSPACE:-$PWD}"
cat > /usr/local/bin/forge-cred <<'H'
#!/bin/sh
# git credential helper: the forge token for the forge's host, Codeberg's for Codeberg.
[ "$1" = get ] || exit 0
host=""; while read -r l && [ -n "$l" ]; do case "$l" in host=*) host="${l#host=}";; esac; done
case "$host" in
  codeberg.org) [ -n "${CODEBERG_TOKEN:-}" ] && printf 'username=%s\npassword=%s\n' "${CODEBERG_USER:-tappaas-forge}" "$CODEBERG_TOKEN" ;;
  *)            [ -n "${FORGE_TOKEN:-}" ]    && printf 'username=%s\npassword=%s\n' "${FORGE_USER:-tappaas-forge}" "$FORGE_TOKEN" ;;
esac
H
chmod +x /usr/local/bin/forge-cred
git config --global credential.helper /usr/local/bin/forge-cred
# The clone Woodpecker made is shallow and single-branch; the train needs it all.
git fetch --quiet --unshallow origin 2>/dev/null || true
git fetch --quiet --tags origin '+refs/heads/*:refs/remotes/origin/*'
export TAPPAAS_REPO_DIR="${CI_WORKSPACE:-$PWD}" TAPPAAS_CONFIG_DIR="/tmp/train-config" TAPPAAS_BIN_DIR="/tmp/train-bin"
mkdir -p "${TAPPAAS_CONFIG_DIR}" "${TAPPAAS_BIN_DIR}"
TRAIN="${TAPPAAS_REPO_DIR}/src/foundation/tappaas-cicd/scripts/tappaas-train.sh"
PUBLISH="${TAPPAAS_REPO_DIR}/src/foundation/tappaas-cicd/scripts/forge-publish.sh"
