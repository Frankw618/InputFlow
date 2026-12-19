import AppKit
import AXSwift
import Combine
import CombineExt

/// One blocking lookup and at most one replacement. Only immutable snapshots
/// cross queues. AppKit objects, AX observers and Core Data all stay on main.
@MainActor
final class LatestLookup<Input: Sendable, Output: Sendable> {
    private let queue = DispatchQueue(label: "com.frank.InputFlow.browser-read", qos: .userInitiated)
    private let read: @Sendable (Input) -> Output
    private var pending: (Input, (Output) -> Void)?
    private var running = false
    private var delivery: ((Output) -> Void)?

    init(read: @escaping @Sendable (Input) -> Output) { self.read = read }

    func submit(_ input: Input, superseding: Bool = true, receive: @escaping (Output) -> Void) {
        if superseding { delivery = nil }
        pending = (input, receive)
        drain()
    }

    func cancel() {
        delivery = nil
        pending = nil
    }

    private func drain() {
        guard !running, let (input, receive) = pending else { return }
        pending = nil
        running = true
        delivery = receive
        queue.async { [weak self, read] in
            let value = read(input)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.running = false
                let publish = self.delivery
                self.delivery = nil
                publish?(value)
                self.drain()
            }
        }
    }
}

@MainActor
final class BrowserObservation {
    struct Request: Sendable {
        let pid: pid_t
        let browser: Browser
    }

    struct Snapshot: Sendable {
        let url: URL?
        let addressBar: Bool
    }

    private let reader = LatestLookup<Request, Snapshot> { request in
        // Create fresh AX handles on this serial queue. Never move observer
        // handles between run loops or fetch rule objects from this queue.
        guard AXIsProcessTrusted() else { return Snapshot(url: nil, addressBar: false) }
        let element = AXUIElementCreateApplication(request.pid)
        AXUIElementSetMessagingTimeout(element, 0.1)
        let app = UIElement(element)
        let field: UIElement? = try? app.attribute(.focusedUIElement)
        if let field { AXUIElementSetMessagingTimeout(field.element, 0.05) }
        let addressBar = request.browser.isFocusOnBrowserAddress(focusedElement: field)
        let url = PreferencesVM.browserURL(
            for: request.browser.rawValue, isAccessibilityEnabled: AXIsProcessTrusted(),
            isEnabled: { $0 == request.browser },
            readURL: { browser in
                guard let window: UIElement = try? app.attribute(.focusedWindow) else { return nil }
                return browser.getCurrentTabURL(focusedWindow: window)
            }
        )
        return Snapshot(url: url, addressBar: addressBar)
    }

    private let refreshes = PassthroughSubject<Void, Never>()

    private var awaitingSample = false
    private var coalescingTitles = false
    var isReading: Bool { awaitingSample }

    private func invalidate(_ event: AXNotification?) {
        // Invalidate before the 40 ms throttle. A continuous title animation
        // gets at most one invalidation per delivered page, avoiding starvation.
        if event == .titleChanged && coalescingTitles { return }
        coalescingTitles = event == .titleChanged
        reader.cancel()
        awaitingSample = true
    }

    func refresh() {
        invalidate(nil)
        refreshes.send(())
    }

    func observe(_ app: NSRunningApplication, browser: Browser,
                 preferences: PreferencesVM) -> AnyPublisher<AppKind, Never> {
        let events = app.watchAX([
            .focusedUIElementChanged, .focusedWindowChanged, .mainWindowChanged,
            .titleChanged, .windowCreated, .uiElementDestroyed,
        ], [.application, .window], earlySnapshot: true)
            .handleEvents(receiveOutput: { [weak self] in self?.invalidate($0.notification) })
            .map { (application: $0.runningApp, isInitial: $0.isInitial) }
            .eraseToAnyPublisher()
        let changes = ApplicationObservation.browserChanges(events, retaining: app)
            .map { _ in () }.merge(with: refreshes)
        let request = Request(pid: app.processIdentifier, browser: browser)
        return AnyPublisher.create { [weak self, reader] subscriber in
            let connection = changes.sink { [weak self] in
                reader.submit(request, superseding: false) { [weak self] result in
                    self?.coalescingTitles = false
                    self?.awaitingSample = false
                    guard !app.isTerminated, preferences.preferences.isEnhancedModeEnabled,
                          preferences.permissionsVM.isAccessibilityEnabled,
                          browser.isEnabled(in: preferences.preferences) else { return }
                    let lookup = result.url.map { preferences.getBrowserRuleResult(url: $0) }
                    subscriber.send(.browser(app: app, info: AppKind.makeBrowserInfo(
                        url: result.url, rule: lookup?.rule, isFocusedOnAddressBar: result.addressBar,
                        isRuleLookupComplete: lookup?.isComplete ?? false
                    )))
                }
            }
            return AnyCancellable { [weak self] in
                connection.cancel()
                reader.cancel()
                self?.coalescingTitles = false
                self?.awaitingSample = false
            }
        }
        // Stop pending work for the outgoing app while the page is unknown.
        .prepend(.browser(app: app, info: AppKind.makeBrowserInfo(
            url: nil, rule: nil, isFocusedOnAddressBar: false, isRuleLookupComplete: false
        )))
        .eraseToAnyPublisher()
    }
}
