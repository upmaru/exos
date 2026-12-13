FROM elixir:1.19.5-otp-27@sha256:5f5f9210a6a8f16968a4b68480495586e6b5a4a744308cf8f9d4b8a200d2fff9 AS build
WORKDIR /src
ENV MIX_ENV=prod
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
COPY config config
RUN mix deps.get --only prod && mix deps.compile
COPY c_src c_src
COPY lib lib
COPY priv priv
RUN mix release --path /opt/exos && rm /opt/exos/releases/COOKIE

FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e
RUN apt-get update && apt-get install -y --no-install-recommends libstdc++6 libncurses6 libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid 10001 exos \
    && useradd --uid 10001 --gid exos --home-dir /var/lib/exos --no-create-home exos \
    && install -d -o exos -g exos -m 0700 /var/lib/exos
COPY --from=build /opt/exos /opt/exos
USER exos:exos
WORKDIR /var/lib/exos
# State (the SQLite journal) lives in /var/lib/exos; mount a volume or tmpfs there for UID
# 10001. The gateway API socket defaults to /tmp so a read-only root still works.
ENV LANG=C.UTF-8 ELIXIR_ERL_OPTIONS=+fnu RELEASE_DISTRIBUTION=none RELEASE_COOKIE=unused RELEASE_TMP=/tmp/exos \
    EXOS_STATE_DIRECTORY=/var/lib/exos EXOS_HTTP_SOCKET=/tmp/exos/http.sock
ENTRYPOINT ["/opt/exos/bin/exos"]
CMD ["start"]
