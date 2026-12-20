package main

/*
#include "../bridge.h"
*/
import "C"

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
)

// The mediastream video clock is 24 kHz (media.videoClockRate in Open
// Screen Sharing; AVConference negotiates it for screen sharing), not the
// usual 90 kHz. Payload types mirror media.payloadTypeHEVC/H264.
const (
	videoClockRate   = 24000
	payloadTypeHEVC  = 100
	payloadTypeH264  = 123
	maxRTPPayload    = 1200 // conservative for Wi-Fi MTU + SRTP overhead
	packetQueueDepth = 240  // ~4 frames of a busy keyframe; drop beyond this

	// Answer feature strings, mirrored from the answerVideoBlob patch in
	// apple/build-apple.sh (keep in sync; logged at OpenVideo). EOD:1
	// means bit 1 of the feature-trailer control byte appended to the
	// last VCL NAL marks end-of-frame (see addFeatureTrailer); the H.264
	// POS:0/SW:4 values come from AVConference's H.264 feature list
	// (media.featureListH264 in Open Screen Sharing's offer.go), the HEVC
	// POS:5/SW:1 pair from its native screen answer.
	featureStringHEVC = "FLS;POS:5;EOD:1;SW:1"
	featureStringH264 = "FLS;MS:-1;LF:-1;LTR;CABAC;POS:0;EOD:1;HTS:2;RR:3;SW:4;AR:16/9,5/8;XR:16/9,5/8;"

	// featureTrailerEndOfFrame is the EOD bit (bit 1) of the control
	// byte VideoProcessing appends after the last VCL NAL's RBSP.
	featureTrailerEndOfFrame = 0x02
)

type videoFeed struct {
	b *bridge

	mu      sync.Mutex
	sources map[*videoSource]struct{}

	// Last parameter sets seen from the encoder, by NAL type. The
	// bridge prepends them to every keyframe from the VT format
	// description, but a PLI-forced IDR whose sample buffer carries no
	// format description (or an empty parameter-set list) would reach
	// the viewer without SPS/PPS and never decode; feedAU re-injects
	// the cached sets into any keyframe that lacks them.
	cacheMu    sync.Mutex
	cachedSets map[int][]byte
}

func newVideoFeed(b *bridge) *videoFeed {
	return &videoFeed{b: b, sources: make(map[*videoSource]struct{})}
}

// capBitrate bounds the encoder bitrate by resolution and codec. Clients
// ask for up to 60 Mbit/s regardless of screen size; at 640x1136 H.264 that
// produces huge frames, Wi-Fi loss, and PLI/IDR storms (the sliding-jank
// seen on iPhone SE). ~0.18 bit/pixel/frame for H.264, ~0.12 for HEVC,
// clamped to [2, 25] Mbit/s and never above the client's own maximum.
func capBitrate(clientMax int64, width, height int, codec media.Codec) int64 {
	bpp := 0.18
	if codec != media.CodecH264 {
		bpp = 0.12
	}
	cap := int64(float64(width*height) * 60 * bpp)
	cap = min(max(cap, 2_000_000), 25_000_000)
	if clientMax > 0 && clientMax < cap {
		return clientMax
	}
	return cap
}

