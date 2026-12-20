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
# Accessibility viewer messages (client message 0x25, gated on the 0x24
# ServerInit command bit): Open Screen Sharing 1.1.0 sends peer
# query/occupied/takeOver messages this way before starting High
# Performance, expecting screensharingd to broadcast them to every viewer
# as server message 0x15 with message 0 and replyTo = messageID. Upstream
# v1.0.3's server neither advertises 0x24 nor parses 0x25 (readClientMessage
# would error and kill the session), so 1.1.0's takeover flow cannot work
# and a busy media stream leaves it stuck connecting. Advertise, parse,
# and broadcast like screensharingd.
# Lock-state gate (auto-unlock protection): apple.11 unlocks reliably;
# later builds that added RFB peer messages during the locked window
# broke it. While the device is locked, new negotiation messages
# (accessibility broadcasts, virtual-display settle) are queued and
# flushed only after unlock. The 0x24 command bit + 0x25 parsing stay
# pre-unlock: OSS 1.1.0 gates sending 0x25 on the bit (its
# accessibility.go) and an unparsed 0x25 would kill the session, so
# that is the minimal pre-unlock subset. Handler opt-in via
# DeviceLocked() bool; absent = never locked (upstream behaviour).
patch("internal/rfb/server.go", [(
    "func (s *Server) Sessions() []*ServerSession {",
    "func (s *Server) handlerLocked() bool {\n"
    "\thandler, ok := s.handler.(interface{ DeviceLocked() bool })\n"
    "\treturn ok && handler.DeviceLocked()\n"
    "}\n\n"
    "func (s *Server) Sessions() []*ServerSession {",
)])

patch("internal/rfb/server_messages.go", [
    (
        "\t0x00, 0x02, 0x03, 0x04, 0x05, 0x06, 0x09, 0x0a, 0x0b, 0x10, 0x12, 0x15, 0x17, 0x1c, 0x1d, 0x1f, 0x21,\n",
        "\t0x00, 0x02, 0x03, 0x04, 0x05, 0x06, 0x09, 0x0a, 0x0b, 0x10, 0x12, 0x15, 0x17, 0x1c, 0x1d, 0x1f, 0x21, 0x24,\n",
    ),
    (
        "\t0x1a, 0x1c, 0x1d, 0x1f, 0x21,\n",
        "\t0x1a, 0x1c, 0x1d, 0x1f, 0x21, 0x24, 0x25,\n",
    ),
])

patch("internal/rfb/server_events.go", [
    (
        "\tclientViewerInfo      = 0x21\n",
        "\tclientViewerInfo      = 0x21\n\tclientAccessibility   = 0x25\n",
    ),
    (
        """\tcase clientPasteboard:
\t\treturn counted(pasteboardHeaderSize, func(header []byte) int { return int(binary.BigEndian.Uint32(header[12:])) }, maximumPasteboard)""",
        """\tcase clientPasteboard:
\t\treturn counted(pasteboardHeaderSize, func(header []byte) int { return int(binary.BigEndian.Uint32(header[12:])) }, maximumPasteboard)
\tcase clientAccessibility:
\t\t// type + feature/message/messageID (u32 LE) + reserved u16 + length u16 LE
\t\treturn counted(17, func(header []byte) int { return int(binary.LittleEndian.Uint16(header[15:])) }, clientMessageLimit)""",
    ),
])

