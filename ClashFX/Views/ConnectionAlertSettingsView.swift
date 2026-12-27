//
//  ConnectionAlertSettingsView.swift
//  ClashFX
//
//  The connection alert's switch and limit in General settings.
//

import Cocoa

final class ConnectionAlertSettingsView: NSStackView {
    convenience init() {
        self.init(frame: .zero)

        let button = NSButton(
            checkboxWithTitle: NSLocalizedString("Alert When Connections Exceed", comment: ""),
            target: self,
            action: #selector(toggleAlert(_:))
        )
        button.state = Settings.connectionAlertEnabled ? .on : .off

        let field = NSTextField(string: String(Settings.connectionAlertLimit))
        field.alignment = .right
        field.target = self
        field.action = #selector(changeLimit(_:))
        field.cell?.sendsActionOnEndEditing = true
        field.widthAnchor.constraint(equalToConstant: 64).isActive = true
        field.setAccessibilityLabel(button.title)

        let row = NSStackView(views: [button, field])
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.spacing = 8

        let hint = NSTextField(wrappingLabelWithString: NSLocalizedString(
            "Notifies you when the total stays above this number, naming the busiest program. Nothing is disconnected automatically.",
            comment: ""
        ))
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        button.setAccessibilityHelp(hint.stringValue)

        orientation = .vertical
        alignment = .leading
        spacing = 4
        addArrangedSubview(row)
        addArrangedSubview(hint)
        hint.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    @objc private func toggleAlert(_ sender: NSButton) {
        Settings.connectionAlertEnabled = sender.state == .on
        ConnectionAlertService.shared.refresh()
    }

    @objc private func changeLimit(_ sender: NSTextField) {
        if let limit = Int(sender.stringValue.trimmingCharacters(in: .whitespaces)), limit > 0 {
            Settings.connectionAlertLimit = limit
        }
        sender.stringValue = String(Settings.connectionAlertLimit)
    }
}