func (f *videoFeed) open(request media.ServerVideoRequest, screen rfb.ServerScreen) (media.ServerVideoSource, error) {
	capped := capBitrate(request.MaximumBitrate, screen.Width, screen.Height, f.b.codec)
	f.b.logf("OpenVideo bitrate: client max %d, capped to %d for %dx%d %s",
		request.MaximumBitrate, capped, screen.Width, screen.Height, f.b.codec)
	// Answer pixel format must match what the encoder actually emits.
	// The H.264 VT encoder writes limited-range (video-range) 709 VUI
	// for BGRA input; answering PixelFormat420FullRange (1) told macOS
	// ScreenSharing the stream was full-range, contradicting the SPS.
	// Answer video-range (2) for H.264. HEVC keeps full-range, matching
	// Open Screen Sharing's own server default. (The media layer still
	// intersects this with the offer; the "media stream started" log
	// shows the final pixel_format.)
	pixelFormat := media.PixelFormat420FullRange
	featureString := featureStringHEVC
	profile := "HEVC Main"
	if f.b.codec == media.CodecH264 {
		pixelFormat = media.PixelFormat420VideoRange
		featureString = featureStringH264
		profile = "H.264 Main"
	}
	// Tiles: the viewer asks for 4, we answer 1 (single slice stream).
	// AVConference negotiates the smaller of offer/answer tiles, so 1
	// is a legal answer and the viewer must not wait for 4 bands.
	f.b.logf("OpenVideo answer: codec=%s profile=%s pixelFormat=%d (offered %#x) tiles=%d (requested %d) featureString=%q",
		f.b.codec, profile, uint32(pixelFormat), uint32(request.PixelFormats), 1, request.TilesPerFrame, featureString)
	var seed [6]byte
	_, _ = rand.Read(seed[:])
	source := &videoSource{
		feed: f,
		info: media.ServerVideoInfo{
			SSRC:          binary.BigEndian.Uint32(seed[0:4]) | 1,
			ReceiverSSRC:  request.ClientSSRC,
			Width:         screen.Width,
			Height:        screen.Height,
			FrameRate:     60,
			PixelFormat:   pixelFormat,
			TilesPerFrame: 1, // single band; encoder produces one slice stream
			Codec:         f.b.codec,
		},
		seq:        binary.BigEndian.Uint16(seed[4:6]),
		packets:    make(chan []byte, packetQueueDepth),
		done:       make(chan struct{}),
		maxBitrate: capped,
	}
	f.mu.Lock()
	f.sources[source] = struct{}{}
	first := len(f.sources) == 1
	f.mu.Unlock()

	f.b.mu.Lock()
	cb := f.b.callbacks
	f.b.mu.Unlock()
	if first {
		C.tv_call_video_start(cb, C.int(screen.Width), C.int(screen.Height), 60,
			C.int64_t(capped), C.int(request.Mode), C.int(request.TilesPerFrame))
	}
	C.tv_call_keyframe(cb)
	return source, nil
}

func (f *videoFeed) feed(au []byte, ptsMicros int64, keyframe bool) {
	f.mu.Lock()
	sources := make([]*videoSource, 0, len(f.sources))
	for source := range f.sources {
		sources = append(sources, source)
	}
	f.mu.Unlock()
	for _, source := range sources {
		source.feedAU(au, ptsMicros, keyframe)
	}
}

func (f *videoFeed) remove(source *videoSource) {
	f.mu.Lock()
	delete(f.sources, source)
	empty := len(f.sources) == 0
	f.mu.Unlock()
	if empty {
		f.b.mu.Lock()
		cb := f.b.callbacks
		f.b.mu.Unlock()
		C.tv_call_video_stop(cb)
	}
}

func (f *videoFeed) closeAll() {
	f.mu.Lock()
	sources := make([]*videoSource, 0, len(f.sources))
	for source := range f.sources {
		sources = append(sources, source)
	}
	f.mu.Unlock()
	for _, source := range sources {
		_ = source.Close()
	}
}

type videoSource struct {
	feed *videoFeed
	info media.ServerVideoInfo

	mu         sync.Mutex
	seq        uint16
	basePTS    int64 // microseconds, first AU
	haveBase   bool
	closed     bool
	maxBitrate int64
	bitrate    int64 // current adapted target, 0 = maxBitrate

	packets chan []byte
	done    chan struct{}
	arrival atomic.Int64 // unix nano of last fed AU
	dropped atomic.Uint64

	// Session diagnostics, logged on Close: distinguishes "server never
	// fed frames" from "client received media but did not present it"
	// (OSS 1.1.0 stuck-connecting reports). PLI/FIR never reach WriteRTCP
	// (the media layer turns them into RequestKeyFrame), so keyframe
	// requests are counted there; RR in WriteRTCP proves the client is
	// receiving RTP.
	fedAUs           atomic.Uint64
	fedKeyframes     atomic.Uint64
	queuedPackets    atomic.Uint64
	readPackets      atomic.Uint64
	keyframeRequests atomic.Uint64
	rtcpPackets      atomic.Uint64
	receiverReports  atomic.Uint64

	// Keyframe diagnostics: pliPending marks that the next keyframe was
	// PLI/FIR-triggered (logged with its NAL layout, capped so a PLI
	// storm does not flood the log); spsLogged gates the one-time SPS
	// hex dump per source.
	pliPending atomic.Bool
	pliLogged  atomic.Uint64
	spsLogged  atomic.Bool
}

