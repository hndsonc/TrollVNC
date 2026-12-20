package main

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
)

type mediaSink struct {
	stopped chan error
}

func (s *mediaSink) VideoFormat(format media.VideoFormat)       {}
func (s *mediaSink) VideoAccessUnit(unit media.VideoAccessUnit) {}
func (s *mediaSink) AudioFormat(format media.AudioFormat)       {}
func (s *mediaSink) AudioPacket(packet media.AudioPacket)       {}
func (s *mediaSink) StreamStopped(err error) {
	select {
	case s.stopped <- err:
	default:
	}
}

func dialViewer(t *testing.T, ctx context.Context, address string) *rfb.Client {
	t.Helper()
	client, _ := dialViewerHandler(t, ctx, address)
	return client
}

func dialViewerHandler(t *testing.T, ctx context.Context, address string) (*rfb.Client, *resizeRecorder) {
	t.Helper()
	handler := &resizeRecorder{resizes: make(chan [2]int, 16)}
	client, err := rfb.Dial(ctx, rfb.Options{
		Address:  address,
		Username: "mobile",
		Password: "test-password",
	}, handler)
	if err != nil {
		t.Fatalf("Dial %s: %v", address, err)
	}
	go func() { _ = client.Run() }()
	return client, handler
}

func startViewerMedia(t *testing.T, client *rfb.Client) *mediaSink {
	t.Helper()
	sink := &mediaSink{stopped: make(chan error, 4)}
	err := client.StartMediaStream(media.OfferOptions{
		Codecs:        []media.Codec{media.CodecHEVC, media.CodecH264},
		TilesPerFrame: 4,
		Audio:         true,
	}, sink)
	if err != nil {
		t.Fatalf("StartMediaStream: %v", err)
	}
	return sink
}

func expectBusy(t *testing.T, sink *mediaSink, who string) {
	t.Helper()
	select {
	case err := <-sink.stopped:
		var refusal *media.ServerError
		if !errors.As(err, &refusal) || refusal.Type != media.ServerErrorBusy || refusal.SubCode != media.ServerErrorBusySubCode {
			t.Fatalf("%s stopped with %v, want busy refusal", who, err)
		}
	case <-time.After(5 * time.Second):
		t.Fatalf("%s was not preempted within 5s", who)
	}
}

func expectRunning(t *testing.T, sink *mediaSink, who string) {
	t.Helper()
	select {
	case err := <-sink.stopped:
		t.Fatalf("%s stopped unexpectedly: %v", who, err)
	case <-time.After(700 * time.Millisecond):
	}
}

// Newest authenticated viewer's media request preempts the current
// holder instead of being refused busy, so a viewer that holds the
// claim without streaming (macOS ScreenSharing never sending its
// offer) cannot block later viewers. Verified both ways round.
func TestMediaPreemption(t *testing.T) {
	if rc := startApple(15910, "iPhone SE", "mobile", "test-password", false, 640, 1136, 2, "iPhone8,4", 1); rc != 0 {
		t.Fatalf("startApple rc=%d", rc)
	}
	defer TVAppleStop()
	time.Sleep(200 * time.Millisecond)

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	first := dialViewer(t, ctx, "127.0.0.1:15910")
	defer first.Close()
	firstSink := startViewerMedia(t, first)
	expectRunning(t, firstSink, "first viewer")

	second := dialViewer(t, ctx, "127.0.0.1:15910")
	defer second.Close()
	secondSink := startViewerMedia(t, second)
	expectBusy(t, firstSink, "first viewer")
	expectRunning(t, secondSink, "second viewer")

	// The preempted viewer can take the stream back with a fresh
	// media request; the claim follows the newest request.
	time.Sleep(300 * time.Millisecond)
	firstSink = startViewerMedia(t, first)
	expectBusy(t, secondSink, "second viewer")
	expectRunning(t, firstSink, "first viewer (retaken)")
}

// A large landscape virtual-display request (macOS ScreenSharing asks
// 3840x2160) must not produce a resize round-trip before the media
// ports/offer; for an OSS endpoint the settle happens on offer instead.
func TestDeferredDisplaySettle(t *testing.T) {
	if rc := startApple(15920, "iPhone SE", "mobile", "test-password", false, 640, 1136, 2, "iPhone8,4", 1); rc != 0 {
		t.Fatalf("startApple rc=%d", rc)
	}
	defer TVAppleStop()
	time.Sleep(200 * time.Millisecond)

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	client, handler := dialViewerHandler(t, ctx, "127.0.0.1:15920")
	defer client.Close()
	time.Sleep(300 * time.Millisecond)
drain:
	for {
		select {
		case <-handler.resizes:
		default:
			break drain
		}
	}
	if err := client.SetVirtualDisplay(1920, 1080, 2, 3840, 2160); err != nil {
		t.Fatalf("SetVirtualDisplay: %v", err)
	}
	select {
	case size := <-handler.resizes:
		t.Fatalf("resize %v before media offer; settle should be deferred", size)
	case <-time.After(500 * time.Millisecond):
	}
	sink := startViewerMedia(t, client)
	var seen [][2]int
	deadline := time.After(5 * time.Second)
	for len(seen) < 2 || seen[len(seen)-1] != [2]int{640, 1136} {
		select {
		case size := <-handler.resizes:
			seen = append(seen, size)
		case err := <-sink.stopped:
			t.Fatalf("media stopped: %v (resizes %v)", err, seen)
		case <-deadline:
			t.Fatalf("settle resizes = %v, want [3840 2160] then [640 1136]", seen)
		}
	}
	found := false
	for _, size := range seen {
		if size == [2]int{3840, 2160} {
			found = true
		}
	}
	if !found {
		t.Fatalf("settle resizes = %v, missing requested [3840 2160]", seen)
	}
}
