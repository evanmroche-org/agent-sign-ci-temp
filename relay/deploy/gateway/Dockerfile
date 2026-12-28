# The push service. Build it from the folder relay/:
#   docker build -f deploy/gateway/Dockerfile -t agent-sign-gateway .
FROM golang:1.26.12-alpine@sha256:4d2cf55d41880773be5cf6ad35fbdd53d3555d44e476a7892594482eac973bbe AS build
ENV CGO_ENABLED=0 GOTOOLCHAIN=local GOFLAGS=-mod=readonly GOPROXY=off
WORKDIR /src
COPY go.mod go.sum ./
COPY cmd/agent-sign-gateway cmd/agent-sign-gateway
COPY internal/gateway internal/gateway
COPY internal/apns internal/apns
COPY internal/pushwire internal/pushwire
RUN go build -trimpath -ldflags "-s -w" -o /agent-sign-gateway ./cmd/agent-sign-gateway

# No shell and no other program.
FROM scratch
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /agent-sign-gateway /agent-sign-gateway
USER 65532:65532
ENTRYPOINT ["/agent-sign-gateway"]
CMD ["serve"]