func (s *videoSource) Info() media.ServerVideoInfo { return s.info }

func (s *videoSource) PacketArrival() time.Time {
	nano := s.arrival.Load()
	if nano == 0 {
		return time.Now()
	}
	return time.Unix(0, nano)
}

func (s *videoSource) ReadPacket(ctx context.Context, buffer []byte) (int, bool, error) {
	select {
	case <-ctx.Done():
		return 0, false, ctx.Err()
	case <-s.done:
		return 0, false, errors.New("apple: video source closed")
	case packet := <-s.packets:
		s.readPackets.Add(1)
		return copy(buffer, packet), false, nil
	}
}

func (s *videoSource) RequestKeyFrame() error {
	s.keyframeRequests.Add(1)
	s.pliPending.Store(true)
	s.feed.b.mu.Lock()
	cb := s.feed.b.callbacks
	s.feed.b.mu.Unlock()
	C.tv_call_keyframe(cb)
	return nil
}

func (s *videoSource) Close() error {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.closed = true
	close(s.done)
	s.mu.Unlock()
	s.feed.b.logf("video source closed: fedAUs=%d fedKeyframes=%d queuedPackets=%d readPackets=%d "+
		"droppedAUs=%d keyframeRequests=%d rtcpPackets=%d receiverReports=%d",
		s.fedAUs.Load(), s.fedKeyframes.Load(), s.queuedPackets.Load(), s.readPackets.Load(),
		s.dropped.Load(), s.keyframeRequests.Load(), s.rtcpPackets.Load(), s.receiverReports.Load())
	s.feed.remove(s)
	return nil
}

// WriteRTCP receives the client RTCP after the media layer rewrote it:
// receiver reports and APP packets (PLI/FIR are turned into
// RequestKeyFrame by the media layer and never reach us).
func (s *videoSource) WriteRTCP(packet []byte) error {
	s.rtcpPackets.Add(1)
	for len(packet) >= 4 {
		length := (int(binary.BigEndian.Uint16(packet[2:4])) + 1) * 4
		if length < 4 || length > len(packet) {
			break
		}
		part := packet[:length]
		packet = packet[length:]
		if part[1] != 201 { // receiver report
			continue
		}
		s.receiverReports.Add(1)
		count := int(part[0] & 0x1f)
		if count == 0 || len(part) < 8+24 {
			continue
		}
		fractionLost := part[12] // first report block: fraction lost (1/256)
		s.adaptBitrate(fractionLost)
	}
	return nil
}

func (s *videoSource) adaptBitrate(fractionLost uint8) {
	s.mu.Lock()
	max := s.maxBitrate
	if max <= 0 {
		max = 20_000_000
	}
	current := s.bitrate
	if current <= 0 {
		current = max
	}
	next := current
	switch {
	case fractionLost > 25: // >10% loss: back off hard
		next = current * 3 / 4
	case fractionLost > 5: // >2% loss: back off gently
		next = current * 7 / 8
	case fractionLost == 0 && current < max:
		next = min(current*9/8, max)
	}
	if floor := min(max/4, 1_000_000); next < floor {
		next = floor
	}
	changed := next != s.bitrate && (next > s.bitrate*21/20 || next < s.bitrate*19/20 || s.bitrate == 0)
	s.bitrate = next
	s.mu.Unlock()
	if changed {
		s.feed.b.mu.Lock()
		cb := s.feed.b.callbacks
		s.feed.b.mu.Unlock()
		C.tv_call_bitrate(cb, C.int64_t(next))
	}
}

