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
        'import (\n\t"bytes"\n\t"compress/zlib"\n\t"encoding/binary"\n',
        'import (\n\t"bytes"\n\t"compress/zlib"\n\t"encoding/binary"\n\t"encoding/hex"\n\t"fmt"\n',
    ),
    (
        '\tanswerFeatureString        = "FLS;POS:5;EOD:1;SW:1"\n',
        '\tanswerFeatureString        = "FLS;POS:5;EOD:1;SW:1"\n'
        '\tanswerFeatureStringH264    = "FLS;MS:-1;LF:-1;LTR;CABAC;POS:0;EOD:1;HTS:2;RR:3;SW:4;AR:16/9,5/8;XR:16/9,5/8;"\n'
        '\t// Native macOS (2026-12-21 log): with the HEVC-narrowed rule\n'
        '\t// formats=128 in an H.264 answer, AVConference configured\n'
        '\t// rxPayloadType=123 but its VideoPacketBuffer rejected every\n'
        '\t// keyframe ("Need image description"). 128 is the HEVC screen\n'
        '\t// answer narrowing of the offer bitmap 0xc3c3; for H.264 keep\n'
        '\t// the full offered bitmap so no field declares HEVC-only.\n'
        '\tanswerRuleFormatsH264      = screenFormats\n',
    ),
    (
        "\tpayload.addUint(1, payloadTypeHEVC)\n",
        "\tpayloadType, featureString, parameterSets := uint64(payloadTypeHEVC), answerFeatureString, uint64(parameterSetsHEVC)\n"
        "\truleFormats := uint64(answerVideoRuleFormats)\n"
        "\tif info.Codec == CodecH264 {\n"
        "\t\tpayloadType, featureString, parameterSets = payloadTypeH264, answerFeatureStringH264, parameterSetsH264\n"
        "\t\truleFormats = answerRuleFormatsH264\n"
        "\t}\n"
        "\tpayload.addUint(1, payloadType)\n",
    ),
    (
        "\t\trule.addUint(3, answerVideoRuleFormats)\n",
        "\t\trule.addUint(3, ruleFormats)\n",
    ),
    (
        "\tpayload.addBytes(3, []byte(answerFeatureString))\n\tpayload.addUint(4, parameterSetsHEVC)\n",
        "\tpayload.addBytes(3, []byte(featureString))\n\tpayload.addUint(4, parameterSets)\n",
    ),
    (
        # Feature string declares LTR; stream field 7 must agree (offer
        # sets it to 1). Answer previously sent 0 for H.264.
        "\tstream.addUint(7, boolUint(info.LTRP))\n",
        "\tstream.addUint(7, boolUint(info.LTRP || info.Codec == CodecH264))\n",
    ),
    (
        "func boolUint(value bool) uint64 {",
        "// DescribeAnswer renders every answer field AVConference may key\n"
        "// codec/size/decoder choice on, plus the full blob hex, for log\n"
        "// correlation with the Mac client log.\n"
        "func DescribeAnswer(info ServerVideoInfo, pixelFormat PixelFormats) string {\n"
        "\tpayloadType, featureString, parameterSets := uint64(payloadTypeHEVC), answerFeatureString, uint64(parameterSetsHEVC)\n"
        "\truleFormats := uint64(answerVideoRuleFormats)\n"
        "\tif info.Codec == CodecH264 {\n"
        "\t\tpayloadType, featureString, parameterSets = payloadTypeH264, answerFeatureStringH264, parameterSetsH264\n"
        "\t\truleFormats = answerRuleFormatsH264\n"
        "\t}\n"
        "\treturn fmt.Sprintf(\"codec=%v payloadType=%d ruleFormats=%#x parameterSets=%d feature=%q width=%d height=%d tiles=%d ltrp=%v pixelFormat=%d hdr=%#x endpointModel=%s blob=%s\",\n"
        "\t\tinfo.Codec, payloadType, ruleFormats, parameterSets, featureString,\n"
        "\t\tinfo.Width, info.Height, info.TilesPerFrame,\n"
        "\t\tinfo.LTRP || info.Codec == CodecH264, pixelFormat,\n"
        "\t\t1<<hdrModeStandard, answerEndpointModel,\n"
        "\t\thex.EncodeToString(answerVideoBlob(info, pixelFormat)))\n"
        "}\n\n"
        "func boolUint(value bool) uint64 {",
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
        'import (\n\t"context"\n',
        'import (\n\t"bytes"\n\t"context"\n',
    ),
    (
        'import (\n\t"bytes"\n\t"context"\n\t"encoding/binary"\n\t"errors"\n\t"fmt"\n\t"io"\n\t"log/slog"\n\t"math"\n\t"net"\n\t"slices"\n',
        'import (\n\t"bytes"\n\t"context"\n\t"encoding/binary"\n\t"errors"\n\t"fmt"\n\t"io"\n\t"log/slog"\n\t"math"\n\t"net"\n\t"slices"\n\t"strings"\n',
    ),
    (
        """\tcase clientPasteboard:""",
        """\tcase clientAccessibility:
\t\tif len(message) >= 17 {
\t\t\tfeature := binary.LittleEndian.Uint32(message[1:])
\t\t\tpeerMessage := binary.LittleEndian.Uint32(message[5:])
\t\t\tmessageID := binary.LittleEndian.Uint32(message[9:])
\t\t\tdata := message[17:]
\t\t\t// OSS 1.1.0 peer actions ride in an NSKeyedArchiver dictionary;
\t\t\t// the action string is plain in the bplist. Log it (takeOver
\t\t\t// timing feeds the media-preemption reason) without decoding.
\t\t\taction := ""
\t\t\tfor _, candidate := range []string{"takeOver", "occupied", "released", "query"} {
\t\t\t\tif bytes.Contains(data, []byte(candidate)) {
\t\t\t\t\taction = candidate
\t\t\t\t\tbreak
\t\t\t\t}
\t\t\t}
\t\t\ts.logger.Info("accessibility peer message", "feature", feature, "message", peerMessage,
\t\t\t\t"messageID", messageID, "action", action, "bytes", len(data))
\t\t\tif action == "takeOver" {
\t\t\t\ts.access.Lock()
\t\t\t\ts.peerTakeOverAt = time.Now()
\t\t\t\ts.access.Unlock()
\t\t\t}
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
#
# macOS ScreenSharing.app caveat (2026-12-20 device log): it requests a
# 3840x2160 virtual display, then SetEncodings/media, but never sends the
# media offer after our ports message, holding the media claim forever.
# Against OSS's own iOS server (which macOS can connect to, README) there
# is no resize round-trip before the ports message and the audio leg is
# enabled. So for large landscape requests (macOS-style; OSS iOS asks
# portrait-ish window sizes) defer the settle until the media offer
# arrives or 1.5s pass: a native endpoint (offer endpoint info is not
# OSS's hardcoded Mac14,3/2215.5.1/25G72) skips the settle entirely, an
# OSS endpoint settles on offer, and no offer falls back to settle +
# re-send ports. Portrait/small requests settle immediately as before.
patch("internal/rfb/server_session.go", [
    (
        "\tmedia            *media.ServerStream\n\tlastLayoutAnswer time.Time\n",
        "\tmedia            *media.ServerStream\n\tlastLayoutAnswer time.Time\n"
        "\tdisplayRequested [2]int // virtual-display size asked for, 0 = none\n"
        "\tdisplaySettle    bool   // a display request still needs settling\n"
        "\tdisplayDeferred  bool   // settle deferred until offer/timeout (large landscape request)\n"
        "\tdisplaySettleGen int    // generation of the pending settle, for timers\n"
        "\tmediaClaimedAt   time.Time\n"
        "\tmediaOfferAt     time.Time\n"
        "\tpeerTakeOverAt   time.Time\n"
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
        """	s.logger.Info("set encodings", "encodings", fmt.Sprint(encodings))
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
	// width/height (u32 BE each; see virtualDisplayMessage). Descriptor
	// maximum size is at 150/154, mode refresh (f64) at 184, HDR flag
	// (u32) at 192.
	requested := [2]int{}
	var point, maximum [2]int
	var refresh float64
	var hdr uint32
	if len(message) >= 184 {
		pixelWidth := int(binary.BigEndian.Uint32(message[168:]))
		pixelHeight := int(binary.BigEndian.Uint32(message[172:]))
		if pixelWidth >= 16 && pixelWidth <= 16384 && pixelHeight >= 16 && pixelHeight <= 16384 {
			requested = [2]int{pixelWidth, pixelHeight}
		}
		point = [2]int{int(binary.BigEndian.Uint32(message[176:])), int(binary.BigEndian.Uint32(message[180:]))}
		maximum = [2]int{int(binary.BigEndian.Uint32(message[150:])), int(binary.BigEndian.Uint32(message[154:]))}
	}
	if len(message) >= 196 {
		refresh = math.Float64frombits(binary.BigEndian.Uint64(message[184:]))
		hdr = binary.BigEndian.Uint32(message[192:])
	}
	// Large landscape requests are macOS ScreenSharing-style (3840x2160);
	// OSS iOS asks for portrait-ish window sizes and needs the settle
	// immediately. Defer the macOS-style settle until the media offer
	// (native viewers skip it) or a fallback timeout, so no resize
	// round-trip precedes the media ports message.
	deferred := requested[0] >= 1920 && requested[0] > requested[1]
	s.access.Lock()
	s.displayRequested = requested
	s.displaySettle = true
	s.displayDeferred = deferred
	s.displaySettleGen++
	generation := s.displaySettleGen
	s.access.Unlock()
	s.logger.Info("virtual display requested on fixed-size screen", "requested", requested,
		"point", point, "maximum", maximum, "refresh", refresh, "hdr", hdr,
		"bytes", len(message), "settleDeferred", deferred)
	if deferred {
		s.scheduleDisplaySettle(generation, 0)
		return
	}
	s.settleDisplayRequest()
}

