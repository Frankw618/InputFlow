import SwiftUI

struct RulesSettingsView: View {
    @EnvironmentObject var ruleSelection: PreferencesRuleSelection

    @EnvironmentObject var preferencesVM: PreferencesVM

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    ApplicationPicker(selectedApp: $ruleSelection.applications)
                        .border(width: 1, edges: [.bottom], color: Color(NSColor.gridColor))

                    HStack(spacing: 5) {
                        Button(action: selectApp) {
                            SwiftUI.Image(systemName: "plus")
                                .frame(width: 14, height: 14)
                        }

                        Button(action: removeApp) {
                            SwiftUI.Image(systemName: "minus")
                                .frame(width: 14, height: 14)
                        }
                        .disabled(ruleSelection.applications.isEmpty)

                        RunningApplicationsPicker(onSelect: selectRunningApp)
                    }
                    .padding(10)
                }
                .frame(width: 245)
                .border(width: 1, edges: [.trailing], color: Color(NSColor.gridColor))

                ApplicationDetail(selectedApp: $ruleSelection.applications)
                    .padding()

                Spacer(minLength: 0)
            }
        }
    }

    func selectApp() {
        let panel = NSOpenPanel()

        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.application]

        if let applicationPath = NSSearchPathForDirectoriesInDomains(
            .applicationDirectory,
            .localDomainMask,
            true
        ).first {
            panel.directoryURL = URL(fileURLWithPath: applicationPath, isDirectory: true)
        }

        if panel.runModal() == .OK {
            let applications = panel.urls.map { ($0, Bundle(url: $0)?.bundleIdentifier ?? "") }
            if let rules = preferencesVM.addAppCustomizations(applications) {
                ruleSelection.applications = Set(rules)
            }
        }
    }

    func removeApp() {
        if preferencesVM.removeAppCustomizations(ruleSelection.applications) { ruleSelection.applications.removeAll() }
    }

    func selectRunningApp(_ app: NSRunningApplication) {
        if let appRule = preferencesVM.addAppCustomization(app) {
            ruleSelection.applications = Set([appRule])
        }
    }
}
