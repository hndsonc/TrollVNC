/*
 Apple high-performance mode bridge for TrollVNC (apple-mode branch).

 Objective-C++ side of apple/bridge.h: owns ScreenCapturer frames, the
 VideoToolbox encoder (HEVC, H.264 fallback), STHIDEventGenerator input
 mapping, clipboard,
 lock-state detection, wake/auto-unlock and Bonjour advertisement. The Go
 side (apple/go) owns the Apple RFB + mediastream protocol.
*/
#if !__has_feature(objc_arc)
#warning This file must be compiled with ARC. Use -fobjc-arc flag.
#endif

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <dispatch/dispatch.h>
#import <libkern/OSByteOrder.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <notify.h>
#import <string.h>
#import <sys/sysctl.h>
#import <unistd.h>

#import "../src/ClipboardManager.h"
#import "../include-spi/PSAssistiveTouchSettingsDetail.h"
#import "../src/Logging.h"
#import "../src/STHIDEventGenerator.h"
#import "../src/ScreenCapturer.h"
#import "IOSurfaceSPI.h"
#import "UIScreen+Private.h"
#import "bridge.h"

@interface STHIDEventGenerator (TVApplePrivate)
- (void)touchDownAtPoints:(CGPoint *)locations touchCount:(NSUInteger)touchCount;
- (void)liftUpAtPoints:(CGPoint *)locations touchCount:(NSUInteger)touchCount;
- (void)_updateTouchPoints:(CGPoint *)points count:(NSUInteger)count;
@end

// Classic VNC client state (trollvncserver.mm), for AssistiveTouch
// restore coordination: never disable the dot under a live classic
// session; hand the restore duty to the classic path instead.
extern "C" int TVAppleClassicClientCount(void);
extern "C" void TVAppleClassicAdoptRestoreAssist(void);

#pragma mark - Preferences

static int gCLIAppleEnabled = -1; // -1 unset, 0 off, 1 on
static int gCLIApplePort = 0;

void TVAppleCLIConfigure(int enabled, int port) {
    if (enabled >= 0)
        gCLIAppleEnabled = enabled;
    if (port > 0)
        gCLIApplePort = port;
}

static NSDictionary *TVApplePrefs(void) {
    NSDictionary *prefs = [[NSUserDefaults standardUserDefaults] persistentDomainForName:@"com.82flex.trollvnc"];
    if (!prefs) {
        // TrollStore/bootstrap layout: prefs plist next to the app container.
        NSArray<NSString *> *candidates = @[
            @"/var/mobile/Library/Preferences/com.82flex.trollvnc.plist",
            [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences/com.82flex.trollvnc.plist"],
        ];
        for (NSString *path in candidates) {
            prefs = [NSDictionary dictionaryWithContentsOfFile:path];
            if (prefs)
                break;
        }
    }
    return prefs ?: @{};
}

// Upgrade migration: keys written only by intermediate apple.12-29
// builds. Overlay installs keep the prefs domain, and stale/wrong-typed
// values there broke auto-unlock until uninstall+reset (2026-12-21).
// Remove them from the domain and ignore them everywhere; validate the
// types of every Apple/unlock pref we read so a bad type can never
// crash or silently disable unlock. Passwords/passcode are only ever
// logged as presence/type/length.
static NSArray<NSString *> *TVAppleStalePrefKeys(void) {
    return @[
        @"AppleUnlockCompat11", @"AppleAudioEnabled", @"AppleDebugUnlockScreenshot",
        @"AppleStandardModeEnabled", @"AppleBroadcastEnabled",
    ];
}

static NSDictionary *TVAppleMigratePrefs(void) {
    NSDictionary *prefs = TVApplePrefs();
    NSMutableArray<NSString *> *removed = [NSMutableArray array];
    for (NSString *key in TVAppleStalePrefKeys()) {
        if (prefs[key]) {
            [removed addObject:key];
            CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL,
                                     CFSTR("com.82flex.trollvnc"));
        }
    }
    if (removed.count) {
        CFPreferencesAppSynchronize(CFSTR("com.82flex.trollvnc"));
        NSLog(@"[apple] prefs migration: removed stale keys %@", removed);
        prefs = TVApplePrefs();
    }
    return prefs;
}

static NSString *TVAppleStringPref(NSDictionary *prefs, NSString *key) {
    id value = prefs[key];
    if ([value isKindOfClass:[NSString class]])
        return value;
    if ([value isKindOfClass:[NSNumber class]])
        return [value stringValue];
    return nil;
}

static BOOL TVAppleBoolPref(NSDictionary *prefs, NSString *key, BOOL fallback) {
    id value = prefs[key];
    if ([value isKindOfClass:[NSNumber class]] || [value isKindOfClass:[NSString class]])
        return [value boolValue];
    return fallback;
}

// Numeric passcode, sanitized: trim whitespace, convert fullwidth
// digits, accept NSNumber storage. Returns nil if not 4-10 digits.
static NSString *TVAppleSanitizedPasscode(NSDictionary *prefs) {
    NSString *raw = TVAppleStringPref(prefs, @"AutoUnlockPasscode");
    if (!raw.length)
        return nil;
    NSMutableString *digits = [NSMutableString string];
    for (NSUInteger i = 0; i < raw.length; i++) {
        unichar ch = [raw characterAtIndex:i];
        if (ch >= 0xFF10 && ch <= 0xFF19)
            ch = '0' + (ch - 0xFF10);
        if (ch >= '0' && ch <= '9')
            [digits appendFormat:@"%C", ch];
        else if (ch != ' ' && ch != '\t' && ch != '\n' && ch != '\r')
            return nil;
    }
    return (digits.length >= 4 && digits.length <= 10) ? digits : nil;
}

static void TVAppleLogRedactedPrefs(NSDictionary *prefs) {
    NSString *passcode = TVAppleSanitizedPasscode(prefs);
    NSLog(@"[apple] prefs: AppleModeEnabled=%d ApplePort=%@ AppleUsername=%@ "
          @"ApplePassword=%@ FullPassword=%@ AppleNoAuthentication=%d "
          @"AutoUnlockEnabled=%d AutoUnlockPasscode(type=%@ len=%lu valid=%d) "
          @"AutoAssistEnabled=%d",
          TVAppleBoolPref(prefs, @"AppleModeEnabled", YES),
          [prefs[@"ApplePort"] isKindOfClass:[NSNumber class]] ? prefs[@"ApplePort"] : @"default",
          TVAppleStringPref(prefs, @"AppleUsername") ?: @"mobile",
          TVAppleStringPref(prefs, @"ApplePassword").length ? @"set" : @"unset",
          TVAppleStringPref(prefs, @"FullPassword").length ? @"set" : @"unset",
          TVAppleBoolPref(prefs, @"AppleNoAuthentication", NO),
          TVAppleBoolPref(prefs, @"AutoUnlockEnabled", NO),
          prefs[@"AutoUnlockPasscode"] ? NSStringFromClass([prefs[@"AutoUnlockPasscode"] class]) : @"absent",
          (unsigned long)TVAppleStringPref(prefs, @"AutoUnlockPasscode").length, passcode != nil,
          TVAppleBoolPref(prefs, @"AutoAssistEnabled", NO));
}

