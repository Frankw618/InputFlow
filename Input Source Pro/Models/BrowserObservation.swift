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
    var hasReplacement: Bool { pending != nil }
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

        func read() -> Snapshot {
            // Build fresh AX handles on the worker. No AppKit, managed objects
            // or observer handles cross this boundary.
            guard AXIsProcessTrusted() else { return .unknown }
            let element = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(element, 0.1)
            let app = UIElement(element)
            return Snapshot.capture(
                addressBar: {
                    guard let field: UIElement = try app.attribute(.focusedUIElement) else { return nil }
                    AXUIElementSetMessagingTimeout(field.element, 0.05)
                    return try browser.isFocusOnBrowserAddress(focusedElement: field)
                },
                page: {
                    guard let window: UIElement = try? app.attribute(.focusedWindow) else { return nil }
                    return browser.getCurrentTabURL(focusedWindow: window)
                }
            )
        }
    }

    struct Snapshot: Sendable, Equatable {
        let url: URL?
        let addressBar: Bool

        static let unknown = Self(url: nil, addressBar: false)
        var needsPage: Bool { url == nil && !addressBar }

        static func capture(addressBar: () throws -> Bool?, page: () -> URL?) -> Self {
            guard let addressBar = try? addressBar() else { return .unknown }
            return Self(url: page(), addressBar: addressBar)
        }
    }

    /// The subscription owns these captures. Queued timers must not retain
    /// the application, its preferences or a downstream subscriber.
    private final class PageRead {
        let request: Request
        let eligible: () -> Bool
        let verifyOwner: () -> SelectionAuthorization
        let hasAddressDefault: () -> Bool
        let receive: (Snapshot) -> Void

        init(request: Request, eligible: @escaping () -> Bool,
             verifyOwner: @escaping () -> SelectionAuthorization, hasAddressDefault: @escaping () -> Bool,
             receive: @escaping (Snapshot) -> Void) {
            self.request = request
            self.eligible = eligible
            self.verifyOwner = verifyOwner
            self.hasAddressDefault = hasAddressDefault
            self.receive = receive
        }
    }

    private let reader: LatestLookup<Request, Snapshot>
    private let schedule: AXObservationRetry.Schedule
    private let refreshes = PassthroughSubject<Void, Never>()
    private let verifying = PassthroughSubject<Void, Never>()
    var willVerify: AnyPublisher<Void, Never> { verifying.eraseToAnyPublisher() }
    private var recheck: AnyCancellable?
    private var generation: UInt = 0
    private var coalescingTitles = false
    private var waitingForTitle = false
    private var superseded: Snapshot?
    private(set) var focusRevision: UInt = 0
    private(set) var isReading = false

    init(read: @escaping @Sendable (Request) -> Snapshot = { $0.read() },
         schedule: @escaping AXObservationRetry.Schedule = AXObservationRetry.scheduleOnMain) {
        self.reader = LatestLookup(read: read)
        self.schedule = schedule
    }

    private func cancelRead() {
        generation &+= 1
        recheck?.cancel()
        recheck = nil
        reader.cancel()
        isReading = false
        coalescingTitles = false
        waitingForTitle = false
        superseded = nil
    }

    private func stopObservation() {
        // A pending tab may lose the last source notification when permission,
        // browser eligibility or the whole subscription changes.
        if isReading { verifying.send(()) }
        cancelRead()
    }

    private func invalidate(_ event: AXNotification?) {
        // Focus changes invalidate immediately, including the throttle interval.
        // Do not treat repeated title animations as a new input focus.
        if event == .titleChanged && coalescingTitles && recheck == nil {
            waitingForTitle = true
            return
        }
        if let event, event != .titleChanged { focusRevision &+= 1 }
        cancelRead()
        isReading = true
        coalescingTitles = event == .titleChanged
    }

    func refresh() {
        invalidate(nil)
        refreshes.send(())
    }

    /// One newer title can denote a different page. During a continuous title
    /// animation, two matching reads establish a stable page without starvation.
    private func isSuperseded(_ result: Snapshot) -> Bool {
        guard waitingForTitle || reader.hasReplacement else {
            superseded = nil
            return false
        }
        defer { superseded = result }
        return result.needsPage || superseded != result
    }

    private func scheduleRecheck(_ read: PageRead, step: Int, addressBar: Bool) -> Bool {
        // Address focus is known. Only a missing fallback URL needs a short
        // wait before using the inherited application default.
        let delays: [TimeInterval] = [0.08, 0.20, 0.45, 1, 2, 4]
        guard step < (addressBar ? 3 : delays.count) else { return false }
        generation &+= 1
        let revision = generation
        recheck = schedule(delays[step]) { [weak self, weak read] in
            guard let self, let read, self.generation == revision else { return }
            self.generation &+= 1
            self.sample(read, step: step + 1)
        }
        return true
    }

    private func sample(_ read: PageRead, step: Int) {
        guard read.eligible() else { stopObservation(); return }
        recheck = nil
        isReading = true
        waitingForTitle = false
        let revision = generation
        reader.submit(read.request, superseding: false) { [weak self, weak read] snapshot in
            guard let self, let read, self.generation == revision else { return }
            guard read.eligible() else { self.stopObservation(); return }
            guard !self.isSuperseded(snapshot) else { return }

            // Even a first read can return after Spotlight took focus.
            let authorization = read.verifyOwner()
            guard self.generation == revision else { return }
            let result = authorization == .allowed ? snapshot : .unknown
            let awaitingURL = result.url == nil && (!result.addressBar || !read.hasAddressDefault())
            if awaitingURL, authorization != .revoked {
                if self.reader.hasReplacement || self.waitingForTitle { return }
                if self.scheduleRecheck(read, step: step, addressBar: result.addressBar) { return }
            }

            // Catch an unreported manual source change before releasing the
            // previous page. Deduplication may suppress this publication.
            self.verifying.send(())
            guard self.generation == revision else { return }
            self.isReading = false
            read.receive(result)
            guard self.generation == revision else { return }
            self.isReading = self.reader.hasReplacement || self.waitingForTitle
            self.coalescingTitles = self.isReading
        }
    }

    func snapshots(
        for request: Request, events: AnyPublisher<NSRunningApplication.WatchAXOutput, Never>,
        retaining app: NSRunningApplication, eligible: @escaping () -> Bool,
        verifyOwner: @escaping () -> SelectionAuthorization, hasAddressDefault: @escaping () -> Bool
    ) -> AnyPublisher<Snapshot, Never> {
        let observations = events
            .handleEvents(receiveOutput: { [weak self] in self?.invalidate($0.notification) })
            .map { (application: $0.runningApp, isInitial: $0.isInitial) }
            .eraseToAnyPublisher()
        let changes = ApplicationObservation.browserChanges(observations, retaining: app)
            .map { _ in () }.merge(with: refreshes)
        return AnyPublisher.create { [weak self] subscriber in
            let read = PageRead(request: request, eligible: eligible, verifyOwner: verifyOwner,
                                hasAddressDefault: hasAddressDefault, receive: { subscriber.send($0) })
            let connection = changes.sink { [weak self] in self?.sample(read, step: 0) }
            return AnyCancellable { [weak self] in
                connection.cancel()
                self?.stopObservation()
            }
        }
    }

    func observe(_ app: NSRunningApplication, browser: Browser, preferences: PreferencesVM,
                 verifyOwner: @escaping () -> SelectionAuthorization,
                 windowReplaced: @escaping () -> Void) -> AnyPublisher<AppKind, Never> {
        let events = app.watchAX([
            .focusedUIElementChanged, .focusedWindowChanged, .mainWindowChanged,
            .titleChanged, .windowCreated, .uiElementDestroyed,
        ], [.application, .window], earlySnapshot: true, windowReplaced: windowReplaced)
        let request = Request(pid: app.processIdentifier, browser: browser)
        return snapshots(for: request, events: events, retaining: app, eligible: {
            !app.isTerminated && preferences.permissionsVM.isAccessibilityEnabled &&
                preferences.preferences[browser]
        }, verifyOwner: verifyOwner, hasAddressDefault: {
            InputSource.resolvePersistedIdentifier(preferences.preferences.browserAddressDefaultKeyboardId) != nil
        })
        .map { result -> AppKind in
            let lookup = result.url.map { preferences.getBrowserRuleResult(url: $0) }
            return .browser(app: app, info: AppKind.makeBrowserInfo(
                url: result.url, rule: lookup?.rule, isFocusedOnAddressBar: result.addressBar,
                isRuleLookupComplete: lookup?.isComplete ?? false
            ))
        }
        // Stop pending work for the outgoing app while the new page is unknown.
        .prepend(.browser(app: app, info: AppKind.makeBrowserInfo(
            url: nil, rule: nil, isFocusedOnAddressBar: false, isRuleLookupComplete: false
        )))
        .eraseToAnyPublisher()
    }
}
