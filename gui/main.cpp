#include "ui/MainWindow.h"      // for MainWindow
#include "utils/AppIcon.h"      // for getAppIcon
#include "utils/ThemeManager.h" // for ThemeManager

#include <QApplication>   // for QApplication
#include <QSurfaceFormat> // for QSurfaceFormat

int main(int argc, char* argv[]) {
    QApplication app(argc, argv);
    app.setApplicationName("DSPMonitor");
    app.setOrganizationName("DSPMonitor");
    app.setDesktopFileName("dspmonitor-gui");
    app.setQuitOnLastWindowClosed(false);
    app.setWindowIcon(AppIcon::getAppIcon());

    // Enable high DPI scaling
    QSurfaceFormat format;
    format.setSamples(4);
    QSurfaceFormat::setDefaultFormat(format);

    // Initialize ThemeManager to respect system dark/light theme setting
    ThemeManager::init();

    MainWindow window;
    window.setWindowIcon(AppIcon::getAppIcon());
    window.show();

    return app.exec();
}
