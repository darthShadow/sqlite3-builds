# syntax=docker/dockerfile:1.5
# WHY: BuildKit syntax enables the cache mount used by the CLI build step.
FROM ghcr.io/linuxserver/baseimage-alpine:3.24

LABEL org.sqlite.static.binary.linux.x86_64.dockerfile.version="2.0.0"

ENTRYPOINT []
CMD ["/bin/sh"]

ARG SQLITE_AMALG_URL
ARG COMPRESS_SQLITE3
ARG MARCH
ARG SQLITE_AMALG_SHA3_256

# Version of SQLite to download (full url to sqlite-amalgamation.zip)
ENV SQLITE_URL_SRC="${SQLITE_AMALG_URL}"
ENV COMPRESSOR="${COMPRESS_SQLITE3}"
ENV MARCH="${MARCH}"
ENV SQLITE_AMALG_SHA3_256="${SQLITE_AMALG_SHA3_256}"
ENV CC="ccache gcc"
ENV CCACHE_DIR="/ccache"

RUN echo "**** Install Dependencies ****" && \
    echo >> /etc/apk/repositories && \
    echo "http://dl-cdn.alpinelinux.org/alpine/edge/community" >> /etc/apk/repositories &&  \
    apk update && apk upgrade &&  \
    apk add --no-cache \
        fakeroot \
        musl-dev \
        linux-headers \
        gcc \
        libgcc \
        ccache \
        coreutils \
        binutils \
        upx \
        file \
        wget \
        unzip \
        zlib-dev \
        zlib-static \
        libhistory \
        readline-static \
        readline-dev \
        ncurses-static \
        ncurses-dev

WORKDIR /app

COPY build/Build.sh /app/Build.sh
RUN --mount=type=cache,target=/ccache chmod +x /app/Build.sh && ./Build.sh cli "${SQLITE_URL_SRC}" "${COMPRESSOR}"
