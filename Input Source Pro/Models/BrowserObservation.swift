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

        let hasKnownField: Bool

        init(url: URL?, addressBar: Bool, hasKnownField: Bool = true) {
            self.url = url
            self.addressBar = addressBar
            self.hasKnownField = hasKnownField
        }

        static let unknown = Self(url: nil, addressBar: false, hasKnownField: false)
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
        let lookup: (URL) -> BrowserRule.LookupResult
        let receive: (Snapshot, BrowserRule.LookupResult?) -> Void

        init(request: Request, eligible: @escaping () -> Bool,
             verifyOwner: @escaping () -> SelectionAuthorization, hasAddressDefault: @escaping () -> Bool,
             lookup: @escaping (URL) -> BrowserRule.LookupResult,
             receive: @escaping (Snapshot, BrowserRule.LookupResult?) -> Void) {
            self.request = request
            self.eligible = eligible
            self.verifyOwner = verifyOwner
            self.hasAddressDefault = hasAddressDefault
            self.lookup = lookup
            self.receive = receive
        }
    }

    private let reader: LatestLookup<Request, Snapshot>
    private let schedule: AXObservationRetry.Schedule
    private let refreshes = PassthroughSubject<Void, Never>()
    enum Verification { case publishing, leaving }
    private let verifying = PassthroughSubject<Verification, Never>()
    var willVerify: AnyPublisher<Verification, Never> { verifying.eraseToAnyPublisher() }
    private var recheck: AnyCancellable?
    private var retries = VerificationRetries()
    private var generation: UInt = 0
    private var coalescingUpdates = false
    private var waitingForUpdate = false
    private var superseded: Snapshot?
    private(set) var focusRevision: UInt = 0
    private(set) var isReading = false
    private(set) var confirmedPageFocus = false

    // Two agreeing reads can deliver a default under continuous AX activity.
    // Do not commit history or expose a menu URL until the newest read lands.
    var hasUnverifiedPage: Bool { isReading || waitingForUpdate || reader.hasReplacement }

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
        coalescingUpdates = false
        waitingForUpdate = false
        superseded = nil
    }

    private func stopObservation() {
        // A pending tab may lose the last source notification when permission,
        // browser eligibility or the whole subscription changes.
        if hasUnverifiedPage { verifying.send(.leaving) }
        confirmedPageFocus = false
        retries = .init()
        cancelRead()
    }

    private func invalidate(_ event: AXNotification?) -> Bool {
        let passive = event == .titleChanged || event == .windowCreated || event == .uiElementDestroyed
        if passive {
            // A burst of background activity cannot establish new focus or
            // keep an address-bar fallback permanently behind its first timer.
            retries.didReceiveUpdate()
            if recheck != nil && retries.coalescesUpdates {
                isReading = true
                return false
            }
            if coalescingUpdates && recheck == nil {
                waitingForUpdate = true
                return true
            }
        } else {
            retries = .init()
            confirmedPageFocus = false
            // A window merely being created or destroyed does not establish
            // new focus. A verified replacement separately invalidates requests.
            if event == .focusedUIElementChanged || event == .focusedWindowChanged || event == .mainWindowChanged {
                focusRevision &+= 1
            }
        }
        cancelRead()
        isReading = true
        coalescingUpdates = passive
        return true
    }

    func refresh() {
        _ = invalidate(nil)
        refreshes.send(())
    }

    /// One notification can denote a different page. During continuous
    /// updates, two matching reads establish a stable page without starvation.
    private func isSuperseded(_ result: Snapshot) -> Bool {
        guard waitingForUpdate || reader.hasReplacement else {
            superseded = nil
            return false
        }
        defer { superseded = result }
        return superseded != result
    }

    /// One finite budget per handoff. Independent limits keep an unavailable
    /// URL from starving a website match, and a failed match from polling.
    struct VerificationRetries {
        enum Cause { case missingPage, addressFallback, ruleLookup }
        private var pageCount = 0
        private var addressCount = 0
        private var lookupCount = 0
        private var lookupURL: URL?
        private var receivedUpdate = false
        private(set) var coalescesUpdates = false

        mutating func didReceiveUpdate() { receivedUpdate = true }

        mutating func matching(_ url: URL) {
            // Title-only navigation to another URL earns a fresh budget.
            // A timer alone must not renew itself on a changing web page.
            if receivedUpdate && url != lookupURL { lookupCount = 0 }
            lookupURL = url
            receivedUpdate = false
        }

        mutating func next(_ cause: Cause) -> TimeInterval? {
            let delays: [TimeInterval] = [0.08, 0.20, 0.45, 1, 2, 4]
            let index: Int
            switch cause {
            case .missingPage:
                guard pageCount < delays.count else { return nil }
                index = pageCount
                pageCount += 1
            case .addressFallback:
                guard addressCount < 3 else { return nil }
                index = addressCount
                addressCount += 1
            case .ruleLookup:
                guard lookupCount < 2 else { return nil }
                index = lookupCount
                lookupCount += 1
            }
            coalescesUpdates = delays[index] <= 0.45
            return delays[index]
        }
    }

    private func scheduleRecheck(_ read: PageRead, for cause: VerificationRetries.Cause) -> Bool {
        guard let delay = retries.next(cause) else { return false }
        // A stable result was repeated during an event burst. Merge any queued
        // replacement into this fresh read instead of letting it reset the wait.
        reader.cancel()
        waitingForUpdate = false
        generation &+= 1
        let revision = generation
        recheck = schedule(delay) { [weak self, weak read] in
            guard let self, let read, self.generation == revision else { return }
            self.generation &+= 1
            self.sample(read)
        }
        return true
    }

    private func sample(_ read: PageRead) {
        guard read.eligible() else { stopObservation(); return }
        recheck = nil
        isReading = true
        waitingForUpdate = false
        let revision = generation
        reader.submit(read.request, superseding: false) { [weak self, weak read] snapshot in
            guard let self, let read, self.generation == revision else { return }
            guard read.eligible() else { self.stopObservation(); return }
            guard !self.isSuperseded(snapshot) else { return }

            // Even a first read can return after Spotlight took focus.
            let authorization = read.verifyOwner()
            guard self.generation == revision else { return }
            let result = authorization == .allowed ? snapshot : .unknown
            self.confirmedPageFocus = result.hasKnownField && !result.addressBar

            // Resolve the rule under the same history barrier as the AX read.
            // Re-read the actual tab for transient failures. Resource limits
            // never justify repeatedly running the same expensive pattern.
            if let url = result.url { self.retries.matching(url) }
            let lookup = result.url.map(read.lookup)
            guard self.generation == revision else { return }
            guard read.eligible() else { self.stopObservation(); return }
            let retry: VerificationRetries.Cause?
            if result.url == nil && authorization != .revoked {
                retry = result.addressBar ? .addressFallback : .missingPage
            } else {
                retry = lookup?.canRetry == true ? .ruleLookup : nil
            }
            if let retry {
                if result.addressBar && read.hasAddressDefault() {
                    // An independent address default can run immediately.
                    // Recover missing menu metadata without requiring a new AX event.
                    self.publish(result, lookup, for: read, revision: revision)
                    guard self.generation == revision else { return }
                    _ = self.scheduleRecheck(read, for: retry)
                    return
                }
                if self.scheduleRecheck(read, for: retry) { return }
            }
            self.publish(result, lookup, for: read, revision: revision)
        }
    }

    private func publish(_ result: Snapshot, _ lookup: BrowserRule.LookupResult?,
                         for read: PageRead, revision: UInt) {
        // Sample AFTER matching, while isReading still blocks attribution to
        // the outgoing website. This also covers duplicate page observations.
        verifying.send(.publishing)
        guard generation == revision else { return }
        isReading = false
        if lookup?.isComplete == true { retries = .init() }
        read.receive(result, lookup)
        guard generation == revision else { return }
        isReading = reader.hasReplacement || waitingForUpdate
        coalescingUpdates = isReading
    }

    func pages(
        for request: Request, events: AnyPublisher<NSRunningApplication.WatchAXOutput, Never>,
        retaining app: NSRunningApplication, eligible: @escaping () -> Bool,
        verifyOwner: @escaping () -> SelectionAuthorization, hasAddressDefault: @escaping () -> Bool,
        lookup: @escaping (URL) -> BrowserRule.LookupResult
    ) -> AnyPublisher<AppKind, Never> {
        let observations = events
            .filter { [weak self] in self?.invalidate($0.notification) == true }
            .map { (application: $0.runningApp, isInitial: $0.isInitial) }
            .eraseToAnyPublisher()
        let changes = ApplicationObservation.browserChanges(observations, retaining: app)
            .map { _ in () }.merge(with: refreshes)
        return AnyPublisher.create { [weak self] subscriber in
            let read = PageRead(request: request, eligible: eligible, verifyOwner: verifyOwner,
                                hasAddressDefault: hasAddressDefault, lookup: lookup) { result, lookup in
                subscriber.send(.browser(app: app, info: AppKind.makeBrowserInfo(
                    url: result.url, rule: lookup?.rule, isFocusedOnAddressBar: result.addressBar,
                    isRuleLookupComplete: lookup?.isComplete ?? false
                )))
            }
            let connection = changes.sink { [weak self] in
                guard let self, self.recheck == nil else { return }
                self.sample(read)
            }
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
        ], [.application, .window], earlySnapshot: true, windowReplaced: { [weak self] in
            // A verified replacement supersedes even a short pending retry.
            _ = self?.invalidate(nil)
            windowReplaced()
        })
        let request = Request(pid: app.processIdentifier, browser: browser)
        return pages(for: request, events: events, retaining: app, eligible: {
            !app.isTerminated && preferences.permissionsVM.isAccessibilityEnabled &&
                preferences.preferences[browser]
        }, verifyOwner: verifyOwner, hasAddressDefault: {
            InputSource.resolvePersistedIdentifier(preferences.preferences.browserAddressDefaultKeyboardId) != nil
        }, lookup: preferences.getBrowserRuleResult)
        // Stop pending work for the outgoing app while the new page is unknown.
        .prepend(.browser(app: app, info: AppKind.makeBrowserInfo(
            url: nil, rule: nil, isFocusedOnAddressBar: false, isRuleLookupComplete: false
        )))
        .eraseToAnyPublisher()
    }
}
