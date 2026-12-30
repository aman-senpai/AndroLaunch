//
//  MirrorEngineHost.m
//  AndroLaunch
//
//  App-side host for the in-process mirror engine. The engine renders into the
//  Mirror Window's NSView; adb work is routed to the in-process AOSP adb
//  library through the backend vtable implemented below. No adb/scrcpy
//  executable is launched on this path.
//

#import "MirrorEngineHost.h"

#import <Cocoa/Cocoa.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "andro_adb.h"
#include "andro_mirror.h"

/* ------------------------------------------------------------------------- */
/* Host-internal input API                                                   */
/* ------------------------------------------------------------------------- */

@interface MirrorEngineHost ()
- (BOOL)sendEngineInput:(const struct andro_mirror_input *)input;
- (BOOL)sendTextInput:(NSString *)text;
- (void)releaseHeldInput;
- (void)installEventMonitor;
- (void)removeEventMonitor;
- (void)installResignKeyObserver;
- (void)removeResignKeyObserver;
- (void)maybeResizeEngine;
- (void)teardownDestroy;
- (NSEvent *)handleLocalEvent:(NSEvent *)event;
- (void)handleViewMouseDown:(NSEvent *)event;
- (void)handleViewMouseDragged:(NSEvent *)event;
- (void)handleViewMouseUp:(NSEvent *)event;
- (void)handleViewMouseMoved:(NSEvent *)event;
- (void)handleViewScrollWheel:(NSEvent *)event;
- (NSPoint)enginePointForWindowPoint:(NSPoint)windowPoint fromView:(NSView *)view;
- (void)engineStateChanged:(NSInteger)state;
- (void)engineDeviceConnected:(NSString *)name;
- (void)engineFinished:(NSInteger)result;
- (uint16_t)currentModifiersForFlags:(NSEventModifierFlags)flags;
- (BOOL)keyboardEventTargetsEngine;
- (void)focusEngineView;
- (BOOL)sendKeyScancode:(uint16_t)scancode down:(BOOL)down mods:(uint16_t)mods repeat:(BOOL)repeat;
- (BOOL)sendMouseButton:(uint8_t)button down:(BOOL)down point:(NSPoint)point;
@end

@interface MirrorEngineView ()
- (void)configureMirrorEngineView;
@end

/* SDL (USB HID) scancode + modifier values, transcribed from SDL's
 * include/SDL3/SDL_scancode.h and SDL_keycode.h. The app target has no SDL
 * include path (engine-only library), so they are hardcoded here.
 */
static const uint16_t mirror_darwin_scancodes[128] = {
    4,   /* 0: A */
    22,  /* 1: S */
    7,   /* 2: D */
    9,   /* 3: F */
    11,  /* 4: H */
    10,  /* 5: G */
    29,  /* 6: Z */
    27,  /* 7: X */
    6,   /* 8: C */
    25,  /* 9: V */
    100, /* 10: NONUSBACKSLASH (ISO/ANSI ambiguity shared with SDL) */
    5,   /* 11: B */
    20,  /* 12: Q */
    26,  /* 13: W */
    8,   /* 14: E */
    21,  /* 15: R */
    28,  /* 16: Y */
    23,  /* 17: T */
    30,  /* 18: 1 */
    31,  /* 19: 2 */
    32,  /* 20: 3 */
    33,  /* 21: 4 */
    35,  /* 22: 6 */
    34,  /* 23: 5 */
    46,  /* 24: EQUALS */
    38,  /* 25: 9 */
    36,  /* 26: 7 */
    45,  /* 27: MINUS */
    37,  /* 28: 8 */
    39,  /* 29: 0 */
    48,  /* 30: RIGHTBRACKET */
    18,  /* 31: O */
    24,  /* 32: U */
    47,  /* 33: LEFTBRACKET */
    12,  /* 34: I */
    19,  /* 35: P */
    40,  /* 36: RETURN */
    15,  /* 37: L */
    13,  /* 38: J */
    52,  /* 39: APOSTROPHE */
    14,  /* 40: K */
    51,  /* 41: SEMICOLON */
    49,  /* 42: BACKSLASH */
    54,  /* 43: COMMA */
    56,  /* 44: SLASH */
    17,  /* 45: N */
    16,  /* 46: M */
    55,  /* 47: PERIOD */
    43,  /* 48: TAB */
    44,  /* 49: SPACE */
    53,  /* 50: GRAVE */
    42,  /* 51: BACKSPACE */
    88,  /* 52: KP_ENTER */
    41,  /* 53: ESCAPE */
    231, /* 54: RGUI */
    227, /* 55: LGUI */
    225, /* 56: LSHIFT */
    57,  /* 57: CAPSLOCK */
    226, /* 58: LALT */
    224, /* 59: LCTRL */
    229, /* 60: RSHIFT */
    230, /* 61: RALT */
    228, /* 62: RCTRL */
    231, /* 63: fn (RGUI in SDL table; host never forwards it) */
    108, /* 64: F17 */
    99,  /* 65: KP_PERIOD */
    0,   /* 66: unknown */
    85,  /* 67: KP_MULTIPLY */
    0,   /* 68: unknown */
    87,  /* 69: KP_PLUS */
    0,   /* 70: unknown */
    83,  /* 71: NUMLOCKCLEAR */
    128, /* 72: VOLUMEUP */
    129, /* 73: VOLUMEDOWN */
    127, /* 74: MUTE */
    84,  /* 75: KP_DIVIDE */
    88,  /* 76: KP_ENTER */
    0,   /* 77: unknown */
    86,  /* 78: KP_MINUS */
    109, /* 79: F18 */
    110, /* 80: F19 */
    103, /* 81: KP_EQUALS */
    98,  /* 82: KP_0 */
    89,  /* 83: KP_1 */
    90,  /* 84: KP_2 */
    91,  /* 85: KP_3 */
    92,  /* 86: KP_4 */
    93,  /* 87: KP_5 */
    94,  /* 88: KP_6 */
    95,  /* 89: KP_7 */
    0,   /* 90: unknown */
    96,  /* 91: KP_8 */
    97,  /* 92: KP_9 */
    137, /* 93: INTERNATIONAL3 */
    135, /* 94: INTERNATIONAL1 */
    140, /* 95: INTERNATIONAL6 */
    62,  /* 96: F5 */
    63,  /* 97: F6 */
    64,  /* 98: F7 */
    60,  /* 99: F3 */
    65,  /* 100: F8 */
    66,  /* 101: F9 */
    145, /* 102: LANG2 */
    68,  /* 103: F11 */
    144, /* 104: LANG1 */
    70,  /* 105: PRINTSCREEN */
    107, /* 106: F16 */
    71,  /* 107: SCROLLLOCK */
    0,   /* 108: unknown */
    67,  /* 109: F10 */
    101, /* 110: APPLICATION */
    69,  /* 111: F12 */
    0,   /* 112: unknown */
    72,  /* 113: PAUSE */
    73,  /* 114: INSERT */
    74,  /* 115: HOME */
    75,  /* 116: PAGEUP */
    76,  /* 117: DELETE */
    61,  /* 118: F4 */
    77,  /* 119: END */
    59,  /* 120: F2 */
    78,  /* 121: PAGEDOWN */
    58,  /* 122: F1 */
    80,  /* 123: LEFT */
    79,  /* 124: RIGHT */
    81,  /* 125: DOWN */
    82,  /* 126: UP */
    102, /* 127: POWER */
};

enum {
    MirrorSDLModLShift = 0x0001,
    MirrorSDLModRShift = 0x0002,
    MirrorSDLModLCtrl = 0x0040,
    MirrorSDLModRCtrl = 0x0080,
    MirrorSDLModLAlt = 0x0100,
    MirrorSDLModRAlt = 0x0200,
    MirrorSDLModLGUI = 0x0400,
    MirrorSDLModRGUI = 0x0800,
    MirrorSDLModNum = 0x1000,
    MirrorSDLModCaps = 0x2000,
};

