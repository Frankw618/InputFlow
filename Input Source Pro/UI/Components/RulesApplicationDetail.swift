import SwiftUI

struct ApplicationDetail: View {
    @Binding var selectedApp: Set<AppRule>

    @EnvironmentObject var preferencesVM: PreferencesVM

    @State private var forceKeyboard: PickerItem?
    @State private var doRestoreKeyboardState = NSToggleViewState.off
    @State private var doNotRestoreKeyboardState = NSToggleViewState.off

    var mixed: Bool {
        Set(selectedApp.map { $0.inputSourceId ?? "" }).count > 1
    }

    var items: [PickerItem] {
        let available = [mixed ? PickerItem.mixed : nil, PickerItem.empty].compactMap { $0 }
            + InputSource.sources.map {
                PickerItem(id: $0.persistentIdentifier, title: $0.name, toolTip: $0.persistentIdentifier)
            }
        guard let forceKeyboard, !available.contains(where: { $0.id == forceKeyboard.id }) else { return available }
        return available + [forceKeyboard]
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

                PopUpButtonPicker<PickerItem?>(
                    items: items,
                    isItemEnabled: { $0?.id != "mixed" },
                    isItemSelected: { $0 == forceKeyboard },
                    getTitle: { $0?.title ?? "" },
                    getToolTip: { $0?.toolTip },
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

            if selectedApp.contains(where: { preferencesVM.needDisplayEnhancedModePrompt(bundleIdentifier: $0.bundleId) }) {
                Divider().padding(.vertical, 4)

                EnhancedModeRequiredBadge()
            }

            Spacer()
        }
        .disabled(selectedApp.isEmpty)
        .onChange(of: selectedApp) { _ in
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
        if mixed {
            forceKeyboard = PickerItem.mixed
        } else if let keyboard = selectedApp.first?.forcedKeyboard {
            forceKeyboard = PickerItem(
                id: keyboard.persistentIdentifier,
                title: keyboard.name,
                toolTip: keyboard.persistentIdentifier
            )
        } else {
            forceKeyboard = .inputSourceSelection(rawID: selectedApp.first?.inputSourceId, available: [])
        }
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

    func handleSelect(_ index: Int) {
        guard items.indices.contains(index) else { return }
        preferencesVM.setForceKeyboard(selectedApp, items[index].id)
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
