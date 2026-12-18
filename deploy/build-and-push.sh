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
#   deploy/build-and-push.sh build
#   IMAGE=mirror.registry:5000/infra/rustxng:0.70.1-<commit> \
#   REGISTRY_USER=rustxng-push REGISTRY_PASSWORD=... INSECURE=1 \
#   deploy/build-and-push.sh push
#
# `build` needs no credential: it downloads crane, builds and checks the
# binary, and writes crane's archive and the layer to $OUT (default
# $CARGO_TARGET_DIR/image). `push` checks crane's archive again and pushes;
# give the password in REGISTRY_PASSWORD or in the file REGISTRY_PASSWORD_FILE.
# IMAGE_BASE and IMAGE_LAYER push another layer on another base the same way
# (the cluster's build runner image is made so).
# Run them as separate CI steps so build scripts never see the password. With
# no argument, the script does both.
#
# The base image's config is kept (USER 65532, no entrypoint), so the pod
# spec names the command: /usr/local/bin/rustxng --bind 0.0.0.0 --port 29483.
# `push` refuses a tag that exists and prints the pushed digest last; deploy
# by digest.
set -eu

phase="${1:-all}"
case "$phase" in
    build | push | all) ;;
    *)
        echo "usage: $0 [build|push|all]" >&2
        exit 2
        ;;
esac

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

out="${OUT:-${CARGO_TARGET_DIR:-target}/image}"
work="$(mktemp -d)"
serve_pid=""
trap '[ -z "$serve_pid" ] || kill "$serve_pid" 2>/dev/null; rm -rf "$work"' EXIT

build() {
    for tool in curl sha256sum tar objdump cargo; do
        command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
    done
    rm -rf "$out"
    mkdir -p "$out"

    echo "== crane $CRANE_VERSION ($crane_arch)"
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
        -o "$out/crane.tar.gz" \
        "https://github.com/google/go-containerregistry/releases/download/$CRANE_VERSION/go-containerregistry_Linux_$crane_arch.tar.gz"
    echo "$crane_sha256  $out/crane.tar.gz" | sha256sum -c -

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
    tar --create --file "$out/layer.tar" --directory "$root" \
        --owner=0 --group=0 --numeric-owner --mtime=@0 --sort=name usr
    sha256sum "$out/layer.tar"
}

