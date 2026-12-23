# From the top of the repository: docker build -f relay/Dockerfile .
FROM node:24-alpine
ENV NODE_ENV=production DATA=/data PLAYER=/relay/player.html
WORKDIR /relay
COPY relay/*.mjs relay/*.pem Sources/ScreeningKit/Resources/player.html ./
RUN mkdir /data && chown node /data
USER node
VOLUME /data
EXPOSE 8080
HEALTHCHECK CMD wget -qO- http://127.0.0.1:8080/health || exit 1
CMD ["node", "main.mjs"]
