//
//  MirrorEngineHost.h
//  AndroLaunch
//
//  Objective-C bridge between the Swift UI and the in-process mirror engine
//  (`native/engine`, libandro_mirror.dylib). The engine renders into an NSView
//  owned by the Mirror Window; every adb operation is routed to the in-process
//  AOSP adb library (`native/adb`) through the engine's backend vtable. No adb
//  or scrcpy executable takes part in this path.
//

#import <AppKit/AppKit.h>

@class MirrorEngineHost;

NS_ASSUME_NONNULL_BEGIN

/// Result codes mirror `andro_mirror_result` in native/engine/include/andro_mirror.h.
typedef NS_ENUM(NSInteger, AndroMirrorResult) {
    AndroMirrorResultOK = 0,
    AndroMirrorResultDisconnected = 1,
    AndroMirrorResultError = -1,
    AndroMirrorResultInvalidArgument = -2,
    AndroMirrorResultBusy = -3,
    AndroMirrorResultNoBackend = -4,
    AndroMirrorResultServer = -5,
};

@interface MirrorEngineConfiguration : NSObject
@property (nonatomic) uint16_t maxSize;
@property (nonatomic) uint16_t maxFPS;
@property (nonatomic) uint32_t videoBitRate;
@property (nonatomic) BOOL audio;
@property (nonatomic) BOOL audioToBlackHole;
@property (nonatomic) BOOL audioOnly;
@property (nonatomic) BOOL camera;
@property (nonatomic, copy, nullable) NSString *cameraFacing;
@property (nonatomic, copy, nullable) NSString *cameraID;
@property (nonatomic, copy, nullable) NSString *cameraSize;
@property (nonatomic, copy, nullable) NSString *cameraAspectRatio;
@property (nonatomic) uint16_t cameraFPS;
@property (nonatomic, copy, nullable) NSString *cameraZoom;
@property (nonatomic) BOOL cameraTorch;
@property (nonatomic, copy, nullable) NSString *startApp;
@property (nonatomic, copy, nullable) NSString *virtualDisplay;
@property (nonatomic) BOOL flexDisplay;
@property (nonatomic, copy, nullable) NSString *windowTitle;
@property (nonatomic) BOOL noControl;
@property (nonatomic) BOOL disableClipboardAutosync;
@property (nonatomic, copy, nullable) NSString *orientation;
@property (nonatomic, copy, nullable) NSString *recordPath;
@property (nonatomic) BOOL screenOff;
@property (nonatomic) BOOL noKeyboard;
@end

/// Dedicated video surface handed to the mirror engine as its `nativeView`.
///
/// The Swift mirror window owns this view: create it, set its `frame` (or let
/// it fill the window content view — it autoresizes with its superview via
/// `NSViewWidthSizable | NSViewHeightSizable`), add it as a subview of the
/// window content view, and pass it as the `nativeView` argument of
/// `startAsyncWithSerial:serverPath:nativeView:adbServer:configuration:onState:onFinished:error:`.
/// The engine adds its SDL Metal child inside this view; this view keeps
/// itself hit-testable (so the Metal child never eats clicks), accepts first
/// responder on click, and acts as the `NSTextInputClient` endpoint for IME
/// composition / `insertText:` (paste, dictation, dead keys).
///
/// `MirrorEngineHost` attaches itself to this view during `startAsync...`
/// (weak) and detaches it on teardown. Pointer input reaches the engine via
/// this view's own `mouseDown/Dragged/Up/ScrollWheel` methods (hit-tested on
/// the surface, never through the SDL child); keyboard/IME input reaches
/// the engine through the host's window-scoped event monitor, which never
/// swallows key events so AppKit's text-input path still completes.
@interface MirrorEngineView : NSView <NSTextInputClient>

/// Host forwarding typed input to the engine; set by `MirrorEngineHost`.
@property (nonatomic, weak, nullable) MirrorEngineHost *engineHost;

@end

@interface MirrorEngineHost : NSObject

/// Async session callbacks (invoked on the main thread from the host pump).
typedef void (^MirrorEngineStateHandler)(NSInteger state, NSString *deviceName);
typedef void (^MirrorEngineFinishHandler)(NSInteger result, NSString *error);

/// Starts a non-blocking session. The host pumps SDL on the main run loop; the
/// caller's window stays responsive and chrome callbacks fire as state changes.
/// `nativeView` should be a `MirrorEngineView` child of the host window; it
/// receives the engine video and all forwarded input. The host forwards
/// pointer input from the surface's responder methods and keyboard/IME input
/// from a window-scoped local event monitor (see `MirrorEngineView` docs),
/// tracks view bounds + backing scale per pump (the engine never resizes the
/// host window), and releases held keys/buttons when the window resigns key.
/// Command-key combinations (menu / Cmd-W/Q/M) stay with AppKit; Option and
/// other modifiers reach the device as scrcpy shortcuts.
- (BOOL)startAsyncWithSerial:(NSString *)serial
                  serverPath:(NSString *)serverPath
                  nativeView:(nullable NSView *)nativeView
                   adbServer:(void *)adbServer
              configuration:(MirrorEngineConfiguration *)configuration
                  onState:(MirrorEngineStateHandler)onState
                onFinished:(MirrorEngineFinishHandler)onFinished
                     error:(NSString *_Nullable *_Nullable)error;

/// Requests the async session to stop; completion arrives via onFinished.
- (void)stopAsync;

/// Destroys the async session (call after onFinished, or on teardown).
/// Safe to call from an engine caller callback: if the pump stack is still
/// active the teardown is deferred until the pump returns.
- (void)destroyAsync;

/// Last reported state (see andro_mirror_state), and completion flag.
@property (nonatomic, readonly) NSInteger state;
@property (nonatomic, readonly, getter=isFinished) BOOL finished;
@property (nonatomic, copy, readonly) NSString *deviceName;

/// Most recently decoded video size in pixels (`andro_mirror_video_size`),
/// or `NSZeroSize` until the first decoded frame / outside streaming.
/// The Swift window uses this to hold the video content aspect ratio when
/// sizing/rotating the `MirrorEngineView` frame.
@property (nonatomic, readonly) NSSize videoSize;

/// Runs one blocking mirror session on the calling (UI) thread. `nativeView`
/// must be the window content view or a dedicated child view that the engine
/// may wrap; the host owns the window and its chrome.
///
/// `adbServer` is an `andro_adb_server *` started by `AdbBridge`; the engine
/// uses it for device discovery, server push, tunnels and `app_process`.
///
/// Returns AndroMirrorResult. On failure `error` describes the reason.
- (AndroMirrorResult)runWithSerial:(NSString *)serial
                        serverPath:(NSString *)serverPath
                        nativeView:(NSView *)nativeView
                         adbServer:(void *)adbServer
                       timeLimitMs:(uint32_t)timeLimitMs
                             error:(NSString *_Nullable *_Nullable)error;

/// Requests the running session (if any) to stop. Safe from any thread.
- (void)requestStop;

/// Whether a session is currently running in this process.
- (BOOL)isRunning;

/// Engine version string, e.g. "andro-mirror/0.1.0 (scrcpy 5.0.1)".
- (NSString *)version;

/// Injects standard Android navigation actions directly through the active
/// session control channel.
- (BOOL)navigateHome;
- (BOOL)navigateBack;
- (BOOL)navigateRecents;
- (BOOL)injectKeycode:(uint16_t)keycode;

@end

NS_ASSUME_NONNULL_END
