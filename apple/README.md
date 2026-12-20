# High Performance Screen Sharing for TrollVNC (apple-mode branch)

Adds the four features classic TrollVNC lacks, on iOS 15–16 TrollStore
devices, alongside the existing classic VNC server:

1. **High Performance Screen Sharing** — macOS ScreenSharing.app and Open Screen
   Sharing clients connect with the Apple RFB + mediastream protocol
   (HEVC video over SRTP/UDP; H.264 fallback, see below) instead of
   classic RFB framebuffer updates.
2. **Touch control** — pointer drag, right-button long press, wheel and
   continuous scroll, magnify/rotate pinch gestures, smart-magnify,
   look-up, edge swipes, keyboard and system commands mapped to
   multi-touch HID injection.
3. **Locked-screen connect** — the server keeps running while locked; a
   connecting viewer wakes the display and sees the lock screen.
4. **Auto-unlock** — optionally enters the numeric passcode automatically
   when a viewer connects to a locked device.

Classic VNC keeps working unchanged on its port (default 5901); High
Performance Screen Sharing listens on its own port (default **5900** TCP, mediastream UDP 5901/5902 —
note the UDP ports are independent of classic VNC's TCP 5901).

## Architecture

```
macOS ScreenSharing.app / Open Screen Sharing client
        │  Apple RFB (TCP 5900) + mediastream (UDP 5901)
        ▼
apple/go            Go adapter: rfb.ServerHandler, HEVC/H.264 RTP
                    packetizer (RFC 7798/6184, 24 kHz clock),
                    RTCP bitrate adaptation,
                    viewer-event → touch-set translation
        │  C ABI (apple/bridge.h)
        ▼
apple/bridge.mm     ObjC++: ScreenCapturer frames → VideoToolbox encode,
                    STHIDEventGenerator input, clipboard, lock state
                    (com.apple.springboard.lockstate), wake/auto-unlock,
                    Bonjour (_rfb._tcp + _device-info._tcp, model TXT)
```

The Apple RFB/mediastream protocol implementation is **not vendored**:
`apple/build-apple.sh` fetches
[nekohasekai/open-screen-sharing](https://github.com/nekohasekai/open-screen-sharing)
at tag **v1.0.3** (the last release containing the iOS VNC server) at build
time and copies `internal/{rfb,bgra,gss,outbox}` into `apple/gen/oss`
(git-ignored). The adapter module path lives under the upstream module tree
so it may import those `internal` packages. Audio is not sent
(`media.ErrAudioUnsupported`); video is a single band
(`TilesPerFrame = 1`, 4:2:0 full range, 60 fps).

**Codec fallback:** the bridge probes for a VideoToolbox HEVC encoder at
server start. Devices without one (A9 and older, e.g. iPhone SE 1st gen —
HEVC session creation fails with `-12908`) automatically use **H.264**
(High profile, Main if High is rejected) for the whole server; the
mediastream negotiation answer then advertises payload type 123 instead of
100. It is still the high-performance mediastream transport, just a
different codec. The selected codec is logged at startup
(`[apple] HEVC encoder available` / `falling back to H.264`).

Upstream-file patches are kept minimal and marked `[apple-mode]`:
`Makefile` (opt-in `APPLE=1`), `src/trollvncserver.mm` (CLI + start call),
`src/ScreenCapturer.{h,mm}` (additional frame handlers so classic and
Apple capture coexist), `prefs/.../Root.plist` (settings UI), and the
GitHub workflow (apple-mode branch only; main is untouched).

## Enabling

In TrollVNC settings → **High Performance Screen Sharing**:

- **High Performance** on (default on in apple-mode builds)
- **High Performance Port** 5900, **Username** `mobile`
- **Password** — or leave empty to reuse the full-access password.
  If neither is set, High Performance Screen Sharing refuses to start
  (no open server).
- **Auto Unlock** + **Device Passcode** (numeric only) if wanted.

CLI equivalents: `trollvncserver -apple on|off -appleport 5900`.

Connect from macOS: Finder → Go → Connect to Server → `vnc://<device-ip>`
(port 5900 is the default), or pick the `<name> Apple` Bonjour service.
In ScreenSharing.app, enable **High Performance** in the connection
settings. From Open Screen Sharing, add the device as a normal server.

> **Passcode storage warning:** the auto-unlock passcode is stored in
> plaintext in TrollVNC's preferences (`com.82flex.trollvnc` domain) on the
> device only. Anyone with filesystem access to the unlocked device (or a
> backup containing that plist) can read it. Only enable auto-unlock if
> that trade-off is acceptable. Auto-unlock stops after 2 consecutive
> failures until the device is unlocked manually, to avoid passcode
> lockout escalation.

## Limitations

- **BFU:** after a reboot, before the first manual unlock, TrollVNC cannot
  run, so neither classic VNC nor High Performance Screen Sharing can connect. This is an iOS
  data-protection boundary, not fixable in userspace.
- **Orientation:** capture and touch use the portrait framebuffer. In
  landscape apps the picture is the portrait frame with rotated content;
  touch coordinates still map correctly to the physical digitizer.
- **Passcode pad geometry** is approximated per device class (Face ID /
  Touch ID incl. 4" SE / iPad) and may need calibration: prefs
  `AutoUnlockPadBottomInset`, `AutoUnlockPadRowPitch`,
  `AutoUnlockPadColPitch` (points) override the defaults without rebuild.
- **Audio:** not streamed.
- Clipboard is text-only (same as classic TrollVNC).

## Building

GitHub Actions on the `apple-mode` branch builds automatically on push
(prerelease tag `trollstore-v<version>-<sha>-apple.<run>`). The workflow
never syncs upstream or pushes `main` from this branch.

Locally (macOS + Xcode + theos, as in the workflow):

```sh
apple/build-apple.sh            # fetch OSS v1.0.3, build apple/gen/libtrollvnc-apple.a
source devkit/bootstrap.sh
FINALPACKAGE=1 APPLE=1 gmake clean package
```

`apple/build-apple.sh --assemble` only assembles `apple/gen/oss`;
`OSS_SRC=/path/to/checkout` assembles from a local Open Screen Sharing
checkout. On Linux the script runs `go vet`/`go test` for the adapter
instead of producing the iOS archive.

## License note

TrollVNC is GPLv2. The fetched Open Screen Sharing code is GPLv3 and is
linked into the same binary in apple-mode builds, so a distributed
apple-mode build must satisfy GPLv3 terms for the combined work. Personal
use is unaffected; think before redistributing binaries.

## Device testing checklist

- [ ] Install the apple-mode `.tipa` via TrollStore; classic VNC still
      connects on 5901.
- [ ] macOS ScreenSharing.app connects on 5900, high-performance mode
      negotiates (smooth HEVC picture, not slideshow).
- [ ] Open Screen Sharing client connects; touch drag, pinch, scroll,
      keyboard all work.
- [ ] Lock the device, let the screen turn off, connect: display wakes,
      lock screen visible and controllable.
- [ ] With Auto Unlock configured, connecting while locked unlocks to the
      home screen; wrong-passcode case stops after 2 failures.
- [ ] Clipboard text syncs both ways.
- [ ] Disconnect/reconnect repeatedly; video restarts with a keyframe.
- [ ] Classic + Apple viewers connected simultaneously.
