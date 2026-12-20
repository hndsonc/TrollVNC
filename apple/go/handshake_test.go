package main

import (
	"context"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/bgra"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
)

type resizeRecorder struct {
	resizes chan [2]int
}

func (h *resizeRecorder) StateChanged(rfb.State)                      {}
func (h *resizeRecorder) FramebufferUpdated(rfb.Update)               {}
func (h *resizeRecorder) CursorChanged(*rfb.Cursor)                   {}
func (h *resizeRecorder) CursorMoved(int, int)                        {}
func (h *resizeRecorder) DisplaysChanged(*rfb.DisplayLayout)          {}
func (h *resizeRecorder) ClipboardReceived(*rfb.Clipboard)            {}
func (h *resizeRecorder) ClipboardFailed(rfb.ClipboardProblem, error) {}
func (h *resizeRecorder) Bell()                                       {}
func (h *resizeRecorder) KeyboardSourceChanged(rfb.KeyboardSource)    {}
func (h *resizeRecorder) StatusReceived(rfb.Status)                   {}
func (h *resizeRecorder) DeviceInfoReceived(rfb.DeviceInfo)           {}
func (h *resizeRecorder) RemoteDragChanged(*rfb.RemoteDrag)           {}
func (h *resizeRecorder) DropDestinationReceived(uint32, string)      {}
func (h *resizeRecorder) SystemCommandsChanged([]rfb.SystemCommand)   {}
func (h *resizeRecorder) ChooseSession(rfb.SessionRequest) (rfb.SessionChoice, error) {
	return rfb.SessionShareConsole, nil
}
func (h *resizeRecorder) ResizeFramebuffer(width, height int) (*bgra.Image, error) {
	h.resizes <- [2]int{width, height}
	return bgra.New(width, height), nil
}

// Local interop check: Open Screen Sharing's own client handshake
// (Probe + CheckLogin, SRP) against our adapter server.
func TestHandshakeSRP(t *testing.T) {
	// Full startup path (regression: logf used to deadlock on g.mu here).
	done := make(chan int, 1)
	go func() {
		done <- startApple(15900, "iPhone", "admin", "test-password", false, 1170, 2532, 3, "iPhone15,2", 0)
	}()
	select {
	case rc := <-done:
		if rc != 0 {
			t.Fatalf("startApple rc=%d", rc)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("startApple deadlocked")
	}
	defer TVAppleStop()
	time.Sleep(200 * time.Millisecond)

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	info, err := rfb.Probe(ctx, rfb.Options{Address: "127.0.0.1:15900"})
	if err != nil {
		t.Fatalf("Probe: %v", err)
	}
	t.Logf("probe: version=%v security=%v dialect=%v", info.Version, info.SecurityTypes, info.Dialect)

	info, err = rfb.CheckLogin(ctx, rfb.Options{
		Address:  "127.0.0.1:15900",
		Username: "admin",
		Password: "test-password",
	})
	if err != nil {
		t.Fatalf("CheckLogin: %v", err)
	}
	t.Logf("checklogin ok: %+v", info)
	// Accessibility command bit (0x24) must be advertised so Open Screen
	// Sharing 1.1.0 can send peer query/takeOver messages.
	if info.Commands[0x24/8]&(0x80>>(0x24%8)) == 0 {
		t.Fatalf("ServerInit commands %v missing accessibility bit 0x24", info.Commands)
	}

	// Virtual display (0x1d) must stay advertised (libsharing gates High
	// Performance on it), and a request against this fixed-size screen
	// must settle via a resize round-trip: requested size, then the real
	// size. OSS 1.1.0 holds video until that settle happens.
	if info.Commands[0x1d/8]&(0x80>>(0x1d%8)) == 0 {
		t.Fatalf("ServerInit commands %v missing virtual-display bit 0x1d", info.Commands)
	}
	handler := &resizeRecorder{resizes: make(chan [2]int, 16)}
	client, err := rfb.Dial(ctx, rfb.Options{
		Address:  "127.0.0.1:15900",
		Username: "admin",
		Password: "test-password",
	}, handler)
	if err != nil {
		t.Fatalf("Dial: %v", err)
	}
	defer client.Close()
	go func() { _ = client.Run() }()
	if err := client.SetVirtualDisplay(800, 600, 2, 1600, 1200); err != nil {
		t.Fatalf("SetVirtualDisplay: %v", err)
	}
	var seen [][2]int
	deadline := time.After(10 * time.Second)
	for len(seen) == 0 || seen[len(seen)-1] != [2]int{1170, 2532} || len(seen) < 2 {
		select {
		case size := <-handler.resizes:
			seen = append(seen, size)
		case <-deadline:
			t.Fatalf("virtual-display settle resizes = %v, want [1600 1200] then [1170 2532]", seen)
		}
	}
	found := false
	for _, size := range seen {
		if size == [2]int{1600, 1200} {
			found = true
		}
	}
	if !found {
		t.Fatalf("virtual-display settle resizes = %v, missing requested [1600 1200]", seen)
	}
	t.Logf("virtual-display settle resizes: %v", seen)
}
