#!/bin/sh
# Runs a command (rebar3 ...) fetching Quanterall's GitHub dependencies from a private mirror
# instead, e.g. a team Gitea, with a token passed to git through the environment only: never
# written to a git config, the lock file or an image. Without GIT_MIRROR it just runs the command.
#   GIT_MIRROR         base URL of the mirror's organisation, e.g. https://git.example/team/
#   GIT_MIRROR_REPOS   the repositories taken from it (default: pqcf); others stay on GitHub
#   GIT_TOKEN_FILE     file holding a token with read access to it
#   GIT_MIRROR_USER    the token's user (default: git)
# Example: GIT_MIRROR=https://git.example/team/ GIT_TOKEN_FILE=~/.mirror_token scripts/git-mirror.sh rebar3 compile
set -e
if [ -n "$GIT_MIRROR" ]; then
    N=0
    for R in ${GIT_MIRROR_REPOS:-pqcf}; do
        export "GIT_CONFIG_KEY_$N=url.${GIT_MIRROR}${R}.git.insteadOf"
        export "GIT_CONFIG_VALUE_$N=https://github.com/quanterall/${R}.git"
        N=$((N + 1))
    done
    if [ -n "$GIT_TOKEN_FILE" ] && [ -s "$GIT_TOKEN_FILE" ]; then
        TOKEN=$(tr -d '[:space:]' < "$GIT_TOKEN_FILE")
        AUTH=$(printf '%s:%s' "${GIT_MIRROR_USER:-git}" "$TOKEN" | base64 | tr -d '\n')
        export "GIT_CONFIG_KEY_$N=http.${GIT_MIRROR}.extraHeader" "GIT_CONFIG_VALUE_$N=Authorization: Basic $AUTH"
        N=$((N + 1))
    fi
    export GIT_CONFIG_COUNT=$N GIT_TERMINAL_PROMPT=0
fi
exec "$@"
