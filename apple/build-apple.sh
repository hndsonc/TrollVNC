#!/usr/bin/env bash
# Build the Go Apple-RFB adapter (apple/go) into a c-archive for iOS arm64:
#   apple/gen/libtrollvnc-apple.a  (+ generated header, unused; bridge.h is
#   the hand-maintained ABI)
#
# The Open Screen Sharing rfb/media packages are fetched at build time at a
# pinned tag instead of being vendored into this repo (GPLv3, ~15k lines).
# Only internal/{rfb,bgra,gss,outbox} are copied into apple/gen/oss.
#
# Usage:
#   apple/build-apple.sh              # fetch + build ios/arm64 c-archive
#   apple/build-apple.sh --assemble   # only assemble apple/gen/oss (no build)
#   OSS_SRC=/path/to/open-screen-sharing apple/build-apple.sh --assemble
#                                     # assemble from a local checkout
#
# Environment:
#   OSS_TAG   tag to fetch (default v1.0.3, the last release with the
#             iOS VNC server; the server was removed in v1.1.0)
#   GO        go binary (default: go from PATH)
set -euo pipefail

APPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GEN_DIR="$APPLE_DIR/gen"
OSS_DIR="$GEN_DIR/oss"
OSS_TAG="${OSS_TAG:-v1.0.3}"
OSS_REPO="https://github.com/nekohasekai/open-screen-sharing.git"
GO="${GO:-go}"

log() { echo "[build-apple] $*" >&2; }

assemble() {
    local src="$1"
    log "assembling $OSS_DIR from $src"
    rm -rf "$OSS_DIR"
    mkdir -p "$OSS_DIR/internal"
    for pkg in rfb bgra gss outbox; do
        cp -R "$src/internal/$pkg" "$OSS_DIR/internal/$pkg"
    done
    # Drop test files: they may import packages we do not copy.
    find "$OSS_DIR" -name '*_test.go' -delete

    # internal/gss uses the GSS/Kerberos framework on darwin+cgo. That is a
    # client-side Kerberos path we never exercise as a server, and the iOS
    # SDK does not ship GSS headers for app builds: force the stub on iOS.
    if [ -f "$OSS_DIR/internal/gss/gss.go" ]; then
        sed -i.bak 's#^//go:build darwin && cgo$#//go:build darwin \&\& !ios \&\& cgo#' "$OSS_DIR/internal/gss/gss.go"
        sed -i.bak 's#^//go:build !darwin || !cgo$#//go:build !darwin || ios || !cgo#' "$OSS_DIR/internal/gss/gss_stub.go"
        rm -f "$OSS_DIR/internal/gss/"*.bak
    fi

    # H.264 fallback for devices without an HEVC encoder (A9 and older):
    # upstream's server negotiation hardcodes HEVC. Add a Codec field to
    # ServerVideoInfo and select payload type / feature string / parameter
    # sets by it in answerVideoBlob. The H.264 feature string mirrors the
    # HEVC short form with featureListH264's POS:0 / SW:4 (offer.go).
    # Every replacement is asserted: if upstream changes shape, fail loudly
    # here instead of silently shipping an HEVC-only answer.
    python3 - "$OSS_DIR" <<'PYEOF'
import pathlib, sys
oss = pathlib.Path(sys.argv[1])

def patch(rel, pairs):
    path = oss / rel
    text = path.read_text()
    for old, new in pairs:
        count = text.count(old)
        assert count == 1, f"{rel}: pattern found {count}x (want 1): {old!r}"
        text = text.replace(old, new)
    path.write_text(text)

patch("internal/rfb/media/server_source.go", [(
    "\tPixelFormat   PixelFormats\n\tTilesPerFrame int\n}",
    "\tPixelFormat   PixelFormats\n\tTilesPerFrame int\n\tCodec         Codec // zero value = HEVC (upstream default)\n}",
)])

patch("internal/rfb/media/server_negotiation.go", [
    (
        '\tanswerFeatureString        = "FLS;POS:5;EOD:1;SW:1"\n',
        '\tanswerFeatureString        = "FLS;POS:5;EOD:1;SW:1"\n'
        '\tanswerFeatureStringH264    = "FLS;POS:0;EOD:1;SW:4"\n',
    ),
    (
        "\tpayload.addUint(1, payloadTypeHEVC)\n",
        "\tpayloadType, featureString, parameterSets := uint64(payloadTypeHEVC), answerFeatureString, uint64(parameterSetsHEVC)\n"
        "\tif info.Codec == CodecH264 {\n"
        "\t\tpayloadType, featureString, parameterSets = payloadTypeH264, answerFeatureStringH264, parameterSetsH264\n"
        "\t}\n"
        "\tpayload.addUint(1, payloadType)\n",
    ),
    (
        "\tpayload.addBytes(3, []byte(answerFeatureString))\n\tpayload.addUint(4, parameterSetsHEVC)\n",
        "\tpayload.addBytes(3, []byte(featureString))\n\tpayload.addUint(4, parameterSets)\n",
    ),
])
print("[build-apple] H.264 negotiation patch applied", file=sys.stderr)
PYEOF

    # Host-verification only: media/socket.go uses syscall.SO_REUSEPORT,
    # which Go's syscall package only defines on darwin. On Linux the value
    # is 15; patch the generated copy so `go vet`/`go test` run on Linux.
    # The macOS/iOS build never takes this branch.
    if [ "$(uname -s)" != "Darwin" ]; then
        sed -i.bak 's/syscall\.SO_REUSEPORT/15 \/* SO_REUSEPORT (linux) *\//' \
            "$OSS_DIR/internal/rfb/media/socket.go"
        rm -f "$OSS_DIR/internal/rfb/media/socket.go.bak"
    fi

    # Generated module for the copied tree. Dependency versions are pinned
    # to the ones Open Screen Sharing v1.0.3 itself uses (its go.mod).
    cat > "$OSS_DIR/go.mod" <<'EOF'
module github.com/nekohasekai/open-screen-sharing

go 1.26.0

require (
	github.com/sagernet/sing v0.9.5-0.20260917142815-f37989cadbf0
	golang.org/x/sys v0.48.0
)
EOF
    cp "$src/LICENSE" "$OSS_DIR/LICENSE" 2>/dev/null || true
    if command -v "$GO" >/dev/null 2>&1; then
        (cd "$OSS_DIR" && "$GO" mod tidy)
    fi
    log "assembled: $(find "$OSS_DIR" -name '*.go' | wc -l | tr -d ' ') Go files"
}