static uint16_t
mirror_scancode_for_key_code(unsigned short key_code) {
    if (key_code >= 128) {
        return 0;
    }
    return mirror_darwin_scancodes[key_code];
}

static BOOL
mirror_is_modifier_key_code(unsigned short key_code) {
    return key_code == 54 || key_code == 55 || key_code == 56
        || key_code == 57 || key_code == 58 || key_code == 59
        || key_code == 60 || key_code == 61 || key_code == 62;
}

/* NSEvent buttonNumber (0=left, 1=right, 2=middle, 3+=back/forward) to the
 * SDL button number (1=left, 2=middle, 3=right, 4/5=back/forward). */
static uint8_t
mirror_sdl_button_number(NSInteger button_number) {
    switch (button_number) {
        case 0:
            return 1; /* SDL_BUTTON_LEFT */
        case 1:
            return 3; /* SDL_BUTTON_RIGHT */
        case 2:
            return 2; /* SDL_BUTTON_MIDDLE */
        case 3:
            return 4; /* SDL_BUTTON_X1 */
        case 4:
            return 5; /* SDL_BUTTON_X2 */
        default:
            return button_number > 4 ? 5 : 1;
    }
}

static uint32_t
mirror_button_mask_for_number(uint8_t button) {
    switch (button) {
        case 1:
            return 1u; /* SDL_BUTTON_LMASK */
        case 2:
            return 2u; /* SDL_BUTTON_MMASK */
        case 3:
            return 4u; /* SDL_BUTTON_RMASK */
        case 4:
            return 8u;  /* SDL_BUTTON_X1MASK */
        case 5:
            return 16u; /* SDL_BUTTON_X2MASK */
        default:
            return 0;
    }
}

/* NSEvent.pressedMouseButtons bits: 1=left, 2=right, 4=other, 8/16=other. */
static uint32_t
mirror_sdl_buttons_from_pressed(NSInteger pressed) {
    uint32_t mask = 0;
    if (pressed & 1) {
        mask |= 1u; /* left */
    }
    if (pressed & 2) {
        mask |= 4u; /* right */
    }
    if (pressed & 4) {
        mask |= 2u; /* other (middle) */
    }
    if (pressed & 8) {
        mask |= 8u; /* X1 */
    }
    if (pressed & 16) {
        mask |= 16u; /* X2 */
    }
    return mask;
}

/* ------------------------------------------------------------------------- */
/* In-process adb backend                                                     */
/* ------------------------------------------------------------------------- */

struct mirror_host_backend {
    andro_adb_server *adb;
    char *serial;
    andro_adb_op *operation;
};

static char *
mirror_dup_string(const char *string) {
    size_t len = strlen(string);
    char *copy = malloc(len + 1);
    if (!copy) {
        return NULL;
    }
    memcpy(copy, string, len + 1);
    return copy;
}

static int
mirror_backend_start_server(void *userdata) {
    (void) userdata;
    // The smoke starts the in-process adb server before the engine runs; this
    // callback only reports that the host adb is ready.
    return 0;
}

static int
mirror_backend_kill_server(void *userdata) {
    (void) userdata;
    // The host owns the embedded adb server lifetime, not the engine.
    return 0;
}

static int
mirror_backend_forward(void *userdata, const char *serial, uint16_t local_port,
                const char *device_socket_name) {
    struct mirror_host_backend *backend = userdata;
    char local[16];
    char remote[128];
    snprintf(local, sizeof(local), "tcp:%" PRIu16, local_port);
    snprintf(remote, sizeof(remote), "localabstract:%s", device_socket_name);

    char *error = NULL;
    int r = andro_adb_forward(backend->adb, serial, local, remote, NULL, &error);
    if (r) {
        fprintf(stderr, "[MirrorEngine] adb forward failed: %s\n",
                error ? error : andro_adb_last_error());
    }
    andro_adb_string_free(error);
    return r;
}

static int
mirror_backend_forward_remove(void *userdata, const char *serial,
                       uint16_t local_port) {
    struct mirror_host_backend *backend = userdata;
    char local[16];
    snprintf(local, sizeof(local), "tcp:%" PRIu16, local_port);

    char *error = NULL;
    int r = andro_adb_forward_remove(backend->adb, serial, local, &error);
    if (r) {
        fprintf(stderr, "[MirrorEngine] adb forward --remove failed: %s\n",
                error ? error : andro_adb_last_error());
    }
    andro_adb_string_free(error);
    return r;
}

static int
mirror_backend_reverse(void *userdata, const char *serial, uint16_t local_port,
                const char *device_socket_name) {
    struct mirror_host_backend *backend = userdata;
    char local[16];
    char remote[128];
    snprintf(local, sizeof(local), "tcp:%" PRIu16, local_port);
    snprintf(remote, sizeof(remote), "localabstract:%s", device_socket_name);

    char *error = NULL;
    int r = andro_adb_reverse(backend->adb, serial, remote, local, NULL, &error);
    if (r) {
        fprintf(stderr, "[MirrorEngine] adb reverse failed: %s\n",
                error ? error : andro_adb_last_error());
    }
    andro_adb_string_free(error);
    return r;
}

static int
mirror_backend_reverse_remove(void *userdata, const char *serial,
                       const char *device_socket_name) {
    struct mirror_host_backend *backend = userdata;
    char remote[128];
    snprintf(remote, sizeof(remote), "localabstract:%s", device_socket_name);

    char *error = NULL;
    int r = andro_adb_reverse_remove(backend->adb, serial, remote, &error);
    if (r) {
        fprintf(stderr, "[MirrorEngine] adb reverse --remove failed: %s\n",
                error ? error : andro_adb_last_error());
    }
    andro_adb_string_free(error);
    return r;
}

static int
mirror_backend_push(void *userdata, const char *serial, const char *local_path,
             const char *remote_path) {
    struct mirror_host_backend *backend = userdata;
    char *error = NULL;
    int r = andro_adb_push(backend->adb, serial, local_path, remote_path,
                           &error);
    if (r) {
        fprintf(stderr, "[MirrorEngine] adb push %s -> %s failed: %s\n", local_path,
                remote_path, error ? error : andro_adb_last_error());
    }
    andro_adb_string_free(error);
    return r;
}

static int
mirror_backend_install(void *userdata, const char *serial, const char *local_path) {
    struct mirror_host_backend *backend = userdata;
    return andro_adb_install(backend->adb, serial, local_path, NULL);
}

/*
 * Execute an adb-style argv (without the adb executable) through native/adb.
 *
 * Supported shapes used by the mirror engine:
 *   { "devices", "-l" }
 *   { "-s", <serial>, "shell", <command...> }
 *   { "connect" | "disconnect" | "tcpip", ... }  (not used by v1)
 */
