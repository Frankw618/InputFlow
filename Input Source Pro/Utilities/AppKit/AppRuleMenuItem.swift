import AppKit
import Combine

/// One selection model per submenu. Matching is shared by all its input-source
/// items; KVO only reads the already selected rule's input-source field.
@MainActor
final class RuleMenuSelection<Rule: NSObject> {
    @Published private(set) var selectedInputSourceID: String?
    private let lookup: () -> Rule?
    private let inputSourceKeyPath: KeyPath<Rule, String?>
    private let resolveSourceID: (String?) -> String?
    private var ruleChanges: AnyCancellable?
    private var fieldChanges: AnyCancellable?

    init(
        changes: AnyPublisher<Void, Never>,
        inputSourceKeyPath: KeyPath<Rule, String?>,
        lookup: @escaping () -> Rule?,
        resolveSourceID: @escaping (String?) -> String?
    ) {
        self.lookup = lookup
        self.inputSourceKeyPath = inputSourceKeyPath
        self.resolveSourceID = resolveSourceID
        refresh()
        ruleChanges = changes.sink { [weak self] in self?.refresh() }
    }

    private func refresh() {
        fieldChanges = nil
        guard let rule = lookup() else {
            selectedInputSourceID = nil
            return
        }
        fieldChanges = rule.publisher(for: inputSourceKeyPath)
            .sink { [weak self] rawID in
                guard let self else { return }
                self.selectedInputSourceID = self.resolveSourceID(rawID)
            }
    }
}

@MainActor
class AppRuleMenuItem: NSMenuItem {
    let app: NSRunningApplication
    let preferencesVM: PreferencesVM
    let inputSourceVM: InputSourceVM
    let inputSource: InputSource?
    let selection: RuleMenuSelection<AppRule>

    var cancelBag = CancelBag()

    init(
        app: NSRunningApplication,
        preferencesVM: PreferencesVM,
        inputSourceVM: InputSourceVM,
        inputSource: InputSource?,
        selection: RuleMenuSelection<AppRule>
    ) {
        self.app = app
        self.preferencesVM = preferencesVM
        self.inputSourceVM = inputSourceVM
        self.inputSource = inputSource
        self.selection = selection

        super.init(title: inputSource?.name ?? "", action: #selector(forceKeyboard(_:)), keyEquivalent: "")

        target = self

        selection.$selectedInputSourceID.sink { [weak self] selectedID in
            guard let self else { return }
            self.state = selectedID == self.inputSource?.persistentIdentifier ? .on : .off
        }.store(in: cancelBag)
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc func forceKeyboard(_: Any) {
        let inputSourceId = inputSource?.persistentIdentifier ?? ""

        guard preferencesVM.setForceKeyboard(for: app, inputSourceId) else { return }

        if let inputSource {
            inputSourceVM.select(inputSource: inputSource, app: app)
        }
    }
}
