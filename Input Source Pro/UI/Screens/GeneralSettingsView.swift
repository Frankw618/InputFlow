import SwiftUI
import UniformTypeIdentifiers

struct GeneralSettingsView: View {
    @EnvironmentObject var preferencesVM: PreferencesVM

    var items: [PickerItem] {
        [PickerItem.empty]
            + InputSource.sources.map {
                PickerItem(id: $0.persistentIdentifier, title: $0.name, toolTip: $0.persistentIdentifier)
            }
    }

    var body: some View {
        let keyboardRestoreStrategyBinding = Binding(
            get: { preferencesVM.preferences.isRestorePreviouslyUsedInputSource ?
                KeyboardRestoreStrategy.RestorePreviouslyUsedOne :
                KeyboardRestoreStrategy.UseDefaultKeyboardInstead
            },
            set: { newValue in
                preferencesVM.update {
                    $0.isRestorePreviouslyUsedInputSource = newValue == .RestorePreviouslyUsedOne
                }
            }
        )

        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SettingsSection(title: "Default Keyboard") {
                    HStack {
                        Text("For All Apps and Websites".i18n())

                        PopUpButtonPicker<PickerItem?>(
                            items: items,
                            isItemSelected: {
                                $0?.id == (preferencesVM.systemWideDefaultKeyboard?.persistentIdentifier ?? PickerItem.empty.id)
                            },
                            getTitle: { $0?.title ?? "" },
                            getToolTip: { $0?.toolTip },
                            onSelect: handleSystemWideDefaultKeyboardSelect
                        )
                    }
                    .padding()
                }

                SettingsSection(title: "Keyboard Restore Strategy") {
                    VStack(alignment: .leading) {
                        Text("When Switching Back to the App or Website".i18n() + ":")

                        Picker("Keyboard Restore Strategy", selection: keyboardRestoreStrategyBinding) {
                            ForEach(KeyboardRestoreStrategy.allCases) { item in
                                Text(item.name).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .flexibleButtonSizing()
                    }
                    .padding()
                }

                SettingsSection(title: "System") {
                    EnhancedModeToggle()
                        .border(width: 1, edges: [.bottom], color: NSColor.border2.color)

                    HStack {
                        Toggle("Launch at Login".i18n(), isOn: $preferencesVM.preferences.isLaunchAtLogin)
                        Text("Launch at Login".i18n())
                        Spacer()
                    }
                    .padding()
                }

                SettingsSection(title: "Settings Backup") {
                    Button(action: exportSettings) {
                        HStack {
                            Text("Export Settings".i18n() + "...")
                            Spacer()
                        }
                    }
                    .buttonStyle(SectionButtonStyle())
                    .border(width: 1, edges: [.bottom], color: NSColor.border2.color)

                    Button(action: importSettings) {
                        HStack {
                            Text("Import Settings".i18n() + "...")
                            Spacer()
                        }
                    }
                    .buttonStyle(SectionButtonStyle())
                }

                VStack(spacing: 4) {
                    Text("Personal · Based on Beta 1175".i18n())
                    Text("Created by Runju & Die2 · GPL-3.0")
                }
                .font(.footnote)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity)
            }
            .padding()
        }
        .labelsHidden()
        .toggleStyle(.switch)
        .background(NSColor.background1.color)
    }

    func handleSystemWideDefaultKeyboardSelect(_ index: Int) {
        let defaultKeyboard = items[index]

        preferencesVM.update {
            $0.systemWideDefaultKeyboardId = defaultKeyboard.id
        }
    }

    func exportSettings() {
        let panel = NSSavePanel()
        panel.title = "Export Settings".i18n()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = "input-source-pro-settings"
        panel.allowedContentTypes = [.json]

        guard panel.runModal() == .OK,
              var url = panel.url
        else { return }

        if url.pathExtension.isEmpty {
            url.appendPathExtension("json")
        }

        do {
            let data = try preferencesVM.exportSettingsBackupData()
            try data.write(to: url, options: .atomic)
            showSettingsBackupAlert(
                title: "Settings Exported".i18n(),
                message: "Settings Exported Message".i18n(),
                style: .informational
            )
        } catch {
            showSettingsBackupAlert(
                title: "Export Settings Failed".i18n(),
                message: error.localizedDescription,
                style: .critical
            )
        }
    }

    func importSettings() {
        let panel = NSOpenPanel()
        panel.title = "Import Settings".i18n()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]

        guard panel.runModal() == .OK,
              let url = panel.url
        else { return }

        do {
            let backup = try preferencesVM.readSettingsBackup(from: url)

            guard confirmSettingsImport() else { return }

            try preferencesVM.importSettingsBackup(backup)
            showSettingsBackupAlert(
                title: "Settings Imported".i18n(),
                message: "Settings Imported Message".i18n(),
                style: .informational
            )
        } catch {
            showSettingsBackupAlert(
                title: "Import Settings Failed".i18n(),
                message: error.localizedDescription,
                style: .critical
            )
        }
    }

    func confirmSettingsImport() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Replace Current Settings?".i18n()
        alert.informativeText = "Import Settings Confirmation Message".i18n()
        alert.addButton(withTitle: "Import Settings".i18n())
        alert.addButton(withTitle: "Cancel".i18n())
        return alert.runModal() == .alertFirstButtonReturn
    }

    func showSettingsBackupAlert(title: String, message: String, style: NSAlert.Style) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
