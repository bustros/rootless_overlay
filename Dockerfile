FROM --platform=$BUILDPLATFORM golang:1.26-alpine AS build
ARG TARGETOS
ARG TARGETARCH
WORKDIR /src
COPY go.mod ./
COPY cmd/ ./cmd/
COPY internal/ ./internal/
RUN go test ./... && CGO_ENABLED=0 GOOS="$TARGETOS" GOARCH="$TARGETARCH" \
    go build -trimpath -ldflags="-s -w" -o /rootless-overlay ./cmd/rootless-overlay

FROM alpine:3.23 AS runtime
RUN apk add --no-cache iproute2 iptables iptables-legacy
COPY --from=build /rootless-overlay /usr/local/bin/rootless-overlay
ENTRYPOINT ["/usr/local/bin/rootless-overlay"]

FROM scratch AS plugin-bundle
COPY --from=runtime / /rootfs/
COPY plugin/config.json /config.json

FROM runtime AS image
