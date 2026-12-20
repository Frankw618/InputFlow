import AppKit
import AXSwift
import WindowFocusKit

/// Timeouts never establish ownership. Two explicit noValue replies allow
/// a separate window proof without weakening nonactivating panel checks.
enum FocusResolver {
    @MainActor
    private static let systemElement: UIElement = {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, 0.1)
        return UIElement(element)
    }()

    enum Reading<Owner> {
        case focused(Owner)
        case missing
        case unreachable
        case denied
    }

    enum Decision<Owner> {
        case confirmed(Owner?)
        case pending
        case permissionLost
    }

    @MainActor
    static func withoutAX(bundleIdentifier: String?, isWebsite: Bool, isFrontmost: Bool) -> SelectionAuthorization {
        // Some apps in the floating list (e.g. Eudic) also own ordinary
        // frontmost windows. Only Spotlight requires special focus evidence.
        guard isFrontmost, !isWebsite, !NSApplication.isSpotlightApp(bundleIdentifier) else { return .revoked }
        return .allowed
    }

    /// An activation notification can arrive while the workspace still shows
    /// the previously published process. Wait for a fresh read of that edge.
    static func needsActivationCheck<Owner: Equatable>(
        announced: Owner?, previous: Owner?, current: Owner?
    ) -> Bool {
        guard let announced, announced != current else { return false }
        return previous == current || current == nil
    }

    static func revalidated<Owner: Equatable>(
        _ decision: Decision<Owner>, initial: Owner?, current: Owner?
    ) -> Decision<Owner> {
        if case .confirmed = decision, initial != current { return .pending }
        return decision
    }

    static func resolve<Owner: Equatable>(
        frontmost: Owner?,
        usesAccessibility: Bool,
        readApplication: () -> Reading<Owner>,
        readElement: () -> Reading<Owner>,
        isPanel: (Owner) -> Bool,
        checkingPanel: Bool,
        confirmsExit: () -> Bool = { false },
        confirmsOrdinaryWindow: (Owner) -> Bool = { _ in false }
    ) -> Decision<Owner> {
        guard usesAccessibility else { return .confirmed(frontmost) }
        let focused = readApplication()
        func confirm(_ app: Owner) -> Decision<Owner> {
            // A nonactivating panel can own the keyboard above another app.
            // Stale AX answers from an ordinary background app cannot.
            isPanel(app) || app == frontmost ? .confirmed(app) : .pending
        }
        switch focused {
        case .denied: return .permissionLost
        case let .focused(app) where !checkingPanel && !isPanel(app) && app == frontmost:
            return .confirmed(app)
        default: break
        }
        switch readElement() {
        case .denied: return .permissionLost
        case let .focused(element):
            if case let .focused(app) = focused, element != app {
                // During a regular activation, the element and the workspace
                // can agree on a new owner before AXFocusedApplication catches up.
                if isPanel(app) || isPanel(element) || element == frontmost { return .pending }
                return confirm(app)
            }
            // A remote UI helper alone cannot replace its ordinary host.
            if isPanel(element) || frontmost == element { return .confirmed(element) }
            if case let .focused(app) = focused { return confirm(app) }
            return .pending
        case .unreachable:
            // A timeout while AXFocusedApplication temporarily reports the
            // host cannot prove that the user has closed the panel.
            if case let .focused(app) = focused, isPanel(app) { return .confirmed(app) }
            return .pending
        case .missing:
            if case let .focused(app) = focused { return confirm(app) }
            guard case .missing = focused, let frontmost else { return .pending }
            if confirmsExit() || (!isPanel(frontmost) && confirmsOrdinaryWindow(frontmost)) {
                return .confirmed(frontmost)
            }
            return .pending
        }
    }

    @MainActor
    static func system(checkingPanel: Bool, previous: NSRunningApplication?,
                       onEmptyExit: () -> Void = {}) -> (Decision<NSRunningApplication>, UIElement?) {
        let host = NSWorkspace.shared.frontmostApplication
        var window: UIElement?
        func read(_ attribute: Attribute) -> Reading<NSRunningApplication> {
            func failure(_ reason: WindowReadFailure) -> Reading<NSRunningApplication> {
                InputSourceDiagnostics.record("focus.read attribute=\(attribute.rawValue) error=\(reason)")
                switch reason {
                case .axError(AXError.apiDisabled.rawValue): return .denied
                case .noValue: return .missing
                default: return .unreachable
                }
            }
            let result = attribute == .focusedUIElement
                ? AXWindowReader.focusedElement(in: systemElement.element)
                : AXWindowReader.attribute(systemElement.element, attribute.rawValue).element
            let element: AXUIElement
            switch result {
            case .value(let value): element = value
            case .unavailable(let reason): return failure(reason)
            }
            let owner: pid_t
            switch AXWindowReader.owner(of: element) {
            case .value(let pid): owner = pid
            case .unavailable(.noValue): return .unreachable
            case .unavailable(let reason): return failure(reason)
            }
            guard let app = NSRunningApplication(processIdentifier: owner), !app.isTerminated else { return .unreachable }
            // A process-local focusedWindow can outlive the search panel.
            if attribute == .focusedUIElement, NSApplication.isSpotlightApp(app.bundleIdentifier),
               case .value(let candidate) = AXWindowReader.attribute(element, kAXWindowAttribute).element,
               case .value(owner) = AXWindowReader.owner(of: candidate) {
                window = UIElement(candidate)
            }
            return .focused(app)
        }
        let result = resolve(
            frontmost: host, usesAccessibility: true,
            readApplication: { read(.focusedApplication) },
            readElement: { read(.focusedUIElement) },
            isPanel: { NSApplication.isFloatingApp($0.bundleIdentifier) },
            checkingPanel: checkingPanel,
            confirmsExit: {
                // Dismissing the status menu over Spotlight can leave both
                // system attributes at noValue indefinitely. A successful empty
                // window list plus a live, focused host window proves departure.
                guard let previous, NSApplication.isFloatingApp(previous.bundleIdentifier),
                      let host, host != previous, !host.isTerminated,
                      !NSApplication.isSpotlightApp(host.bundleIdentifier) else { return false }
                if !previous.isTerminated {
                    let panel = AXUIElementCreateApplication(previous.processIdentifier)
                    AXUIElementSetMessagingTimeout(panel, 0.05)
                    var count: CFIndex = -1
                    guard AXUIElementGetAttributeValueCount(panel, kAXWindowsAttribute as CFString, &count) == .success,
                          count == 0 else { return false }
                }
                guard let hostAX = Application(host),
                      let focused: UIElement = try? hostAX.attribute(.focusedWindow),
                      (try? focused.pid()) == host.processIdentifier,
                      NSWorkspace.shared.frontmostApplication == host else { return false }
                onEmptyExit()
                InputSourceDiagnostics.record("focus.exit emptyPanel pid=\(previous.processIdentifier)")
                return true
            },
            confirmsOrdinaryWindow: { current in
                window = OrdinaryWindowFocus.read(host: current, previous: previous, system: systemElement.element)
                return window != nil
            }
        )
        let verified = revalidated(result, initial: host, current: NSWorkspace.shared.frontmostApplication)
        return (verified, window)
    }
}