patch("internal/rfb/server_session.go", [
    (
        """\tcase clientPasteboard:""",
        """\tcase clientAccessibility:
\t\tif len(message) >= 17 {
\t\t\tfeature := binary.LittleEndian.Uint32(message[1:])
\t\t\tmessageID := binary.LittleEndian.Uint32(message[9:])
\t\t\tdata := message[17:]
\t\t\tpacket := make([]byte, 0, 15+len(data))
\t\t\tpacket = append(packet, 0x15)
\t\t\tpacket = binary.LittleEndian.AppendUint32(packet, feature)
\t\t\tpacket = binary.LittleEndian.AppendUint32(packet, 0)
\t\t\tpacket = binary.LittleEndian.AppendUint32(packet, messageID)
\t\t\tpacket = binary.LittleEndian.AppendUint16(packet, uint16(len(data)))
\t\t\tpacket = append(packet, data...)
\t\t\tif s.server.handlerLocked() {
\t\t\t\ts.access.Lock()
\t\t\t\ts.pendingAccessibility = append(s.pendingAccessibility, packet)
\t\t\t\ts.access.Unlock()
\t\t\t\ts.logger.Info("accessibility peer message queued until unlock")
\t\t\t\ts.ensureUnlockWaiter()
\t\t\t} else {
\t\t\t\tfor _, session := range s.server.Sessions() {
\t\t\t\t\tsession.send(packet)
\t\t\t\t}
\t\t\t}
\t\t}
\tcase clientPasteboard:""",
    ),
])
print("[build-apple] accessibility peer-message patch applied", file=sys.stderr)

