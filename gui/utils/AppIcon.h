#ifndef APP_ICON_H
#define APP_ICON_H

#include <QIcon>

namespace AppIcon {

/**
 * The application / tray icon: the macOS app's icon (packaging/macos/AppIcon.icns),
 * at every size from 16x16 to 256x256 so each DPI scale gets a sharp image.
 */
QIcon getAppIcon();

} // namespace AppIcon

#endif // APP_ICON_H