// feedAU packetizes one AVCC access unit into RTP packets (RFC 7798 for
// HEVC, RFC 6184 for the H.264 fallback).
func (s *videoSource) feedAU(au []byte, ptsMicros int64, keyframe bool) {
	codec := s.info.Codec
	nals := splitAVCC(au, codec)
	if len(nals) == 0 {
		return
	}
	// Dedupe/cache parameter sets and re-inject cached ones into a
	// keyframe that arrived without them (see videoFeed.cachedSets).
	s.feed.cacheMu.Lock()
	if s.feed.cachedSets == nil {
		s.feed.cachedSets = make(map[int][]byte)
	}
	var injected bool
	nals, injected = prepareAccessUnit(nals, codec, keyframe, s.feed.cachedSets)
	s.feed.cacheMu.Unlock()

	s.arrival.Store(time.Now().UnixNano())
	s.fedAUs.Add(1)
	if keyframe {
		keyframeNumber := s.fedKeyframes.Add(1)
		pliTriggered := s.pliPending.Swap(false)
		// Log the NAL layout of the first few keyframes and of
		// PLI-triggered ones (capped): distinguishes "IDR without
		// SPS/PPS" from "complete IDR the viewer still rejects".
		logLayout := keyframeNumber <= 8
		if pliTriggered && s.pliLogged.Add(1) <= 10 {
			logLayout = true
		}
		if logLayout || injected {
			s.feed.b.logf("keyframe AU #%d pli=%v injectedParameterSets=%v nals=%s",
				keyframeNumber, pliTriggered, injected, nalSummary(nals, codec))
		}
		if missing := missingParameterSets(nals, codec); len(missing) > 0 {
			s.feed.b.logf("keyframe AU #%d MISSING parameter sets %v nals=%s",
				keyframeNumber, missing, nalSummary(nals, codec))
		}
		if sps := findParameterSet(nals, codec, spsNALType(codec)); sps != nil && s.spsLogged.CompareAndSwap(false, true) {
			s.feed.b.logf("SPS (%d bytes): %s", len(sps), hex.EncodeToString(sps))
		}
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return
	}
	if !s.haveBase {
		s.basePTS = ptsMicros
		s.haveBase = true
	}
	timestamp := uint32((ptsMicros - s.basePTS) * videoClockRate / 1_000_000)
	var packets [][]byte
	if codec == media.CodecH264 {
		packets = packetizeH264(nals, s.info.SSRC, &s.seq, timestamp)
	} else {
		packets = packetizeHEVC(nals, s.info.SSRC, &s.seq, timestamp)
	}
	s.mu.Unlock()

	// Drop whole non-keyframe AUs when the consumer falls behind; a partial
	// AU is useless and would only corrupt the decoder until the next IDR.
	if !keyframe && len(s.packets)+len(packets) > packetQueueDepth {
		if s.dropped.Add(1)%60 == 1 {
			s.feed.b.logf("video queue full, dropping frames (total %d)", s.dropped.Load())
		}
		_ = s.RequestKeyFrame()
		return
	}
	for _, packet := range packets {
		select {
		case s.packets <- packet:
			s.queuedPackets.Add(1)
		case <-s.done:
			return
		default:
			// Keyframe overflow: drop the rest and ask for a fresh IDR.
			s.dropped.Add(1)
			_ = s.RequestKeyFrame()
			return
		}
	}
}

// splitAVCC splits 4-byte-length-prefixed NAL units, dropping AUDs
// (HEVC type 35 with a 2-byte header; H.264 type 9 with a 1-byte header).
func splitAVCC(au []byte, codec media.Codec) [][]byte {
	var nals [][]byte
	for len(au) >= 4 {
		size := int(binary.BigEndian.Uint32(au[:4]))
		au = au[4:]
		if size <= 0 || size > len(au) {
			break
		}
		nal := au[:size]
		au = au[size:]
		if codec == media.CodecH264 {
			if len(nal) >= 1 && nal[0]&0x1f != 9 { // 9 = AUD
				nals = append(nals, nal)
			}
		} else if len(nal) >= 2 && nalType(nal) != 35 { // 35 = AUD
			nals = append(nals, nal)
		}
	}
	return nals
}

func nalType(nal []byte) int {
	return int(nal[0]>>1) & 0x3f
}

// nalTypeOf returns the NAL unit type for either codec (HEVC: 6 bits
// after the forbidden bit; H.264: low 5 bits of the header byte).
func nalTypeOf(nal []byte, codec media.Codec) int {
	if len(nal) == 0 {
		return -1
	}
	if codec == media.CodecH264 {
		return int(nal[0] & 0x1f)
	}
	return nalType(nal)
}

