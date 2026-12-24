#!/bin/sh
# Runs a command (rebar3 ...) with read access to the private Gitea repositories (team/pqcf),
# the token passed to git through the environment only: never written to a git config, the
# lock file or an image.
#   GITEA_TOKEN_FILE  file holding the token (default ~/.git_mirror_token)
#   GITEA_USER        Gitea user the token belongs to (default git)
# Example: scripts/gitea-auth.sh rebar3 compile
set -e
TOKEN_FILE=${GITEA_TOKEN_FILE:-$HOME/.git_mirror_token}
[ -r "$TOKEN_FILE" ] || { echo "gitea-auth: no token file at $TOKEN_FILE" >&2; exit 1; }
TOKEN=$(tr -d '[:space:]' < "$TOKEN_FILE")
AUTH=$(printf '%s:%s' "${GITEA_USER:-git}" "$TOKEN" | base64 | tr -d '\n')
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="http.http://git.example:3000/.extraHeader"
export GIT_CONFIG_VALUE_0="Authorization: Basic $AUTH"
export GIT_TERMINAL_PROMPT=0
exec "$@"