func (s *ServerSession) scheduleDisplaySettle(generation, attempt int) {
	time.AfterFunc(1500*time.Millisecond, func() {
		s.settleDisplay(true, generation, attempt)
	})
}

// settleDisplayRequest is the setEncodings path: settle a pending
// non-deferred request once the initial layout has been sent.
func (s *ServerSession) settleDisplayRequest() {
	s.settleDisplay(false, 0, 0)
}

// settleDisplay answers a virtual-display request this fixed-size server
// cannot honour with a resize round-trip (requested size, then the real
// size), so clients waiting for the display to settle (OSS 1.1.0) release
// held video. Deferred requests only settle when forced (media offer or
// fallback timer); a viewer whose offer endpoint is not OSS's hardcoded
// Mac14,3/2215.5.1/25G72 (i.e. native ScreenSharing) skips the settle
// entirely, matching OSS's own iOS server, which never resizes. If the
// fallback timer fires with no offer yet, settle and re-send the media
// ports in case the viewer dropped the first ports message while
// reconfiguring its display.
func (s *ServerSession) settleDisplay(force bool, generation, attempt int) {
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
	if !s.displaySettle || s.ending || s.ctx.Err() != nil {
		s.access.Unlock()
		return
	}
	if generation != 0 && generation != s.displaySettleGen {
		s.access.Unlock()
		return
	}
	if s.displayDeferred && !force {
		s.access.Unlock()
		return
	}
	if !s.layoutSent {
		s.access.Unlock()
		if force && attempt < 20 {
			s.scheduleDisplaySettle(generation, attempt+1)
		}
		return
	}
	stream := s.media
	var stats media.ServerStreamStats
	if stream != nil {
		stats = stream.Stats()
	}
	if stats.Offered && !ossOfferEndpoint(stats.OfferEndpoint) {
		s.displaySettle = false
		s.displayDeferred = false
		s.access.Unlock()
		s.logger.Info("skipping virtual-display resize settle for native viewer",
			"endpoint", fmt.Sprintf("%q", stats.OfferEndpoint))
		return
	}
	s.displaySettle = false
	s.displayDeferred = false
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
		"requested", fake.Width, "x", fake.Height, "actual", screen.Width, "x", screen.Height,
		"forced", force, "offered", stats.Offered)
	if len(first) > 0 {
		s.send(framebufferUpdate(first...))
	}
	if len(second) > 0 {
		s.send(framebufferUpdate(second...))
	}
	if force && stream != nil && !stats.Offered {
		s.logger.Info("no media offer yet; re-sending media ports after display settle")
		s.send(mediaStreamUpdate(stream.PortsMessage()))
	}
}

