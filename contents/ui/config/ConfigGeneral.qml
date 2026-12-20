import QtQuick
import QtQuick.Controls as QQCtrls
import QtQuick.Layouts
import org.kde.kirigami as Kirigami

Kirigami.FormLayout {
    id: page

    // plasma config pages bind to cfg_<entry> properties automatically
    property alias cfg_interval: intervalSpin.value
    property alias cfg_tempUnit: tempUnitCombo.currentText
    property alias cfg_showProcesses: showTopCheck.checked

    QQCtrls.SpinBox {
        id: intervalSpin
        Kirigami.FormData.label: i18n("Refresh every (seconds):")
        from: 1
        to: 30
        value: 2
    }

    QQCtrls.ComboBox {
        id: tempUnitCombo
        Kirigami.FormData.label: i18n("Temperature unit:")
        model: ["C", "F"]
        currentIndex: 0
    }

    QQCtrls.CheckBox {
        id: showTopCheck
        Kirigami.FormData.label: i18n("Show top processes by memory:")
        checked: true
    }
}
