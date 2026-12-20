// Command apple is the Go side of TrollVNC's Apple high-performance mode.
//
// It embeds the Apple RFB + mediastream server from Open Screen Sharing
// v1.0.3 (internal/rfb, fetched at build time by apple/build-apple.sh into
// apple/gen/oss, GPLv3) and adapts it to TrollVNC's local capture/HID via
// the C ABI in apple/bridge.h. The Objective-C++ side (apple/bridge.mm)
// owns ScreenCapturer, the VideoToolbox encoder (HEVC, H.264 fallback), STHIDEventGenerator,
// clipboard, lock state and auto-unlock.
package main

/*
#include <stdlib.h>
#include <string.h>
#include "../bridge.h"
*/
import "C"

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"fmt"
	"log/slog"
	"net"
	"sync"
	"syscall"
	"unsafe"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
	"github.com/nekohasekai/open-screen-sharing/internal/rfb/media"
)

type bridge struct {
	mu        sync.Mutex
	callbacks C.TVAppleCallbacks
	server    *rfb.Server
	listener  net.Listener
	screen    rfb.ServerScreen
	codec     media.Codec // selected at start: HEVC, or H.264 fallback
	sessions  map[*rfb.ServerSession]struct{}
	video     *videoFeed
	input     *inputMapper
}

var g = &bridge{sessions: make(map[*rfb.ServerSession]struct{})}

func (b *bridge) logf(format string, args ...any) {
	msg := fmt.Sprintf(format, args...)
	cmsg := C.CString("[apple] " + msg)
	defer C.free(unsafe.Pointer(cmsg))
	// Deliberately no b.mu here: TVAppleStart logs while holding it, and
	// Go mutexes are not reentrant (that deadlocked server startup).
	// callbacks is set once via TVAppleSetCallbacks before TVAppleStart.
	C.tv_call_log(b.callbacks, cmsg)
}

//export TVAppleSetCallbacks
func TVAppleSetCallbacks(cb C.TVAppleCallbacks) {
	g.mu.Lock()
	g.callbacks = cb
	g.mu.Unlock()
}

//export TVAppleStart
func TVAppleStart(port C.int, name, username, password *C.char, noAuth C.int, width, height C.int, scale C.double, model *C.char, codec C.int) C.int {
	return C.int(startApple(int(port), C.GoString(name), C.GoString(username), C.GoString(password),
		noAuth != 0, int(width), int(height), float64(scale), C.GoString(model), int(codec)))
}

// codec values mirror TVAppleCodec* in bridge.h.
func startApple(port int, name, username, password string, noAuth bool, width, height int, scale float64, model string, codec int) int {
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.server != nil {
		return -1
	}
	g.screen = rfb.ServerScreen{
		Width:  width,
		Height: height,
		Scale:  scale,
		Model:  model,
	}
	if g.screen.Scale <= 0 {
		g.screen.Scale = 2
	}
	g.codec = media.CodecHEVC
	if codec == 1 { // TVAppleCodecH264: no HEVC encoder on this device
		g.codec = media.CodecH264
	}
	g.video = newVideoFeed(g)
	g.input = newInputMapper(g)

	logger := slog.New(slog.NewTextHandler(logWriter{b: g}, &slog.HandlerOptions{Level: slog.LevelInfo}))
	server, err := rfb.NewServer(rfb.ServerOptions{
		Name:             name,
		Username:         username,
		Password:         password,
		NoAuthentication: noAuth,
		Logger:           logger,
		Handler:          (*handler)(g),
		SystemCommands: []rfb.SystemCommand{
			rfb.SystemCommandLaunchpad, rfb.SystemCommandShowDesktop,
			rfb.SystemCommandMissionControl, rfb.SystemCommandAppWindows,
		},
		DeviceModel: model,
		Media: media.ServerStreamConfig{
			VideoPort: uint16(port) + 1,
			AudioPort: uint16(port) + 2,
			// Audio leg enabled (silent source, see OpenAudio): OSS's
			// own iOS server, which macOS ScreenSharing can connect
			// to, always announces both legs; with audio=0 in the
			// ports message macOS never sent its media offer in the
			// 2026-12-20 device log. A failed audio bind degrades to
			// video-only in the generated media layer.
			ListenUDP: listenMediaUDP,
		},
	})
	if err != nil {
		g.logf("NewServer: %v", err)
		return -2
	}
	listener, err := net.Listen("tcp", fmt.Sprintf(":%d", port))
	if err != nil {
		g.logf("listen %d: %v", port, err)
		return -3
	}
	g.server = server
	g.listener = listener
	go func() {
		err := server.Serve(listener)
		g.logf("serve ended: %v", err)
	}()
	g.logf("Apple RFB server listening on tcp/%d (mediastream udp/%d), screen %dx%d@%.0fx model %s codec %s",
		port, port+1, g.screen.Width, g.screen.Height, g.screen.Scale, g.screen.Model, g.codec)
	return 0
}