static NSString *TVAppleHardwareModel(void) {
    char buffer[64] = {0};
    size_t size = sizeof(buffer);
    if (sysctlbyname("hw.machine", buffer, &size, NULL, 0) == 0 && buffer[0])
        return [NSString stringWithUTF8String:buffer];
    return @"iPhone";
}

#pragma mark - Lock state

// com.apple.springboard.lockstate Darwin notification state: 1 = locked.
// This is the long-standing public-ish signal also used by lockdown's
// notification proxy (com.apple.mobile.lockdown.remote.trusted aside).
static int TVAppleLockState(void) {
    static int token = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        notify_register_check("com.apple.springboard.lockstate", &token);
    });
    if (token == 0)
        return -1;
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK)
        return -1;
    return state != 0 ? 1 : 0;
}

static BOOL TVAppleScreenBlanked(void) {
    static int token = 0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        notify_register_check("com.apple.springboard.hasBlankedScreen", &token);
    });
    if (token == 0)
        return NO;
    uint64_t state = 0;
    if (notify_get_state(token, &state) != NOTIFY_STATUS_OK)
        return NO;
    return state != 0;
}

#pragma mark - Bridge object


static void TVAppleLogCallback(const char *message);
static void TVAppleSessionCallback(int started, int sessionCount);
static void TVAppleVideoStartCallback(int width, int height, int fps, int64_t maxBitrate, int mode, int tilesPerFrame);
static void TVAppleVideoStopCallback(void);
static void TVAppleKeyframeCallback(void);
static void TVAppleBitrateCallback(int64_t bitsPerSecond);
static void TVAppleTouchesCallback(const TVAppleTouch *touches, int count);
static void TVAppleKeyCallback(uint32_t keysym, int down);
static void TVAppleSystemCommandCallback(uint32_t command);
static char *TVAppleClipboardGetCallback(void);
static void TVAppleClipboardSetCallback(const char *utf8Text);
static int TVAppleLockStateCallback(void);
static void TVAppleWakeUnlockCallback(void);
static void TVAppleEncoderOutput(void *outputCallbackRefCon, void *sourceFrameRefCon, OSStatus status,
                                 VTEncodeInfoFlags infoFlags, CMSampleBufferRef sampleBuffer);
static NSString *TVAppleKeysymToString(uint32_t ks);

@interface TVAppleBridge : NSObject
+ (instancetype)shared;
- (void)startIfEnabled;
- (void)stop;
- (void)startVideoWithWidth:(int)width height:(int)height fps:(int)fps maxBitrate:(int64_t)maxBitrate;
- (void)stopVideo;
- (void)requestKeyframe;
- (void)setBitrate:(int64_t)bitsPerSecond;
- (void)handleTouches:(const TVAppleTouch *)touches count:(int)count;
- (void)handleKey:(uint32_t)keysym down:(BOOL)down;
- (void)handleSystemCommand:(uint32_t)command;
- (void)sessionChanged:(BOOL)started count:(int)count;
- (void)wakeAndUnlock;
- (void)performWakeAndUnlock;
- (BOOL)isHomeButtonDevice;
- (CGPoint)passcodePadPointForDigit:(int)digit;
- (void)encoderOutput:(CMSampleBufferRef)sampleBuffer;
- (void)encoderFrameDone;
@end

@implementation TVAppleBridge {
    BOOL _started;
    int _port;
    NSString *_name;
    int _srcWidth;
    int _srcHeight;
    double _scale;
    NSString *_model;
    int _codec; // TVAppleCodecHEVC or TVAppleCodecH264, probed at start

    // Video
    VTCompressionSessionRef _encoder;
    int _encoderWidth;
    int _encoderHeight;
    CVPixelBufferPoolRef _pool;
    IOSurfaceAcceleratorRef _accelerator;
    id _captureToken;
    BOOL _videoRunning;
    BOOL _forceKeyframe;
    int64_t _bitrate;
    int _inFlight;            // frames submitted to VT, not yet output
    int _droppedFrames;       // frames skipped while encoder was behind
    NSDate *_lastKeyframeAt;  // forced-IDR throttle
    dispatch_queue_t _encodeQueue;

    // Input
    NSMutableArray<NSValue *> *_activePoints; // CGPoint, device pixels

    // Session / keep-alive
    int _sessionCount;
    uint32_t _powerAssertion;
    BOOL _autoAssistEnabled; // classic-connect parity priming
    BOOL _restoreAssist;     // we enabled AssistiveTouch; restore on last session end
    BOOL _hidPrimed;         // hardwareUnlock sent once per process // IOPMAssertionID, 0 = none

    // Auto-unlock
    BOOL _autoUnlockEnabled;
    NSString *_autoUnlockPasscode;
    int _unlockFailures;
    BOOL _unlockInProgress;
    NSDate *_lastUnlockAttempt;

    // Bonjour
    NSNetService *_rfbService;
    NSNetService *_deviceInfoService;

    void (^_previousClipboardOnChange)(NSString *_Nullable);
}

+ (instancetype)shared {
    static TVAppleBridge *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (!self)
        return nil;
    _activePoints = [NSMutableArray array];
    _encodeQueue = dispatch_queue_create("com.82flex.trollvnc.apple-encode", DISPATCH_QUEUE_SERIAL);
    return self;
}

#pragma mark Start/stop