static int
mirror_backend_execute(void *userdata, const char *const argv[], char **out_stdout,
                char **out_stderr, int *out_exit_code) {
    struct mirror_host_backend *backend = userdata;

    if (out_stdout) {
        *out_stdout = NULL;
    }
    if (out_stderr) {
        *out_stderr = NULL;
    }
    if (out_exit_code) {
        *out_exit_code = -1;
    }

    if (!argv || !argv[0]) {
        return -1;
    }

    const char *serial = backend->serial;
    size_t i = 0;

    if (!strcmp(argv[0], "devices")) {
        char *out = NULL;
        char *error = NULL;
        int r = andro_adb_devices(backend->adb, &out, &error);
        if (r) {
            if (out_stderr) {
                *out_stderr = mirror_dup_string(error ? error
                                               : andro_adb_last_error());
            }
            andro_adb_string_free(error);
            return r;
        }
        // scrcpy parses `adb devices -l` CLI output, which starts with this
        // header; native/adb returns the raw host:devices-l payload.
        static const char header[] = "List of devices attached\n";
        char *with_header = malloc(sizeof(header) - 1 + strlen(out) + 1);
        if (!with_header) {
            andro_adb_string_free(out);
            return -1;
        }
        memcpy(with_header, header, sizeof(header) - 1);
        strcpy(with_header + sizeof(header) - 1, out);
        andro_adb_string_free(out);

        if (out_stdout) {
            *out_stdout = with_header;
        } else {
            free(with_header);
        }
        if (out_exit_code) {
            *out_exit_code = 0;
        }
        return 0;
    }

    if (!strcmp(argv[0], "-s")) {
        serial = argv[1];
        i = 2;
    }

    if (argv[i] && !strcmp(argv[i], "shell")) {
        // Join the shell arguments exactly like the adb CLI does: the command
        // is sent to the device as one string.
        size_t len = 0;
        for (size_t j = i + 1; argv[j]; ++j) {
            len += strlen(argv[j]) + 1;
        }
        char *command = malloc(len + 1);
        if (!command) {
            return -1;
        }
        command[0] = '\0';
        for (size_t j = i + 1; argv[j]; ++j) {
            if (j > i + 1) {
                strcat(command, " ");
            }
            strcat(command, argv[j]);
        }

        char *out = NULL;
        char *error = NULL;
        char *stderr_output = NULL;
        size_t stdout_size = 0, stderr_size = 0;
        int exit_code = -1;
        int r = andro_adb_shell_bytes(backend->adb, serial, command,
            backend->operation, &out, &stdout_size, &stderr_output,
            &stderr_size, &exit_code, &error);
        free(command);

        if (r) {
            andro_adb_string_free(out);
            andro_adb_string_free(stderr_output);
            if (out_stderr) {
                *out_stderr = mirror_dup_string(error ? error
                                               : andro_adb_last_error());
            }
            andro_adb_string_free(error);
            return r;
        }
        if (out_stderr) *out_stderr = stderr_output;
        else andro_adb_string_free(stderr_output);
        if (out_stdout) {
            *out_stdout = out;
        } else {
            andro_adb_string_free(out);
        }
        if (out_exit_code) {
            *out_exit_code = exit_code;
        }
        return 0;
    }

    // connect/disconnect/tcpip and other commands are not exercised by the
    // device-USB mirror path.
    if (out_stderr) {
        *out_stderr = mirror_dup_string("unsupported adb command in the app backend");
    }
    return -1;
}

static void
mirror_backend_free_string(void *userdata, char *string) {
    (void) userdata;
    andro_adb_string_free(string);
}

static const struct andro_mirror_adb_backend mirror_backend_vtable = {
    .userdata = NULL, // set at runtime
    .start_server = mirror_backend_start_server,
    .kill_server = mirror_backend_kill_server,
    .forward = mirror_backend_forward,
    .forward_remove = mirror_backend_forward_remove,
    .reverse = mirror_backend_reverse,
    .reverse_remove = mirror_backend_reverse_remove,
    .push = mirror_backend_push,
    .install = mirror_backend_install,
    .execute = mirror_backend_execute,
    .free_string = mirror_backend_free_string,
};

/* ------------------------------------------------------------------------- */
/* MirrorEngineView                                                           */
/* ------------------------------------------------------------------------- */

@implementation MirrorEngineView {
    NSString *_markedText;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        [self configureMirrorEngineView];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if (self) {
        [self configureMirrorEngineView];
    }
    return self;
}

