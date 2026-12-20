package main

import (
	"bytes"
	"encoding/binary"
	"testing"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
)

func avcc(nals ...[]byte) []byte {
	var out []byte
	for _, nal := range nals {
		out = binary.BigEndian.AppendUint32(out, uint32(len(nal)))
		out = append(out, nal...)
	}
	return out
}

func TestSplitAVCC(t *testing.T) {
	vps := []byte{0x40, 0x01, 1, 2, 3}
	aud := []byte{0x46, 0x01, 0x50}
	slice := []byte{0x26, 0x01, 9, 9, 9, 9}
	nals := splitAVCC(avcc(vps, aud, slice), media.CodecHEVC)
	if len(nals) != 2 {
		t.Fatalf("want 2 NALs (AUD dropped), got %d", len(nals))
	}
	if !bytes.Equal(nals[0], vps) || !bytes.Equal(nals[1], slice) {
		t.Fatalf("NAL mismatch: %x", nals)
	}
	if got := splitAVCC([]byte{0, 0, 0, 9, 1}, media.CodecHEVC); got != nil {
		t.Fatalf("truncated AU should yield no NALs, got %x", got)
	}
}

func TestPacketizeKeyframe(t *testing.T) {
	vps := []byte{32 << 1, 0x01, 1, 2, 3, 4}
	sps := []byte{33 << 1, 0x01, 5, 6, 7, 8, 9}
	pps := []byte{34 << 1, 0x01, 10, 11}
	idr := append([]byte{19 << 1, 0x01}, bytes.Repeat([]byte{0xab}, 3000)...)
	seq := uint16(100)
	packets := packetizeHEVC([][]byte{vps, sps, pps, idr}, 0x11223344, &seq, 24000)

	// 1 AP + ceil(3000/(1200-3)) FU packets.
	if len(packets) != 1+3 {
		t.Fatalf("want 4 packets, got %d", len(packets))
	}
	for i, packet := range packets {
		if packet[0] != 0x80 {
			t.Fatalf("packet %d version byte %#x", i, packet[0])
		}
		if got := binary.BigEndian.Uint16(packet[2:4]); got != uint16(100+i) {
			t.Fatalf("packet %d seq %d", i, got)
		}
		if got := binary.BigEndian.Uint32(packet[4:8]); got != 24000 {
			t.Fatalf("packet %d timestamp %d", i, got)
		}
		if got := binary.BigEndian.Uint32(packet[8:12]); got != 0x11223344 {
			t.Fatalf("packet %d ssrc %#x", i, got)
		}
		marker := packet[1]&0x80 != 0
		if marker != (i == len(packets)-1) {
			t.Fatalf("packet %d marker %v", i, marker)
		}
		if packet[1]&0x7f != payloadTypeHEVC {
			t.Fatalf("packet %d payload type %d", i, packet[1]&0x7f)
		}
		if len(packet) > 12+maxRTPPayload {
			t.Fatalf("packet %d too large: %d", i, len(packet))
		}
	}
	// AP payload: type 48 header then length-prefixed VPS/SPS/PPS.
	ap := packets[0][12:]
	if nalType(ap) != 48 {
		t.Fatalf("first packet should be AP, type %d", nalType(ap))
	}
	// FU headers: S bit on first, E bit on last, original type preserved.
	fuFirst := packets[1][12:]
	if nalType(fuFirst) != 49 || fuFirst[2]&0x80 == 0 || fuFirst[2]&0x3f != 19 {
		t.Fatalf("bad first FU header %x", fuFirst[:3])
	}
	fuLast := packets[len(packets)-1][12:]
	if fuLast[2]&0x40 == 0 {
		t.Fatalf("last FU missing E bit: %x", fuLast[:3])
	}
	// Reassemble FU bodies and compare with the IDR body.
	var body []byte
	for _, packet := range packets[1:] {
		body = append(body, packet[12+3:]...)
	}
	if !bytes.Equal(body, idr[2:]) {
		t.Fatalf("FU reassembly mismatch: %d vs %d bytes", len(body), len(idr)-2)
	}
	if seq != 104 {
		t.Fatalf("seq should advance to 104, got %d", seq)
	}
}