- (void)startIfEnabled {
    NSLog(@"[apple] startIfEnabled entered (started=%d)", _started);
    if (_started)
        return;
    NSDictionary *prefs = TVAppleMigratePrefs();
    NSLog(@"[apple] prefs keys: %@", [[prefs allKeys] sortedArrayUsingSelector:@selector(compare:)]);
    TVAppleLogRedactedPrefs(prefs);

    BOOL enabled = TVAppleBoolPref(prefs, @"AppleModeEnabled", YES);
    if (gCLIAppleEnabled >= 0)
        enabled = gCLIAppleEnabled != 0;
    if (!enabled) {
        TVLog(@"[apple] Apple mode disabled");
        return;
    }

    _port = 5900;
    NSNumber *portN = prefs[@"ApplePort"];
    if ([portN isKindOfClass:[NSNumber class]] && portN.intValue > 0 && portN.intValue < 65534)
        _port = portN.intValue;
    if (gCLIApplePort > 0)
        _port = gCLIApplePort;

    _name = TVAppleStringPref(prefs, @"AppleName") ?: TVAppleStringPref(prefs, @"DesktopName")
            ?: [UIDevice currentDevice].name ?: @"TrollVNC";
    NSString *username = TVAppleStringPref(prefs, @"AppleUsername") ?: @"mobile";
    NSString *password = TVAppleStringPref(prefs, @"ApplePassword")
                         ?: TVAppleStringPref(prefs, @"FullPassword");
    BOOL noAuth = TVAppleBoolPref(prefs, @"AppleNoAuthentication", NO);
    if (!password.length && !noAuth) {
        TVLog(@"[apple] no ApplePassword/FullPassword set and AppleNoAuthentication is off; not starting "
              @"(set a password in TrollVNC settings)");
        return;
    }

    _autoUnlockEnabled = TVAppleBoolPref(prefs, @"AutoUnlockEnabled", NO);
    _autoAssistEnabled = TVAppleBoolPref(prefs, @"AutoAssistEnabled", NO);
    _autoUnlockPasscode = TVAppleSanitizedPasscode(prefs);

    NSDictionary *props = [[ScreenCapturer sharedCapturer] renderProperties];
    _srcWidth = [props[(__bridge NSString *)kIOSurfaceWidth] intValue];
    _srcHeight = [props[(__bridge NSString *)kIOSurfaceHeight] intValue];
    _scale = [UIScreen mainScreen].nativeScale;
    if (_scale <= 0)
        _scale = 2;
    _model = TVAppleHardwareModel();
    if (_srcWidth <= 0 || _srcHeight <= 0) {
        TVLog(@"[apple] invalid screen size %dx%d; not starting", _srcWidth, _srcHeight);
        return;
    }

    // Decide the codec before negotiation: A9 and older have no HEVC
    // encoder (VTCompressionSessionCreate fails with -12908), so probe once
    // at screen size and fall back to H.264 for the whole server.
    _codec = TVAppleCodecHEVC;
    {
        VTCompressionSessionRef probe = NULL;
        OSStatus probeStatus = VTCompressionSessionCreate(kCFAllocatorDefault, _srcWidth & ~1, _srcHeight & ~1,
                                                          kCMVideoCodecType_HEVC, NULL, NULL, NULL,
                                                          TVAppleEncoderOutput, (__bridge void *)self, &probe);
        if (probeStatus == noErr && probe) {
            VTCompressionSessionInvalidate(probe);
            CFRelease(probe);
            NSLog(@"[apple] HEVC encoder available; using HEVC");
        } else {
            _codec = TVAppleCodecH264;
            NSLog(@"[apple] HEVC encoder unavailable (VTCompressionSessionCreate failed: %d); "
                  @"falling back to H.264 for this device",
                  (int)probeStatus);
        }
    }

    TVAppleCallbacks callbacks = {};
    callbacks.log = TVAppleLogCallback;
    callbacks.session = TVAppleSessionCallback;
    callbacks.videoStart = TVAppleVideoStartCallback;
    callbacks.videoStop = TVAppleVideoStopCallback;
    callbacks.requestKeyframe = TVAppleKeyframeCallback;
    callbacks.setBitrate = TVAppleBitrateCallback;
    callbacks.touches = TVAppleTouchesCallback;
    callbacks.key = TVAppleKeyCallback;
    callbacks.systemCommand = TVAppleSystemCommandCallback;
    callbacks.clipboardGet = TVAppleClipboardGetCallback;
    callbacks.clipboardSet = TVAppleClipboardSetCallback;
    callbacks.lockState = TVAppleLockStateCallback;
    callbacks.wakeAndUnlock = TVAppleWakeUnlockCallback;
    TVAppleSetCallbacks(callbacks);

    NSLog(@"[apple] calling TVAppleStart port=%d user=%@ name=%@ screen=%dx%d@%.0fx model=%@ codec=%s", _port,
          username, _name, _srcWidth, _srcHeight, _scale, _model, _codec == TVAppleCodecH264 ? "H.264" : "HEVC");
    int result = TVAppleStart(_port, (char *)_name.UTF8String, (char *)username.UTF8String,
                              (char *)(password.UTF8String ?: ""), noAuth ? 1 : 0, _srcWidth, _srcHeight, _scale,
                              (char *)_model.UTF8String, _codec);
    if (result != 0) {
        TVLog(@"[apple] TVAppleStart failed: %d", result);
        return;
    }
    _started = YES;
    [self publishBonjour];
    [self hookClipboard];
    TVLog(@"[apple] priming state at start: AssistiveTouch enabled=%d autoAssist=%d keepAliveInterval=%.0f",
          [PSAssistiveTouchSettingsDetail isEnabled], _autoAssistEnabled,
          [STHIDEventGenerator sharedGenerator].keepAliveInterval);
    TVLog(@"[apple] started on port %d (%dx%d@%.0fx, model %@, codec %s, auto-unlock %@)", _port, _srcWidth,
          _srcHeight, _scale, _model, _codec == TVAppleCodecH264 ? "H.264" : "HEVC",
          _autoUnlockEnabled ? @"on" : @"off");
}

- (void)stop {
    if (!_started)
        return;
    _started = NO;
    [self stopVideo];
    [_rfbService stop];
    [_deviceInfoService stop];
    _rfbService = nil;
    _deviceInfoService = nil;
    TVAppleStop();
}

- (void)publishBonjour {
    // macOS ScreenSharing.app discovery: _rfb._tcp with a model TXT record,
    // plus _device-info._tcp (same TXT) as real Macs/iOS advertise.
    NSString *serviceName = [_name stringByAppendingString:@" Apple"];
    NSDictionary *txt = @{@"model" : _model};
    NSData *txtData = [NSNetService dataFromTXTRecordDictionary:txt];
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_rfbService = [[NSNetService alloc] initWithDomain:@"local." type:@"_rfb._tcp." name:serviceName
                                                             port:self->_port];
        [self->_rfbService setTXTRecordData:txtData];
        [self->_rfbService publish];
        self->_deviceInfoService = [[NSNetService alloc] initWithDomain:@"local." type:@"_device-info._tcp."
                                                                     name:serviceName port:self->_port];
        [self->_deviceInfoService setTXTRecordData:txtData];
        [self->_deviceInfoService publish];
    });
}

- (void)hookClipboard {
    ClipboardManager *manager = [ClipboardManager sharedManager];
    _previousClipboardOnChange = manager.onChange;
    __weak TVAppleBridge *weakSelf = self;
    manager.onChange = ^(NSString *_Nullable text) {
        TVAppleBridge *strongSelf = weakSelf;
        if (strongSelf && strongSelf->_previousClipboardOnChange)
            strongSelf->_previousClipboardOnChange(text);
        TVAppleClipboardChanged();
    };
}

#pragma mark Video (capture + VideoToolbox encode)