- (void)configureMirrorEngineView {
    // Fill the superview (the window content view) while the host window is
    // resized; the Swift window owns the actual frame.
    self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.wantsLayer = YES;
    self.layer.backgroundColor = [[NSColor blackColor] CGColor];
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (BOOL)acceptFirstMouse:(NSEvent *)event {
    (void) event;
    return YES;
}

- (BOOL)mouseDownCanMoveWindow {
    // Clicks and drags on the mirrored screen are device input, never window
    // drags (the host also disables `isMovableByWindowBackground`).
    return NO;
}

 - (NSView *)hitTest:(NSPoint)point {
     // `point` is in the superview's coordinate system. This view is the
     // window's contentView (no superview), so AppKit passes window
     // coordinates: comparing them to `self.bounds` directly drops every
     // click in the titlebar-height strip at the top of the surface, which
     // is exactly where Android's tappable UI lives. Convert first, with a
     // raw-bounds fallback for AppKit paths that already pass view coords.
     NSPoint local = [self convertPoint:point fromView:self.superview];
     if (!NSPointInRect(local, self.bounds)) {
         if (NSPointInRect(point, self.bounds)) {
             local = point;
         } else {
             return nil;
         }
     }
     // Consult subviews topmost-first so host chrome (hover rail,
     // disconnected overlay) receives clicks where it needs them. The
     // engine's own SDL Metal child must never win a hit: the host
     // forwards pointer input through this view's responder methods, and
     // the engine drops SDL's native mouse events (host_input), so a
     // click landing on the child would vanish silently. Skip it (and
     // any other engine-owned subview) by class, even though the pinned
     // SDL's Metal view already returns nil from its hitTest.
     // Hidden or fully transparent chrome (rail at rest, overlay while
     // streaming, fading rail tail) must never intercept: AppKit's
     // recursion skips hidden views, but calling hitTest directly would
     // not, so skip them explicitly.
     for (NSView *subview in [self.subviews reverseObjectEnumerator]) {
         if (subview.isHidden || subview.alphaValue < 0.02) {
             continue;
         }
         if ([NSStringFromClass([subview class]) containsString:@"SDL"]) {
             continue;
         }
         NSView *hit = [subview hitTest:local];
         if (hit) {
             return hit;
         }
     }
     return self;
 }

- (void)mouseDown:(NSEvent *)event {
    if (self.window && self.window.firstResponder != self) {
        [self.window makeFirstResponder:self];
    }
    [self.engineHost handleViewMouseDown:event];
}

- (void)rightMouseDown:(NSEvent *)event {
    if (self.window && self.window.firstResponder != self) {
        [self.window makeFirstResponder:self];
    }
    [self.engineHost handleViewMouseDown:event];
}

- (void)otherMouseDown:(NSEvent *)event {
    if (self.window && self.window.firstResponder != self) {
        [self.window makeFirstResponder:self];
    }
    [self.engineHost handleViewMouseDown:event];
}

- (void)mouseDragged:(NSEvent *)event {
    [self.engineHost handleViewMouseDragged:event];
}

- (void)rightMouseDragged:(NSEvent *)event {
    [self.engineHost handleViewMouseDragged:event];
}

- (void)otherMouseDragged:(NSEvent *)event {
    [self.engineHost handleViewMouseDragged:event];
}

- (void)mouseUp:(NSEvent *)event {
    [self.engineHost handleViewMouseUp:event];
}

- (void)rightMouseUp:(NSEvent *)event {
    [self.engineHost handleViewMouseUp:event];
}

- (void)otherMouseUp:(NSEvent *)event {
    [self.engineHost handleViewMouseUp:event];
}

- (void)mouseMoved:(NSEvent *)event {
    [self.engineHost handleViewMouseMoved:event];
}

- (void)scrollWheel:(NSEvent *)event {
    [self.engineHost handleViewScrollWheel:event];
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (!self.window) {
        [self.engineHost releaseHeldInput];
    }
}

- (void)viewDidHide {
    [super viewDidHide];
    [self.engineHost releaseHeldInput];
}

#pragma mark NSTextInputClient

- (NSTextInputContext *)textInputContext {
    return [NSTextInputContext currentInputContext];
}

- (void)insertText:(id)string {
    NSString *text = nil;
    if ([string isKindOfClass:[NSString class]]) {
        text = (NSString *)string;
    } else if ([string isKindOfClass:[NSAttributedString class]]) {
        text = [(NSAttributedString *)string string];
    }
    if (text.length) {
        [self.engineHost sendTextInput:text];
    }
}

- (void)setMarkedText:(id)string
        selectedRange:(NSRange)selectedRange
     replacementRange:(NSRange)replacementRange {
    (void) selectedRange;
    (void) replacementRange;
    if ([string isKindOfClass:[NSString class]]) {
        _markedText = [(NSString *)string copy];
    } else if ([string isKindOfClass:[NSAttributedString class]]) {
        _markedText = [[(NSAttributedString *)string string] copy];
    } else {
        _markedText = nil;
    }
}

- (void)unmarkText {
    _markedText = nil;
}

- (BOOL)hasMarkedText {
    return _markedText != nil;
}

- (NSRange)markedRange {
    return _markedText ? NSMakeRange(0, _markedText.length)
                       : NSMakeRange(NSNotFound, 0);
}

- (NSRange)selectedRange {
    return NSMakeRange(0, 0);
}

- (NSArray *)validAttributesForMarkedText {
    return @[];
}

- (NSAttributedString *)attributedSubstringForProposedRange:(NSRange)proposedRange
                                             actualRange:(NSRangePointer)actualRange {
    (void) proposedRange;
    if (actualRange) {
        *actualRange = NSMakeRange(NSNotFound, 0);
    }
    return nil;
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point {
    (void) point;
    return 0;
}

- (NSRect)firstRectForCharacterRange:(NSRange)characterRange
                       actualRange:(NSRangePointer)actualRange {
    (void) characterRange;
    if (actualRange) {
        *actualRange = NSMakeRange(NSNotFound, 0);
    }
    if (!self.window) {
        return NSZeroRect;
    }
    NSRect inWindow = [self convertRect:self.bounds toView:nil];
    return [self.window convertRectToScreen:inWindow];
}
- (NSArray *)segmentsFromRange:(NSRange)range
                         style:(NSTextLayoutManagerSegmentOptions)style {
    (void) range;
    (void) style;
    return @[];
}

@end

/* ------------------------------------------------------------------------- */
/* Host                                                                       */
/* ------------------------------------------------------------------------- */

static void
mirror_engine_on_state(void *userdata, enum andro_mirror_state state) {
    MirrorEngineHost *host = (__bridge MirrorEngineHost *)userdata;
    [host engineStateChanged:(NSInteger)state];
}

static void
mirror_engine_on_device_connected(void *userdata, const char *device_name) {
    MirrorEngineHost *host = (__bridge MirrorEngineHost *)userdata;
    NSString *name = device_name ? [NSString stringWithUTF8String:device_name] : @"";
    [host engineDeviceConnected:name ?: @""];
}

static void
mirror_engine_on_finished(void *userdata, int result) {
    MirrorEngineHost *host = (__bridge MirrorEngineHost *)userdata;
    [host engineFinished:result];
}

@implementation MirrorEngineConfiguration
@end

@implementation MirrorEngineHost {
    BOOL _running;

    // Async session state.
    andro_mirror *_asyncSession;
    NSTimer *_pumpTimer;
    NSInteger _asyncState;
    BOOL _asyncFinished;
    NSInteger _asyncResult;
    NSString *_deviceName;
    char *_serialCopy;
    MirrorEngineStateHandler _stateHandler;
    MirrorEngineFinishHandler _finishHandler;
    struct mirror_host_backend _backend;
    struct andro_mirror_adb_backend _asyncVtable;
    BOOL _pumping;
    NSWindow *_hostWindow;
    NSView *_hostContentView;
    id<NSWindowDelegate> _hostDelegate;

    // Input bridge state (async path only).
    NSView *_nativeView;
    id _eventMonitor;
    id _resignKeyObserver;
    BOOL _noControl;
    BOOL _noKeyboard;
    BOOL _mouseCaptured;
    uint16_t _physicalMods;
    NSMutableSet<NSNumber *> *_heldScancodes;
    uint32_t _heldButtonMask;
    NSPoint _lastPointerPoint;
    BOOL _hasLastPointerPoint;
    BOOL _previousMouseMovedEvents;
    int _lastResizeWidth;
    int _lastResizeHeight;
    CGFloat _lastBackingScale;
    BOOL _destroyPending;
}

@synthesize state = _asyncState;
@synthesize finished = _asyncFinished;
@synthesize deviceName = _deviceName;

- (instancetype)init {
    self = [super init];
    if (self) {
        _heldScancodes = [NSMutableSet set];
        _lastPointerPoint = NSZeroPoint;
    }
    return self;
}

- (BOOL)startAsyncWithSerial:(NSString *)serial
                  serverPath:(NSString *)serverPath
                  nativeView:(NSView *)nativeView
                   adbServer:(void *)adbServer
              configuration:(MirrorEngineConfiguration *)configuration
                    onState:(MirrorEngineStateHandler)onState
                  onFinished:(MirrorEngineFinishHandler)onFinished
                       error:(NSString *_Nullable *_Nullable)error {
    if (error) *error = nil;
    if (_asyncSession) {
        if (error) *error = @"A mirror session is already running in this process.";
        return NO;
    }
    if (serial.length == 0 || serverPath.length == 0
        || (!configuration.audioOnly && nativeView == nil) || adbServer == NULL) {
        if (error) *error = @"Missing serial, server path, native view or adb server.";
        return NO;
    }

    char *serialCopy = strdup(serial.UTF8String);
    if (!serialCopy) {
        if (error) *error = @"Out of memory.";
        return NO;
    }
    _serialCopy = serialCopy;
    _backend.adb = (andro_adb_server *)adbServer;
    _backend.serial = _serialCopy;
    _backend.operation = andro_adb_op_create();
    if (!_backend.operation) {
        free(_serialCopy);
        _serialCopy = NULL;
        _backend.serial = NULL;
        if (error) *error = @"Out of memory creating adb cancellation token.";
        return NO;
    }

    _noControl = configuration.noControl || configuration.camera || configuration.audioOnly;
    _noKeyboard = configuration.noKeyboard;
    _heldScancodes = [NSMutableSet set];
    _physicalMods = 0;
    _heldButtonMask = 0;
    _mouseCaptured = NO;
    _hasLastPointerPoint = NO;
    _destroyPending = NO;

    struct andro_mirror_options options = {
        .serial = serialCopy,
        .server_path = serverPath.fileSystemRepresentation,
        .max_size = configuration.maxSize,
        .max_fps = configuration.maxFPS,
        .video_bit_rate = configuration.videoBitRate,
        .audio = configuration.audio,
        .audio_to_blackhole = configuration.audioToBlackHole,
        .log_level = ANDRO_MIRROR_LOG_INFO,
        .video_source = configuration.camera ? ANDRO_MIRROR_VIDEO_SOURCE_CAMERA : ANDRO_MIRROR_VIDEO_SOURCE_DISPLAY,
        .camera_facing = [configuration.cameraFacing isEqualToString:@"front"] ? ANDRO_MIRROR_CAMERA_FACING_FRONT :
            [configuration.cameraFacing isEqualToString:@"back"] ? ANDRO_MIRROR_CAMERA_FACING_BACK :
            [configuration.cameraFacing isEqualToString:@"external"] ? ANDRO_MIRROR_CAMERA_FACING_EXTERNAL : ANDRO_MIRROR_CAMERA_FACING_ANY,
        .camera_id = configuration.cameraID.UTF8String,
        .camera_size = configuration.cameraSize.UTF8String,
        .camera_ar = configuration.cameraAspectRatio.UTF8String,
        .camera_fps = configuration.cameraFPS,
        .camera_zoom = configuration.cameraZoom.UTF8String,
        .camera_torch = configuration.cameraTorch,
        .start_app = configuration.startApp.UTF8String,
        .new_display = configuration.virtualDisplay.UTF8String,
        .flex_display = configuration.flexDisplay,
        .window_title = configuration.windowTitle.UTF8String,
        .no_control = _noControl,
        .no_video = configuration.audioOnly,
        .no_window = configuration.audioOnly,
        .disable_clipboard_autosync = configuration.disableClipboardAutosync || configuration.audioOnly,
        .capture_orientation = configuration.orientation.UTF8String,
        .record_path = configuration.recordPath.fileSystemRepresentation,
        .turn_screen_off = configuration.screenOff,
        .no_keyboard = _noKeyboard,
        // The host forwards input through the event monitor below; SDL
        // native events are dropped engine-side so nothing fires twice.
        .host_input = YES,
    };
    _asyncVtable = mirror_backend_vtable;
    _asyncVtable.userdata = &_backend;
    struct andro_mirror_callbacks callbacks = {
        .userdata = (__bridge void *)self,
        .on_state_changed = mirror_engine_on_state,
        .on_device_connected = mirror_engine_on_device_connected,
        .on_finished = mirror_engine_on_finished,
    };

    _stateHandler = [onState copy];
    _finishHandler = [onFinished copy];
    _asyncState = ANDRO_MIRROR_STATE_IDLE;
    _asyncFinished = NO;
    _asyncResult = ANDRO_MIRROR_OK;
    _deviceName = @"";

    _nativeView = nativeView;
    _hostWindow = nativeView.window;
    _hostContentView = _hostWindow.contentView;
    _hostDelegate = _hostWindow.delegate;
    if ([nativeView isKindOfClass:[MirrorEngineView class]]) {
        ((MirrorEngineView *)nativeView).engineHost = self;
    }
    _asyncSession = andro_mirror_create(&options, &_asyncVtable,
                                        (__bridge void *)nativeView, &callbacks);

    if (!_asyncSession) {
        if ([nativeView isKindOfClass:[MirrorEngineView class]]) {
            ((MirrorEngineView *)nativeView).engineHost = nil;
        }
        _nativeView = nil;
        free(_serialCopy);
        _serialCopy = NULL;
        _backend.serial = NULL;
        andro_adb_op_free(_backend.operation);
        _backend.operation = NULL;
        const char *message = andro_mirror_last_error();
        if (error && message) *error = [NSString stringWithUTF8String:message];
        _stateHandler = nil;
        _finishHandler = nil;
        return NO;
    }

    [self installEventMonitor];
    [self installResignKeyObserver];

    __weak MirrorEngineHost *weakSelf = self;
    _pumpTimer = [NSTimer timerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *timer) {
        MirrorEngineHost *strongSelf = weakSelf;
        if (!strongSelf) {
            [timer invalidate];
            return;
        }
        [strongSelf pumpAsync];
    }];
    [[NSRunLoop mainRunLoop] addTimer:_pumpTimer forMode:NSRunLoopCommonModes];

    return YES;
}

- (void)pumpAsync {
    if (!_asyncSession || _asyncFinished || _pumping) return;
    andro_mirror *session = _asyncSession;
    _pumping = YES;
    [self maybeResizeEngine];
    int pump = andro_mirror_pump(session, 0);
    _pumping = NO;

    // Engine caller callbacks ran on the pump stack; a destroy requested
    // there was deferred, so the session is still alive here.
    if (_asyncSession != session) {
        return;
    }

    if (pump == ANDRO_MIRROR_PUMP_FINISHED || andro_mirror_is_finished(session)) {
        _asyncFinished = YES;
        _asyncResult = andro_mirror_result(session);
        _asyncState = andro_mirror_state(session);
        [_pumpTimer invalidate];
        _pumpTimer = nil;
        MirrorEngineFinishHandler finish = _finishHandler;
        _finishHandler = nil;
        if (finish) {
            const char *message = andro_mirror_last_error();
            NSString *text = (_asyncResult != ANDRO_MIRROR_OK
                              && _asyncResult != ANDRO_MIRROR_DISCONNECTED
                              && message && *message)
                ? [NSString stringWithUTF8String:message]
                : nil;
            finish(_asyncResult, text);
        }
    }

    if (_destroyPending) {
        [self teardownDestroy];
    }
}

- (void)engineStateChanged:(NSInteger)state {
    _asyncState = state;
    if (_stateHandler) {
        _stateHandler(state, _deviceName ?: @"");
    }
}

- (void)engineDeviceConnected:(NSString *)name {
    _deviceName = [name copy];
    if (_stateHandler) {
        _stateHandler(_asyncState, _deviceName);
    }
}

- (void)engineFinished:(NSInteger)result {
    _asyncFinished = YES;
    _asyncResult = result;
    _asyncState = andro_mirror_state(_asyncSession);
}

- (void)stopAsync {
    [self releaseHeldInput];
    if (_asyncSession) {
        andro_mirror_stop(_asyncSession);
        andro_adb_op_cancel(_backend.operation);
    }
}

- (void)destroyAsync {
    andro_adb_op_cancel(_backend.operation);
    if (_pumping) {
        // Never destroy the coroutine from inside its own pump stack; the
        // pump tail performs the teardown once andro_mirror_pump returns.
        _destroyPending = YES;
        andro_mirror_stop(_asyncSession);
        return;
    }
    [self teardownDestroy];
}

- (void)teardownDestroy {
    [self releaseHeldInput];
    [self removeEventMonitor];
    [self removeResignKeyObserver];
    [_pumpTimer invalidate];
    _pumpTimer = nil;
    andro_adb_op_cancel(_backend.operation);
    if (_asyncSession) {
        andro_mirror_destroy(_asyncSession);
        _asyncSession = NULL;
    }
    andro_adb_op_free(_backend.operation);
    _backend.operation = NULL;
    if ([_nativeView isKindOfClass:[MirrorEngineView class]]) {
        ((MirrorEngineView *)_nativeView).engineHost = nil;
    }
    _nativeView = nil;
    _hostWindow.delegate = _hostDelegate;
    if (_hostContentView) _hostWindow.contentView = _hostContentView;
    _hostDelegate = nil;
    _hostContentView = nil;
    _hostWindow = nil;
    _stateHandler = nil;
    _finishHandler = nil;
    _deviceName = @"";
    if (_serialCopy) {
        free(_serialCopy);
        _serialCopy = NULL;
    }
    _backend.serial = NULL;
    _asyncFinished = NO;
    _asyncState = ANDRO_MIRROR_STATE_IDLE;
    _destroyPending = NO;
    _noControl = NO;
    _noKeyboard = NO;
}

- (NSString *)version {
    const char *version = andro_mirror_version();
    return version ? [NSString stringWithUTF8String:version] : @"andro-mirror";
}

- (BOOL)isRunning {
    return _running || _asyncSession != NULL || andro_mirror_is_running();
}

- (void)requestStop {
    andro_mirror_request_stop();
}

- (NSSize)videoSize {
    if (!_asyncSession || _asyncFinished) {
        return NSZeroSize;
    }
    uint16_t width = 0, height = 0;
    if (!andro_mirror_video_size(_asyncSession, &width, &height)) {
        return NSZeroSize;
    }
    return NSMakeSize((CGFloat)width, (CGFloat)height);
}

- (AndroMirrorResult)runWithSerial:(NSString *)serial
                        serverPath:(NSString *)serverPath
                        nativeView:(NSView *)nativeView
                         adbServer:(void *)adbServer
                       timeLimitMs:(uint32_t)timeLimitMs
                             error:(NSString *_Nullable *_Nullable)error {
    if (error) {
        *error = nil;
    }
    if (_running || _asyncSession) {
        if (error) {
            *error = @"A mirror session is already running in this process.";
        }
        return AndroMirrorResultBusy;
    }
    if (serial.length == 0 || serverPath.length == 0 || nativeView == nil ||
        adbServer == NULL) {
        if (error) {
            *error = @"Missing serial, server path, native view or adb server.";
        }
        return AndroMirrorResultInvalidArgument;
    }

    char *serialCopy = strdup(serial.UTF8String);
    if (!serialCopy) {
        if (error) {
            *error = @"Out of memory.";
        }
        return AndroMirrorResultError;
    }

    _serialCopy = serialCopy;
    _backend.adb = (andro_adb_server *)adbServer;
    _backend.serial = _serialCopy;

    struct andro_mirror_options options = {
        .serial = serialCopy,
        .server_path = serverPath.fileSystemRepresentation,
        .max_size = 0,
        .max_fps = 0,
        .video_bit_rate = 0,
        .audio = false,
        .force_adb_forward = false,
        .time_limit_ms = timeLimitMs,
        .log_level = ANDRO_MIRROR_LOG_INFO,
    };

    struct andro_mirror_adb_backend vtable = mirror_backend_vtable;
    vtable.userdata = &_backend;

    _running = YES;
    int result = andro_mirror_run(&options, &vtable,
                                  (__bridge void *)nativeView);
    _running = NO;
    free(serialCopy);
    _serialCopy = NULL;
    _backend.serial = NULL;

    if (result != ANDRO_MIRROR_OK && result != ANDRO_MIRROR_DISCONNECTED) {
        const char *message = andro_mirror_last_error();
        if (error && message && *message) {
            *error = [NSString stringWithUTF8String:message];
        }
    }
    return (AndroMirrorResult)result;
}

/* ------------------------------------------------------------------------- */
/* Input bridge                                                               */
/* ------------------------------------------------------------------------- */

- (void)dealloc {
    [self removeEventMonitor];
    [self removeResignKeyObserver];
}

- (void)installEventMonitor {
    if (_eventMonitor || !_nativeView) {
        return;
    }
    // Keyboard (incl. Cmd shortcuts + IME) stays on the local monitor so the
    // event still propagates to AppKit's text-input path afterwards (the
    // monitor never swallows it). Pointer input deliberately does NOT use
    // the monitor: MirrorEngineView receives mouse events directly via
    // hit-testing on the surface and forwards them through the
    // handleView* methods below. Relying on NSEvent.window in the monitor
    // silently drops real clicks when SDL re-parents the surface or the
    // event carries no window, which is how the mouse path regressed while
    // synthetic adb taps kept working.
    NSEventMask mask = NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged;
    __weak MirrorEngineHost *weakSelf = self;
    _eventMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent *(NSEvent *event) {
        MirrorEngineHost *strongSelf = weakSelf;
        if (!strongSelf) {
            return event;
        }
        return [strongSelf handleLocalEvent:event];
    }];
    // NSEventTypeMouseMoved reaches MirrorEngineView only when the window
    // does not drop it; AppKit defaults to NO. Save and restore the host
    // window's previous value so the caller's chrome is left as found.
    _previousMouseMovedEvents = _hostWindow.acceptsMouseMovedEvents;
    _hostWindow.acceptsMouseMovedEvents = YES;
}

