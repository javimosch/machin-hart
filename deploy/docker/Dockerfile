# hart container image. Build from the repo root:
#   docker build -f deploy/docker/Dockerfile -t hart .
FROM ubuntu:24.04 AS build
ARG MACHIN_VERSION=0.150.0
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl gcc libc6-dev libssl-dev libsqlite3-dev
WORKDIR /src
RUN base=https://github.com/javimosch/machin/releases/download/v$MACHIN_VERSION \
 && curl -fsSLO $base/machin-v$MACHIN_VERSION-linux-amd64 -O $base/SHA256SUMS.txt \
 && grep " machin-v$MACHIN_VERSION-linux-amd64\$" SHA256SUMS.txt | sha256sum -c - \
 && install -m 755 machin-v$MACHIN_VERSION-linux-amd64 /usr/local/bin/machin
COPY build.sh ./
COPY framework/ framework/
COPY src/ src/
RUN ./build.sh
# JSX runtime, pinned: an unpinned major tag moves under us.
RUN mkdir runtime && cd runtime \
 && curl -fsSL https://unpkg.com/react@18.3.1/umd/react.production.min.js -o react.js \
 && curl -fsSL https://unpkg.com/react-dom@18.3.1/umd/react-dom.production.min.js -o react-dom.js \
 && curl -fsSL https://unpkg.com/@babel/standalone@8.0.1/babel.min.js -o babel.js \
 && printf '%s  %s\n' \
    d949f1c3687aedadcedac85261865f29b17cd273997e7f6b2bfc53b2f9d4c4dd react.js \
    35f4f974f4b2bcd44da73963347f8952e341f83909e4498227d4e26b98f66f0d react-dom.js \
    b2d9709a77cc774eb21e6bb88fd2aee28261fa973b5c4d4a32dbe84bf28c93d5 babel.js | sha256sum -c -

FROM ubuntu:24.04
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl libssl3t64 libsqlite3-0 \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 65532 --home-dir /data hart \
 && install -d -o hart -g hart /data
COPY --from=build /src/hart /usr/local/bin/hart
COPY --from=build /src/runtime/ /opt/hart/runtime/
LABEL org.opencontainers.image.source=https://github.com/javimosch/machin-hart
ENV HOME=/data HART_DB=/data/hart.db HART_RUNTIME_DIR=/opt/hart/runtime
USER hart
WORKDIR /data
EXPOSE 8799
HEALTHCHECK --interval=30s --timeout=5s CMD curl -fsS http://127.0.0.1:8799/_health || exit 1
CMD ["hart", "serve", "8799", "--host", "0.0.0.0"]