- (void)startVideoWithWidth:(int)width height:(int)height fps:(int)fps maxBitrate:(int64_t)maxBitrate {
    dispatch_async(_encodeQueue, ^{
        if (self->_videoRunning) {
            self->_forceKeyframe = YES;
            [[ScreenCapturer sharedCapturer] forceNextFrameUpdate];
            return;
        }
        if (![self createEncoderWithFps:fps maxBitrate:maxBitrate])
            return;
        self->_inFlight = 0;
        self->_droppedFrames = 0;
        self->_lastKeyframeAt = nil;
        self->_videoRunning = YES;
        self->_forceKeyframe = YES;
        __weak TVAppleBridge *weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            TVAppleBridge *strongSelf = weakSelf;
            if (!strongSelf)
                return;
            strongSelf->_captureToken = [[ScreenCapturer sharedCapturer] addFrameHandler:^(CMSampleBufferRef sampleBuffer) {
                [strongSelf handleFrame:sampleBuffer];
            }];
            [[ScreenCapturer sharedCapturer] forceNextFrameUpdate];
        });
        TVLog(@"[apple] video started %dx%d fps=%d maxBitrate=%lld", width, height, fps, maxBitrate);
    });
}

- (void)stopVideo {
    dispatch_async(_encodeQueue, ^{
        if (!self->_videoRunning)
            return;
        self->_videoRunning = NO;
        id token = self->_captureToken;
        self->_captureToken = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (token)
                [[ScreenCapturer sharedCapturer] removeFrameHandler:token];
        });
        if (self->_encoder) {
            VTCompressionSessionCompleteFrames(self->_encoder, kCMTimeInvalid);
            VTCompressionSessionInvalidate(self->_encoder);
            CFRelease(self->_encoder);
            self->_encoder = NULL;
        }
        if (self->_pool) {
            CVPixelBufferPoolRelease(self->_pool);
            self->_pool = NULL;
        }
        TVLog(@"[apple] video stopped");
    });
}

- (BOOL)createEncoderWithFps:(int)fps maxBitrate:(int64_t)maxBitrate {
    // Both codecs need even dimensions; native iPhone/iPad sizes already are.
    _encoderWidth = _srcWidth & ~1;
    _encoderHeight = _srcHeight & ~1;

    NSDictionary *poolAttrs = @{
        (NSString *)kCVPixelBufferPoolMinimumBufferCountKey : @6,
    };
    NSDictionary *bufferAttrs = @{
        (NSString *)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
        (NSString *)kCVPixelBufferWidthKey : @(_srcWidth),
        (NSString *)kCVPixelBufferHeightKey : @(_srcHeight),
        (NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
    };
    CVReturn poolStatus = CVPixelBufferPoolCreate(kCFAllocatorDefault, (__bridge CFDictionaryRef)poolAttrs,
                                                  (__bridge CFDictionaryRef)bufferAttrs, &_pool);
    if (poolStatus != kCVReturnSuccess) {
        TVLog(@"[apple] CVPixelBufferPoolCreate failed: %d", poolStatus);
        return NO;
    }
    if (!_accelerator) {
        IOSurfaceAcceleratorCreate(kCFAllocatorDefault, NULL, &_accelerator);
    }

    BOOL h264 = _codec == TVAppleCodecH264;
    OSStatus status = VTCompressionSessionCreate(kCFAllocatorDefault, _encoderWidth, _encoderHeight,
                                                 h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC, NULL, NULL,
                                                 NULL, TVAppleEncoderOutput, (__bridge void *)self, &_encoder);
    if (status != noErr || !_encoder) {
        TVLog(@"[apple] VTCompressionSessionCreate %s failed: %d", h264 ? "H.264" : "HEVC", (int)status);
        return NO;
    }

    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    if (h264) {
        // Main, not High: macOS ScreenSharing's AVConference H.264 path
        // never decoded our High-profile stream (PLI storm, no picture);
        // Main is the profile native screen-sharing encoders use.
        // Main AutoLevel only: Main_4_2 fails -12900 on A9 and the old
        // High fallback made the SPS declare High while the answer
        // feature string declares the Main/CABAC set.
        OSStatus profileStatus = VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_ProfileLevel,
                                                      kVTProfileLevel_H264_Main_AutoLevel);
        TVLog(@"[apple] H.264 Main AutoLevel profile set: %d", (int)profileStatus);
    } else {
        OSStatus profileStatus = VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_ProfileLevel,
                                                      kVTProfileLevel_HEVC_Main_AutoLevel);
        TVLog(@"[apple] HEVC Main profile set: %d", (int)profileStatus);
    }
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_ExpectedFrameRate,
                         (__bridge CFTypeRef)@(fps > 0 ? fps : 60));
    // Keyframes on demand (PLI / new viewer); periodic IDR every 10 s as a
    // safety net so a lost keyframe never wedges the viewer for long.
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                         (__bridge CFTypeRef)@10);
    // 709 color description. Range: VT writes limited-range (video
    // range) VUI for this BGRA input, and the Go side answers
    // PixelFormat420VideoRange for H.264 to match (it previously
    // answered full-range, contradicting the SPS).
    OSStatus primariesStatus = VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_ColorPrimaries,
                                                    kCVImageBufferColorPrimaries_ITU_R_709_2);
    OSStatus transferStatus = VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_TransferFunction,
                                                   kCVImageBufferTransferFunction_ITU_R_709_2);
    OSStatus matrixStatus = VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_YCbCrMatrix,
                                                 kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    TVLog(@"[apple] encoder color 709 set: primaries=%d transfer=%d matrix=%d", (int)primariesStatus,
          (int)transferStatus, (int)matrixStatus);

    _bitrate = maxBitrate > 0 ? maxBitrate : 20000000;
    [self applyBitrate:_bitrate];
    VTCompressionSessionPrepareToEncodeFrames(_encoder);
    return YES;
}

- (void)applyBitrate:(int64_t)bitsPerSecond {
    if (!_encoder || bitsPerSecond <= 0)
        return;
    if (_bitrate > 0 && (bitsPerSecond > _bitrate * 11 / 10 || bitsPerSecond < _bitrate * 9 / 10))
        TVLog(@"[apple] encoder bitrate %lld -> %lld", _bitrate, bitsPerSecond);
    _bitrate = bitsPerSecond;
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(bitsPerSecond));
    // DataRateLimits: [bytes, seconds] pairs; cap bursts at 1.5x average
    // over a 0.5 s window (tighter than 1 s: smaller IDR bursts on Wi-Fi).
    NSArray *limits = @[ @(bitsPerSecond * 3 / 32), @0.5 ];
    VTSessionSetProperty(_encoder, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)limits);
}

- (void)requestKeyframe {
    // Throttle forced IDRs: PLI storms after loss otherwise keep the
    // encoder emitting huge keyframes instead of recovering smoothly.
    NSDate *now = [NSDate date];
    if (_lastKeyframeAt && [now timeIntervalSinceDate:_lastKeyframeAt] < 0.5)
        return;
    _lastKeyframeAt = now;
    _forceKeyframe = YES;
    [[ScreenCapturer sharedCapturer] forceNextFrameUpdate];
}

- (void)setBitrate:(int64_t)bitsPerSecond {
    dispatch_async(_encodeQueue, ^{
        [self applyBitrate:bitsPerSecond];
    });
}

