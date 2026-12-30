#include <QtCore/QCommandLineParser>
#include <QtCore/QDebug>
#include <QtCore/QEvent>
#include <QtCore/QObject>
#include <QtCore/QString>
#include <QtGui/QGuiApplication>
#include <QtWidgets/QApplication>
#include <QtWidgets/QMessageBox>
#include <QtWidgets/QWidget>

#include "mirror_host.h"

namespace {

class ResizeFilter : public QObject {
public:
    explicit ResizeFilter(andro_launch_qt::MirrorHost *host)
        : QObject(), m_host(host) {}

protected:
    bool eventFilter(QObject *watched, QEvent *event) override {
        if (event->type() == QEvent::Resize && m_host != nullptr) {
            const auto *resize = static_cast<QResizeEvent *>(event);
            m_host->Resize(resize->size().width(), resize->size().height());
        }
        return QObject::eventFilter(watched, event);
    }

private:
    andro_launch_qt::MirrorHost *m_host;
};

} // namespace

int main(int argc, char *argv[]) {
    QApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("AndroLaunch"));
    app.setOrganizationName(QStringLiteral("AndroLaunch"));

    QCommandLineParser parser;
    parser.setApplicationDescription(
        QStringLiteral("AndroLaunch mirror window (in-process engine, no adb/scrcpy CLI)."));
    parser.addHelpOption();
    parser.addOption({QStringLiteral("serial"), QStringLiteral("Device serial (required)")});
    parser.addOption({QStringLiteral("server"), QStringLiteral("Path to the pinned scrcpy-server jar")});
    parser.process(app);

    const QString serial = parser.value(QStringLiteral("serial"));
    const QString serverPath = parser.value(QStringLiteral("server"));

    QWidget window;
    window.setWindowTitle(QStringLiteral("Mirror — %1").arg(QGuiApplication::platformName()));
    window.resize(560, 900);

    andro_launch_qt::MirrorHost host(&window, serial, serverPath);
    ResizeFilter filter(&host);
    window.installEventFilter(&filter);

    QObject::connect(
        &host, &andro_launch_qt::MirrorHost::stateChanged, &window,
        [&](andro_launch_qt::MirrorHost::State state, const QString &deviceName) {
            switch (state) {
            case andro_launch_qt::MirrorHost::State::Connecting:
                window.setWindowTitle(deviceName.isEmpty()
                                          ? QStringLiteral("Connecting…")
                                          : QStringLiteral("Connecting to %1…").arg(deviceName));
                break;
            case andro_launch_qt::MirrorHost::State::Streaming:
                window.setWindowTitle(deviceName.isEmpty()
                                          ? QStringLiteral("Mirror — live")
                                          : QStringLiteral("Mirror — %1").arg(deviceName));
                break;
            default:
                break;
            }
        });

    QObject::connect(
        &host, &andro_launch_qt::MirrorHost::finished, &window,
        [&](int result, const QString &detail) {
            window.setWindowTitle(result == ANDRO_MIRROR_DISCONNECTED
                                      ? QStringLiteral("Device disconnected")
                                      : (result == ANDRO_MIRROR_OK
                                             ? QStringLiteral("Session stopped")
                                             : QStringLiteral("Mirror session failed")));
            qInfo() << detail;
        });

    QString error;
    if (!host.Start(error)) {
        QMessageBox::critical(&window, QStringLiteral("Mirror unavailable"), error);
        window.show();
        return 0;
    }

    window.show();
    return app.exec();
}
