package main

/*
#include "../bridge.h"
*/
import "C"

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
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
	packetQueueDepth = 480  // ~8 frames of a busy keyframe; drop beyond this
)

type videoFeed struct {
	b *bridge

	mu      sync.Mutex
	sources map[*videoSource]struct{}
}

func newVideoFeed(b *bridge) *videoFeed {
	return &videoFeed{b: b, sources: make(map[*videoSource]struct{})}
}

func (f *videoFeed) open(request media.ServerVideoRequest, screen rfb.ServerScreen) (media.ServerVideoSource, error) {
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
			PixelFormat:   media.PixelFormat420FullRange,
			TilesPerFrame: 1, // single band; encoder produces one slice stream
			Codec:         f.b.codec,
		},
		seq:        binary.BigEndian.Uint16(seed[4:6]),
		packets:    make(chan []byte, packetQueueDepth),
		done:       make(chan struct{}),
		maxBitrate: request.MaximumBitrate,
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
			C.int64_t(request.MaximumBitrate), C.int(request.Mode), C.int(request.TilesPerFrame))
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
		return copy(buffer, packet), false, nil
	}
}

func (s *videoSource) RequestKeyFrame() error {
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
	s.feed.remove(s)
	return nil
}

// WriteRTCP receives the client RTCP after the media layer rewrote it:
// receiver reports and APP packets (PLI/FIR are turned into
// RequestKeyFrame by the media layer and never reach us).
func (s *videoSource) WriteRTCP(packet []byte) error {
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
	if next < 1_000_000 {
		next = 1_000_000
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
	s.arrival.Store(time.Now().UnixNano())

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

// packetizeHEVC builds RTP packets for one access unit: aggregation packet
// for the parameter sets + first slice when they fit, single-NAL packets for
// small NALs, fragmentation units for large ones. Marker bit on the last
// packet of the AU.
func packetizeHEVC(nals [][]byte, ssrc uint32, seq *uint16, timestamp uint32) [][]byte {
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

// packetizeH264 builds RTP packets for one access unit (RFC 6184):
// STAP-A aggregation for the leading SPS/PPS/SEI when they fit, single-NAL
// packets for small NALs, FU-A fragmentation for large ones. Marker bit on
// the last packet of the AU.
func packetizeH264(nals [][]byte, ssrc uint32, seq *uint16, timestamp uint32) [][]byte {
	var payloads [][]byte

	// Aggregate leading non-VCL NALs (SEI=6, SPS=7, PPS=8) into one STAP-A
	// if the whole group fits; otherwise emit them as single packets.
	lead := 0
	leadSize := 1 // STAP-A header
	for lead < len(nals) {
		if t := nals[lead][0] & 0x1f; t < 6 || t > 8 {
			break
		}
		leadSize += 2 + len(nals[lead])
		lead++
	}
	if lead > 1 && leadSize <= maxRTPPayload {
		stap := make([]byte, 0, leadSize)
		// STAP-A header: forbidden bit + nal_ref_idc from the first
		// aggregated NAL, type 24.
		stap = append(stap, (nals[0][0]&0xe0)|24)
		for _, nal := range nals[:lead] {
			stap = binary.BigEndian.AppendUint16(stap, uint16(len(nal)))
			stap = append(stap, nal...)
		}
		payloads = append(payloads, stap)
		nals = nals[lead:]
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