- (void)handleFrame:(CMSampleBufferRef)sampleBuffer {
    if (!_videoRunning || !_encoder)
        return;
    // Encoder behind (A9 H.264 at 60 fps while sliding): skip frames
    // instead of queueing stale ones. A forced keyframe always goes out.
    if (_inFlight >= 3 && !_forceKeyframe) {
        if (++_droppedFrames % 120 == 1)
            TVLog(@"[apple] encoder behind, dropped %d frames so far", _droppedFrames);
        return;
    }
    CVPixelBufferRef source = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!source)
        return;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);

    // ScreenCapturer reuses one IOSurface; copy into a pooled buffer before
    // the next render overwrites it (the encoder is asynchronous).
    CVPixelBufferRef copy = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _pool, &copy) != kCVReturnSuccess || !copy)
        return;
    IOSurfaceRef srcSurface = CVPixelBufferGetIOSurface(source);
    IOSurfaceRef dstSurface = CVPixelBufferGetIOSurface(copy);
    if (srcSurface && dstSurface && _accelerator) {
        IOSurfaceAcceleratorTransferSurface(_accelerator, srcSurface, dstSurface, NULL, NULL, NULL, NULL);
    } else {
        // Fallback: row copy.
        CVPixelBufferLockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
        CVPixelBufferLockBaseAddress(copy, 0);
        uint8_t *srcBase = (uint8_t *)CVPixelBufferGetBaseAddress(source);
        uint8_t *dstBase = (uint8_t *)CVPixelBufferGetBaseAddress(copy);
        size_t srcRow = CVPixelBufferGetBytesPerRow(source);
        size_t dstRow = CVPixelBufferGetBytesPerRow(copy);
        size_t rows = MIN(CVPixelBufferGetHeight(source), CVPixelBufferGetHeight(copy));
        for (size_t y = 0; y < rows; y++)
            memcpy(dstBase + y * dstRow, srcBase + y * srcRow, MIN(srcRow, dstRow));
        CVPixelBufferUnlockBaseAddress(copy, 0);
        CVPixelBufferUnlockBaseAddress(source, kCVPixelBufferLock_ReadOnly);
    }

    NSDictionary *frameProps = nil;
    if (_forceKeyframe) {
        _forceKeyframe = NO;
        frameProps = @{(NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES};
    }
    // The output callback releases the pooled buffer (passed as source refcon).
    __sync_add_and_fetch(&_inFlight, 1);
    OSStatus status = VTCompressionSessionEncodeFrame(_encoder, copy, pts, kCMTimeInvalid,
                                                      (__bridge CFDictionaryRef)frameProps, copy, NULL);
    if (status != noErr) {
        __sync_sub_and_fetch(&_inFlight, 1);
        CVPixelBufferRelease(copy);
        TVLog(@"[apple] VTCompressionSessionEncodeFrame failed: %d", (int)status);
    }
}

- (void)encoderFrameDone {
    __sync_sub_and_fetch(&_inFlight, 1);
}

- (void)encoderOutput:(CMSampleBufferRef)sampleBuffer {
    if (!sampleBuffer)
        return;
    CMBlockBufferRef blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (!blockBuffer)
        return;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    BOOL keyframe = YES;
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFBooleanRef notSync = (CFBooleanRef)CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
        keyframe = !(notSync && CFBooleanGetValue(notSync));
    }

    NSMutableData *au = [NSMutableData data];
    if (keyframe) {
        // Prepend parameter sets (AVCC length-prefixed) from the format
        // description: VPS/SPS/PPS for HEVC, SPS/PPS for H.264.
        CMVideoFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sampleBuffer);
        size_t parameterSetCount = 0;
        if (_codec == TVAppleCodecH264)
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, NULL, NULL, &parameterSetCount, NULL);
        else
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, 0, NULL, NULL, &parameterSetCount, NULL);
        for (size_t i = 0; i < parameterSetCount; i++) {
            const uint8_t *data = NULL;
            size_t size = 0;
            OSStatus psStatus =
                _codec == TVAppleCodecH264
                    ? CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, i, &data, &size, NULL, NULL)
                    : CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, i, &data, &size, NULL, NULL);
            if (psStatus == noErr && data && size > 0) {
                uint32_t length = OSSwapHostToBigInt32((uint32_t)size);
                [au appendBytes:&length length:4];
                [au appendBytes:data length:size];
            }
        }
    }
    size_t totalLength = 0;
    char *dataPointer = NULL;
    if (CMBlockBufferGetDataPointer(blockBuffer, 0, NULL, &totalLength, &dataPointer) == noErr && dataPointer) {
        [au appendBytes:dataPointer length:totalLength];
    } else {
        size_t length = CMBlockBufferGetDataLength(blockBuffer);
        NSMutableData *tmp = [NSMutableData dataWithLength:length];
        if (CMBlockBufferCopyDataBytes(blockBuffer, 0, length, tmp.mutableBytes) == noErr)
            [au appendData:tmp];
    }
    if (au.length == 0)
        return;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    int64_t ptsMicros = (int64_t)(CMTimeGetSeconds(pts) * 1000000.0);
    TVAppleFeedAccessUnit((uint8_t *)au.bytes, (int)au.length, ptsMicros, keyframe ? 1 : 0);
}

static void TVAppleEncoderOutput(void *outputCallbackRefCon, void *sourceFrameRefCon, OSStatus status,
                                 VTEncodeInfoFlags infoFlags, CMSampleBufferRef sampleBuffer) {
    TVAppleBridge *bridge = (__bridge TVAppleBridge *)outputCallbackRefCon;
    [bridge encoderFrameDone];
    if (status == noErr && sampleBuffer)
        [bridge encoderOutput:sampleBuffer];
    if (sourceFrameRefCon)
        CVPixelBufferRelease((CVPixelBufferRef)sourceFrameRefCon);
}

#pragma mark Input

- (CGPoint)devicePointForNormalizedX:(double)x y:(double)y {
    return CGPointMake((CGFloat)(x * (_srcWidth - 1)), (CGFloat)(y * (_srcHeight - 1)));
}

