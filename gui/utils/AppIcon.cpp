#include "utils/AppIcon.h"

#include <QSize>   // for QSize
#include <QString> // for QString

namespace AppIcon {

QIcon getAppIcon() {
    QIcon icon;
    for (int size : {16, 20, 24, 32, 48, 64, 128}) {
        icon.addFile(QStringLiteral(":/icons/app_%1.png").arg(size), QSize(size, size));
    }
    icon.addFile(QStringLiteral(":/icons/app.png"), QSize(256, 256));
    return icon;
}

} // namespace AppIcon
