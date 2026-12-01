# syntax=docker/dockerfile:1
FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
# The netcoredbg release AI Studio pins (NetCoreDbg.version), checked against its SHA-256.
ARG NETCOREDBG=3.2.0-1092
RUN case "$(uname -m)" in \
      x86_64) file=netcoredbg-linux-amd64.tar.gz; sum=080eb3b2d2152465f599d3b33d1ee6e747794e11cc0a3773ec689f5e5f2c5afa;; \
      aarch64) file=netcoredbg-linux-arm64.tar.gz; sum=065ff49badec8a695dbea2de6ab6a330c774a191e426a217ab8cc05250627ccb;; \
    esac \
    && curl -fsSL -o /tmp/netcoredbg.tgz https://github.com/Samsung/netcoredbg/releases/download/$NETCOREDBG/$file \
    && echo "$sum  /tmp/netcoredbg.tgz" | sha256sum -c - \
    && mkdir -p /out/lib /out/bin && tar -xzf /tmp/netcoredbg.tgz -C /out/lib \
    && ln -s /usr/share/dotnet/dotnet /out/bin/dotnet \
    && dotnet tool install --tool-path /out/tools csharp-ls --version 0.28.0 \
    && ln -s /usr/local/lib/dotnet-tools/csharp-ls /out/bin/csharp-ls \
    && ln -s /usr/local/lib/netcoredbg/netcoredbg /out/bin/netcoredbg

FROM scratch
COPY --from=build /usr/share/dotnet /usr/share/dotnet
COPY --from=build /out/lib/netcoredbg /usr/local/lib/netcoredbg
COPY --from=build /out/tools /usr/local/lib/dotnet-tools
COPY --from=build /out/bin/ /usr/local/bin/
# The sandbox has no ICU; debugging doesn't need cultures.
ENV DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 \
    DOTNET_CLI_TELEMETRY_OPTOUT=1 \
    DOTNET_NOLOGO=1
