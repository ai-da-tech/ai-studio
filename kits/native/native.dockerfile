# syntax=docker/dockerfile:1
# Installed on plain Debian 13, the sandbox's own release: the mixin keeps only what the install adds to it.
# (Installing in the sandbox fails: its hardened mirror lacks some of clang's dependencies.)
FROM debian:trixie-slim
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends clang clangd lldb-19 gdb \
    && ln -sf /usr/bin/lldb-dap-19 /usr/local/bin/lldb-dap \
    && ln -sf /usr/bin/clang /usr/local/bin/cc \
    && ln -sf /usr/bin/clang++ /usr/local/bin/c++ \
    && rm -rf /var/lib/apt/lists/* /var/cache/apt/*
