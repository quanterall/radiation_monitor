# syntax=docker/dockerfile:1
# The radmon backend: the Erlang release (cowboy API on :8090).
# PQCF comes from the team's private Gitea: its token is a build secret (compose: gitea_token),
# mounted only for the fetch, so it is in no layer of the image.
FROM erlang:27 AS build
WORKDIR /src
COPY rebar.config rebar.lock ./
COPY scripts/gitea-auth.sh scripts/
RUN --mount=type=secret,id=gitea_token \
    GITEA_TOKEN_FILE=/run/secrets/gitea_token sh scripts/gitea-auth.sh rebar3 get-deps \
 && rebar3 compile --deps_only
COPY apps apps
COPY config config
RUN rebar3 as prod release

FROM erlang:27-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=build /src/_build/prod/rel/radiation_monitor /app
ENV RADMON_DATA_DIR=/data \
    RADMON_PORT=8090
VOLUME /data
EXPOSE 8090
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s \
  CMD curl -fsS http://127.0.0.1:8090/api/health || exit 1
CMD ["/app/bin/radiation_monitor", "foreground"]