- (void)removeEventMonitor {
    BOOL hadMonitor = _eventMonitor != nil;
    if (_eventMonitor) {
        [NSEvent removeMonitor:_eventMonitor];
        _eventMonitor = nil;
    }
    if (hadMonitor && _hostWindow) {
        _hostWindow.acceptsMouseMovedEvents = _previousMouseMovedEvents;
    }
}

- (void)installResignKeyObserver {
    if (_resignKeyObserver || !_hostWindow) {
        return;
    }
    __weak MirrorEngineHost *weakSelf = self;
    _resignKeyObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSWindowDidResignKeyNotification
                    object:_hostWindow
                       queue:[NSOperationQueue mainQueue]
                  usingBlock:^(NSNotification *notification) {
        (void) notification;
        MirrorEngineHost *strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf releaseHeldInput];
        }
    }];
}

- (void)removeResignKeyObserver {
    if (_resignKeyObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_resignKeyObserver];
        _resignKeyObserver = nil;
    }
}

- (void)maybeResizeEngine {
    NSView *view = _nativeView;
    if (!view || !_asyncSession || _asyncFinished) {
        return;
    }
    // `andro_mirror_resize` is a silent no-op until the session reaches the
    // streaming state (the engine only exposes its SDL window from that
    // point). Do not record the size before then: the view is laid out by
    // Auto Layout during connection, so caching an earlier size makes the
    // first streaming pump believe nothing changed and skip the resize. The
    // engine viewport would stay at the size the NSView had when the session
    // was created, cropping the video on the right and bottom.
    if (_asyncState != ANDRO_MIRROR_STATE_STREAMING) {
        return;
    }
    NSSize size = view.bounds.size;
    if (size.width <= 0 || size.height <= 0) {
        return;
    }
    int width = (int)(size.width + 0.5);
    int height = (int)(size.height + 0.5);
    CGFloat scale = view.window ? view.window.backingScaleFactor : 1.0;
    if (width == _lastResizeWidth && height == _lastResizeHeight
        && scale == _lastBackingScale) {
        return;
    }
    _lastResizeWidth = width;
    _lastResizeHeight = height;
    _lastBackingScale = scale;
    // Logical points only; the patched SDL external window refreshes its
    // viewport from the view bounds and never resizes the host NSWindow.
    andro_mirror_resize(_asyncSession, width, height);
}