# Fixed-size screen vs OSS 1.1.0 virtual-display wait: 1.1.0 removed the
# "!isIOS" exclusion from wantsVirtualDisplay, so it now requests a virtual
# display from iOS servers too and holds video presentation
# (pipeline.setHoldsVideo) until VirtualDisplayRequests settles — which
# requires a framebuffer resize (exact requested size, or any resize) or a
# matching virtual-display layout. This server advertises 0x1d (required:
# libsharing's SupportsHighPerformance = Accepts(0x1c) && Accepts(0x1d)) but
# cannot resize the physical screen; upstream answerDisplayRequest only
# re-sends the same layout, so 1.1.0 stays on "connecting" at 0 fps while
# media flows. Settle the request with a resize round-trip: report the
# requested size once, then immediately report the real size again. The
# media stream dimensions never change.
patch("internal/rfb/server_session.go", [
    (
        "\tmedia            *media.ServerStream\n\tlastLayoutAnswer time.Time\n",
        "\tmedia            *media.ServerStream\n\tlastLayoutAnswer time.Time\n"
        "\tdisplayRequested [2]int // virtual-display size asked for, 0 = none\n"
        "\tdisplaySettle    bool   // a display request still needs settling\n"
        "\tpendingAccessibility [][]byte // 0x15 broadcasts queued while locked\n"
        "\tunlockWaiter     bool   // unlock-flush goroutine running\n",
    ),
    (
        "\tcase clientDisplayConfig:\n"
        "\t\ts.logger.Debug(\"viewer asked for virtual displays, which the server cannot make\", \"bytes\", len(message))\n"
        "\t\ts.answerDisplayRequest()\n",
        "\tcase clientDisplayConfig:\n"
        "\t\ts.answerDisplayRequest(message)\n",
    ),
    (
        """	s.logger.Debug("set encodings", "encodings", fmt.Sprint(encodings))
	if len(rectangles) > 0 {
		s.send(framebufferUpdate(rectangles...))
	}
""",
        """	s.logger.Debug("set encodings", "encodings", fmt.Sprint(encodings))
	if len(rectangles) > 0 {
		s.send(framebufferUpdate(rectangles...))
	}
	s.settleDisplayRequest()
""",
    ),
    (
        """func (s *ServerSession) answerDisplayRequest() {
	now := time.Now()
	s.access.Lock()
	var rectangles []serverRectangle
	if s.layoutSent && now.Sub(s.lastLayoutAnswer) >= layoutAnswerInterval {
		s.lastLayoutAnswer = now
		rectangles = s.layoutLocked(s.screen)
	}
	s.access.Unlock()
	if len(rectangles) > 0 {
		s.send(framebufferUpdate(rectangles...))
	}
}
""",
        """func (s *ServerSession) answerDisplayRequest(message []byte) {
	// Message 0x1d: 4-byte header, 8-byte body head, 0x9c-byte descriptor,
	// then 0x1c-byte modes starting with pixel width/height and point
	// width/height (u32 BE each; see virtualDisplayMessage).
	requested := [2]int{}
	if len(message) >= 184 {
		pixelWidth := int(binary.BigEndian.Uint32(message[168:]))
		pixelHeight := int(binary.BigEndian.Uint32(message[172:]))
		if pixelWidth >= 16 && pixelWidth <= 16384 && pixelHeight >= 16 && pixelHeight <= 16384 {
			requested = [2]int{pixelWidth, pixelHeight}
		}
	}
	s.access.Lock()
	s.displayRequested = requested
	s.displaySettle = true
	s.access.Unlock()
	s.logger.Info("virtual display requested on fixed-size screen", "requested", requested)
	s.settleDisplayRequest()
}

// settleDisplayRequest answers a virtual-display request this fixed-size
// server cannot honour with a resize round-trip (requested size, then the
// real size), so clients waiting for the display to settle (OSS 1.1.0)
// release held video. No-op until the initial layout has been sent; the
// request is then settled from setEncodings.
func (s *ServerSession) settleDisplayRequest() {
	if s.server.handlerLocked() {
		s.access.Lock()
		pending := s.displaySettle
		s.access.Unlock()
		if pending {
			s.logger.Info("virtual-display settle deferred until unlock")
			s.ensureUnlockWaiter()
		}
		return
	}
	s.access.Lock()
	if !s.displaySettle || !s.layoutSent || s.ending {
		s.access.Unlock()
		return
	}
	s.displaySettle = false
	s.lastLayoutAnswer = time.Now()
	screen := s.screen
	if screen.Width <= 0 || screen.Height <= 0 {
		screen = s.server.handler.Screen()
	}
	fake := screen
	if s.displayRequested[0] > 0 {
		fake.Width, fake.Height = s.displayRequested[0], s.displayRequested[1]
	}
	if fake.Width == screen.Width && fake.Height == screen.Height {
		fake.Width += 2
	}
	first := s.layoutLocked(fake)
	second := s.layoutLocked(screen)
	s.access.Unlock()
	s.logger.Info("settling virtual display request with resize round-trip",
		"requested", fake.Width, "x", fake.Height, "actual", screen.Width, "x", screen.Height)
	if len(first) > 0 {
		s.send(framebufferUpdate(first...))
	}
	if len(second) > 0 {
		s.send(framebufferUpdate(second...))
	}
}

// ensureUnlockWaiter flushes queued accessibility broadcasts and the
// virtual-display settle once the device unlocks. Polls lock state;
// sends nothing while locked (apple.11 session shape during unlock).
func (s *ServerSession) ensureUnlockWaiter() {
	s.access.Lock()
	if s.unlockWaiter || s.ending {
		s.access.Unlock()
		return
	}
	s.unlockWaiter = true
	s.access.Unlock()
	go func() {
		defer func() {
			s.access.Lock()
			s.unlockWaiter = false
			s.access.Unlock()
		}()
		deadline := time.Now().Add(60 * time.Second)
		for time.Now().Before(deadline) {
			s.access.Lock()
			ending := s.ending
			s.access.Unlock()
			if ending {
				return
			}
			if !s.server.handlerLocked() {
				s.access.Lock()
				pending := s.pendingAccessibility
				s.pendingAccessibility = nil
				s.access.Unlock()
				for _, packet := range pending {
					for _, session := range s.server.Sessions() {
						session.send(packet)
					}
				}
				if len(pending) > 0 {
					s.logger.Info("flushed queued accessibility messages after unlock", "count", len(pending))
				}
				s.settleDisplayRequest()
				return
			}
			time.Sleep(250 * time.Millisecond)
		}
		s.logger.Info("unlock waiter timed out; queued messages dropped")
	}()
}
""",
    ),
])
print("[build-apple] fixed-size virtual-display settle patch applied", file=sys.stderr)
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
