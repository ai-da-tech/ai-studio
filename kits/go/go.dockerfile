# syntax=docker/dockerfile:1
# Built in a Go image; only the toolchain and dlv go into the sandbox.
FROM golang:1 AS build
RUN go install github.com/go-delve/delve/cmd/dlv@latest \
    && go install golang.org/x/tools/gopls@latest \
    && mkdir -p /out/bin \
    && ln -s /usr/local/go/bin/go /out/bin/go \
    && ln -s /usr/local/go/bin/gofmt /out/bin/gofmt \
    && cp /go/bin/dlv /out/bin/dlv \
    && cp /go/bin/gopls /out/bin/gopls

FROM scratch
COPY --from=build /usr/local/go /usr/local/go
COPY --from=build /out/bin/ /usr/local/bin/
