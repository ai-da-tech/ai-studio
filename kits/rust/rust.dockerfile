# syntax=docker/dockerfile:1
FROM rust:1 AS build
RUN rustup component add rust-analyzer \
    && mkdir -p /out/bin && for tool in cargo rustc rustup rustfmt rust-lldb rust-gdb rust-analyzer; do \
      [ -e /usr/local/cargo/bin/$tool ] && ln -s /usr/local/cargo/bin/$tool /out/bin/$tool; done; true

FROM scratch
COPY --from=build /usr/local/rustup /usr/local/rustup
COPY --from=build /usr/local/cargo/bin /usr/local/cargo/bin
COPY --from=build /out/bin/ /usr/local/bin/
# The toolchain is read from here; crates download into the agent's own home.
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/home/agent/.cargo
