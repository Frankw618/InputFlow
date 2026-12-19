import Combine
import CoreGraphics
import Foundation

/// A resize can be an animation, a menu or a real exit. Verify a previously
/// visible nonactivating text panel twice before offering its host to the
/// ordinary focus pipeline. This object never chooses or writes a keyboard.
@MainActor
final class PanelExitObserver<Owner: Equatable, Window: Equatable> {
    typealias Focus = PanelFocus<Window>
    typealias Decision = FocusResolver.Decision<Owner>
    typealias Scan = (Owner, Owner, @escaping (PanelVisibility?) -> Void) -> Void

    private struct Anchor {
        let focus: Focus
        let id: CGWindowID
    }

    private struct Check {
        let source: String
        let began: TimeInterval
        var firstFade: (time: TimeInterval, frame: CGRect)?
    }

    private struct Proof {
        let anchor: Anchor
        let frame: CGRect
        let time: TimeInterval
        var source: String?

        func matches(_ current: Focus) -> Bool {
            !current.frontmost && current.sameWindows(as: anchor.focus) &&
                PanelWindowSnapshot.sameFrame(current.frame, frame)
        }
    }

    /// After settlement, keep only the original window number and two
    /// independent clocks. A read-only probe can protect history without
    /// restarting the interval that filters ambiguous focus reports.
    private struct Echo {
        let windowID: CGWindowID
        let returnedAt: TimeInterval
        var protectHistoryFrom: TimeInterval
    }

    private enum Phase {
        case entering
        case watching(Anchor)
        case checking(Anchor, Check)
        case offered(Proof)
        case returned(Proof)
        case settled(Echo)
    }

    private final class Visit {
        let panel: Owner
        let host: Owner
        var phase = Phase.entering
        init(panel: Owner, host: Owner) {
            self.panel = panel
            self.host = host
        }
    }

