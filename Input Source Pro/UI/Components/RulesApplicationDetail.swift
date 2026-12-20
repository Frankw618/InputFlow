import SwiftUI

struct ApplicationDetail: View {
    @Binding var selectedApp: Set<AppRule>

    @EnvironmentObject var permissionsVM: PermissionsVM
    @EnvironmentObject var preferencesVM: PreferencesVM

    @State private var forceKeyboard: PickerItem?

    /// Compare the actual provider and mode, keeping unknown identifiers
    /// distinct so opening a multi-selection never rewrites an unavailable IME.
    static func keyboardSelection(for rules: Set<AppRule>, available: [PickerItem],
                                  resolve: (String?) -> String?) -> PickerItem {
        let ids = Set(rules.map { rule in resolve(rule.inputSourceId) ?? rule.inputSourceId ?? "" })
        guard ids.count <= 1 else { return .mixed }
        return .inputSourceSelection(rawID: ids.first, available: available)
    }

    var items: [PickerItem] {
        let available = PickerItem.sourceChoices(InputSource.sources)
        guard let forceKeyboard, !available.contains(where: { $0.id == forceKeyboard.id }) else { return available }
        return forceKeyboard == .mixed ? [.mixed] + available : available + [forceKeyboard]
    }

    var body: some View {
        VStack(alignment: .leading) {
            Text(String(format: "%@ App(s) Selected".i18n(), "\(selectedApp.count)"))
                .font(.subheadline.monospacedDigit())
                .opacity(0.5)
                .padding(.bottom, 5)

            VStack(alignment: .leading) {
                Text("Default Keyboard".i18n())
                    .fontWeight(.medium)

                PopUpButtonPicker<PickerItem>(
                    items: items,
                    isItemEnabled: { $0.id != "mixed" },
                    isItemSelected: { $0.id == forceKeyboard?.id },
                    getTitle: { $0.title },
                    getToolTip: { $0.toolTip },
                    onSelect: handleSelect
                )
            }

            if selectedApp.contains(where: {
                PermissionsVM.needsAccessibilityPrompt(bundleIdentifier: $0.bundleId, trusted: permissionsVM.isAccessibilityEnabled)
            }) {
                Divider().padding(.vertical, 4)

                AccessibilityPermissionBadge()
            }

            Spacer()
        }
        .disabled(selectedApp.isEmpty)
        .onChange(of: selectedApp) {
            refreshSelection()
        }
        .onAppear(perform: refreshSelection)
        .onReceive(NotificationCenter.default.publisher(
            for: .NSManagedObjectContextObjectsDidChange,
            object: preferencesVM.container.viewContext
        )) { _ in
            guard !preferencesVM.container.viewContext.hasChanges else { return }
            selectedApp = selectedApp.filter { !$0.isDeleted && $0.managedObjectContext != nil }
            refreshSelection()
        }
        .onReceive(preferencesVM.runtimeRuleChanges) { _ in
            selectedApp = selectedApp.filter { !$0.isDeleted && $0.managedObjectContext != nil }
            refreshSelection()
        }
    }

    private func refreshSelection() {
        let sources = InputSource.sources
        forceKeyboard = Self.keyboardSelection(for: selectedApp, available: PickerItem.sourceChoices(sources),
                                               resolve: InputSource.sourceResolver(in: sources))
    }

    func handleSelect(_ item: PickerItem) {
        preferencesVM.setForceKeyboard(selectedApp, item.id)
        refreshSelection()
    }
}
