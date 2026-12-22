# Kubernetes 1.36+ DRA driver (DRAConsumableCapacity + CDI) for metal-virtio.
# Multi-stage static linux/arm64 build with zero runtime dependencies.
FROM --platform=$BUILDPLATFORM golang:1.24-bookworm AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
ARG TARGETARCH=arm64
RUN CGO_ENABLED=0 GOOS=linux GOARCH=${TARGETARCH} go build -trimpath -ldflags="-s -w" -o /out/metal-virtio-dra-driver .

FROM gcr.io/distroless/static-debian12:nonroot
USER 0:0
COPY --from=build /out/metal-virtio-dra-driver /metal-virtio-dra-driver
ENTRYPOINT ["/metal-virtio-dra-driver"]