func spsNALType(codec media.Codec) int {
	if codec == media.CodecH264 {
		return 7
	}
	return 33
}

// parameterSetTypes lists the parameter-set NAL types in canonical
// order: VPS/SPS/PPS for HEVC, SPS/PPS for H.264.
func parameterSetTypes(codec media.Codec) []int {
	if codec == media.CodecH264 {
		return []int{7, 8}
	}
	return []int{32, 33, 34}
}

func isParameterSetType(nalType int, codec media.Codec) bool {
	for _, t := range parameterSetTypes(codec) {
		if nalType == t {
			return true
		}
	}
	return false
}

func isVCLType(nalType int, codec media.Codec) bool {
	if codec == media.CodecH264 {
		return nalType >= 1 && nalType <= 5
	}
	return nalType < 32
}

func findParameterSet(nals [][]byte, codec media.Codec, want int) []byte {
	for _, nal := range nals {
		if nalTypeOf(nal, codec) == want {
			return nal
		}
	}
	return nil
}

func missingParameterSets(nals [][]byte, codec media.Codec) []int {
	var missing []int
	for _, t := range parameterSetTypes(codec) {
		if findParameterSet(nals, codec, t) == nil {
			missing = append(missing, t)
		}
	}
	return missing
}

// prepareAccessUnit normalizes the parameter sets of one access unit:
// duplicate leading parameter sets are dropped (VT sometimes emits them
// in-band on top of the bridge's format-description copies), the sets
// present are cached, and a keyframe missing sets gets the cached ones
// prepended in canonical order. cache is mutated; the caller holds the
// lock. Returns the (possibly rebuilt) NAL list and whether cached sets
// were injected.
func prepareAccessUnit(nals [][]byte, codec media.Codec, keyframe bool, cache map[int][]byte) ([][]byte, bool) {
	seen := make(map[int]bool)
	out := nals[:0:0]
	for _, nal := range nals {
		t := nalTypeOf(nal, codec)
		if isParameterSetType(t, codec) {
			if seen[t] {
				continue // duplicate parameter set
			}
			seen[t] = true
			if !bytes.Equal(cache[t], nal) {
				cache[t] = bytes.Clone(nal)
			}
		}
		out = append(out, nal)
	}
	if !keyframe {
		return out, false
	}
	var inject [][]byte
	for _, t := range parameterSetTypes(codec) {
		if !seen[t] && cache[t] != nil {
			inject = append(inject, cache[t])
		}
	}
	if len(inject) == 0 {
		return out, false
	}
	return append(inject, out...), true
}

// nalSummary renders "type(size)" pairs for keyframe diagnostics, plus
// the last VCL NAL's final byte before the feature trailer is appended
// (a native AVConference stream ends it with the EOD control byte).
func nalSummary(nals [][]byte, codec media.Codec) string {
	var sb strings.Builder
	lastVCLTail := -1
	for i, nal := range nals {
		if i > 0 {
			sb.WriteByte(' ')
		}
		t := nalTypeOf(nal, codec)
		fmt.Fprintf(&sb, "%d(%d)", t, len(nal))
		if isVCLType(t, codec) && len(nal) > 0 {
			lastVCLTail = int(nal[len(nal)-1])
		}
	}
	if lastVCLTail >= 0 {
		fmt.Fprintf(&sb, " lastVCLTail=%#02x", lastVCLTail)
	}
	return sb.String()
}

