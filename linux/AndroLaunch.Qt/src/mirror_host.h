#pragma once

// MirrorHost — the Linux host seam for the in-process mirror engine.
// Owns one andro_mirror session, drives its pump from a QTimer on the Qt
// main thread, and hands the engine a host-owned native surface:
//
//   * X11 — QWidget::winId() (X11 Window id). The engine patch
//     (native/engine/patches/0001-...) sets
//     SDL_PROP_WINDOW_CREATE_X11_WINDOW_NUMBER. Supported v1 path.
//   * Wayland — needs a wl_surface via
//     SDL_PROP_WINDOW_CREATE_WAYLAND_WL_SURFACE_POINTER, which the pinned
//     patch does NOT set. surfaceKind() therefore reports Wayland as an
//     explicit unsupported state (no black window / silent fallback).
//     The full Qt/Kirigami standalone app is the product direction; the
//     Plasma widget cannot host arbitrary video on Wayland (see
//     docs/mirror-engine-plan.md §3.4).
//
// CLI absence: the host receives the adb backend from adb_backend.cpp
// (in-process native/adb). It never launches `adb` or `scrcpy`.

#include <QtCore/QTimer>
#include <QtCore/QString>
#include <QtWidgets/QWidget>

extern "C" {
#include "andro_mirror.h"
}

namespace andro_launch_qt {

class MirrorHost : public QObject {
    Q_OBJECT
public:
    enum class SurfaceKind { X11, Wayland, Unsupported };
    enum class State { Idle, Connecting, Streaming, Finished };

    MirrorHost(QWidget *parent, const QString &serial, const QString &serverPath);

    // Creates the session. On Wayland this fails with a descriptive error
    // instead of rendering into the wrong surface.
    bool Start(QString &error);

    void Stop();
    void Resize(int width, int height);
    void SendInput(const andro_mirror_input &input);

    static SurfaceKind surfaceKind();

    State state() const { return m_state; }
    const QString &deviceName() const { return m_deviceName; }
    int result() const { return m_result; }

signals:
    void stateChanged(State state, const QString &deviceName);
    void finished(int result, const QString &detail);

private slots:
    void Pump();

private:
    static void OnStateChanged(void *userdata, enum andro_mirror_state state);
    static void OnDeviceConnected(void *userdata, const char *device_name);
    static void OnFinished(void *userdata, int result);

    QWidget *m_parent;
    QString m_serial;
    QString m_serverPath;

    andro_mirror *m_session = nullptr;
    andro_mirror_callbacks m_callbacks{};
    struct andro_mirror_adb_backend m_backend{};
    QTimer m_pump;

    State m_state = State::Idle;
    QString m_deviceName;
    int m_result = ANDRO_MIRROR_ERROR;
    bool m_finishedEmitted = false;

    void EmitFinished(int result, const QString &detail);
};

} // namespace andro_launch_qt

#include "mirror_host.moc"
