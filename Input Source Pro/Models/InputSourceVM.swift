import AppKit
import Carbon
import Combine
import Foundation
import CombineExt

@MainActor
class InputSourceVM: ObservableObject {
    private var cancelBag = CancelBag()

    private let inputSourceChangesSubject = PassthroughSubject<Void, Never>()

    let inputSourceChangesPublisher: AnyPublisher<InputSource, Never>

    init() {
        inputSourceChangesPublisher = SourceReconciliationCore.observations(
            tokens: inputSourceChangesSubject.eraseToAnyPublisher(),
            readActual: { InputSource.getCurrentInputSource() },
            observed: { InputSourceDiagnostics.record("inputSource.observed source=\($0.persistentIdentifier)") }
        )

        watchSystemNotification()

        // Requests perform selection; they never reset the read-only heartbeat.
        SourceReconciliationCore.connectHeartbeat(
            tokens: Timer.interval(seconds: 1).map { _ in () }.eraseToAnyPublisher(),
            deliver: { [weak self] in
                InputSourceDiagnostics.record("inputSource.trigger reason=poll")
                self?.inputSourceChangesSubject.send(())
            }
        )
        .store(in: cancelBag)

    }

    @discardableResult
    func select(
        inputSource: InputSource,
        app: NSRunningApplication? = nil,
        authorizeSelection: (() -> Bool)? = nil,
        onSelectionAttempt: () -> Void = {}
    ) -> Bool {
        InputSourceDiagnostics.record("inputSource.select source=\(inputSource.persistentIdentifier) pid=\(app?.processIdentifier ?? 0)")
        if let authorizeSelection {
            // A late-completion correction must still be authorized after the
            // native target is resolved. A rejected correction is not an attempt.
            return Self.selectIfNeeded(
                inputSource,
                readActual: { InputSource.getCurrentInputSource() },
                performSelection: {
                    $0.select(authorizeSelection: authorizeSelection, onSelectionAttempt: onSelectionAttempt)
                }
            )
        }
        return Self.selectIfNeeded(
            inputSource,
            readActual: { InputSource.getCurrentInputSource() },
            performSelection: { $0.select() },
            onSelectionAttempt: onSelectionAttempt
        )
    }

    static func selectIfNeeded<Source: Equatable>(
        _ source: Source,
        readActual: () -> Source,
        performSelection: (Source) -> Bool,
        onSelectionAttempt: () -> Void = {}
    ) -> Bool {
        // Always inspect the system, not the coordinator's optimistic state:
        // the user may have manually changed sources since the last event.
        guard source != readActual() else { return true }
        onSelectionAttempt()
        return performSelection(source)
    }

    private func watchSystemNotification() {
        DistributedNotificationCenter.default()
            .publisher(for: Notification.Name(rawValue: kTISNotifySelectedKeyboardInputSourceChanged as String))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                InputSourceDiagnostics.record("inputSource.trigger reason=TIS-notification")
                self?.inputSourceChangesSubject.send(())
            }
            .store(in: cancelBag)
    }
}