- (BOOL)sendEngineInput:(const struct andro_mirror_input *)input {
    if (!_asyncSession || _asyncFinished || _noControl || !input) {
        return NO;
    }
    return andro_mirror_send_input(_asyncSession, input);
}

- (BOOL)sendTextInput:(NSString *)text {
    if (!text.length || _noKeyboard || _noControl || !_asyncSession) {
        return NO;
    }
    const char *utf8 = text.UTF8String;
    if (!utf8) {
        return NO;
    }
    size_t length = strlen(utf8);
    if (!length) {
        return NO;
    }
    // The engine queue holds at most 255 bytes + NUL. Truncate on a UTF-8
    // boundary so the device never receives a split sequence.
    size_t copyLength = length < 255 ? length : 255;
    if (copyLength < length) {
        size_t sequenceStart = copyLength;
        while (sequenceStart > 0
               && (((unsigned char)utf8[sequenceStart]) & 0xC0) == 0x80) {
            sequenceStart--;
        }
        if (sequenceStart < copyLength
            && (unsigned char)utf8[sequenceStart] >= 0xC0) {
            copyLength = sequenceStart;
        }
    }
    if (!copyLength) {
        return NO;
    }
    struct andro_mirror_input input = {0};
    input.type = ANDRO_MIRROR_INPUT_TEXT;
    memcpy(input.text, utf8, copyLength);
    input.text[copyLength] = '\0';
    return [self sendEngineInput:&input];
}

- (BOOL)sendKeyScancode:(uint16_t)scancode down:(BOOL)down
                    mods:(uint16_t)mods repeat:(BOOL)repeat {
    if (!scancode) {
        return NO;
    }
    struct andro_mirror_input input = {0};
    input.type = down ? ANDRO_MIRROR_INPUT_KEY_DOWN : ANDRO_MIRROR_INPUT_KEY_UP;
    input.key = scancode;
    input.modifiers = mods;
    input.repeat = repeat;
    return [self sendEngineInput:&input];
}

- (BOOL)injectKeycode:(uint16_t)keycode {
    if (!_asyncSession || _asyncFinished || _noControl) {
        return NO;
    }
    return andro_mirror_inject_keycode(_asyncSession, keycode);
}

- (BOOL)navigateHome {
    // AKEYCODE_HOME is 3. Pushes directly into scrcpy controller message queue.
    if (!_asyncSession || _asyncFinished || _noControl) {
        return NO;
    }
    return andro_mirror_inject_keycode(_asyncSession, 3);
}

- (BOOL)navigateBack {
    // Injects SC_CONTROL_MSG_TYPE_BACK_OR_SCREEN_ON (or AKEYCODE_BACK 4),
    // matching scrcpy's native back handling.
    if (!_asyncSession || _asyncFinished || _noControl) {
        return NO;
    }
    return andro_mirror_inject_back(_asyncSession);
}

- (BOOL)navigateRecents {
    // AKEYCODE_APP_SWITCH is 187. Pushes directly into scrcpy controller queue.
    if (!_asyncSession || _asyncFinished || _noControl) {
        return NO;
    }
    return andro_mirror_inject_keycode(_asyncSession, 187);
}

