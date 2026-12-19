import SwiftUI
import UniformTypeIdentifiers

struct GeneralSettingsView: View {
    @EnvironmentObject var preferencesVM: PreferencesVM
    @EnvironmentObject var settingsImportCoordinator: SettingsImportCoordinator

    var items: [PickerItem] {
        let available = [PickerItem.empty]
            + InputSource.sources.map {
                PickerItem(id: $0.persistentIdentifier, title: $0.name, toolTip: $0.persistentIdentifier)
            }
        return PickerItem.includingInputSourceSelection(
            preferencesVM.systemWideDefaultKeyboard?.persistentIdentifier ?? preferencesVM.preferences.systemWideDefaultKeyboardId,
            in: available
        )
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

                        PopUpButtonPicker<PickerItem>(
                            items: items,
                            isItemSelected: {
                                $0.id == (preferencesVM.systemWideDefaultKeyboard?.persistentIdentifier ?? preferencesVM.preferences.systemWideDefaultKeyboardId)
                            },
                            getTitle: { $0.title },
                            getToolTip: { $0.toolTip },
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

                    LoginItemToggle()
                        .border(width: 1, edges: [.bottom], color: NSColor.border2.color)

                    HStack(alignment: .firstTextBaseline) {
                        Toggle("Hide Menu Bar Icon".i18n(), isOn: Binding(
                            get: { preferencesVM.preferences.isMenuBarIconHidden },
                            set: { isHidden in
                                preferencesVM.update { $0.isMenuBarIconHidden = isHidden }
                            }
                        ))
                        .labelsHidden()
                        .accessibilityHint("Hide Menu Bar Icon Description".i18n())

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Hide Menu Bar Icon".i18n())
                            Text("Hide Menu Bar Icon Description".i18n())
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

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
                    .disabled(settingsImportCoordinator.isBusy)
                }

                VStack(spacing: 4) {
                    Text("InputFlow \(preferencesVM.versionStr)")
                    Text("Upstream Attribution".i18n())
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

    func handleSystemWideDefaultKeyboardSelect(_ defaultKeyboard: PickerItem) {
        preferencesVM.update {
            $0.systemWideDefaultKeyboardId = defaultKeyboard.id
        }
    }

    func exportSettings() {
        let panel = NSSavePanel()
        panel.title = "Export Settings".i18n()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = "inputflow-settings"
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

        settingsImportCoordinator.requestImport(from: url)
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
