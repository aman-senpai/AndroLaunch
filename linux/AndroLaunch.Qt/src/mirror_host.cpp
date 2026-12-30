#include "mirror_host.h"

#include <QtCore/QByteArray>
#include <QtGui/QGuiApplication>
#include <QtGui/QPlatformNativeInterface.h>

#include "adb_backend.h"

namespace andro_launch_qt {

MirrorHost::MirrorHost(QWidget *parent, const QString &serial, const QString &serverPath)
    : QObject(parent)
    , m_parent(parent)
    , m_serial(serial)
    , m_serverPath(serverPath)
    , m_pump(this) {
    m_pump.setInterval(16); // ~60 Hz host pump, same cadence as the macOS host
    m_pump.setSingleShot(false);
    connect(&m_pump, &QTimer::timeout, this, &MirrorHost::Pump);
}

MirrorHost::SurfaceKind MirrorHost::surfaceKind() {
    const QString platform = QGuiApplication::platformName();
#ifdef ANDRO_LAUNCH_REQUIRE_X11
    // The X11 seam is the only one wired in the pinned engine patch. A
    // Wayland session is refused loudly here (see mirror_host.h) rather
    // than handed the engine an X11 window id that SDL would misinterpret.
    if (platform == QStringLiteral("wayland")
        || platform == QStringLiteral("wayland-xcb")) {
        return SurfaceKind::Wayland;
    }
#endif
    return platform == QStringLiteral("xcb") ? SurfaceKind::X11
                                             : SurfaceKind::Unsupported;
}

bool MirrorHost::Start(QString &error) {
    const SurfaceKind kind = surfaceKind();
    if (kind == SurfaceKind::Wayland) {
        error = QStringLiteral(
            "Wayland embedding needs SDL_PROP_WINDOW_CREATE_WAYLAND_WL_SURFACE_POINTER, "
            "which the pinned engine patch does not set yet (docs/mirror-engine-plan.md "
            "§3.4/§4.3). Run on X11 (xcb) or keep the device for the Wayland follow-up.");
        return false;
    }
    if (kind == SurfaceKind::Unsupported) {
        error = QStringLiteral("Unsupported Qt platform: ") +
                QGuiApplication::platformName();
        return false;
    }
    if (m_serial.isEmpty()) {
        error = QStringLiteral("A device serial is required.");
        return false;
    }
    if (m_serverPath.isEmpty()) {
        error = QStringLiteral("scrcpy-server path is required (stage the pinned jar).");
        return false;
    }

    if (!AdbBackend::Install(&m_backend, m_serial, error)) {
        return false;
    }

    m_callbacks.userdata = this;
    m_callbacks.on_state_changed = &MirrorHost::OnStateChanged;
    m_callbacks.on_device_connected = &MirrorHost::OnDeviceConnected;
    m_callbacks.on_finished = &MirrorHost::OnFinished;

    andro_mirror_options options{};
    options.serial = m_serial.toUtf8().constData();
    options.server_path = m_serverPath.toUtf8().constData();
    options.log_level = ANDRO_MIRROR_LOG_INFO;
    options.window_title = "AndroLaunch Mirror";

    // X11: QWidget::winId() is both the Qt window handle and, on xcb, the
    // X11 Window id SDL wraps. The host keeps owning the geometry.
    void *nativeView = reinterpret_cast<void *>(
        static_cast<uintptr_t>(m_parent->winId()));

    m_session = andro_mirror_create(&options, &m_backend, nativeView, &m_callbacks);
    if (m_session == nullptr) {
        const char *err = andro_mirror_last_error();
        error = err != nullptr ? QString::fromUtf8(err)
                               : QStringLiteral("in-process mirror engine could not start.");
        AdbBackend::Uninstall(&m_backend);
        return false;
    }

    m_state = State::Connecting;
    Resize(m_parent->width(), m_parent->height());
    m_pump.start();
    return true;
}

void MirrorHost::Stop() {
    if (m_session != nullptr) {
        andro_mirror_stop(m_session);
    }
}

void MirrorHost::Resize(int width, int height) {
    if (m_session != nullptr && width > 0 && height > 0) {
        andro_mirror_resize(m_session, width, height);
    }
}

void MirrorHost::SendInput(const andro_mirror_input &input) {
    if (m_session != nullptr) {
        andro_mirror_send_input(m_session, &input);
    }
}

void MirrorHost::Pump() {
    if (m_session == nullptr) {
        return;
    }
    if (andro_mirror_pump(m_session, 0) == ANDRO_MIRROR_PUMP_FINISHED) {
        m_pump.stop();
        EmitFinished(andro_mirror_result(m_session),
                     QString::fromUtf8(andro_mirror_last_error() ?? ""));
    }
}

void MirrorHost::OnStateChanged(void *userdata, enum andro_mirror_state state) {
    auto *self = static_cast<MirrorHost *>(userdata);
    switch (state) {
    case ANDRO_MIRROR_STATE_CONNECTING:
        self->m_state = State::Connecting;
        break;
    case ANDRO_MIRROR_STATE_STREAMING:
        self->m_state = State::Streaming;
        break;
    default:
        break;
    }
    emit self->stateChanged(self->m_state, self->m_deviceName);
}

void MirrorHost::OnDeviceConnected(void *userdata, const char *device_name) {
    auto *self = static_cast<MirrorHost *>(userdata);
    self->m_deviceName =
        device_name != nullptr ? QString::fromUtf8(device_name) : QString();
    emit self->stateChanged(self->m_state, self->m_deviceName);
}

void MirrorHost::OnFinished(void *userdata, int result) {
    auto *self = static_cast<MirrorHost *>(userdata);
    self->m_result = result;
    // Emitted from Pump() once pump() returns FINISHED; OnFinished only
    // records the code so a race with Pump() cannot double-destroy.
}

void MirrorHost::EmitFinished(int result, const QString &detail) {
    if (m_finishedEmitted) {
        return;
    }
    m_finishedEmitted = true;
    m_state = State::Finished;
    m_result = result;
    andro_mirror *session = m_session;
    m_session = nullptr;
    emit finished(result, detail);
    andro_mirror_destroy(session);
    AdbBackend::Uninstall(&m_backend);
}

} // namespace andro_launch_qt