push() {
    : "${IMAGE:?set IMAGE to registry/repository:tag}"
    : "${REGISTRY_USER:?set REGISTRY_USER}"
    layer="${IMAGE_LAYER:-$out/layer.tar}"
    test -f "$layer" || { echo "no $layer: run the build phase first" >&2; exit 1; }
    for tool in curl sha256sum tar python3; do
        command -v "$tool" >/dev/null || { echo "$tool is required" >&2; exit 1; }
    done

    # Checked again here: the build phase ran the repository's code.
    echo "$crane_sha256  $out/crane.tar.gz" | sha256sum -c -
    tar -xzf "$out/crane.tar.gz" -C "$work" crane
    crane="$work/crane"

    registry="${IMAGE%%/*}"
    rest="${IMAGE#*/}"
    repo="${rest%:*}"
    tag="${rest##*:}"
    if [ "$repo" = "$rest" ] || [ -z "$tag" ]; then
        echo "IMAGE must be registry/repository:tag" >&2
        exit 1
    fi
    scheme=https
    if [ "${INSECURE:-0}" = 1 ]; then
        scheme=http
    fi
    target="$scheme://$registry/v2/$repo"

    # The password goes to curl in a config file that the exit trap removes,
    # never on a command line.
    auth="$work/auth"
    if [ -n "${REGISTRY_PASSWORD_FILE:-}" ]; then
        password="$(cat "$REGISTRY_PASSWORD_FILE")"
    else
        : "${REGISTRY_PASSWORD:?set REGISTRY_PASSWORD or REGISTRY_PASSWORD_FILE}"
        password="$REGISTRY_PASSWORD"
    fi
    escaped="$(printf '%s:%s' "$REGISTRY_USER" "$password" | sed 's/[\\"]/\\&/g')"
    printf 'user = "%s"\n' "$escaped" >"$auth"
    unset password escaped

    status="$(curl -s -o /dev/null -w '%{http_code}' -K "$auth" "$scheme://$registry/v2/")"
    if [ "$status" != 200 ]; then
        echo "$registry refused $REGISTRY_USER's login (HTTP $status)" >&2
        exit 1
    fi
    accept='application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json'
    # Never report an existing tag's digest as ours: zot looks a name it does not
    # hold up on Docker Hub, so the tag may be someone else's image.
    if [ "$(curl -s -o /dev/null -w '%{http_code}' -K "$auth" -H "Accept: $accept" "$target/manifests/$tag")" = 200 ]; then
        echo "$IMAGE exists already. If an earlier run pushed it, its log has the digest;" >&2
        echo "otherwise find out who made it before deploying anything from it." >&2
        exit 1
    fi

    # crane assembles the image in a registry of its own on loopback; the blobs and
    # the manifest then go to $IMAGE as plain uploads. crane's own push asks first
    # whether the tag exists, and zot answers 503 for every tag it does not hold
    # (Docker Hub refuses the lookup), which crane takes as a failure.
    port="${LOCAL_REGISTRY_PORT:-5999}"
    mkdir "$work/registry"
    "$crane" registry serve --address "127.0.0.1:$port" --disk "$work/registry" >"$work/registry.log" 2>&1 &
    serve_pid=$!
    i=0
    until curl -fs -o /dev/null "http://127.0.0.1:$port/v2/"; do
        i=$((i + 1))
        if [ "$i" -gt 50 ]; then
            cat "$work/registry.log" >&2
            exit 1
        fi
        sleep 0.2
    done
    local_ref="127.0.0.1:$port/image:build"
    "$crane" append --platform "$platform" \
        --base "${IMAGE_BASE:-$BASE}" --new_layer "$layer" --new_tag "$local_ref"
    "$crane" manifest "$local_ref" >"$work/manifest.json"
    digest="$("$crane" digest "$local_ref")"
    media_type="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["mediaType"])' "$work/manifest.json")"
    blobs="$(python3 -I -c 'import json, sys; m = json.load(open(sys.argv[1])); print(" ".join([m["config"]["digest"]] + [l["digest"] for l in m["layers"]]))' "$work/manifest.json")"

    echo "== push $IMAGE"
    for blob in $blobs; do
        if [ "$(curl -s -o /dev/null -w '%{http_code}' -I -K "$auth" "$target/blobs/$blob")" = 200 ]; then
            echo "$blob: there already"
            continue
        fi
        "$crane" blob "127.0.0.1:$port/image@$blob" >"$work/blob"
        location="$(curl -sS --fail-with-body -K "$auth" -X POST -D - -o /dev/null "$target/blobs/uploads/" |
            tr -d '\r' | sed -n 's/^[Ll]ocation: *//p')"
        case "$location" in
            http://* | https://*) ;;
            *) location="$scheme://$registry$location" ;;
        esac
        case "$location" in
            *\?*) separator='&' ;;
            *) separator='?' ;;
        esac
        curl -sS --fail-with-body -K "$auth" -o /dev/null -T "$work/blob" \
            -H 'Content-Type: application/octet-stream' "$location${separator}digest=$blob"
        echo "$blob: uploaded"
    done
    curl -sS --fail-with-body -K "$auth" -X PUT -H "Content-Type: $media_type" \
        --data-binary @"$work/manifest.json" -D "$work/put.headers" -o /dev/null "$target/manifests/$tag"
    pushed="$(tr -d '\r' <"$work/put.headers" | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: *//p')"
    if [ "$pushed" != "$digest" ]; then
        echo "the registry stored $pushed, not $digest" >&2
        exit 1
    fi
    echo "$registry/$repo@$digest"
    echo "$digest"
}

case "$phase" in
    build) build ;;
    push) push ;;
    all)
        build
        push
        ;;
esac
