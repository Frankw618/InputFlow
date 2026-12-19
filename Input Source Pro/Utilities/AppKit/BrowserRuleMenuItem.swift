import AppKit

@MainActor
class BrowserRuleMenuItem: NSMenuItem {
    let app: NSRunningApplication
    let url: URL
    let preferencesVM: PreferencesVM
    let inputSourceVM: InputSourceVM
    let inputSource: InputSource?
    let selection: RuleMenuSelection<BrowserRule>

    var cancelBag = CancelBag()

    init(
        app: NSRunningApplication,
        url: URL,
        preferencesVM: PreferencesVM,
        inputSourceVM: InputSourceVM,
        inputSource: InputSource?,
        selection: RuleMenuSelection<BrowserRule>
    ) {
        self.app = app
        self.url = url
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
        guard preferencesVM.setBrowserInputSource(inputSourceId, for: url) else { return }

        if let inputSource {
            inputSourceVM.select(inputSource: inputSource, app: app)
        }
    }
}