//export TVAppleStop
func TVAppleStop() {
	g.mu.Lock()
	server := g.server
	g.server = nil
	g.listener = nil
	video := g.video
	g.mu.Unlock()
	if video != nil {
		video.closeAll()
	}
	if server != nil {
		_ = server.Close()
	}
}

//export TVAppleFeedAccessUnit
func TVAppleFeedAccessUnit(data *C.uint8_t, length C.int, ptsMicros C.int64_t, keyframe C.int) {
	if data == nil || length <= 0 {
		return
	}
	au := C.GoBytes(unsafe.Pointer(data), length)
	g.mu.Lock()
	video := g.video
	g.mu.Unlock()
	if video != nil {
		video.feed(au, int64(ptsMicros), keyframe != 0)
	}
}

//export TVAppleScreenChanged
func TVAppleScreenChanged(width, height C.int, scale C.double) {
	g.mu.Lock()
	g.screen.Width = int(width)
	g.screen.Height = int(height)
	if scale > 0 {
		g.screen.Scale = float64(scale)
	}
	server := g.server
	g.mu.Unlock()
	if server != nil {
		server.ScreenChanged()
	}
}

//export TVAppleClipboardChanged
func TVAppleClipboardChanged() {
	g.mu.Lock()
	server := g.server
	g.mu.Unlock()
	if server != nil {
		server.ClipboardChanged()
	}
}

type logWriter struct{ b *bridge }

func (w logWriter) Write(p []byte) (int, error) {
	w.b.logf("%s", string(p))
	return len(p), nil
}

// handler implements rfb.ServerHandler.
type handler bridge

func (h *handler) b() *bridge { return (*bridge)(h) }

// DeviceLocked lets the generated server defer new negotiation
// messages (accessibility broadcasts, virtual-display settle, silent
// audio leg) until auto-unlock completes, keeping the locked session
// apple.11-shaped.
func (h *handler) DeviceLocked() bool {
	b := h.b()
	b.mu.Lock()
	cb := b.callbacks
	b.mu.Unlock()
	return C.tv_call_lock_state(cb) == 1
}

func (h *handler) Screen() rfb.ServerScreen {
	b := h.b()
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.screen
}

func (h *handler) SessionStarted(session *rfb.ServerSession) {
	b := h.b()
	b.mu.Lock()
	b.sessions[session] = struct{}{}
	count := len(b.sessions)
	cb := b.callbacks
	b.mu.Unlock()
	b.logf("viewer session started (%d live)", count)
	C.tv_call_session(cb, 1, C.int(count))
	// Locked-screen connect: ask the ObjC side to wake and auto-unlock.
	if C.tv_call_lock_state(cb) == 1 {
		b.logf("device is locked; requesting wake/auto-unlock")
		C.tv_call_wake_unlock(cb)
	}
}

func (h *handler) SessionEnded(session *rfb.ServerSession, err error) {
	b := h.b()
	b.mu.Lock()
	delete(b.sessions, session)
	count := len(b.sessions)
	cb := b.callbacks
	input := b.input
	b.mu.Unlock()
	b.logf("viewer session ended (%d live): %v", count, err)
	if input != nil {
		input.reset()
	}
	C.tv_call_session(cb, 0, C.int(count))
}

func (h *handler) HandleEvent(session *rfb.ServerSession, event rfb.ViewerEvent) {
	b := h.b()
	switch event := event.(type) {
	case rfb.ViewerPointer, rfb.ViewerKey, rfb.ViewerScroll, rfb.ViewerGesture, rfb.ViewerSystemCommand:
		b.mu.Lock()
		input := b.input
		b.mu.Unlock()
		if input != nil {
			input.handle(event)
		}
	case rfb.ViewerClipboard:
		if event.Clipboard != nil {
			if text, ok := event.Clipboard.Text(); ok {
				b.mu.Lock()
				cb := b.callbacks
				b.mu.Unlock()
				ctext := C.CString(text)
				C.tv_call_clipboard_set(cb, ctext)
				C.free(unsafe.Pointer(ctext))
			}
		}
	case rfb.ViewerClipboardSharing, rfb.ViewerMode:
		// Observe/control mode and clipboard sharing need no local action:
		// input is dropped by the server layer in observe mode.
	}
}

