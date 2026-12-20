/*
 Apple high-performance mode bridge for TrollVNC (apple-mode branch).

 This header is the C ABI between:
   - apple/go  : Go adapter embedding the Open Screen Sharing v1.0.3 Apple
                 RFB + mediastream server (fetched at build time, GPLv3)
   - apple/bridge.mm : Objective-C++ side (VideoToolbox HEVC encode,
                 ScreenCapturer frames, STHIDEventGenerator input,
                 clipboard, lock state, auto-unlock, Bonjour)

 It must stay valid plain C: the Go cgo preamble includes it, and the Go
 module is also built on Linux for local verification.
*/
#ifndef TV_APPLE_BRIDGE_H
#define TV_APPLE_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Touch phases delivered to the touches callback. */
enum {
    TVAppleTouchBegan = 0,
    TVAppleTouchMoved = 1,
    TVAppleTouchEnded = 2,
};

/* One touch point, normalized to the portrait framebuffer (0..1, 0..1).
   The ObjC side scales to device pixels for STHIDEventGenerator. */
typedef struct {
    int32_t id;
    int32_t phase; /* TVAppleTouch* */
    double x;
    double y;
} TVAppleTouch;

/* Video codec selected at server start (before mediastream negotiation).
   HEVC is preferred; devices without an HEVC encoder (A9 and older, where
   VTCompressionSessionCreate HEVC fails with -12908) fall back to H.264. */
enum {
    TVAppleCodecHEVC = 0,
    TVAppleCodecH264 = 1,
};

/* System commands (mirrors rfb.SystemCommand values from Open Screen Sharing). */
enum {
    TVAppleCommandLaunchpad = 0x1008fd00,
    TVAppleCommandShowDesktop = 0x1008fd01,
    TVAppleCommandMissionControl = 0x1008fd02,
    TVAppleCommandAppWindows = 0x1008fd03,
};

/* Callbacks implemented in bridge.mm, invoked from Go goroutines.
   All callbacks must be thread-safe and non-blocking (dispatch internally). */
typedef struct {
    void (*log)(const char *message);
    /* A viewer session started (started=1) or ended (started=0);
       sessionCount is the number of live sessions after the change. */
    void (*session)(int started, int sessionCount);
    /* Mediastream video requested: start capture+HEVC encode.
       mode: 5=CoreDevice, 7=RemoteDesktop, 9=Nearby, 0=automatic.
       maxBitrate: bits/sec, 0 = unspecified. */
    void (*videoStart)(int width, int height, int fps, int64_t maxBitrate, int mode, int tilesPerFrame);
    void (*videoStop)(void);
    void (*requestKeyframe)(void);
    void (*setBitrate)(int64_t bitsPerSecond);
    /* Full current touch set after applying an event (ended touches included
       once with phase=Ended). count may be 0 after a reset. */
    void (*touches)(const TVAppleTouch *touches, int count);
    /* Keyboard: X11 keysym, down=1/0. */
    void (*key)(uint32_t keysym, int down);
    void (*systemCommand)(uint32_t command);
    /* Clipboard: get returns a malloc()'d UTF-8 string (Go frees it) or NULL. */
    char *(*clipboardGet)(void);
    void (*clipboardSet)(const char *utf8Text);
    /* 1 = locked, 0 = unlocked, -1 = unknown. */
    int (*lockState)(void);
    /* Ask ObjC side to wake the display and, if configured, auto-unlock.
       Called when a session starts while locked. */
    void (*wakeAndUnlock)(void);
} TVAppleCallbacks;


