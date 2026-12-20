# Test image: stock Ubuntu + one pinned DuckDB release + (optionally) one
# pinned Arrow GLib release from Apache's APT repository + Nim. Nothing
# project-specific is baked in; sources are mounted read-only at run time (see
# docker/run-tests.sh and `just docker-test`).
#
#   docker build -t nimdrake-test --build-arg DUCKDB_VERSION=2.0.1 --build-arg ARROW_VERSION=26.0.1 docker
#   docker run --rm --cap-add=SYS_PTRACE -v "$PWD:/src/NimDrake:ro" -v "$PWD/../narrow:/src/narrow:ro" nimdrake-test

ARG UBUNTU_VERSION=24.04
FROM ubuntu:${UBUNTU_VERSION}

ARG DUCKDB_VERSION=1.5.4
# Required for DuckDB releases not listed in install_duckdb below.
ARG DUCKDB_SHA256=""
# Empty: no Arrow GLib, so only the non-Arrow suites can run.
ARG ARROW_VERSION=""
ARG NIM_VERSION=2.4.4
ARG JUST_VERSION=1.60.0
ARG JUST_SHA256=c8f0c3c43a4ad4061857a491dce23427f2828f24cff2ebb6dd8d8024ba79a131

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl git gnupg lsb-release xz-utils unzip \
      gcc g++ clang pkg-config \
 && rm -rf /var/lib/apt/lists/*

# DuckDB, installed system-wide the way a distribution would (no pkg-config
# file, found through the linker path), so NimDrake's system lookup is what
# gets tested. 1.x ships a zip with libduckdb.so; 2.x renamed the asset to a
# tarball. Digests: 1.x from the GitHub release metadata, 2.0.1 recorded
# on download (the release publishes none).
RUN set -eu; \
    case "${DUCKDB_VERSION}" in \
      1.5.4) sum=838d98a85e697bab9935010c88a8c67d3312ccedcab4cb4a0ba01da65113bb70 ;; \
      2.0.1) sum=e25502612fed533a243b61f23a2a574daad030e7e88906222a5f0ab30d06769e ;; \
      *)     sum="${DUCKDB_SHA256}" ;; \
    esac; \
    [ -n "$sum" ] || { echo "DUCKDB_SHA256 is required for DuckDB ${DUCKDB_VERSION}" >&2; exit 1; }; \
    base="https://github.com/duckdb/duckdb/releases/download/v${DUCKDB_VERSION}"; \
    mkdir /tmp/duckdb && cd /tmp/duckdb; \
    case "${DUCKDB_VERSION}" in \
      1.*) curl -fsSLo pkg "$base/libduckdb-linux-amd64.zip" ;; \
      *)   curl -fsSLo pkg "$base/duckdb-shared-libs-linux-amd64.tar.gz" ;; \
    esac; \
    echo "$sum  pkg" | sha256sum -c -; \
    case "${DUCKDB_VERSION}" in 1.*) unzip -q pkg ;; *) tar -xzf pkg ;; esac; \
    install -m 0755 libduckdb.so /usr/local/lib/; \
    install -m 0644 duckdb*.h /usr/local/include/; \
    ldconfig; cd /; rm -rf /tmp/duckdb

# Apache Arrow's APT repository, pinned so every Arrow/Parquet package,
# dependencies included, is exactly ARROW_VERSION.
RUN set -eu; \
    [ -n "${ARROW_VERSION}" ] || exit 0; \
    curl -fsSLo /tmp/apache-arrow-apt-source.deb \
      "https://packages.apache.org/artifactory/arrow/ubuntu/apache-arrow-apt-source-latest-$(lsb_release -cs).deb"; \
    apt-get install -y --no-install-recommends /tmp/apache-arrow-apt-source.deb; \
    rm /tmp/apache-arrow-apt-source.deb; \
    printf 'Package: *arrow* *parquet*\nPin: version %s-*\nPin-Priority: 1001\n' \
      "${ARROW_VERSION}" > /etc/apt/preferences.d/apache-arrow; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      libarrow-glib-dev libarrow-dataset-glib-dev libparquet-glib-dev; \
    rm -rf /var/lib/apt/lists/*; \
    test "$(pkg-config --modversion arrow-glib)" = "${ARROW_VERSION}"

# Nim, from the official binary release, checked against its published digest.
RUN cd /tmp \
 && curl -fsSLO "https://nim-lang.org/download/nim-${NIM_VERSION}-linux_x64.tar.xz" \
 && curl -fsSL "https://nim-lang.org/download/nim-${NIM_VERSION}-linux_x64.tar.xz.sha256" | sha256sum -c - \
 && tar -xJf "nim-${NIM_VERSION}-linux_x64.tar.xz" -C /opt \
 && rm "nim-${NIM_VERSION}-linux_x64.tar.xz"
ENV PATH=/opt/nim-${NIM_VERSION}/bin:/root/.nimble/bin:${PATH} \
    NIMBLE_USE_SYSTEM_NIM=1

# just, which the test recipes run under.
RUN cd /tmp \
 && curl -fsSLO "https://github.com/casey/just/releases/download/${JUST_VERSION}/just-${JUST_VERSION}-x86_64-unknown-linux-musl.tar.gz" \
 && echo "${JUST_SHA256}  just-${JUST_VERSION}-x86_64-unknown-linux-musl.tar.gz" | sha256sum -c - \
 && tar -xzf "just-${JUST_VERSION}-x86_64-unknown-linux-musl.tar.gz" -C /usr/local/bin just \
 && rm "just-${JUST_VERSION}-x86_64-unknown-linux-musl.tar.gz"

COPY run-tests.sh /usr/local/bin/run-tests
ENTRYPOINT ["run-tests"]