- (BOOL)sendMouseButton:(uint8_t)button down:(BOOL)down point:(NSPoint)point {
    struct andro_mirror_input input = {0};
    input.type = down ? ANDRO_MIRROR_INPUT_DOWN : ANDRO_MIRROR_INPUT_UP;
    input.x = (float)point.x;
    input.y = (float)point.y;
    input.button = button;
    input.buttons = down ? mirror_button_mask_for_number(button) : 0;
    return [self sendEngineInput:&input];
}

- (NSPoint)enginePointForWindowPoint:(NSPoint)windowPoint fromView:(NSView *)view {
    // AppKit locationInWindow is in window-base points with the origin at
    // the bottom-left. The engine expects logical points (never backing
    // pixels) with a top-left origin, so flip Y inside the view bounds. The
    // horizontal/vertical Retina scale is applied engine-side; multiplying
    // here would double every coordinate on Retina displays.
    NSPoint local = [view convertPoint:windowPoint fromView:nil];
    NSRect bounds = view.bounds;
    CGFloat relativeY = local.y - bounds.origin.y;
    return NSMakePoint(local.x - bounds.origin.x,
                       bounds.size.height - relativeY);
}

- (void)handleViewMouseDown:(NSEvent *)event {
    if (!event || !_nativeView || !_asyncSession) {
        return;
    }
    NSView *view = _nativeView;
    [self focusEngineView];
    NSPoint point = [self enginePointForWindowPoint:event.locationInWindow fromView:view];
    // The whole surface (video pixels plus letterbox bars) is an input
    // target; the engine resolves the video content rect itself, so clicks
    // in the bars are accepted here and ignored/clamped engine-side.
    uint8_t button = mirror_sdl_button_number(event.buttonNumber);
    struct andro_mirror_input input = {0};
    input.type = ANDRO_MIRROR_INPUT_DOWN;
    input.x = (float)point.x;
    input.y = (float)point.y;
    input.button = button;
    input.buttons = mirror_sdl_buttons_from_pressed([NSEvent pressedMouseButtons]);
    BOOL queued = [self sendEngineInput:&input];
#if DEBUG
    NSLog(@"[MirrorInput] down queued=%d x=%.1f y=%.1f button=%u state=%ld", queued, point.x, point.y, button, (long)_asyncState);
#endif
    if (queued) {
        _heldButtonMask |= mirror_button_mask_for_number(button);
        _lastPointerPoint = point;
        _hasLastPointerPoint = YES;
    }
    // Track capture so the trailing mouseUp still releases even if it is
    // delivered outside the view bounds (AppKit routes it to this view
    // because it owns the mouse-down).
    _mouseCaptured = _heldButtonMask != 0;
}

- (void)handleViewMouseDragged:(NSEvent *)event {
    if (!event || !_nativeView || !_asyncSession) {
        return;
    }
    [self focusEngineView];
    // During a drag AppKit keeps sending dragged events to the view even
    // when the pointer leaves the surface, so releases outside the window
    // still arrive through handleViewMouseUp.
    NSPoint point = [self enginePointForWindowPoint:event.locationInWindow fromView:_nativeView];
    struct andro_mirror_input input = {0};
    input.type = ANDRO_MIRROR_INPUT_MOTION;
    input.x = (float)point.x;
    input.y = (float)point.y;
    input.buttons = mirror_sdl_buttons_from_pressed([NSEvent pressedMouseButtons]);
    if ([self sendEngineInput:&input]) {
        _lastPointerPoint = point;
        _hasLastPointerPoint = YES;
    }
}

- (void)handleViewMouseUp:(NSEvent *)event {
    if (!event || !_nativeView || !_asyncSession) {
        return;
    }
    [self focusEngineView];
    NSPoint point = [self enginePointForWindowPoint:event.locationInWindow fromView:_nativeView];
    uint8_t button = mirror_sdl_button_number(event.buttonNumber);
    struct andro_mirror_input input = {0};
    input.type = ANDRO_MIRROR_INPUT_UP;
    input.x = (float)point.x;
    input.y = (float)point.y;
    input.button = button;
    input.buttons = mirror_sdl_buttons_from_pressed([NSEvent pressedMouseButtons]);
    [self sendEngineInput:&input];
    _lastPointerPoint = point;
    _hasLastPointerPoint = YES;
    _heldButtonMask &= ~mirror_button_mask_for_number(button);
    _mouseCaptured = _heldButtonMask != 0;
}

- (void)handleViewMouseMoved:(NSEvent *)event {
    if (!event || !_nativeView || !_asyncSession) {
        return;
    }
    NSPoint point = [self enginePointForWindowPoint:event.locationInWindow fromView:_nativeView];
    // Hover motion is only delivered while the pointer is over the surface;
    // no bounds check is needed (AppKit already scoped it).
    struct andro_mirror_input input = {0};
    input.type = ANDRO_MIRROR_INPUT_MOTION;
    input.x = (float)point.x;
    input.y = (float)point.y;
    input.buttons = mirror_sdl_buttons_from_pressed([NSEvent pressedMouseButtons]);
    if ([self sendEngineInput:&input]) {
        _lastPointerPoint = point;
        _hasLastPointerPoint = YES;
    }
}

- (void)handleViewScrollWheel:(NSEvent *)event {
    if (!event || !_nativeView || !_asyncSession) {
        return;
    }
    // Trackpad scroll events are scrollWheel events too (with
    // hasPreciseScrollingDeltas); deltaX/deltaY cover mouse wheel and
    // touchpad swipes via the same path.
    NSPoint point = [self enginePointForWindowPoint:event.locationInWindow fromView:_nativeView];
    [self focusEngineView];
    struct andro_mirror_input input = {0};
    input.type = ANDRO_MIRROR_INPUT_SCROLL;
    input.x = (float)point.x;
    input.y = (float)point.y;
    input.delta_x = (float)event.deltaX;
    input.delta_y = (float)event.deltaY;
    input.buttons = mirror_sdl_buttons_from_pressed([NSEvent pressedMouseButtons]);
    if ([self sendEngineInput:&input]) {
        _lastPointerPoint = point;
        _hasLastPointerPoint = YES;
    }
}

- (void)releaseHeldInput {
    if (!_asyncSession) {
        _physicalMods = 0;
        _heldButtonMask = 0;
        _mouseCaptured = NO;
        [_heldScancodes removeAllObjects];
        return;
    }
    NSPoint point = _hasLastPointerPoint ? _lastPointerPoint : NSZeroPoint;
    uint32_t buttons = _heldButtonMask;
    if (buttons & 1u) {
        [self sendMouseButton:1 down:NO point:point];
    }
    if (buttons & 2u) {
        [self sendMouseButton:2 down:NO point:point];
    }
    if (buttons & 4u) {
        [self sendMouseButton:3 down:NO point:point];
    }
    if (buttons & 8u) {
        [self sendMouseButton:4 down:NO point:point];
    }
    if (buttons & 16u) {
        [self sendMouseButton:5 down:NO point:point];
    }
    NSArray<NSNumber *> *scancodes = _heldScancodes ? [_heldScancodes.allObjects copy] : @[];
    for (NSNumber *number in scancodes) {
        [self sendKeyScancode:number.unsignedShortValue down:NO
                          mods:_physicalMods repeat:NO];
    }
    uint16_t mods = _physicalMods;
    if (mods & MirrorSDLModLShift) {
        [self sendKeyScancode:225 down:NO mods:0 repeat:NO];
    }
    if (mods & MirrorSDLModRShift) {
        [self sendKeyScancode:229 down:NO mods:0 repeat:NO];
    }
    if (mods & MirrorSDLModLCtrl) {
        [self sendKeyScancode:224 down:NO mods:0 repeat:NO];
    }
    if (mods & MirrorSDLModRCtrl) {
        [self sendKeyScancode:228 down:NO mods:0 repeat:NO];
    }
    if (mods & MirrorSDLModLAlt) {
        [self sendKeyScancode:226 down:NO mods:0 repeat:NO];
    }
    if (mods & MirrorSDLModRAlt) {
        [self sendKeyScancode:230 down:NO mods:0 repeat:NO];
    }
    if (mods & MirrorSDLModCaps) {
        [self sendKeyScancode:57 down:NO mods:0 repeat:NO];
    }
    _heldButtonMask = 0;
    _mouseCaptured = NO;
    [_heldScancodes removeAllObjects];
    _physicalMods = 0;
}

