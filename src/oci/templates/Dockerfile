# ZYGOS OCI Container Build Recipe
# This Dockerfile demonstrates a production-grade multi-stage build for a WASM
# workload intended to run under the ZYGOS OCI runtime shim in Kubernetes/Containerd.

# --- Stage 1: Build the WebAssembly Application ---
FROM --platform=$BUILDPLATFORM rust:1.85-slim AS builder

WORKDIR /build

# Install the WASI target
RUN rustup target add wasm32-wasip1

# Copy source code and build the WASM binary
COPY . .
RUN cargo build --target wasm32-wasip1 --release

# --- Stage 2: Packaging the WebAssembly OCI Image ---
# We use a scratch/noop base image because the container will contain ONLY the
# WebAssembly bytecode. The ZYGOS runtime shim on the host will load and run
# this bytecode natively inside a secure VM sandbox.
FROM scratch

# Copy the compiled WebAssembly binary to the rootfs
COPY --from=builder /build/target/wasm32-wasip1/release/app.wasm /app.wasm

# Define the entrypoint as the WASM file.
# The ZYGOS OCI shim will parse the OCI config.json, extract this command,
# and execute "/app.wasm" under the secure ZYGOS runtime.
ENTRYPOINT ["/app.wasm"]
