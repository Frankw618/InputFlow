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
final class RuleMenuItem: NSMenuItem {
    private let selection: AnyObject
    private let perform: () -> Void
    private var selectedSource: AnyCancellable?

    init<Rule>(source: InputSource?, selection: RuleMenuSelection<Rule>, perform: @escaping () -> Void) {
        self.selection = selection
        self.perform = perform
        super.init(title: source?.name ?? "", action: #selector(choose), keyEquivalent: "")
        target = self
        let sourceID = source?.persistentIdentifier
        selectedSource = selection.$selectedInputSourceID.sink { [weak self] value in
            self?.state = value == sourceID ? .on : .off
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Unavailable") }

    @objc private func choose() { perform() }
}