extension FocusResolver {
    /// This synchronous check binds AX window identities and authorizes the
    /// final handoff. Routine animation samples use independent worker handles.
    @MainActor
    static func panelFocus(_ panel: NSRunningApplication, over host: NSRunningApplication) -> PanelFocus<UIElement>? {
        guard !panel.isTerminated, !host.isTerminated, panel != host,
              NSApplication.isFloatingApp(panel.bundleIdentifier),
              !NSApplication.isSpotlightApp(host.bundleIdentifier),
              NSWorkspace.shared.frontmostApplication == host else { return nil }
        let probe = PanelProbe(panel: panel.processIdentifier, host: host.processIdentifier)
        guard let focus = probe.focus(using: systemElement),
              NSWorkspace.shared.frontmostApplication == host, !panel.isTerminated, !host.isTerminated
        else { return nil }
        return focus
    }
}

/// Only this handoff can reuse an empty panel as evidence when both AX
/// attributes are missing. A direct host confirmation or the original
/// one-second selection deadline ends that authority.
struct PanelDeparture<Owner: Equatable> {
    private var edge: (panel: Owner, host: Owner, expires: TimeInterval)?
    private var interrupted: (panel: Owner, host: Owner)?

    mutating func confirmed(from previous: Owner?, to current: Owner?, wasPanel: Bool,
                            usingExitEvidence: Bool, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        // AX can announce reentry before the source notification. Carry
        // attribution across observer replacement for this one edge only.
        interrupted = nil
        if let edge, previous == edge.host, current == edge.panel, now < edge.expires {
            interrupted = (edge.panel, edge.host)
        }
        guard usingExitEvidence else { edge = nil; return }
        if let previous, let current, previous != current, wasPanel {
            edge = (previous, current, now + 1)
        } else if current != edge?.host {
            edge = nil
        }
    }