/* Callback dispatch helpers (used by the Go cgo layer). */
static inline void tv_call_log(TVAppleCallbacks cb, const char *msg) { if (cb.log) cb.log(msg); }
static inline void tv_call_session(TVAppleCallbacks cb, int started, int count) { if (cb.session) cb.session(started, count); }
static inline void tv_call_video_start(TVAppleCallbacks cb, int w, int h, int fps, int64_t br, int mode, int tiles) {
    if (cb.videoStart) cb.videoStart(w, h, fps, br, mode, tiles);
}
static inline void tv_call_video_stop(TVAppleCallbacks cb) { if (cb.videoStop) cb.videoStop(); }
static inline void tv_call_keyframe(TVAppleCallbacks cb) { if (cb.requestKeyframe) cb.requestKeyframe(); }
static inline void tv_call_bitrate(TVAppleCallbacks cb, int64_t bps) { if (cb.setBitrate) cb.setBitrate(bps); }
static inline void tv_call_touches(TVAppleCallbacks cb, const TVAppleTouch *t, int n) { if (cb.touches) cb.touches(t, n); }
static inline void tv_call_key(TVAppleCallbacks cb, uint32_t keysym, int down) { if (cb.key) cb.key(keysym, down); }
static inline void tv_call_system_command(TVAppleCallbacks cb, uint32_t cmd) { if (cb.systemCommand) cb.systemCommand(cmd); }
static inline char *tv_call_clipboard_get(TVAppleCallbacks cb) { return cb.clipboardGet ? cb.clipboardGet() : (char *)0; }
static inline void tv_call_clipboard_set(TVAppleCallbacks cb, const char *text) { if (cb.clipboardSet) cb.clipboardSet(text); }
static inline int tv_call_lock_state(TVAppleCallbacks cb) { return cb.lockState ? cb.lockState() : -1; }
static inline void tv_call_wake_unlock(TVAppleCallbacks cb) { if (cb.wakeAndUnlock) cb.wakeAndUnlock(); }

/* ---- Implemented in Go (apple/go), called from bridge.mm ---- */

/* Register callbacks. Call once before TVAppleStart. */
void TVAppleSetCallbacks(TVAppleCallbacks callbacks);

/* Start the Apple RFB server. Returns 0 on success, negative on failure.
   port: TCP RFB port (UDP mediastream uses port+1 video, port+2 audio).
   username/password may be NULL; noAuth!=0 disables authentication.
   width/height: portrait framebuffer pixels; scale: point scale (2 or 3);
   model: hardware model identifier, e.g. "iPhone15,2" (may be NULL);
   codec: TVAppleCodecHEVC or TVAppleCodecH264, decided by the ObjC side
   probing the VideoToolbox encoder before the server starts. */
int TVAppleStart(int port, char *name, char *username, char *password, int noAuth, int width, int height,
                 double scale, char *model, int codec);
void TVAppleStop(void);

/* Feed one access unit (HEVC or H.264, per TVAppleStart's codec) from the
   VideoToolbox encoder.
   data: AVCC-style length-prefixed NAL units (4-byte big-endian lengths),
         including VPS/SPS/PPS (HEVC) or SPS/PPS (H.264) NALs on keyframes.
   ptsMicros: presentation timestamp in microseconds (monotonic).
   keyframe: 1 if this access unit is an IDR/keyframe. */
void TVAppleFeedAccessUnit(uint8_t *data, int length, int64_t ptsMicros, int keyframe);

/* Update the advertised screen size (orientation change). */
void TVAppleScreenChanged(int width, int height, double scale);

/* Notify that the local clipboard changed (push to viewers). */
void TVAppleClipboardChanged(void);

/* ---- Implemented in bridge.mm, called from trollvncserver.mm ---- */

/* CLI overrides from -apple on|off / -appleport N (enabled: -1 unset, 0 off, 1 on). */
void TVAppleCLIConfigure(int enabled, int port);

/* Read prefs (com.82flex.trollvnc domain) and start Apple mode if enabled.
   Safe to call once from main() after geometry/capturer setup. */
void TVAppleBridgeStartIfEnabled(void);
void TVAppleBridgeStop(void);

#ifdef __cplusplus
}
#endif

#endif /* TV_APPLE_BRIDGE_H */
