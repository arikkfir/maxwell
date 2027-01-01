# syntax=docker/dockerfile:1

# The relay's image, built from the repository's root, since the relay shares its tools and signatures with messages/.
FROM golang:1.27.5-trixie@sha256:9e90ede802d84ae4c908cea5ebd9751386bd5c925d94e51c45b38844341e4e50 AS builder
ARG VERSION=dev
ENV CGO_ENABLED=0
COPY messages/go.mod messages/go.sum /source/messages/
COPY relay/go.mod relay/go.sum /source/relay/
COPY ci/go-mod-download.sh /source/ci/
WORKDIR /source/relay
RUN sh ../ci/go-mod-download.sh
COPY messages/agenttools /source/messages/agenttools
COPY messages/tunnelauth /source/messages/tunnelauth
COPY relay /source/relay
RUN go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" -o /relay .

FROM gcr.io/distroless/static:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=builder /relay /relay
USER 65532:65532
ENTRYPOINT ["/relay"]