- (void)handleTouches:(const TVAppleTouch *)touches count:(int)count {
    NSMutableArray<NSValue *> *active = [NSMutableArray array];
    NSMutableArray<NSValue *> *ended = [NSMutableArray array];
    for (int i = 0; i < count; i++) {
        CGPoint pt = [self devicePointForNormalizedX:touches[i].x y:touches[i].y];
        if (touches[i].phase == TVAppleTouchEnded)
            [ended addObject:[NSValue valueWithCGPoint:pt]];
        else
            [active addObject:[NSValue valueWithCGPoint:pt]];
    }
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    NSUInteger previous = _activePoints.count;

    if (active.count == 0) {
        if (previous > 0) {
            CGPoint points[30];
            NSUInteger n = MIN(ended.count ?: previous, (NSUInteger)30);
            for (NSUInteger i = 0; i < n; i++)
                points[i] = ended.count ? ended[i].CGPointValue : _activePoints[i].CGPointValue;
            [gen liftUpAtPoints:points touchCount:n];
        }
    } else if (active.count > previous) {
        CGPoint points[30];
        NSUInteger n = MIN(active.count, (NSUInteger)30);
        for (NSUInteger i = 0; i < n; i++)
            points[i] = active[i].CGPointValue;
        [gen touchDownAtPoints:points touchCount:n];
    } else if (active.count < previous) {
        if (ended.count > 0) {
            CGPoint points[30];
            NSUInteger n = MIN(ended.count, (NSUInteger)30);
            for (NSUInteger i = 0; i < n; i++)
                points[i] = ended[i].CGPointValue;
            [gen liftUpAtPoints:points touchCount:n];
        }
        CGPoint points[30];
        NSUInteger n = MIN(active.count, (NSUInteger)30);
        for (NSUInteger i = 0; i < n; i++)
            points[i] = active[i].CGPointValue;
        [gen _updateTouchPoints:points count:n];
    } else {
        CGPoint points[30];
        NSUInteger n = MIN(active.count, (NSUInteger)30);
        for (NSUInteger i = 0; i < n; i++)
            points[i] = active[i].CGPointValue;
        [gen _updateTouchPoints:points count:n];
    }
    _activePoints = active;
}

- (void)handleKey:(uint32_t)keysym down:(BOOL)down {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    // XF86 media/brightness keysyms, same mapping as classic TrollVNC.
    switch (keysym) {
    case 0x1008ff02: // XF86MonBrightnessUp
        down ? [gen displayBrightnessIncrementDown] : [gen displayBrightnessIncrementUp];
        return;
    case 0x1008ff03: // XF86MonBrightnessDown
        down ? [gen displayBrightnessDecrementDown] : [gen displayBrightnessDecrementUp];
        return;
    case 0x1008ff13: // XF86AudioRaiseVolume
        down ? [gen volumeIncrementDown] : [gen volumeIncrementUp];
        return;
    case 0x1008ff11: // XF86AudioLowerVolume
        down ? [gen volumeDecrementDown] : [gen volumeDecrementUp];
        return;
    case 0x1008ff12: // XF86AudioMute
        down ? [gen muteDown] : [gen muteUp];
        return;
    default:
        break;
    }
    NSString *key = TVAppleKeysymToString(keysym);
    if (!key)
        return;
    if (down)
        [gen keyDown:key];
    else
        [gen keyUp:key];
}

static NSString *TVAppleKeysymToString(uint32_t ks) {
    if (ks >= 0x20 && ks <= 0x7e) {
        unichar ch = (unichar)ks;
        return [NSString stringWithCharacters:&ch length:1];
    }
    // Unicode keysyms (0x01000000 | codepoint) from Apple clients.
    if ((ks & 0xff000000) == 0x01000000) {
        uint32_t cp = ks & 0x00ffffff;
        if (cp >= 0x20 && cp < 0x10000) {
            unichar ch = (unichar)cp;
            return [NSString stringWithCharacters:&ch length:1];
        }
        return nil;
    }
    switch (ks) {
    case 0xff0d: return @"RETURN";       // XK_Return
    case 0xff8d: return @"RETURN";       // XK_KP_Enter
    case 0xff09: return @"TAB";          // XK_Tab
    case 0xff1b: return @"ESCAPE";       // XK_Escape
    case 0xff08: return @"BACKSPACE";    // XK_BackSpace
    case 0xffff: return @"FORWARDDELETE";// XK_Delete
    case 0xff63: return @"INSERT";       // XK_Insert
    case 0xff50: return @"HOME";         // XK_Home
    case 0xff57: return @"END";          // XK_End
    case 0xff55: return @"PAGEUP";       // XK_Page_Up
    case 0xff56: return @"PAGEDOWN";     // XK_Page_Down
    case 0xff51: return @"LEFTARROW";    // XK_Left
    case 0xff53: return @"RIGHTARROW";   // XK_Right
    case 0xff52: return @"UPARROW";      // XK_Up
    case 0xff54: return @"DOWNARROW";    // XK_Down
    case 0xffe1: return @"LEFTSHIFT";
    case 0xffe2: return @"RIGHTSHIFT";
    case 0xffe3: return @"LEFTCONTROL";
    case 0xffe4: return @"RIGHTCONTROL";
    // ScreenSharing maps Option->Meta (0xffe7/8) and Command->Alt (0xffe9/a)
    // in its keycode table; plain key events use the commandKeyKeysym /
    // optionKeyKeysym preferences (defaults 0xffe9 / 0xffe7). Treat
    // 0xffe7/8 as Option and 0xffe9/a as Command, matching those defaults.
    case 0xffe7: return @"LEFTALT";
    case 0xffe8: return @"RIGHTALT";
    case 0xffe9: return @"LEFTCOMMAND";
    case 0xffea: return @"RIGHTCOMMAND";
    case 0xffeb: return @"LEFTCOMMAND";  // XK_Super_L
    case 0xffec: return @"RIGHTCOMMAND"; // XK_Super_R
    default:
        break;
    }
    if (ks >= 0xffbe && ks <= 0xffd5) // XK_F1..XK_F24
        return [NSString stringWithFormat:@"F%d", (int)(ks - 0xffbe) + 1];
    return nil;
}

- (void)handleSystemCommand:(uint32_t)command {
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    switch (command) {
    case TVAppleCommandLaunchpad:
    case TVAppleCommandShowDesktop:
        [gen menuPress];
        break;
    case TVAppleCommandMissionControl:
    case TVAppleCommandAppWindows:
        [gen menuDoublePress];
        break;
    default:
        break;
    }
}

#pragma mark Session / keep-alive