    mutating func takeInterruptedHost(entering panel: Owner?) -> Owner? {
        defer { interrupted = nil }
        guard let interrupted, interrupted.panel == panel else { return nil }
        return interrupted.host
    }

    /// A browser or selection read can be the first direct host confirmation.
    /// Recheck the original deadline after the potentially blocking AX calls.
    mutating func validate(_ decision: FocusResolver.Decision<Owner>, for owner: Owner?,
                           witness panel: Owner?, emptyExit: Bool,
                           now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> FocusResolver.Decision<Owner> {
        if case .permissionLost = decision { self = .init() }
        guard case let .confirmed(current) = decision else { return decision }
        if emptyExit, let panel {
            guard current == owner, witness(for: owner, now: now) == panel else { return .pending }
        } else if !emptyExit, let previous = edge, current != previous.panel {
            // A stale report of the departing panel is handled by the echo
            // filter. A direct host or third-party owner ends this handoff.
            edge = nil
        }
        return decision
    }

    mutating func witness(for owner: Owner?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Owner? {
        guard let edge, owner == edge.host, now < edge.expires else {
            self.edge = nil
            return nil
        }
        return edge.panel
    }
}

/// A missing window is not evidence of a new session. A confirmed change of
/// owner, or two distinct verified windows on the same owner, is an edge.
struct FocusSession<Owner: Equatable, Window: Equatable> {
    private(set) var owner: Owner?
    private var window: Window?
    private var awaitingRuleConfirmation = false

    /// Public context may need to become nil on a rule edit. Keep the previous
    /// verified owner and window internally until AX can confirm the handoff.
    mutating func pendingOwner(
        frontmost: Owner?, checkingPanel: Bool, refreshingRules: Bool, step: Int,
        isPanel: Bool, exited: Bool
    ) -> Owner? {
        if exited { self = .init() }
        if refreshingRules {
            awaitingRuleConfirmation = true
            return nil
        }
        if let owner, isPanel || owner == frontmost || step < 3 {
            if !awaitingRuleConfirmation { return owner }
            if isPanel || step < 3 { return nil }
        }
        guard !checkingPanel || step >= 3 else { return nil }
        // Ordinary activation may outlive a nonresponsive application. It is
        // still checked again against system focus before an input-source write.
        _ = accept(frontmost, window: nil)
        return frontmost
    }

    /// Validate a previous decision without mutating the observed session.
    /// A missing answer may recover. A confirmed departure revokes the request.
    func authorization(
        for app: Owner, decision: FocusResolver.Decision<Owner>, window: Window?
    ) -> SelectionAuthorization {
        guard owner == app, !awaitingRuleConfirmation else { return .revoked }
        switch decision {
        case .permissionLost: return .revoked
        case .pending: return .pendingFocus
        case .confirmed(let current):
            var check = self
            return check.accept(current, window: window) ? .revoked : .allowed
        }
    }

    mutating func accept(_ newOwner: Owner?, window newWindow: Window?) -> Bool {
        awaitingRuleConfirmation = false
        if owner != newOwner {
            owner = newOwner
            window = newWindow
            return true
        }
        guard let newWindow else { return false }
        defer { window = newWindow }
        return window != nil && window != newWindow
    }
}

/// Focus correction is immediate. Replacing the observer additionally needs
/// a stable independent sample after the close animation has had a chance to
/// deliver its last AX notification. A TIS burst is a single piece of evidence.
struct PanelHealth<Owner: Equatable> {
    private var missed: (panel: Owner, owner: Owner?, verifyAt: TimeInterval)?

    mutating func receivedEvent(from panel: Owner) {
        if missed?.panel == panel { missed = nil }
    }

    mutating func independent(
        previous: Owner?, current: Owner?, now: TimeInterval = ProcessInfo.processInfo.systemUptime,
        isPanel: (Owner) -> Bool
    ) -> Owner? {
        if previous != current {
            missed = nil
            if let panel = [previous, current].compactMap({ $0 }).first(where: isPanel) {
                missed = (panel, current, now + 1)
            }
            return nil
        }
        guard let pending = missed else { return nil }
        guard pending.owner == current else { missed = nil; return nil }
        guard now >= pending.verifyAt else { return nil }
        missed = nil
        return pending.panel
    }
}