// addFeatureTrailer appends the AVConference feature-trailer control
// byte (EOD bit set: end of frame) to the last VCL NAL of the access
// unit. Native VideoProcessing encoders append this byte after the
// slice RBSP and the receiving side reads/strips it before decoding
// (Open Screen Sharing's depacketizer frameEnd reads bit 1 of the last
// VCL NAL; its server band positioner validates and rewrites exactly
// this byte). Our VT output has no trailer, so a native viewer reads
// the slice's real last byte as the control byte, strips it, and the
// slice no longer decodes — the constant PLI/FIR storm macOS
// ScreenSharing showed while the OSS client (which forces frame-end
// for a single band and hands the NAL to VT untouched) decoded fine.
// The OSS client tolerates the extra byte because native streams it
// already decodes carry it. Emulation prevention: if the RBSP ends in
// two zero bytes, an 0x03 escape precedes the control byte, as in
// server_band.go's place().
func addFeatureTrailer(nals [][]byte, codec media.Codec) [][]byte {
	last := -1
	for i, nal := range nals {
		if isVCLType(nalTypeOf(nal, codec), codec) {
			last = i
		}
	}
	if last < 0 {
		return nals
	}
	nal := nals[last]
	trailer := []byte{featureTrailerEndOfFrame}
	if len(nal) >= 2 && nal[len(nal)-1] == 0 && nal[len(nal)-2] == 0 {
		trailer = []byte{0x03, featureTrailerEndOfFrame}
	}
	out := make([][]byte, len(nals))
	copy(out, nals)
	out[last] = append(bytes.Clone(nal), trailer...)
	return out
}

// packetizeHEVC builds RTP packets for one access unit: aggregation packet
// for the parameter sets + first slice when they fit, single-NAL packets for
// small NALs, fragmentation units for large ones. Marker bit on the last
// packet of the AU.
func packetizeHEVC(nals [][]byte, ssrc uint32, seq *uint16, timestamp uint32) [][]byte {
	nals = addFeatureTrailer(nals, media.CodecHEVC)
	var payloads [][]byte

	// Aggregate leading non-VCL NALs (VPS/SPS/PPS/SEI) into one AP if the
	// whole group fits; otherwise emit them as single packets.
	lead := 0
	leadSize := 2 // AP header
	for lead < len(nals) && nalType(nals[lead]) >= 32 {
		leadSize += 2 + len(nals[lead])
		lead++
	}
	if lead > 1 && leadSize <= maxRTPPayload {
		ap := make([]byte, 0, leadSize)
		// AP NAL header: type 48, layer 0, TID 1 (copy forbidden/layer/TID
		// bits from the first aggregated NAL where sensible).
		ap = append(ap, 48<<1, 0x01)
		for _, nal := range nals[:lead] {
			ap = binary.BigEndian.AppendUint16(ap, uint16(len(nal)))
			ap = append(ap, nal...)
		}
		payloads = append(payloads, ap)
		nals = nals[lead:]
	}

	for _, nal := range nals {
		if len(nal) <= maxRTPPayload {
			payloads = append(payloads, nal)
			continue
		}
		// FU: 2-byte FU NAL header (type 49) + 1-byte FU header.
		body := nal[2:]
		first := true
		for len(body) > 0 {
			chunk := min(len(body), maxRTPPayload-3)
			last := chunk == len(body)
			fu := make([]byte, 0, chunk+3)
			fu = append(fu, (nal[0]&0x81)|(49<<1), nal[1])
			fuHeader := byte(nalType(nal))
			if first {
				fuHeader |= 0x80
			}
			if last {
				fuHeader |= 0x40
			}
			fu = append(fu, fuHeader)
			fu = append(fu, body[:chunk]...)
			payloads = append(payloads, fu)
			body = body[chunk:]
			first = false
		}
	}

	return rtpPackets(payloads, payloadTypeHEVC, ssrc, seq, timestamp)
}

// avcCBox builds an ISO-BMFF avcC box (size + "avcC" +
// AVCDecoderConfigurationRecord) from one SPS and one PPS.
func avcCBox(sps, pps []byte) []byte {
	record := []byte{
		1,      // configurationVersion
		sps[1], // AVCProfileIndication
		sps[2], // profile_compatibility
		sps[3], // AVCLevelIndication
		0xff,   // reserved(6) + lengthSizeMinusOne=3 (4-byte lengths)
		0xe1,   // reserved(3) + numOfSequenceParameterSets=1
	}
	record = binary.BigEndian.AppendUint16(record, uint16(len(sps)))
	record = append(record, sps...)
	record = append(record, 1) // numOfPictureParameterSets
	record = binary.BigEndian.AppendUint16(record, uint16(len(pps)))
	record = append(record, pps...)
	box := binary.BigEndian.AppendUint32(nil, uint32(len(record)+8))
	box = append(box, "avcC"...)
	return append(box, record...)
}

