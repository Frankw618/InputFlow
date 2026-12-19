import SwiftUI

struct ApplicationDetail: View {
    @Binding var selectedApp: Set<AppRule>

    @EnvironmentObject var permissionsVM: PermissionsVM
    @EnvironmentObject var preferencesVM: PreferencesVM

    @State private var forceKeyboard: PickerItem?
    @State private var doRestoreKeyboardState = NSToggleViewState.off
    @State private var doNotRestoreKeyboardState = NSToggleViewState.off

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

            Divider()
                .padding(.vertical, 4)

            VStack(alignment: .leading) {
                Text("Keyboard Restore Strategy".i18n())
                    .fontWeight(.medium)

                HStack {
                    RuleSettingIcon(systemName: "d.circle.fill", color: .green)
                    NSToggleView(
                        label: restoreStrategyName(strategy: .UseDefaultKeyboardInstead),
                        state: preferencesVM.preferences.isRestorePreviouslyUsedInputSource
                            ? doNotRestoreKeyboardState
                            : .on,
                        onStateUpdate: handleToggleDoNotRestoreKeyboard
                    )
                    .fixedSize()
                    .disabled(!preferencesVM.preferences.isRestorePreviouslyUsedInputSource)
                }

                HStack {
                    RuleSettingIcon(systemName: "arrow.uturn.left.circle.fill", color: .blue)
                    NSToggleView(
                        label: restoreStrategyName(strategy: .RestorePreviouslyUsedOne),
                        state: preferencesVM.preferences.isRestorePreviouslyUsedInputSource
                            ? .on
                            : doRestoreKeyboardState,
                        onStateUpdate: handleToggleDoRestoreKeyboard
                    )
                    .fixedSize()
                    .disabled(preferencesVM.preferences.isRestorePreviouslyUsedInputSource)
                }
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
        updateForceKeyboardId()
        updateDoRestoreKeyboardState()
        updateDoNotRestoreKeyboardState()
    }

    func updateForceKeyboardId() {
        let sources = InputSource.sources
        forceKeyboard = Self.keyboardSelection(for: selectedApp, available: PickerItem.sourceChoices(sources),
                                               resolve: InputSource.sourceResolver(in: sources))
    }

    func updateDoRestoreKeyboardState() {
        let stateSet = Set(selectedApp.map { $0.doRestoreKeyboard })

        if stateSet.count > 1 {
            doRestoreKeyboardState = .mixed
        } else {
            doRestoreKeyboardState = stateSet.first == true ? .on : .off
        }
    }

    func updateDoNotRestoreKeyboardState() {
        let stateSet = Set(selectedApp.map { $0.doNotRestoreKeyboard })

        if stateSet.count > 1 {
            doNotRestoreKeyboardState = .mixed
        } else {
            doNotRestoreKeyboardState = stateSet.first == true ? .on : .off
        }
    }

    func handleSelect(_ item: PickerItem) {
        preferencesVM.setForceKeyboard(selectedApp, item.id)
        refreshSelection()
    }

    func handleToggleDoNotRestoreKeyboard() -> NSControl.StateValue {
        preferencesVM.setDoNotRestoreKeyboard(selectedApp, doNotRestoreKeyboardState != .on)
        refreshSelection()
        return doNotRestoreKeyboardState.controlState
    }

    func handleToggleDoRestoreKeyboard() -> NSControl.StateValue {
        preferencesVM.setDoRestoreKeyboard(selectedApp, doRestoreKeyboardState != .on)
        refreshSelection()
        return doRestoreKeyboardState.controlState
    }

    func restoreStrategyName(strategy: KeyboardRestoreStrategy) -> String {
        strategy.name + restoreStrategyTips(strategy: strategy)
    }

    func restoreStrategyTips(strategy: KeyboardRestoreStrategy) -> String {
        switch strategy {
        case .RestorePreviouslyUsedOne:
            return preferencesVM.preferences.isRestorePreviouslyUsedInputSource ? " (\("Default".i18n()))" : ""
        case .UseDefaultKeyboardInstead:
            return !preferencesVM.preferences.isRestorePreviouslyUsedInputSource ? " (\("Default".i18n()))" : ""
        }
    }
}