func (h *handler) Clipboard(ctx context.Context) (*rfb.Clipboard, error) {
	b := h.b()
	b.mu.Lock()
	cb := b.callbacks
	b.mu.Unlock()
	ctext := C.tv_call_clipboard_get(cb)
	if ctext == nil {
		return &rfb.Clipboard{}, nil
	}
	text := C.GoString(ctext)
	C.free(unsafe.Pointer(ctext))
	return rfb.NewTextClipboard(text), nil
}

func (h *handler) OpenVideo(ctx context.Context, request media.ServerVideoRequest) (media.ServerVideoSource, error) {
	b := h.b()
	b.mu.Lock()
	video := b.video
	screen := b.screen
	cb := b.callbacks
	b.mu.Unlock()
	if video == nil {
		return nil, fmt.Errorf("apple: video feed not ready")
	}
	b.logf("OpenVideo mode=%s tiles=%d maxBitrate=%d audio=%v pixelFormats=%#x clientSSRC=%d",
		request.Mode, request.TilesPerFrame, request.MaximumBitrate, request.Audio, uint32(request.PixelFormats), request.ClientSSRC)
	// Wake/unlock also on video open: the viewer may connect while the
	// display is asleep even if the session started unlocked-but-dark.
	if C.tv_call_lock_state(cb) == 1 {
		C.tv_call_wake_unlock(cb)
	}
	return video.open(request, screen)
}

// OpenAudio returns a silent source: the answer carries an audio blob
// and the audio leg stays up, but no audio packets are sent. TrollVNC
// has no system-audio capture; a present but silent leg matches native
// servers' negotiation shape better than an empty audio answer, which
// macOS ScreenSharing may reject. RTCP sender reports on the audio leg
// are synthesized by the build-apple.sh keepalive patch: without them
// AVConference tears virtual-display sessions down after ~6s
// (AVCAudioStream RTCP timeout, device log 2026-12-21).
func (h *handler) OpenAudio() (media.ServerAudioSource, error) {
	var seed [4]byte
	_, _ = rand.Read(seed[:])
	source := &silentAudioSource{bridge: h.b(), info: media.ServerAudioInfo{
		SSRC: binary.BigEndian.Uint32(seed[:]) | 1,
	}}
	h.b().logf("OpenAudio: silent audio source ssrc=%d", source.info.SSRC)
	return source, nil
}

type silentAudioSource struct {
	info     media.ServerAudioInfo
	bridge   *bridge
	rtcpSeen int
}

func (s *silentAudioSource) Info() media.ServerAudioInfo { return s.info }

func (s *silentAudioSource) ReadPacket(ctx context.Context, buffer []byte) (int, bool, error) {
	<-ctx.Done()
	return 0, false, ctx.Err()
}

func (s *silentAudioSource) WriteRTCP(packet []byte) error {
	s.rtcpSeen++
	if s.rtcpSeen == 1 || s.rtcpSeen%30 == 0 {
		s.bridge.logf("audio leg: client RTCP received count=%d bytes=%d", s.rtcpSeen, len(packet))
	}
	return nil
}

func (s *silentAudioSource) Close() error { return nil }

// listenMediaUDP binds a mediastream UDP port with SO_REUSEADDR/
// SO_REUSEPORT, mirroring the client leg (media dialLeg): viewers bind
// the same port number locally, and preemption rebinds the port
// immediately after closing the previous owner's leg.
func listenMediaUDP(port uint16) (*net.UDPConn, error) {
	config := net.ListenConfig{
		Control: func(network, address string, raw syscall.RawConn) error {
			var optionErr error
			err := raw.Control(func(fd uintptr) {
				optionErr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, syscall.SO_REUSEADDR, 1)
				if optionErr == nil {
					optionErr = syscall.SetsockoptInt(int(fd), syscall.SOL_SOCKET, soReusePort, 1)
				}
			})
			if err != nil {
				return err
			}
			return optionErr
		},
	}
	conn, err := config.ListenPacket(context.Background(), "udp", fmt.Sprintf(":%d", port))
	if err != nil {
		return nil, err
	}
	return conn.(*net.UDPConn), nil
}

func main() {}
