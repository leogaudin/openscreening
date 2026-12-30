# The command line with ffmpeg, for any server: docker build -t screening engine
# The program in it needs nothing else from the system, so it also runs outside of the image.
FROM rust:1.99-alpine AS build
RUN apk add --no-cache musl-dev gcc make
WORKDIR /engine
COPY Cargo.toml Cargo.lock LICENCES.txt ./
COPY src src
RUN cargo build --release --locked && mv target/release/screening / && rm -r target

FROM alpine:3.25
RUN apk add --no-cache ffmpeg && mkdir -m 700 /films && chown nobody /films
COPY --from=build /screening /usr/local/bin/
USER nobody
ENV SCREENING_HOME=/films FILMS=/in
EXPOSE 8000
VOLUME /films
ENTRYPOINT ["screening"]
CMD ["serve"]