// ossOfferEndpoint reports whether an offer's endpoint info matches Open
// Screen Sharing's hardcoded client identity (offer.go:
// endpointDeviceModel/endpointAVConferenceVersion/endpointOSBuild). The
// endpoint info is a protobuf blob; the strings are plain inside it.
func ossOfferEndpoint(endpoint string) bool {
	return strings.Contains(endpoint, "Mac14,3") &&
		strings.Contains(endpoint, "2215.5.1") &&
		strings.Contains(endpoint, "25G72")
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
				s.settleDisplay(true, 0, 0)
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
# Media preemption (personal single-user server, newest viewer wins):
# upstream claimMedia refuses a second viewer while the first holds the
# media claim, so a viewer that never sends its offer (macOS
# ScreenSharing, 2026-12-20 log) blocks every later viewer until it
# disconnects or the process restarts. Transfer the claim instead: the
# previous owner is notified with a busy error (OSS clients treat that
# as taken-over and do not retry; a takeOver peer message from the new
# viewer is already broadcast by the accessibility patch above), its
# media leg is closed before the new stream listens on the same UDP
# ports, and the preemption is logged with both addresses and how long
# the victim had been idle (no offer, or no RTCP since).
patch("internal/rfb/server.go", [
    (
        """func (s *Server) claimMedia(session *ServerSession) bool {
	s.access.Lock()
	defer s.access.Unlock()
	if s.mediaOwner != nil && s.mediaOwner != session {
		return false
	}
	s.mediaOwner = session
	return true
}
""",
        """// claimMedia transfers the single media claim to session and returns
// the previous owner (nil if none or session itself), which the caller
// must preempt outside the server lock.
func (s *Server) claimMedia(session *ServerSession) *ServerSession {
	s.access.Lock()
	defer s.access.Unlock()
	previous := s.mediaOwner
	s.mediaOwner = session
	if previous == session {
		return nil
	}
	return previous
}

func (s *Server) isMediaOwner(session *ServerSession) bool {
	s.access.Lock()
	defer s.access.Unlock()
	return s.mediaOwner == session
}
""",
    ),
])

patch("internal/rfb/server_session.go", [
    (
        """func (s *ServerSession) startMedia() {
	if !s.server.claimMedia(s) {
		s.logger.Info("media stream refused: another viewer has it")
		s.mediaWanted = false
		s.send(mediaStreamUpdate(media.ErrorMessage(media.ServerErrorBusy, media.ServerErrorBusySubCode)))
		return
	}
""",
        """func (s *ServerSession) startMedia() {
	victim := s.server.claimMedia(s)
	s.access.Lock()
	s.mediaClaimedAt = time.Now()
	s.mediaOfferAt = time.Time{}
	s.access.Unlock()
	if victim != nil {
		s.preemptMedia(victim)
	}
""",
    ),
    (
        """	stream, err := media.ListenServerStream(config)
	if err != nil {
		s.server.releaseMedia(s)
		s.mediaWanted = false
		s.logger.Warn("media stream", "error", err)
		s.send(mediaStreamUpdate(media.ErrorMessage(media.ServerErrorBadConfiguration, 0)))
		return
	}
""",
        """	stream, err := media.ListenServerStream(config)
	if err != nil {
		s.server.releaseMedia(s)
		s.mediaWanted = false
		s.logger.Warn("media stream", "error", err)
		s.send(mediaStreamUpdate(media.ErrorMessage(media.ServerErrorBadConfiguration, 0)))
		return
	}
	if !s.server.isMediaOwner(s) {
		// A newer viewer claimed the media stream while this one was
		// starting (and already preempted us); do not send ports.
		_ = stream.Close()
		s.mediaWanted = false
		s.logger.Info("media stream superseded by a newer viewer before ports")
		s.send(mediaStreamUpdate(media.ErrorMessage(media.ServerErrorBusy, media.ServerErrorBusySubCode)))
		return
	}
""",
    ),
    (
        """func (s *ServerSession) stopMedia() {""",
        """// preemptMedia closes victim's media leg after s took over the claim.
// The victim keeps its RFB session; only the media stream ends. Closing
// happens before s listens on the same UDP ports.
func (s *ServerSession) preemptMedia(victim *ServerSession) {
	victim.access.Lock()
	stream := victim.media
	victim.media = nil
	victim.mediaWanted = false
	claimedAt := victim.mediaClaimedAt
	offerAt := victim.mediaOfferAt
	victim.access.Unlock()
	var stats media.ServerStreamStats
	if stream != nil {
		stats = stream.Stats()
	}
	lastActivity := claimedAt
	if offerAt.After(lastActivity) {
		lastActivity = offerAt
	}
	if stats.LastClientReport.After(lastActivity) {
		lastActivity = stats.LastClientReport
	}
	idle := time.Duration(0)
	if !lastActivity.IsZero() {
		idle = time.Since(lastActivity)
	}
	s.access.Lock()
	takeOver := !s.peerTakeOverAt.IsZero() && time.Since(s.peerTakeOverAt) < 10*time.Second
	s.access.Unlock()
	reason := "newest-viewer"
	switch {
	case takeOver:
		reason = "accessibility-takeover"
	case !stats.Offered && idle > 10*time.Second:
		reason = "idle-no-offer"
	case stats.Offered && idle > 15*time.Second:
		reason = "idle-no-rtcp"
	}
	s.logger.Info("media stream preempted",
		"victim", victim.conn.RemoteAddr().String(), "victimSession", victim.id,
		"idle", idle.Round(time.Millisecond), "offered", stats.Offered,
		"clientReports", stats.ClientReports, "reason", reason)
	victim.logger.Info("media stream taken over by another viewer",
		"by", s.conn.RemoteAddr().String(), "idle", idle.Round(time.Millisecond), "reason", reason)
	victim.send(mediaStreamUpdate(media.ErrorMessage(media.ServerErrorBusy, media.ServerErrorBusySubCode)))
	if stream != nil {
		_ = stream.Close()
	}
}

func (s *ServerSession) stopMedia() {""",
    ),
    (
        """func (s *ServerSession) handleOffer(message []byte) {
	s.access.Lock()
	stream := s.media
	s.access.Unlock()
	if stream == nil {
		if s.server.mediaTakenBy(s) {
			s.send(mediaStreamUpdate(media.ErrorMessage(media.ServerErrorBusy, media.ServerErrorBusySubCode)))
		} else {
			s.logger.Debug("media offer without a media stream")
			s.send(mediaStreamUpdate(media.ErrorMessage(media.ServerErrorBadConfiguration, 0)))
		}
		return
	}
	err := stream.HandleOffer(message)
	if err != nil {
		s.logger.Debug("media offer", "error", err)
	}
}
""",
        """func (s *ServerSession) handleOffer(message []byte) {
	s.access.Lock()
	stream := s.media
	s.access.Unlock()
	if stream == nil {
		taken := s.server.mediaTakenBy(s)
		s.logger.Info("media offer without a media stream", "takenByAnotherViewer", taken, "bytes", len(message))
		if taken {
			s.send(mediaStreamUpdate(media.ErrorMessage(media.ServerErrorBusy, media.ServerErrorBusySubCode)))
		} else {
			s.send(mediaStreamUpdate(media.ErrorMessage(media.ServerErrorBadConfiguration, 0)))
		}
		return
	}
	s.access.Lock()
	s.mediaOfferAt = time.Now()
	settlePending := s.displaySettle
	settleGeneration := s.displaySettleGen
	s.access.Unlock()
	err := stream.HandleOffer(message)
	if err != nil {
		s.logger.Info("media offer failed", "error", err, "bytes", len(message))
		return
	}
	if settlePending {
		// Deferred (macOS-style) display request: OSS endpoints settle
		// now that media is starting, native endpoints skip the settle.
		s.settleDisplay(true, settleGeneration, 0)
	}
}
""",
    ),
    (
        """	default:
		s.logger.Debug("client message", "type", fmt.Sprintf("%#02x", message[0]), "bytes", len(message))
""",
        """	case clientViewerInfo:
		// Viewer info (0x21): version fields then a capability bitmap.
		// Logged verbatim: it distinguishes native ScreenSharing from
		// OSS clients in negotiation reports.
		var fields []uint32
		for offset := 6; offset+4 <= len(message) && len(fields) < 7; offset += 4 {
			fields = append(fields, binary.BigEndian.Uint32(message[offset:]))
		}
		bitmap := []byte{}
		if len(message) > 34 {
			bitmap = message[34:]
		}
		s.logger.Info("viewer info", "fields", fields, "bitmap", fmt.Sprintf("%x", bitmap), "bytes", len(message))
	default:
		s.logger.Debug("client message", "type", fmt.Sprintf("%#02x", message[0]), "bytes", len(message))
""",
    ),
])
print("[build-apple] media preemption patch applied", file=sys.stderr)

# Silent audio leg always announced, including while locked:
# macOS ScreenSharing never sent its media offer with audio=0 in the
# ports message (2026-12-20 log), and apple.31's locked-session
# audio=0 likely kept Mac from offering at all (2026-12-21 result).
# The leg is silent (OpenAudio source blocks, zero packets; no audio
# transmission), so announcing it changes negotiation shape only.
patch("internal/rfb/server_session.go", [(
    "\tconfig := s.server.options.Media\n",
    "\tconfig := s.server.options.Media\n"
    "\ts.logger.Info(\"media stream: announcing silent audio leg\", \"locked\", s.server.handlerLocked(), \"disableAudioLeg\", config.DisableAudioLeg)\n",
)])

# Negotiation logging + activity tracking in the media layer, and audio
# leg degradation: offer codecs/mode/tiles/audio/endpoint per viewer at
# Info (was Debug, invisible in device logs), last-RTCP time for the
# preemption idle calculation, answer codec in the started log, and a
# failed audio-leg bind no longer kills the video leg.
patch("internal/rfb/media/server_negotiation.go", [
    (
        "\tMode           int\n\tSSRC           uint32\n",
        "\tMode           int\n\tSSRC           uint32\n\tCodecs         []uint64 // payload types offered, video only\n\tEndpoint       string   // raw avcMediaStreamOptionRemoteEndpointInfo\n\tDirection      int64    // avcMediaStreamNegotiatorDirection, 0 if absent\n",
    ),
    (
        """	mode, _ := dictionary["avcMediaStreamNegotiatorMode"].(int64)
	stream.Mode = int(mode)
""",
        """	mode, _ := dictionary["avcMediaStreamNegotiatorMode"].(int64)
	stream.Mode = int(mode)
	if endpoint, isData := dictionary["avcMediaStreamOptionRemoteEndpointInfo"].([]byte); isData {
		stream.Endpoint = string(endpoint)
	}
	stream.Direction, _ = dictionary["avcMediaStreamNegotiatorDirection"].(int64)
""",
    ),
    (
        """	width, _ := settings.uint(4)
""",
        """	for _, payload := range settings.messages(3) {
		if payloadType, ok := payload.uint(1); ok {
			stream.Codecs = append(stream.Codecs, payloadType)
		}
	}
	width, _ := settings.uint(4)
""",
    ),
])

patch("internal/rfb/media/server_stream.go", [
    (
        'import (\n\t"context"\n\t"errors"\n',
        'import (\n\t"context"\n\t"errors"\n\t"fmt"\n',
    ),
    (
        "\tVideoTarget      netip.AddrPort\n\tAudioTarget      netip.AddrPort\n\tRunning          bool\n}",
        "\tVideoTarget      netip.AddrPort\n\tAudioTarget      netip.AddrPort\n\tRunning          bool\n\tOffered          bool\n\tLastClientReport time.Time\n\tOfferEndpoint    string\n\tOfferCodecs      []uint64\n}",
    ),
    (
        "\taccess          sync.Mutex\n\tclosed          bool\n",
        "\taccess          sync.Mutex\n\tclosed          bool\n\tlastReport      atomic.Int64 // unix nano of last authenticated client RTCP\n\tofferEndpoint   string\n\tofferCodecs     []uint64\n",
    ),
    (
        """	if !config.DisableAudioLeg {
		audioConn, err := config.ListenUDP(config.AudioPort)
		if err != nil {
			cancel()
			_ = videoConn.Close()
			return nil, E.Cause(err, "media: listen on UDP port ", config.AudioPort)
		}
		_ = audioConn.SetReadBuffer(serverReadBuffer)
		s.audio = newServerLeg("audio", audioConn, audioSampleRate, initial, config.Logger)
	}
""",
        """	if !config.DisableAudioLeg {
		audioConn, err := config.ListenUDP(config.AudioPort)
		if err != nil {
			// Degrade to video-only instead of failing the whole
			// stream if the audio port is unavailable.
			if config.Logger != nil {
				config.Logger.Warn("media: audio leg unavailable, continuing video-only",
					"port", config.AudioPort, "error", err)
			}
		} else {
			_ = audioConn.SetReadBuffer(serverReadBuffer)
			s.audio = newServerLeg("audio", audioConn, audioSampleRate, initial, config.Logger)
		}
	}
""",
    ),
    (
        """	s.logger.Debug("media offer", "video_mode", offer.Video.Mode, "audio_mode", offer.Audio.Mode,
		"width", offer.Video.Width, "height", offer.Video.Height, "frame_rate_60", offer.FrameRate60,
		"pixel_formats", offer.Video.PixelFormats, "maximum_bitrate", offer.Video.MaximumBitrate)
""",
        """	s.offerEndpoint = offer.Video.Endpoint
	s.offerCodecs = offer.Video.Codecs
	s.logger.Info("media offer", "video_mode", offer.Video.Mode, "audio_mode", offer.Audio.Mode,
		"audio_present", offer.Audio.Present, "direction", offer.Video.Direction,
		"width", offer.Video.Width, "height", offer.Video.Height, "tiles", offer.Video.TilesPerFrame,
		"frame_rate_60", offer.FrameRate60, "pixel_formats", offer.Video.PixelFormats,
		"maximum_bitrate", offer.Video.MaximumBitrate, "codecs", offer.Video.Codecs,
		"endpoint", fmt.Sprintf("%q", offer.Video.Endpoint))
""",
    ),
    (
        """	s.logger.Info("media stream started", "ssrc", info.SSRC, "width", info.Width, "height", info.Height,
		"sound", audio != nil, "target", s.video.currentTarget())
""",
        """	s.logger.Info("media stream started", "ssrc", info.SSRC, "width", info.Width, "height", info.Height,
		"codec", info.Codec, "tiles", info.TilesPerFrame, "pixel_format", answer.PixelFormat,
		"answer", DescribeAnswer(info, answer.PixelFormat),
		"sound", audio != nil, "target", s.video.currentTarget())
""",
    ),
    (
        """func (s *ServerStream) Stats() ServerStreamStats {
	s.access.Lock()
	stats := s.stats
	stats.Running = s.session != nil
	s.access.Unlock()
""",
        """func (s *ServerStream) Stats() ServerStreamStats {
	s.access.Lock()
	stats := s.stats
	stats.Running = s.session != nil
	stats.Offered = s.offered
	stats.OfferEndpoint = s.offerEndpoint
	stats.OfferCodecs = s.offerCodecs
	s.access.Unlock()
	if nano := s.lastReport.Load(); nano != 0 {
		stats.LastClientReport = time.Unix(0, nano)
	}
""",
    ),
    (
        """	leg.clientReports++
	missed := leg.latchLocked(from)
""",
        """	leg.clientReports++
	s.lastReport.Store(now.UnixNano())
	missed := leg.latchLocked(from)
""",
    ),
])
print("[build-apple] media negotiation logging patch applied", file=sys.stderr)

# Silent audio leg RTCP keepalive: our audio source sends no RTP packets
# (no system-audio capture), so output.started never becomes true and
# housekeep never sends RTCP sender reports on the audio leg.
# AVConference then tears the whole High Performance session down after
# ~6s with AVCAudioStream streamDidRTCPTimeOut ("Last RTCP packet
# receive time:nan", Mac log 2026-12-21 01:27:53-56, virtual-display
# sessions only). Synthesize a sender report for the audio leg even
# with zero packets sent so the RTCP timeout never fires. This is
# keepalive only, not audio transmission.
patch("internal/rfb/media/server_rtcp.go", [(
    """	output := l.outputs[active.ssrc]
	if output == nil || !output.started {
		return nil, false
	}
""",
    """	output := l.outputs[active.ssrc]
	if output == nil || !output.started {
		if l.name != "audio" || l.reports == nil {
			return nil, false
		}
		ntp := ntpTime(now)
		timestamp := uint32(now.Unix() * int64(l.clockRate))
		packet := senderReport(active.ssrc, ntp, timestamp, 0, 0)
		l.sentReports[l.sentNext] = sentReport{middle: uint32(ntp >> 16), at: now}
		l.sentNext = (l.sentNext + 1) % len(l.sentReports)
		return l.reports.appendProtected(nil, packet), true
	}
""",
)])
print("[build-apple] silent audio RTCP keepalive patch applied", file=sys.stderr)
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
