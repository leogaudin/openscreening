# The relay with Cloudflare's open-source runtime, for any server: docker build relay
FROM node:24-slim AS runtime
WORKDIR /get
COPY package.json package-lock.json ./
RUN npm ci --ignore-scripts

FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates && rm -rf /var/lib/apt/lists/*
COPY --from=runtime /get/node_modules/@cloudflare/workerd-linux-*/bin/workerd /usr/local/bin/
WORKDIR /relay
COPY relay.capnp ./
COPY src src
RUN mkdir data && chown nobody data
USER nobody
VOLUME /relay/data
EXPOSE 8080
CMD ["workerd", "serve", "relay.capnp"]