// packetizeH264 builds RTP packets for one access unit (RFC 6184):
// parameter sets as an avcC box inside a STAP-A (see below), single-NAL
// packets for small NALs, FU-A fragmentation for large ones. Marker bit
// on the last packet of the AU.
func packetizeH264(nals [][]byte, ssrc uint32, seq *uint16, timestamp uint32) [][]byte {
	// Drop SEI (type 6): VT emits a 30-byte SEI on keyframes; native
	// AVConference streams do not carry it and its depacketizer may
	// reject the AU. OSS client tolerates either form.
	filtered := nals[:0:0]
	for _, nal := range nals {
		if len(nal) > 0 && nal[0]&0x1f == 6 {
			continue
		}
		filtered = append(filtered, nal)
	}
	nals = addFeatureTrailer(filtered, media.CodecH264)
	var payloads [][]byte

	// Parameter sets go out the way AVConference sends them: not as
	// plain SPS/PPS NAL units, but as an avcC decoder-configuration
	// record. Open Screen Sharing's depacketizer (processH264 /
	// avcCParameterSets) only needs that code path if native senders
	// do this, and it extracts the sets from an avcC box carried as a
	// STAP-A item whose first byte is the box size's top byte (0x00,
	// forbidden bit clear but NAL type 0, so it falls through to the
	// avcC parser). Plain SPS/PPS in a STAP-A decoded fine in the OSS
	// client but macOS ScreenSharing never initialized its decoder
	// (constant PLI/FIR, no picture), consistent with AVConference
	// looking for the avcC record to build its format description.
	// If either set is missing, fall back to single-NAL packets for
	// whatever parameter sets are present.
	sps := findParameterSet(nals, media.CodecH264, 7)
	pps := findParameterSet(nals, media.CodecH264, 8)
	if sps != nil && pps != nil && len(sps) >= 4 {
		box := avcCBox(sps, pps)
		stap := make([]byte, 0, 1+2+len(box))
		// STAP-A header: forbidden bit + nal_ref_idc from the SPS, type 24.
		stap = append(stap, (sps[0]&0xe0)|24)
		stap = binary.BigEndian.AppendUint16(stap, uint16(len(box)))
		stap = append(stap, box...)
		payloads = append(payloads, stap)
		rest := nals[:0:0]
		for _, nal := range nals {
			if t := nal[0] & 0x1f; t == 7 || t == 8 {
				continue
			}
			rest = append(rest, nal)
		}
		nals = rest
	}

	for _, nal := range nals {
		if len(nal) <= maxRTPPayload {
			payloads = append(payloads, nal)
			continue
		}
		// FU-A: 1-byte FU indicator (type 28) + 1-byte FU header.
		body := nal[1:]
		first := true
		for len(body) > 0 {
			chunk := min(len(body), maxRTPPayload-2)
			last := chunk == len(body)
			fu := make([]byte, 0, chunk+2)
			fu = append(fu, (nal[0]&0xe0)|28)
			fuHeader := nal[0] & 0x1f
			if first {
				fuHeader |= 0x80
			}
			if last {
				fuHeader |= 0x40
			}
			fu = append(fu, fuHeader)
			fu = append(fu, body[:chunk]...)
			payloads = append(payloads, fu)
			body = body[chunk:]
			first = false
		}
	}

	return rtpPackets(payloads, payloadTypeH264, ssrc, seq, timestamp)
}

func rtpPackets(payloads [][]byte, payloadType byte, ssrc uint32, seq *uint16, timestamp uint32) [][]byte {
	packets := make([][]byte, 0, len(payloads))
	for i, payload := range payloads {
		packet := make([]byte, 12, 12+len(payload))
		packet[0] = 0x80 // V=2, no padding/extension/CSRC
		packet[1] = payloadType
		if i == len(payloads)-1 {
			packet[1] |= 0x80 // marker: end of access unit
		}
		binary.BigEndian.PutUint16(packet[2:4], *seq)
		*seq++
		binary.BigEndian.PutUint32(packet[4:8], timestamp)
		binary.BigEndian.PutUint32(packet[8:12], ssrc)
		packet = append(packet, payload...)
		packets = append(packets, packet)
	}
	return packets
}