- (void)sessionChanged:(BOOL)started count:(int)count {
    _sessionCount = count;
    STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
    if (count > 0) {
        // Keep the display awake while a viewer is connected: HID dummy
        // keep-alive (existing TrollVNC mechanism) + power assertion.
        gen.keepAliveInterval = 30;
        if (!_powerAssertion) {
            // IOPMAssertionCreateWithName via dlsym to avoid linking IOKit
            // power symbols that may not be in the theos SDK stubs.
            typedef int (*CreateFn)(CFStringRef, uint32_t, CFStringRef, uint32_t *);
            static CreateFn createFn = NULL;
            static dispatch_once_t onceToken;
            dispatch_once(&onceToken, ^{
                void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
                if (handle)
                    createFn = (CreateFn)dlsym(handle, "IOPMAssertionCreateWithName");
            });
            if (createFn) {
                uint32_t assertion = 0;
                // kIOPMAssertionTypePreventUserIdleDisplaySleep, level on=255
                if (createFn(CFSTR("PreventUserIdleDisplaySleep"), 255, CFSTR("TrollVNC Apple mode"), &assertion) ==
                    0)
                    _powerAssertion = assertion;
            }
        }
        [[ScreenCapturer sharedCapturer] forceNextFrameUpdate];
        // Classic-connect parity priming (2026-12-21 device result:
        // auto-unlock only worked after one classic VNC connect).
        // Mirror every side effect of the classic client-connect path
        // (trollvncserver.mm clientConnected) that an Apple session
        // lacked, before wakeAndUnlock runs (SessionStarted calls
        // sessionChanged first). Unlock sequence itself unchanged.
        if (!_hidPrimed) {
            _hidPrimed = YES;
            // Immediate ACUnlock: classic keep-alive only fires after
            // >=30s; sending it now primes the HID sender registration
            // with backboardd before the first menuPress.
            [gen hardwareUnlock];
            TVLog(@"[apple] priming: hardwareUnlock (ACUnlock) sent");
        }
        [[ClipboardManager sharedManager] start];
        TVLog(@"[apple] priming: clipboard listening started");
#if !TARGET_OS_SIMULATOR
        if (_autoAssistEnabled && ![PSAssistiveTouchSettingsDetail isEnabled]) {
            _restoreAssist = YES;
            [PSAssistiveTouchSettingsDetail setEnabled:YES];
            TVLog(@"[apple] priming: AssistiveTouch enabled (AutoAssist, was off, will restore on disconnect)");
        } else {
            TVLog(@"[apple] priming: AssistiveTouch autoAssist=%d enabled=%d",
                  _autoAssistEnabled, [PSAssistiveTouchSettingsDetail isEnabled]);
        }
#endif
        TVLog(@"[apple] priming: keepAliveInterval=30 powerAssertion=%u lockstate=%d blanked=%d",
              _powerAssertion, TVAppleLockState(), TVAppleScreenBlanked());
        // Biometry/passcode state: distinguishes Touch ID grace-period
        // opens from real passcode-pad entry in the device log.
        {
            void *handle = dlopen("/System/Library/Frameworks/LocalAuthentication.framework/LocalAuthentication", RTLD_LAZY);
            Class laContext = handle ? NSClassFromString(@"LAContext") : Nil;
            if (laContext) {
                id ctx = [[laContext alloc] init];
                NSError *err = nil;
                // LAPolicyDeviceOwnerAuthenticationWithBiometrics = 1
                BOOL (*canEval)(id, SEL, NSInteger, NSError **) =
                    (BOOL (*)(id, SEL, NSInteger, NSError **))objc_msgSend;
                BOOL bio = canEval(ctx, @selector(canEvaluatePolicy:error:), 1, &err);
                TVLog(@"[apple] priming: biometry canEvaluate=%d errorCode=%ld",
                      bio, err ? (long)err.code : 0L);
            }
        }
    } else {
        gen.keepAliveInterval = 0;
        [gen releaseEveryKeys];
        if (_activePoints.count > 0)
            [self handleTouches:NULL count:0];
        if (_powerAssertion) {
            typedef int (*ReleaseFn)(uint32_t);
            void *handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
            ReleaseFn releaseFn = handle ? (ReleaseFn)dlsym(handle, "IOPMAssertionRelease") : NULL;
            if (releaseFn)
                releaseFn(_powerAssertion);
            _powerAssertion = 0;
        }
#if !TARGET_OS_SIMULATOR
        // Mirror classic AutoAssist teardown: if priming enabled
        // AssistiveTouch (it was off before), turn the dot back off
        // when the last High Performance session ends. If a classic
        // session is still live, hand restore duty to it instead of
        // disabling under it.
        if (_restoreAssist) {
            _restoreAssist = NO;
            int classic = TVAppleClassicClientCount();
            if (classic > 0) {
                TVAppleClassicAdoptRestoreAssist();
                TVLog(@"[apple] priming: AssistiveTouch restore handed to classic session (classic clients=%d)", classic);
            } else {
                [PSAssistiveTouchSettingsDetail setEnabled:NO];
                TVLog(@"[apple] priming: AssistiveTouch disabled (restored, was off before session) enabled=%d",
                      [PSAssistiveTouchSettingsDetail isEnabled]);
            }
        }
#endif
    }
}

#pragma mark Wake / auto-unlock

- (void)wakeAndUnlock {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self performWakeAndUnlock];
    });
}

- (void)performWakeAndUnlock {
    @synchronized(self) {
        if (_unlockInProgress)
            return;
        if (_lastUnlockAttempt && [[NSDate date] timeIntervalSinceDate:_lastUnlockAttempt] < 5)
            return;
        _unlockInProgress = YES;
        _lastUnlockAttempt = [NSDate date];
    }
    @try {
        STHIDEventGenerator *gen = [STHIDEventGenerator sharedGenerator];
        if (TVAppleScreenBlanked()) {
            TVLog(@"[apple] waking display");
            [gen powerPress];
            usleep(700000);
        }
        if (TVAppleLockState() != 1) {
            _unlockFailures = 0;
            return;
        }
        // Fresh prefs read per unlock attempt: password/passcode
        // changes apply without restart, and a stale cfprefsd cache at
        // process start (the two-restarts ritual) cannot wedge unlock.
        {
            NSDictionary *fresh = TVAppleMigratePrefs();
            _autoUnlockEnabled = TVAppleBoolPref(fresh, @"AutoUnlockEnabled", NO);
            _autoUnlockPasscode = TVAppleSanitizedPasscode(fresh);
            _autoAssistEnabled = TVAppleBoolPref(fresh, @"AutoAssistEnabled", NO);
            TVLog(@"[apple] unlock: fresh prefs AutoUnlockEnabled=%d passcodeLen=%lu",
                  _autoUnlockEnabled, (unsigned long)_autoUnlockPasscode.length);
        }
        if (!_autoUnlockEnabled || !_autoUnlockPasscode.length) {
            TVLog(@"[apple] locked; auto-unlock not configured, viewer sees lock screen");
            return;
        }
        if (_unlockFailures >= 2) {
            TVLog(@"[apple] auto-unlock disabled after %d failures (until manual unlock)", _unlockFailures);
            return;
        }
        NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
        if ([_autoUnlockPasscode rangeOfCharacterFromSet:digits.invertedSet].location != NSNotFound) {
            TVLog(@"[apple] auto-unlock only supports numeric passcodes");
            return;
        }

        BOOL homeButton = [self isHomeButtonDevice];
        TVLog(@"[apple] unlock: %@ device, revealing passcode pad", homeButton ? @"Home-button" : @"Face ID/iPad");
        for (int attempt = 0; attempt < 2 && TVAppleLockState() == 1; attempt++) {
            if (homeButton) {
                // Home-button (Touch ID) devices: Home wakes / shows the
                // lock screen, a second press reveals the passcode pad
                // (the first may just trigger Touch ID). No swipe-up.
                TVLog(@"[apple] unlock: home press (attempt %d)", attempt + 1);
                [gen menuPress];
                usleep(600000);
                if (TVAppleLockState() != 1)
                    break;
                TVLog(@"[apple] unlock: home press again for passcode pad");
                [gen menuPress];
                usleep(600000);
            } else {
                // Swipe up from the bottom edge to reveal the passcode pad.
                TVLog(@"[apple] unlock: swipe up (attempt %d)", attempt + 1);
                CGPoint from = CGPointMake(_srcWidth / 2.0, _srcHeight - 4);
                CGPoint to = CGPointMake(_srcWidth / 2.0, _srcHeight * 0.45);
                [gen dragLinearWithStartPoint:from endPoint:to duration:0.35];
                usleep(600000);
            }
            if (TVAppleLockState() != 1)
                break;
            TVLog(@"[apple] unlock: tapping passcode (%lu digits)", (unsigned long)_autoUnlockPasscode.length);
            for (NSUInteger i = 0; i < _autoUnlockPasscode.length; i++) {
                unichar ch = [_autoUnlockPasscode characterAtIndex:i];
                CGPoint pt = [self passcodePadPointForDigit:(ch - '0')];
                // Not [gen tap:]: upstream tap: passes delayBetweenTaps:0
                // into _sendTaps:... which asserts delay > 0 and crashes.
                [gen sendTaps:1 location:pt numberOfTouches:1 delayBetweenTaps:0.01];
                usleep(180000);
            }
            usleep(800000);
        }
        if (TVAppleLockState() == 1) {
            _unlockFailures++;
            TVLog(@"[apple] unlock: result still locked (failed, %d consecutive)", _unlockFailures);
        } else {
            _unlockFailures = 0;
            TVLog(@"[apple] unlock: result unlocked");
            [[ScreenCapturer sharedCapturer] forceNextFrameUpdate];
        }
    } @finally {
        @synchronized(self) {
            _unlockInProgress = NO;
        }
    }
}