    private let now: () -> TimeInterval
    private let schedule: AXObservationRetry.Schedule
    private let focus: @MainActor (Owner, Owner) -> Focus?
    private let liveWindows: (Owner) -> PanelWindowSnapshot?
    private let source: () -> String?
    private let scan: Scan
    private let cancelScan: () -> Void
    private let offer: () -> Void
    private var visit: Visit?
    private var timer: AnyCancellable?
    private var generation: UInt = 0

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         schedule: @escaping AXObservationRetry.Schedule = AXObservationRetry.scheduleOnMain,
         focus: @escaping @MainActor (Owner, Owner) -> Focus?,
         liveWindows: @escaping (Owner) -> PanelWindowSnapshot?, source: @escaping () -> String?,
         scan: @escaping Scan, cancelScan: @escaping () -> Void, offer: @escaping () -> Void) {
        self.now = now
        self.schedule = schedule
        self.focus = focus
        self.liveWindows = liveWindows
        self.source = source
        self.scan = scan
        self.cancelScan = cancelScan
        self.offer = offer
    }

    func enter(_ panel: Owner, over host: Owner) {
        cancel()
        guard panel != host else { return }
        let visit = Visit(panel: panel, host: host)
        self.visit = visit
        scheduleSample(visit, step: 0)
    }

    func keepHost(_ current: Owner?) {
        if let visit, current != visit.host { cancel() }
    }

    func keepRunning(_ panels: Set<Owner>) where Owner: Hashable {
        if let visit, !panels.contains(visit.panel) { cancel() }
    }

    func resized(_ panel: Owner) {
        guard let visit, visit.panel == panel else { return }
        switch visit.phase {
        case let .watching(anchor):
            guard let current = source() else { cancel(); return }
            // A burst shares a single deadline, independent of the focus throttle.
            visit.phase = .checking(anchor, Check(source: current, began: now()))
            scheduleSample(visit, step: 0)
        case .offered, .returned:
            // Even if the process reuses the same AX object, a new animation
            // invalidates the geometry behind a not-yet-executed write.
            invalidate()
        default: break
        }
    }

    func sourceChanged() {
        switch visit?.phase {
        case .checking, .offered, .returned: invalidate()
        default: break
        }
    }

    private func scheduleSample(_ visit: Visit, step: Int) {
        let delays: [TimeInterval]
        switch visit.phase {
        case .entering: delays = [0.16, 0.17, 0.42, 0.35, 0.35]
        case let .checking(anchor, check):
            guard now() - check.began < 0.48 else { visit.phase = .watching(anchor); return }
            delays = [0.13, 0.06, 0.06, 0.09]
        default: return
        }
        guard delays.indices.contains(step) else {
            if case let .checking(anchor, _) = visit.phase { visit.phase = .watching(anchor) }
            else { cancel() }
            return
        }
        generation &+= 1
        let token = generation
        timer = schedule(delays[step]) { [weak self, weak visit] in
            guard let self, let visit, self.visit === visit, self.generation == token else { return }
            self.timer = nil
            let started = self.now()
            self.scan(visit.panel, visit.host) { [weak self, weak visit] result in
                guard let self, let visit, self.visit === visit, self.generation == token else { return }
                if let result, self.now() - started <= 0.08 {
                    if self.sample(visit, result, started: started) { return }
                } else if case .checking(let anchor, var check) = visit.phase {
                    check.firstFade = nil
                    visit.phase = .checking(anchor, check)
                }
                guard self.visit === visit, self.generation == token else { return }
                self.scheduleSample(visit, step: step + 1)
            }
        }
    }

    /// WindowServer and Accessibility samples are paired on the worker. Only
    /// bind AX objects on successful entry and at the final handoff boundary.
    private func sample(_ visit: Visit, _ result: PanelVisibility, started: TimeInterval) -> Bool {
        switch visit.phase {
        case .entering:
            guard result.frontmost, let id = result.windows.visibleWindow(at: result.frame),
                  let current = focus(visit.panel, visit.host), current.frontmost,
                  PanelWindowSnapshot.sameFrame(current.frame, result.frame),
                  now() - started <= 0.08, self.visit === visit else { return false }
            visit.phase = .watching(Anchor(focus: current, id: id))
            return true
        case .checking(let anchor, var check):
            guard source() == check.source else { cancel(); return true }
            let time = now()
            guard !result.frontmost, time - check.began <= 0.48 else {
                visit.phase = .watching(anchor)
                return true
            }
            guard result.windows.hasFaded(anchor.id, at: result.frame) else {
                check.firstFade = nil
                visit.phase = .checking(anchor, check)
                return false
            }
            guard let first = check.firstFade, time - first.time >= 0.04, time - first.time <= 0.18,
                  PanelWindowSnapshot.sameFrame(first.frame, result.frame) else {
                check.firstFade = (time, result.frame)
                visit.phase = .checking(anchor, check)
                return false
            }
            visit.phase = .offered(Proof(anchor: anchor, frame: result.frame, time: started, source: check.source))
            offer()
            if case .offered = visit.phase { cancel() }
            return true
        default: return true
        }
    }

    /// The original owner wins on actual changes. A late AX echo is not a
    /// second visit. Losing early write authority must not create that visit.
    func resolve(_ raw: Decision, accepting: Bool = false, authorizing: Bool = false) -> Decision {
        guard let visit else { return raw }
        if case let .returned(proof) = visit.phase, now() - proof.time >= 0.85 {
            settle(visit, proof)
        }
        guard case let .confirmed(owner) = raw else { return raw }
        if owner == visit.host, case let .returned(proof) = visit.phase { settle(visit, proof) }
        guard owner == visit.panel else { return raw }
        switch visit.phase {
        case let .offered(proof) where accepting:
            guard let current = focus(visit.panel, visit.host), proof.matches(current),
                  liveWindows(visit.panel)?.hasFaded(proof.anchor.id, at: current.frame) == true,
                  let expected = proof.source, source() == expected, now() - proof.time <= 0.08,
                  self.visit === visit, case .offered = visit.phase else { return raw }
            visit.phase = .returned(proof)
            return .confirmed(visit.host)
        case let .returned(proof):
            guard let current = focus(visit.panel, visit.host) else { return .pending }
            if current.frontmost || current.panelWindow != proof.anchor.focus.panelWindow {
                // An authorization check does not publish a new owner.
                // Keep protecting history until the session actually changes.
                settle(visit, proof, reentry: true)
                return raw
            }
            guard proof.matches(current) else { return .pending }
            if authorizing {
                guard let expected = proof.source, now() - proof.time <= 0.08,
                      liveWindows(visit.panel)?.hasFaded(proof.anchor.id, at: current.frame) == true,
                      let actual = source(), now() - proof.time <= 0.08 else {
                    // The normal gate can still finish after real AX handoff.
                    return .pending
                }
                guard expected == actual else { return raw }
            }
            return .confirmed(visit.host)
        case .settled(var echo):
            let recent = now() - echo.returnedAt < 0.85
            if let current = focus(visit.panel, visit.host) {
                if !current.frontmost {
                    let windows = liveWindows(visit.panel)
                    if recent {
                        guard windows?.visibleWindow(at: current.frame) != nil else { return .pending }
                    } else if windows?.hasFaded(echo.windowID, at: current.frame) == true {
                        // Past the grace period, suppress only positive evidence
                        // of the old hidden window. Otherwise use ordinary AX.
                        return .pending
                    }
                }
            } else if recent { return .pending }
            echo.protectHistoryFrom = now()
            visit.phase = .settled(echo)
            return raw
        default: return raw
        }
    }

    private func settle(_ visit: Visit, _ proof: Proof, reentry: Bool = false) {
        visit.phase = .settled(Echo(windowID: proof.anchor.id, returnedAt: proof.time,
                                    protectHistoryFrom: reentry ? now() : proof.time))
    }

    /// During the early handoff a TIS notification can beat a quick re-open's
    /// AX notification. No automatic or manual sample may edit an uncertain host.
    func allowsHistory(for owner: Owner, actualOwner: () -> Decision) -> Bool {
        guard let visit, owner == visit.host else { return true }
        switch visit.phase {
        case .returned: break
        case let .settled(echo) where now() - echo.protectHistoryFrom < 0.85: break
        default: return true
        }
        guard case .confirmed(owner) = actualOwner() else { return false }
        return true
    }

    func invalidate() {
        guard let visit else { return }
        switch visit.phase {
        case .returned(var proof):
            proof.source = nil
            visit.phase = .returned(proof)
        case .settled: break
        default: cancel()
        }
    }

    var returningHost: Owner? {
        guard let visit, case .returned = visit.phase else { return nil }
        return visit.host
    }

    private func stopWork() {
        generation &+= 1
        timer?.cancel()
        timer = nil
        cancelScan()
    }

    func cancel() {
        stopWork()
        visit = nil
    }
}
