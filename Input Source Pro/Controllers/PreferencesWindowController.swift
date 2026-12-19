import AppKit
import SwiftUI

@MainActor
class PreferencesWindowController: NSWindowController {
    private struct ScrollPosition {
        let path: [Int]
        let origin: NSPoint
    }

    private let makeContent: @MainActor () -> NSViewController
    private let schedule: (@escaping @MainActor @Sendable () -> Void) -> Void
    private let present: @MainActor (NSWindow) -> Void
    private let didClose: @MainActor () -> Void
    private let hasModalInteraction: @MainActor () -> Bool
    private let becomeAccessory: @MainActor () -> Void
    private var revision: UInt64 = 0
    private var hasBeenPresented = false
    private var isClosing = false
    private var scrollPositions: [ScrollPosition] = []

    convenience init(
        navigationVM: NavigationVM,
        permissionsVM: PermissionsVM,
        preferencesVM: PreferencesVM,
        cursorLagFixModel: CursorLagFixModel,
        cursorServiceRecoveryModel: CursorServiceRecoveryModel,
        loginItemModel: LoginItemModel,
        settingsImportCoordinator: SettingsImportCoordinator,
        didClose: @escaping @MainActor () -> Void
    ) {
        self.init(makeContent: {
            navigationVM.ruleSelection.reconcile(in: preferencesVM.container.viewContext)
            return NSHostingController(
                rootView: PreferencesView(selection: navigationVM.selection)
                    .environmentObject(navigationVM)
                    .environmentObject(navigationVM.ruleSelection)
                    .environmentObject(preferencesVM)
                    .environmentObject(permissionsVM)
                    .environmentObject(cursorLagFixModel)
                    .environmentObject(cursorServiceRecoveryModel)
                    .environmentObject(loginItemModel)
                    .environmentObject(settingsImportCoordinator)
            )
        }, didClose: didClose)
    }

    // Tests construct only a hidden window and injected content, without live models.
    init(
        makeContent: @escaping @MainActor () -> NSViewController,
        schedule: @escaping (@escaping @MainActor @Sendable () -> Void) -> Void = { action in DispatchQueue.main.async { action() } },
        present: @escaping @MainActor (NSWindow) -> Void = { $0.makeKeyAndOrderFront(nil) },
        didClose: @escaping @MainActor () -> Void = {},
        hasModalInteraction: @escaping @MainActor () -> Bool = { NSApp.modalWindow != nil },
        becomeAccessory: @escaping @MainActor () -> Void = { NSApp.setActivationPolicy(.accessory) }
    ) {
        self.makeContent = makeContent
        self.schedule = schedule
        self.present = present
        self.didClose = didClose
        self.hasModalInteraction = hasModalInteraction
        self.becomeAccessory = becomeAccessory
        let window = NSWindow(contentViewController: makeContent())
        super.init(window: window)
        window.isReleasedWhenClosed = false
        window.delegate = self
        configureWindow()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func showPreferences() {
        guard let window else { return }
        revision &+= 1
        let requestedRevision = revision
        isClosing = false
        let savedFrame = window.frame
        if window.contentViewController == nil {
            window.contentViewController = makeContent()
            window.updateConstraintsIfNeeded()
            window.layoutIfNeeded()
            window.setFrame(savedFrame, display: false)
        }
        schedule { [weak self] in
            guard let self, self.revision == requestedRevision, !self.isClosing,
                  let window = self.window, window.attachedSheet == nil,
                  !self.hasModalInteraction() else { return }
            window.updateConstraintsIfNeeded()
            window.layoutIfNeeded()
            if !self.hasBeenPresented {
                self.hasBeenPresented = true
                window.center()
            }
            if let content = window.contentView { self.restoreScrollPositions(in: content) }
            self.present(window)
        }
    }

    private func configureWindow() {
        window?.standardWindowButton(.zoomButton)?.isEnabled = false
        window?.standardWindowButton(.miniaturizeButton)?.isEnabled = false
        window?.title = "InputFlow"
        window?.titleVisibility = .hidden
        window?.titlebarAppearsTransparent = true
        window?.styleMask.insert(.fullSizeContentView)
    }

    private func captureScrollPositions(in view: NSView, path: [Int] = []) {
        if let scroll = view as? NSScrollView {
            scrollPositions.append(ScrollPosition(path: path, origin: scroll.contentView.bounds.origin))
        }
        for (index, child) in view.subviews.enumerated() {
            captureScrollPositions(in: child, path: path + [index])
        }
    }

    private func restoreScrollPositions(in root: NSView) {
        for position in scrollPositions {
            var view: NSView? = root
            for index in position.path {
                view = view.flatMap { $0.subviews.indices.contains(index) ? $0.subviews[index] : nil }
            }
            guard let scroll = view as? NSScrollView else { continue }
            scroll.contentView.scroll(to: position.origin)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        scrollPositions.removeAll()
    }
}

extension PreferencesWindowController: NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.attachedSheet == nil && !hasModalInteraction()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === self.window else { return }
        revision &+= 1
        let closedRevision = revision
        isClosing = true
        scrollPositions.removeAll()
        if let content = window.contentView { captureScrollPositions(in: content) }
        didClose()
        becomeAccessory()
        // Finish AppKit callbacks before releasing SwiftUI and its subscriptions.
        // A reopen invalidates this cleanup, including one in the same main turn.
        schedule { [weak self] in
            guard let self, self.revision == closedRevision, self.isClosing,
                  let window = self.window, !window.isVisible,
                  window.attachedSheet == nil, !self.hasModalInteraction() else { return }
            let savedFrame = window.frame
            window.makeFirstResponder(nil)
            window.contentViewController = nil
            window.contentView = nil
            window.setFrame(savedFrame, display: false)
        }
    }
}
