package main

import (
	"context"
	"testing"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
)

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
}