// Home-button (Touch ID) iPhones: 4" SE (568pt), 4.7" (667pt), 5.5"
// (736pt) — all <= 736pt tall, vs 812pt+ for Face ID models.
- (BOOL)isHomeButtonDevice {
    if ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad)
        return NO;
    return _srcHeight / _scale <= 736;
}

// Passcode pad geometry in device pixels. Layout constants are in points
// and can be calibrated via prefs (AutoUnlockPadBottomInset,
// AutoUnlockPadRowPitch, AutoUnlockPadColPitch) without rebuilding.
- (CGPoint)passcodePadPointForDigit:(int)digit {
    NSDictionary *prefs = TVApplePrefs();
    CGSize points = CGSizeMake(_srcWidth / _scale, _srcHeight / _scale);
    BOOL isPad = [UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad;
    BOOL homeButton = [self isHomeButtonDevice];
    // 4" SE (320x568pt): tighter pad than 4.7"/5.5" — bottom (0) row
    // ~426pt, top row ~162pt, columns at 160 +/- 71pt.
    BOOL smallPhone = homeButton && points.height <= 568;

    double colPitch = [prefs[@"AutoUnlockPadColPitch"] doubleValue];
    if (!(colPitch >= 30 && colPitch <= 200))
        colPitch = isPad ? 110 : points.width * 0.223;
    double rowPitch = [prefs[@"AutoUnlockPadRowPitch"] doubleValue];
    if (!(rowPitch >= 40 && rowPitch <= 160))
        rowPitch = smallPhone ? 88 : 95;
    double bottomInset = [prefs[@"AutoUnlockPadBottomInset"] doubleValue];
    if (!(bottomInset >= 40 && bottomInset <= points.height * 0.8))
        bottomInset = isPad ? points.height / 2 - 140 : (smallPhone ? 142 : (homeButton ? 150 : 190));

    int row, col;
    if (digit == 0) {
        row = 3;
        col = 1;
    } else {
        row = (digit - 1) / 3;
        col = (digit - 1) % 3;
    }
    double x = points.width / 2 + (col - 1) * colPitch;
    double bottomRowY = points.height - bottomInset;
    double y = bottomRowY - (3 - row) * rowPitch;
    return CGPointMake((CGFloat)(x * _scale), (CGFloat)(y * _scale));
}

@end

#pragma mark - C callbacks (called from Go goroutines)

static void TVAppleLogCallback(const char *message) {
    NSLog(@"%s", message ?: "");
}

static void TVAppleSessionCallback(int started, int sessionCount) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[TVAppleBridge shared] sessionChanged:started != 0 count:sessionCount];
    });
}

static void TVAppleVideoStartCallback(int width, int height, int fps, int64_t maxBitrate, int mode,
                                      int tilesPerFrame) {
    (void)mode;
    (void)tilesPerFrame;
    [[TVAppleBridge shared] startVideoWithWidth:width height:height fps:fps maxBitrate:maxBitrate];
}

static void TVAppleVideoStopCallback(void) {
    [[TVAppleBridge shared] stopVideo];
}

static void TVAppleKeyframeCallback(void) {
    TVAppleBridge *bridge = [TVAppleBridge shared];
    [bridge requestKeyframe];
}

static void TVAppleBitrateCallback(int64_t bitsPerSecond) {
    [[TVAppleBridge shared] setBitrate:bitsPerSecond];
}

static void TVAppleTouchesCallback(const TVAppleTouch *touches, int count) {
    // Copy: the Go slice is only valid for the duration of the call.
    NSMutableData *copy = count > 0 ? [NSMutableData dataWithBytes:touches length:sizeof(TVAppleTouch) * count] : nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[TVAppleBridge shared] handleTouches:(const TVAppleTouch *)copy.bytes count:count];
    });
}

static void TVAppleKeyCallback(uint32_t keysym, int down) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[TVAppleBridge shared] handleKey:keysym down:down != 0];
    });
}

static void TVAppleSystemCommandCallback(uint32_t command) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[TVAppleBridge shared] handleSystemCommand:command];
    });
}

static char *TVAppleClipboardGetCallback(void) {
    __block NSString *text = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        text = [[ClipboardManager sharedManager] currentString];
    });
    if (!text)
        return NULL;
    return strdup(text.UTF8String);
}

static void TVAppleClipboardSetCallback(const char *utf8Text) {
    if (!utf8Text)
        return;
    NSString *text = [NSString stringWithUTF8String:utf8Text];
    dispatch_async(dispatch_get_main_queue(), ^{
        [[ClipboardManager sharedManager] setStringFromRemote:text];
    });
}

static int TVAppleLockStateCallback(void) {
    return TVAppleLockState();
}

static void TVAppleWakeUnlockCallback(void) {
    [[TVAppleBridge shared] wakeAndUnlock];
}

#pragma mark - Entry points for trollvncserver.mm

void TVAppleBridgeStartIfEnabled(void) {
    [[TVAppleBridge shared] startIfEnabled];
}

void TVAppleBridgeStop(void) {
    [[TVAppleBridge shared] stop];
}