fetch() {
    local dest="$GEN_DIR/oss-src"
    if [ -d "$dest/.git" ]; then
        log "updating cached checkout in $dest"
        git -C "$dest" fetch --depth 1 origin "refs/tags/$OSS_TAG:refs/tags/$OSS_TAG"
        git -C "$dest" checkout -q "$OSS_TAG"
    else
        log "fetching $OSS_REPO @ $OSS_TAG"
        rm -rf "$dest"
        git clone --depth 1 --branch "$OSS_TAG" "$OSS_REPO" "$dest"
    fi
    echo "$dest"
}

mkdir -p "$GEN_DIR"
if [ -n "${OSS_SRC:-}" ]; then
    assemble "$OSS_SRC"
else
    assemble "$(fetch)"
fi

if [ "${1:-}" = "--assemble" ]; then
    log "assemble-only mode; skipping build"
    exit 0
fi

# Resolve module dependencies (sing, x/sys) for both modules.
log "go mod tidy (apple/go)"
(cd "$APPLE_DIR/go" && "$GO" mod tidy)

if [ "$(uname -s)" != "Darwin" ]; then
    log "not on macOS: verifying with a host build instead of ios/arm64"
    (cd "$APPLE_DIR/go" && CGO_ENABLED=1 "$GO" vet ./... && "$GO" test ./...)
    log "host verification passed; run on macOS/Xcode for the c-archive"
    exit 0
fi

SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path)"
CLANG="$(xcrun --sdk iphoneos --find clang)"
log "building ios/arm64 c-archive with $CLANG (SDK $SDK_PATH)"
cd "$APPLE_DIR/go"
CGO_ENABLED=1 GOOS=ios GOARCH=arm64 \
    CC="$CLANG -arch arm64 -isysroot $SDK_PATH -miphoneos-version-min=15.0" \
    CGO_CFLAGS="-miphoneos-version-min=15.0" \
    CGO_LDFLAGS="-miphoneos-version-min=15.0" \
    "$GO" build -buildmode=c-archive -trimpath \
    -o "$GEN_DIR/libtrollvnc-apple.a" .
ls -lh "$GEN_DIR/libtrollvnc-apple.a"
log "done"
