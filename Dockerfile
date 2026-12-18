# Stage 1: build binaries and compile test binaries
FROM golang:1.22-alpine@sha256:1699c10032ca2582ec89a24a1312d986a3f094aed3d5c1147b19880afe40e052 AS gobuild

RUN apk add --no-cache gcc musl-dev

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .

RUN CGO_ENABLED=0 go test ./internal/... ./cmd/...

RUN CGO_ENABLED=0 go build -ldflags '-s -w' -o balena-extension-runtime ./cmd/balena-extension-runtime/
RUN ln -f balena-extension-runtime balena-extension-manager
RUN CGO_ENABLED=0 go test -c -o integration.test ./integration/
RUN CGO_ENABLED=0 go test -c -o e2e.test ./e2e/

# Stage 2: test image with Docker-in-Docker
FROM docker:25-dind@sha256:b41d0183012e2334aacd4e0b8e339b89246c4fdb7eada6cc86b0355f41328549 AS testimage

RUN apk add --no-cache bash e2fsprogs util-linux

COPY --from=gobuild /src/balena-extension-runtime /src/balena-extension-runtime
COPY --from=gobuild /src/balena-extension-manager /src/balena-extension-manager
COPY --from=gobuild /src/integration.test /src/integration.test
COPY --from=gobuild /src/e2e.test /src/e2e.test

# The runtime dials balena-engine's socket, which is what the host OS runs.
RUN ln -s /var/run/docker.sock /var/run/balena-engine.sock

# Register extension runtime so containers created with --runtime=extension
# go through our binary.
RUN mkdir -p /etc/docker && \
    echo '{"runtimes":{"extension":{"path":"/src/balena-extension-runtime"}}}' > /etc/docker/daemon.json

# Place e2e test binary in /src/e2e/ so the relative path ../balena-extension-runtime resolves.
RUN mkdir -p /src/e2e && cp /src/e2e.test /src/e2e/e2e.test

# Disable TLS so dockerd listens on unix socket only and docker CLI can connect.
ENV DOCKER_TLS_CERTDIR=

COPY <<'ENTRYPOINT' /src/run-tests.sh
#!/bin/bash
set -e

# Start dockerd in background (no TLS).
dockerd-entrypoint.sh &

# Wait for Docker daemon to be ready.
# Poll via socket existence + `docker version` (not `docker info`): concurrent
# `docker info` probes on Alpine/busybox contend with dockerd's own startup
# (spawning heavy Go binaries during the daemon's init races with it), and
# dockerd never completes listener setup. Lighter probes avoid the contention.
export DOCKER_HOST=unix:///var/run/docker.sock
echo "Waiting for Docker daemon..."
for i in $(seq 1 60); do
    if [ -S /var/run/docker.sock ] && docker version --format '.' >/dev/null 2>&1; then
        echo "Docker daemon ready."
        break
    fi
    if [ "$i" -eq 60 ]; then
        echo "Timed out waiting for Docker daemon."
        exit 1
    fi
    sleep 1
done

# The runtime writes to the paths the device has, so the test image gets
# them.
mkdir -p /mnt/state /mnt/data /mnt/boot
mount --bind /mnt/state /mnt/state
mkdir -p /mnt/data/docker
mount --bind /var/lib/docker /mnt/data/docker

# The runtime resolves the block's partition through /dev/disk/by-state, so
# the boot mount must be a real block device. udev is not in this image, so
# the link is made by hand.
truncate -s 16M /boot.img
# The kernel hands out a loop index, but this container has its own /dev, so
# the node may be missing.
bootdev="$(losetup -f)"
[ -b "$bootdev" ] || mknod "$bootdev" b 7 "${bootdev##*loop}"
losetup "$bootdev" /boot.img
mkfs.ext4 -q -L balena-boot "$bootdev"
mount "$bootdev" /mnt/boot
mkdir -p /dev/disk/by-state
ln -sf "$bootdev" /dev/disk/by-state/balena-boot

# What "grub-editenv create" plus a set leaves behind, seeded by hand: grub is
# not in this image and the runtime's own reader is what the test exercises.
{
    printf '# GRUB Environment Block\n'
    printf 'kernel_override_trial=2\n'
} > /mnt/boot/bootenv
# Pad to grub's fixed block size, measured rather than hardcoded.
printf '%0.s#' $(seq 1 $((1024 - $(wc -c < /mnt/boot/bootenv)))) >> /mnt/boot/bootenv
[ "$(wc -c < /mnt/boot/bootenv)" = "1024" ] || { echo "seeded bootenv is not 1024 bytes"; exit 1; }

echo "=== Running integration tests ==="
/src/integration.test -test.v

echo "=== Running e2e tests ==="
cd /src/e2e && ./e2e.test -test.v

echo "=== All tests passed ==="
ENTRYPOINT

RUN chmod +x /src/run-tests.sh

CMD ["/src/run-tests.sh"]
