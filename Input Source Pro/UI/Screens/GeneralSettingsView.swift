import SwiftUI
import UniformTypeIdentifiers

struct GeneralSettingsView: View {
    @EnvironmentObject var preferencesVM: PreferencesVM
    @EnvironmentObject var permissionsVM: PermissionsVM
    @EnvironmentObject var settingsImportCoordinator: SettingsImportCoordinator
    @EnvironmentObject var loginItemModel: LoginItemModel

    var body: some View {
        let sources = InputSource.sources
        let rawSelection = preferencesVM.preferences.systemWideDefaultKeyboardId
        let selectedID = InputSource.resolvePersistedIdentifier(rawSelection, in: sources)?.persistentIdentifier ?? rawSelection
        let items = PickerItem.includingInputSourceSelection(
            selectedID,
            in: PickerItem.sourceChoices(sources)
        )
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
                            isItemSelected: { $0.id == selectedID },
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
                        .buttonSizing(.flexible)
                    }
                    .padding()
                }

                SettingsSection(title: "System") {
                    if !permissionsVM.isAccessibilityEnabled {
                        HStack {
                            Text("Accessibility Permission Description".i18n())
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            AccessibilityPermissionBadge()
                        }
                        .padding()
                        .border(width: 1, edges: [.bottom], color: NSColor.border2.color)
                    }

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
                }
                .disabled(settingsImportCoordinator.isBusy || loginItemModel.status == .unavailable)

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

        settingsImportCoordinator.requestExport(to: url)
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
}
