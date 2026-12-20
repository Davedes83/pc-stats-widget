import QtQuick
import org.kde.plasma.configuration
import org.kde.plasma.plasmoid

ConfigModel {
    ConfigCategory {
        name: i18n("General")
        icon: "preferences-system-performance"
        source: "ConfigGeneral.qml"
    }
}