- (uint16_t)currentModifiersForFlags:(NSEventModifierFlags)flags {
    uint16_t mods = _physicalMods;
    if ((flags & NSEventModifierFlagShift) != 0
        && !(mods & (MirrorSDLModLShift | MirrorSDLModRShift))) {
        mods |= MirrorSDLModLShift | MirrorSDLModRShift;
    }
    if ((flags & NSEventModifierFlagControl) != 0
        && !(mods & (MirrorSDLModLCtrl | MirrorSDLModRCtrl))) {
        mods |= MirrorSDLModLCtrl | MirrorSDLModRCtrl;
    }
    if ((flags & NSEventModifierFlagOption) != 0
        && !(mods & (MirrorSDLModLAlt | MirrorSDLModRAlt))) {
        mods |= MirrorSDLModLAlt | MirrorSDLModRAlt;
    }
    if ((flags & NSEventModifierFlagCommand) != 0
        && !(mods & (MirrorSDLModLGUI | MirrorSDLModRGUI))) {
        mods |= MirrorSDLModLGUI | MirrorSDLModRGUI;
    }
    if ((flags & NSEventModifierFlagCapsLock) != 0) {
        mods |= MirrorSDLModCaps;
    }
    if ((flags & NSEventModifierFlagNumericPad) != 0) {
        mods |= MirrorSDLModNum;
    }
    return mods;
}

- (BOOL)keyboardEventTargetsEngine {
    NSWindow *window = _nativeView.window ?: _hostWindow;
    if (!window || ![window isKeyWindow]) {
        return NO;
    }
    NSResponder *firstResponder = window.firstResponder;
    if (firstResponder == _nativeView) {
        return YES;
    }
    // Focus on the SDL Metal child (a subview of the surface) must also count
    // as engine focus. The previous check tested the inverted direction
    // (_nativeView descendant of the responder), so any child first
    // responder silently dropped all keyboard input. Toolbar controls are
    // NOT descendants of the surface, so they stay excluded.
    return firstResponder && [firstResponder isKindOfClass:[NSView class]]
        && [(NSView *)firstResponder isDescendantOf:_nativeView];
}

- (void)focusEngineView {
    NSView *view = _nativeView;
    NSWindow *window = view.window ?: _hostWindow;
    if (!view || !window) {
        return;
    }
    if (![window isKeyWindow]) {
        [window makeKeyWindow];
    }
    if (window.firstResponder != view) {
        [window makeFirstResponder:view];
    }
}

- (NSEvent *)handleLocalEvent:(NSEvent *)event {
    if (!event || !_nativeView || !_asyncSession) {
        return event;
    }
    // Key events always carry a window, but tolerate a nil-window event by
    // requiring the host window to be key before forwarding. Pointer events
    // never reach this monitor any more (see installEventMonitor).
    NSWindow *hostWindow = _nativeView.window ?: _hostWindow;
    if (!hostWindow) {
        return event;
    }
    if (event.window && event.window != hostWindow) {
        return event;
    }
    if (!event.window && ![hostWindow isKeyWindow]) {
        return event;
    }
    NSEventType type = event.type;

    if (type == NSEventTypeFlagsChanged) {
        unsigned short keyCode = event.keyCode;
        if (keyCode > 126) {
            return event;
        }
        NSEventModifierFlags flags = event.modifierFlags;
        uint16_t scancode = mirror_scancode_for_key_code(keyCode);
        uint16_t bit = 0;
        BOOL pressed = NO;
        switch (keyCode) {
            case 56:
                bit = MirrorSDLModLShift;
                pressed = (flags & NSEventModifierFlagShift) != 0;
                break;
            case 60:
                bit = MirrorSDLModRShift;
                pressed = (flags & NSEventModifierFlagShift) != 0;
                break;
            case 59:
                bit = MirrorSDLModLCtrl;
                pressed = (flags & NSEventModifierFlagControl) != 0;
                break;
            case 62:
                bit = MirrorSDLModRCtrl;
                pressed = (flags & NSEventModifierFlagControl) != 0;
                break;
            case 58:
                bit = MirrorSDLModLAlt;
                pressed = (flags & NSEventModifierFlagOption) != 0;
                break;
            case 61:
                bit = MirrorSDLModRAlt;
                pressed = (flags & NSEventModifierFlagOption) != 0;
                break;
            case 55:
                bit = MirrorSDLModLGUI;
                pressed = (flags & NSEventModifierFlagCommand) != 0;
                break;
            case 54:
                bit = MirrorSDLModRGUI;
                pressed = (flags & NSEventModifierFlagCommand) != 0;
                break;
            case 57:
                bit = MirrorSDLModCaps;
                pressed = (flags & NSEventModifierFlagCapsLock) != 0;
                break;
            default:
                break;
        }
        if (!bit) {
            return event;
        }
        if (pressed) {
            _physicalMods |= bit;
        } else {
            _physicalMods &= (uint16_t)~bit;
        }
        // Command itself is host-only (menu / Cmd-W/Q/M): track it for the
        // modifier mask but never forward it to the device.
        if (keyCode == 54 || keyCode == 55) {
            return event;
        }
        if (_noKeyboard || _noControl || ![self keyboardEventTargetsEngine]) {
            return event;
        }
        [self sendKeyScancode:scancode down:pressed mods:_physicalMods repeat:NO];
        return event;
    }

    if (type == NSEventTypeKeyDown || type == NSEventTypeKeyUp) {
        unsigned short keyCode = event.keyCode;
        if (keyCode == 63 || keyCode > 126) {
            return event; // fn / unknown
        }
        uint16_t scancode = mirror_scancode_for_key_code(keyCode);
        if (!scancode) {
            return event;
        }
        NSEventModifierFlags flags = event.modifierFlags;
        if ((flags & NSEventModifierFlagCommand) != 0) {
            // Host wins for Command: menus, toolbar, Cmd-W/Q/M, Cmd-V paste.
            if (type == NSEventTypeKeyDown && keyCode == 9
                && (flags & (NSEventModifierFlagControl
                             | NSEventModifierFlagOption)) == 0) {
                NSString *text = [[NSPasteboard generalPasteboard]
                    stringForType:NSPasteboardTypeString];
                if (text.length) {
                    [self sendTextInput:text];
                }
                return nil;
            }
            return event;
        }
        BOOL down = type == NSEventTypeKeyDown;
        uint16_t mods = [self currentModifiersForFlags:flags];
#if DEBUG
        NSLog(@"[MirrorKeyboard] code=%hu scancode=%hu down=%d mods=%u targets=%d noKeyboard=%d noControl=%d", keyCode, scancode, down, mods, [self keyboardEventTargetsEngine], _noKeyboard, _noControl);
#endif
        if (![self keyboardEventTargetsEngine]) {
            return event; // toolbar / other controls in the same window
        }
        if (_noControl || _noKeyboard) {
            return event;
        }
        [self sendKeyScancode:scancode down:down mods:mods repeat:down && event.isARepeat];
        if (!mirror_is_modifier_key_code(keyCode)) {
            if (down) {
                [_heldScancodes addObject:@(scancode)];
            } else {
                [_heldScancodes removeObject:@(scancode)];
            }
        }
        // Return the event so AppKit's text-input path still reaches
        // MirrorEngineView (IME composition + insertText:). scrcpy's mixed
        // key-injection mode de-duplicates letters/space.
        return event;
    }

    // Pointer events are forwarded by MirrorEngineView (handleView*) and
    // never pass through this monitor, so there is no mouse/scroll case here.

    return event;
}

@end
