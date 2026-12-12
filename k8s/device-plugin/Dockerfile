# Capacity-aware Kubernetes Device Plugin for metal-virtio shared Mac GPU nodes.
# Build for the arm64 Linux node VM:
#   container build --platform linux/arm64 -t metal-virtio-device-plugin:dev k8s/device-plugin

FROM --platform=$BUILDPLATFORM golang:1.24-bookworm AS build
ARG TARGETOS=linux
ARG TARGETARCH=arm64

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w" -o /out/metal-virtio-device-plugin .

FROM scratch
COPY --from=build /out/metal-virtio-device-plugin /metal-virtio-device-plugin
ENTRYPOINT ["/metal-virtio-device-plugin"]
