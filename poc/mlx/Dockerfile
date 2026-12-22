# syntax=docker/dockerfile:1
# Builds a Linux arm64 container image with Python mlx (Metal backend via metal-cpp / virtio-gpu)
# and mlx-lm. Staged by poc/mlx/build-image.sh, which supplies the macOS-built mlx.metallib,
# JIT kernel sources, and FetchContent dependencies produced by poc/mlx/build-mac.sh.

FROM debian:trixie-slim AS builder

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    clang \
    cmake \
    git \
    libblocksruntime-dev \
    libc++-dev \
    libc++abi-dev \
    liblapack-dev \
    liblapacke-dev \
    libopenblas-dev \
    lld \
    llvm \
    make \
    ninja-build \
    pkg-config \
    python3 \
    python3-dev \
    python3-pip \
    python3-venv \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build
COPY poc /build/poc
COPY mlx-src /build/mlx-src
COPY mlx-deps /build/mlx-deps
COPY mlx-jit /build/mlx-jit
COPY mlx.metallib /build/metallib/mlx.metallib
COPY build-python-guest.sh /build/build-python-guest.sh

RUN MTLCPP=/build/poc/mtlcpp \
    LIBCXX_OUT=/build/mtlcpp-libcxx \
    INSTALL_MLX_LM=0 \
    bash /build/build-python-guest.sh \
      /build/mlx-src \
      /build/mlx-deps \
      /build/mlx-jit \
      /build/metallib \
      /opt/mlx-venv

ARG INSTALL_MLX_LM=1
RUN if [ "$INSTALL_MLX_LM" = "1" ]; then \
      /opt/mlx-venv/bin/pip install --no-cache-dir mlx-lm && \
      test -f /opt/mlx-venv/lib/python*/site-packages/mlx/lib/mlx.metallib; \
    fi

FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    libblocksruntime0 \
    libc++1 \
    libc++abi1 \
    libgomp1 \
    liblapack3 \
    liblapacke \
    libopenblas0 \
    python3 \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder /opt/mlx-venv /opt/mlx-venv
COPY test_python_mlx.py /app/test_python_mlx.py

ENV PATH="/opt/mlx-venv/bin:${PATH}"
# Batch more ops/bytes per MTLCommandBuffer over virtio-gpu (cut commits/token ~10x on MoE models;
# overridable at runtime with `container run -e MLX_MAX_MB_PER_BUFFER=...`).
ENV MLX_MAX_MB_PER_BUFFER=500
ENV MLX_MAX_OPS_PER_BUFFER=500
WORKDIR /app

CMD ["python3", "/app/test_python_mlx.py"]
