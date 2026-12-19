import SwiftUI

struct ApplicationPicker: View {
    @Binding var selectedApp: Set<AppRule>

    @EnvironmentObject var preferencesVM: PreferencesVM
    @EnvironmentObject var ruleSelection: PreferencesRuleSelection

    @FetchRequest(sortDescriptors: [NSSortDescriptor(key: "bundleName", ascending: true)])
    var appCustomizations: FetchedResults<AppRule>

    let appIconSize: CGFloat = 18
    let keyboardIconSize: CGFloat = 16

    var body: some View {
        let sources = InputSource.sources
        VStack(spacing: 0) {
            List(appCustomizations, id: \.self, selection: $selectedApp) { app in
                ApplicationPickerRow(
                    app: app,
                    sources: sources,
                    isSelected: selectedApp.contains(app),
                    appIconSize: appIconSize,
                    keyboardIconSize: keyboardIconSize
                )
            }
            .scrollContentBackground(.hidden)
            .listRowInsets(EdgeInsets())
        }
        .onAppear {
            ruleSelection.prepareApplications(first: appCustomizations.first,
                                              in: preferencesVM.container.viewContext)
        }
    }
}

private struct ApplicationPickerRow: View {
    @ObservedObject var app: AppRule

    @EnvironmentObject var permissionsVM: PermissionsVM
    @EnvironmentObject var preferencesVM: PreferencesVM

    let sources: [InputSource]
    let isSelected: Bool
    let appIconSize: CGFloat
    let keyboardIconSize: CGFloat

    var body: some View {
        HStack {
            if let image = app.image {
                SwiftUI.Image(nsImage: image)
                    .resizable()
                    .frame(width: appIconSize, height: appIconSize)
            } else {
                SwiftUI.Image(systemName: "app.dashed")
                    .resizable()
                    .frame(width: appIconSize, height: appIconSize)
            }

            Text(app.displayName)
                .lineLimit(1)

            Spacer()

            if PreferencesVM.needsEnhancedModePrompt(bundleIdentifier: app.bundleId, enabled: preferencesVM.preferences.isEnhancedModeEnabled, trusted: permissionsVM.isAccessibilityEnabled) {
                RuleSettingIcon(
                    systemName: "exclamationmark.triangle.fill",
                    color: Color(red: 1.0, green: 0.84, blue: 0.0)
                )
            }

            if preferencesVM.preferences.isRestorePreviouslyUsedInputSource {
                if app.doNotRestoreKeyboard {
                    RuleSettingIcon(systemName: "d.circle.fill", color: isSelected ? .primary : .green)
                        .opacity(isSelected ? 0.7 : 1.0)
                }
            } else {
                if app.doRestoreKeyboard {
                    RuleSettingIcon(systemName: "arrow.uturn.left.circle.fill", color: isSelected ? .primary : .blue)
                        .opacity(isSelected ? 0.7 : 1.0)
                }
            }

            if let icon = InputSource.resolvePersistedIdentifier(app.inputSourceId ?? "", in: sources)?.icon {
                SwiftUI.Image(nsImage: icon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: keyboardIconSize, height: keyboardIconSize)
                    .opacity(0.7)
            }
        }
        .help(app.displayName)
    }
}
