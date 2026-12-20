package main

import (
	"bytes"
	"encoding/binary"
	"testing"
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
	nals := splitAVCC(avcc(vps, aud, slice))
	if len(nals) != 2 {
		t.Fatalf("want 2 NALs (AUD dropped), got %d", len(nals))
	}
	if !bytes.Equal(nals[0], vps) || !bytes.Equal(nals[1], slice) {
		t.Fatalf("NAL mismatch: %x", nals)
	}
	if got := splitAVCC([]byte{0, 0, 0, 9, 1}); got != nil {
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