func TestSplitAVCCH264(t *testing.T) {
	sps := []byte{0x67, 0x64, 0x00, 0x28, 1, 2, 3}
	aud := []byte{0x09, 0x10}
	pps := []byte{0x68, 0xee, 0x3c, 0x80}
	idr := []byte{0x65, 0x88, 9, 9}
	nals := splitAVCC(avcc(sps, aud, pps, idr), media.CodecH264)
	if len(nals) != 3 {
		t.Fatalf("want 3 NALs (AUD dropped), got %d", len(nals))
	}
	if !bytes.Equal(nals[0], sps) || !bytes.Equal(nals[1], pps) || !bytes.Equal(nals[2], idr) {
		t.Fatalf("NAL mismatch: %x", nals)
	}
	// An HEVC VPS (0x40...) must not be mistaken for an H.264 AUD and
	// vice versa: H.264 type is the low 5 bits of the single header byte.
	if got := splitAVCC(avcc([]byte{0x09}), media.CodecH264); len(got) != 0 {
		t.Fatalf("bare H.264 AUD should be dropped, got %x", got)
	}
}

func TestPacketizeH264Keyframe(t *testing.T) {
	sps := []byte{0x67, 0x64, 0x00, 0x28, 1, 2, 3, 4, 5}
	pps := []byte{0x68, 0xee, 0x3c, 0x80}
	idr := append([]byte{0x65}, bytes.Repeat([]byte{0xab}, 3000)...)
	seq := uint16(200)
	packets := packetizeH264([][]byte{sps, pps, idr}, 0x11223344, &seq, 48000)

	// 1 STAP-A + ceil(3000/(1200-2)) FU-A packets.
	if len(packets) != 1+3 {
		t.Fatalf("want 4 packets, got %d", len(packets))
	}
	for i, packet := range packets {
		if packet[0] != 0x80 {
			t.Fatalf("packet %d version byte %#x", i, packet[0])
		}
		if got := binary.BigEndian.Uint16(packet[2:4]); got != uint16(200+i) {
			t.Fatalf("packet %d seq %d", i, got)
		}
		if got := binary.BigEndian.Uint32(packet[4:8]); got != 48000 {
			t.Fatalf("packet %d timestamp %d", i, got)
		}
		if got := binary.BigEndian.Uint32(packet[8:12]); got != 0x11223344 {
			t.Fatalf("packet %d ssrc %#x", i, got)
		}
		marker := packet[1]&0x80 != 0
		if marker != (i == len(packets)-1) {
			t.Fatalf("packet %d marker %v", i, marker)
		}
		if packet[1]&0x7f != payloadTypeH264 {
			t.Fatalf("packet %d payload type %d", i, packet[1]&0x7f)
		}
		if len(packet) > 12+maxRTPPayload {
			t.Fatalf("packet %d too large: %d", i, len(packet))
		}
	}
	// STAP-A: type 24 header (nal_ref_idc copied from SPS), then
	// length-prefixed SPS/PPS.
	stap := packets[0][12:]
	if stap[0] != 0x78 {
		t.Fatalf("first packet should be STAP-A 0x78, got %#x", stap[0])
	}
	at := 1
	for _, want := range [][]byte{sps, pps} {
		size := int(binary.BigEndian.Uint16(stap[at:]))
		if !bytes.Equal(stap[at+2:at+2+size], want) {
			t.Fatalf("STAP-A unit mismatch: %x vs %x", stap[at+2:at+2+size], want)
		}
		at += 2 + size
	}
	if at != len(stap) {
		t.Fatalf("STAP-A trailing bytes: %d vs %d", at, len(stap))
	}
	// FU-A headers: indicator type 28 with IDR nal_ref_idc, S bit on
	// first, E bit on last, original type 5 preserved.
	fuFirst := packets[1][12:]
	if fuFirst[0] != 0x7c || fuFirst[1]&0x80 == 0 || fuFirst[1]&0x1f != 5 {
		t.Fatalf("bad first FU-A header %x", fuFirst[:2])
	}
	fuLast := packets[len(packets)-1][12:]
	if fuLast[1]&0x40 == 0 || fuLast[1]&0x80 != 0 {
		t.Fatalf("bad last FU-A header %x", fuLast[:2])
	}
	// Reassemble FU-A bodies and compare with the IDR body.
	var body []byte
	for _, packet := range packets[1:] {
		body = append(body, packet[12+2:]...)
	}
	if !bytes.Equal(body, idr[1:]) {
		t.Fatalf("FU-A reassembly mismatch: %d vs %d bytes", len(body), len(idr)-1)
	}
	if seq != 204 {
		t.Fatalf("seq should advance to 204, got %d", seq)
	}
	// Small non-keyframe AU: single-NAL packet, marker set.
	seq = 7
	single := packetizeH264([][]byte{{0x41, 0x9a, 1, 2}}, 1, &seq, 0)
	if len(single) != 1 || single[0][1] != 0x80|payloadTypeH264 || single[0][12] != 0x41 {
		t.Fatalf("bad single-NAL packet: %x", single)
	}
}
