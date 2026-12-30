#pragma once

// Qt -> andro_mirror_input translation table. The engine contract (see
// native/engine/include/andro_mirror.h, "Main-thread native input"):
//   * coordinates are logical points in the embedded view, top-left origin;
//   * button is an SDL button number (1=left, 2=middle, 3=right,
//     4/5=back/forward); double-click is inferred by the engine;
//   * key is a USB HID usage (SDL scancode), modifiers use SDL's mask;
//   * text is UTF-8, NUL-terminated, at most 255 bytes.

#include <QtCore/QEvent>
#include <QtCore/QObject>
#include <QtCore/QString>
#include <QtGui/QInputEvent>
#include <QtGui/QKeyEvent>
#include <QtGui/QMouseEvent>
#include <QtGui/QWheelEvent>

#include <stdint.h>

extern "C" {
#include "andro_mirror.h"
}

namespace andro_launch_qt {

// SDL stable modifiers bit (do not mirror Qt::KeyboardModifier bits).
inline constexpr uint16_t kModCtrl = 0x0002;
inline constexpr uint16_t kModAlt = 0x0004;
inline constexpr uint16_t kModShift = 0x0008;
inline constexpr uint16_t kModMeta = 0x0100;

inline uint16_t Modifiers(Qt::KeyboardModifiers m) {
    uint16_t out = 0;
    if (m & Qt::ControlModifier) out |= kModCtrl;
    if (m & Qt::AltModifier) out |= kModAlt;
    if (m & Qt::ShiftModifier) out |= kModShift;
    if (m & Qt::MetaModifier) out |= kModMeta;
    return out;
}

// Qt mouse button -> SDL button number. Back/forward (0x44/0x45 USB) come
// from Qt::XButton1/XButton2 where the platform exposes them.
inline uint8_t Button(Qt::MouseButton b) {
    switch (b) {
    case Qt::LeftButton: return 1;
    case Qt::MiddleButton: return 2;
    case Qt::RightButton: return 3;
    case Qt::XButton1: return 4;
    case Qt::XButton2: return 5;
    default: return 0;
    }
}

// Translate a Qt key to a USB HID usage (SDL scancode). Pocket table covers
// the printable/keypad block; anything unknown maps to 0, which the engine
// ignores. Host commits to the SDL_USAGESet include when the Qt host grows
// beyond this table (menu shortcuts, game keys).
inline uint16_t HidUsage(Qt::Key k) {
    switch (k) {
    case Qt::Key_A: return 4;
    case Qt::Key_B: return 5;
    case Qt::Key_C: return 6;
    case Qt::Key_D: return 7;
    case Qt::Key_E: return 8;
    case Qt::Key_F: return 9;
    case Qt::Key_G: return 10;
    case Qt::Key_H: return 11;
    case Qt::Key_I: return 12;
    case Qt::Key_J: return 13;
    case Qt::Key_K: return 14;
    case Qt::Key_L: return 15;
    case Qt::Key_M: return 16;
    case Qt::Key_N: return 17;
    case Qt::Key_O: return 18;
    case Qt::Key_P: return 19;
    case Qt::Key_Q: return 20;
    case Qt::Key_R: return 21;
    case Qt::Key_S: return 22;
    case Qt::Key_T: return 23;
    case Qt::Key_U: return 24;
    case Qt::Key_V: return 25;
    case Qt::Key_W: return 26;
    case Qt::Key_X: return 27;
    case Qt::Key_Y: return 28;
    case Qt::Key_Z: return 29;
    case Qt::Key_1: return 30;
    case Qt::Key_2: return 31;
    case Qt::Key_3: return 32;
    case Qt::Key_4: return 33;
    case Qt::Key_5: return 34;
    case Qt::Key_6: return 35;
    case Qt::Key_7: return 36;
    case Qt::Key_8: return 37;
    case Qt::Key_9: return 38;
    case Qt::Key_0: return 39;
    case Qt::Key_Return: return 40;
    case Qt::Key_Enter: return 40;
    case Qt::Key_Escape: return 41;
    case Qt::Key_Backspace: return 42;
    case Qt::Key_Tab: return 43;
    case Qt::Key_Space: return 44;
    case Qt::Key_Left: return 80;
    case Qt::Key_Right: return 79;
    case Qt::Key_Up: return 82;
    case Qt::Key_Down: return 81;
    default: return 0;
    }
}

inline void FillInput(andro_mirror_input &in, andro_mirror_input_type type,
                      const QPointF &pos) {
    in.type = type;
    in.x = static_cast<float>(pos.x());
    in.y = static_cast<float>(pos.y());
    in.delta_x = 0.f;
    in.delta_y = 0.f;
    in.buttons = 0;
    in.key = 0;
    in.modifiers = 0;
    in.button = 0;
    in.repeat = false;
    in.text[0] = '\0';
}

inline andro_mirror_input Mouse(const QMouseEvent *e) {
    andro_mirror_input in{};
    FillInput(in, e->type() == QEvent::MouseButtonPress
                      ? ANDRO_MIRROR_INPUT_DOWN
                      : ANDRO_MIRROR_INPUT_UP,
              e->position());
    in.button = Button(e->button());
    in.modifiers = Modifiers(e->modifiers());
    return in;
}

inline andro_mirror_input Motion(const QMouseEvent *e) {
    andro_mirror_input in{};
    FillInput(in, ANDRO_MIRROR_INPUT_MOTION, e->position());
    in.buttons = static_cast<uint32_t>(e->buttons() & Qt::AllMouseButtons);
    in.modifiers = Modifiers(e->modifiers());
    return in;
}

inline andro_mirror_input Wheel(const QWheelEvent *e) {
    andro_mirror_input in{};
    FillInput(in, ANDRO_MIRROR_INPUT_SCROLL, e->position());
    // Qt reports degrees (angleDelta) or pixels (pixelDelta); the engine
    // takes floats in the same unit, so normalise to one Qt "notch" step.
    const QPointF d = e->pixelDelta().isNull() ? e->angleDelta() : e->pixelDelta();
    in.delta_x = static_cast<float>(d.x());
    in.delta_y = static_cast<float>(d.y());
    in.modifiers = Modifiers(e->modifiers());
    return in;
}

inline andro_mirror_input Key(const QKeyEvent *e) {
    andro_mirror_input in{};
    // Logical points are irrelevant for keys; position stays 0,0.
    FillInput(in, e->type() == QEvent::KeyPress ? ANDRO_MIRROR_INPUT_KEY_DOWN
                                               : ANDRO_MIRROR_INPUT_KEY_UP,
              QPointF(0, 0));
    in.key = HidUsage(e->key());
    in.modifiers = Modifiers(e->modifiers());
    in.repeat = e->isAutoRepeat();
    return in;
}

inline andro_mirror_input Text(const QInputMethodEvent *e) {
    andro_mirror_input in{};
    FillInput(in, ANDRO_MIRROR_INPUT_TEXT, QPointF(0, 0));
    const QByteArray utf8 = e->commitString().toUtf8();
    const size_t n = static_cast<size_t>(utf8.size()) < sizeof(in.text) - 1
                         ? static_cast<size_t>(utf8.size())
                         : sizeof(in.text) - 1;
    for (size_t i = 0; i < n; ++i) in.text[i] = utf8[i];
    in.text[n] = '\0';
    return in;
}

} // namespace andro_launch_qt
