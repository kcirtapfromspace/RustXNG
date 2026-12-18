#!/bin/sh
# Build the slim release binary and push an image that adds it, as one layer,
# to the pinned distroless base: the same image deploy/Dockerfile.hardened
# makes, without a container daemon, so it runs in a restricted Kubernetes
# pod (non-root, no privileges). One push per tag, which a create-only
# registry identity allows.
#
# Run from the repository root, in a Debian 12 Rust image (glibc 2.36, the
# runtime's) that has curl and binutils, as any user:
# docker.io/library/rust:1.100.1-bookworm@sha256:348bbd81d9ca743b08e1093f830fb4c0460cedbf34e99689bb8f68872a33efd8
#
#   IMAGE=mirror.registry.svc:5000/infra/rustxng:0.70.1-<commit> \
#   REGISTRY_USER=rustxng-push REGISTRY_PASSWORD_FILE=/run/secrets/push \
#   INSECURE=1 deploy/build-and-push.sh
#
# The base image's config is kept (USER 65532, no entrypoint), so the pod
# spec names the command: /usr/local/bin/rustxng --bind 0.0.0.0 --port 29483.
# Prints the pushed digest last; deploy by digest.
set -eu

: "${IMAGE:?set IMAGE to registry/repository:tag}"
: "${REGISTRY_USER:?set REGISTRY_USER}"
: "${REGISTRY_PASSWORD_FILE:?set REGISTRY_PASSWORD_FILE}"
BASE=gcr.io/distroless/cc-debian12:nonroot@sha256:9dac0a79194e45a7da0158a9c6da57b217585af0786db3845d1f0ec1a0dd182f
CRANE_VERSION=v0.22.1
case "$(uname -m)" in
    aarch64 | arm64)
        crane_arch=arm64
        crane_sha256=898c0cff975f898a33e8c4580bdafb0e7c02c7faa33374e946762f97c4ab7110
        platform=linux/arm64
        ;;
    x86_64)
        crane_arch=x86_64
        crane_sha256=0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0
        platform=linux/amd64
        ;;
    *)
        echo "unsupported architecture $(uname -m)" >&2
        exit 1
        ;;
esac

for tool in curl sha256sum tar objdump cargo; do
    command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
done

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

echo "== crane $CRANE_VERSION ($crane_arch)"
archive="$work/crane.tar.gz"
curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
    -o "$archive" \
    "https://github.com/google/go-containerregistry/releases/download/$CRANE_VERSION/go-containerregistry_Linux_$crane_arch.tar.gz"
echo "$crane_sha256  $archive" | sha256sum -c -
tar -xzf "$archive" -C "$work" crane
crane="$work/crane"

echo "== build $(git rev-parse HEAD 2>/dev/null || echo 'commit unknown')"
cargo fetch --locked
cargo build --frozen --release --bin rustxng --no-default-features
binary="${CARGO_TARGET_DIR:-target}/release/rustxng"
sh deploy/check-binary.sh "$binary"

echo "== layer"
root="$work/root"
install -D -m 0555 "$binary" "$root/usr/local/bin/rustxng"
install -d "$root/usr/share/doc/rustxng"
install -m 0444 LICENSE NOTICE "$root/usr/share/doc/rustxng/"
tar --create --file "$work/layer.tar" --directory "$root" \
    --owner=0 --group=0 --numeric-owner --mtime=@0 --sort=name usr
sha256sum "$work/layer.tar"

echo "== push $IMAGE"
insecure=""
if [ "${INSECURE:-0}" = 1 ]; then
    insecure="--insecure"
fi
registry="${IMAGE%%/*}"
"$crane" auth login $insecure "$registry" -u "$REGISTRY_USER" --password-stdin <"$REGISTRY_PASSWORD_FILE"
"$crane" append $insecure --platform "$platform" \
    --base "$BASE" --new_layer "$work/layer.tar" --new_tag "$IMAGE"
"$crane" digest $insecure "$IMAGE"
