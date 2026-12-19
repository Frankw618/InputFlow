import AppKit
import Carbon
import Combine
import Foundation

@MainActor
class InputSourceVM: ObservableObject {
    private var subscriptions = Set<AnyCancellable>()

    enum Trigger { case notification, heartbeat }
    private let triggers = PassthroughSubject<Trigger, Never>()
    var focusTriggers: AnyPublisher<Trigger, Never> { triggers.eraseToAnyPublisher() }

    private let inputSourceChangesSubject = PassthroughSubject<Void, Never>()

    let inputSourceChangesPublisher: AnyPublisher<InputSource, Never>

    init() {
        inputSourceChangesPublisher = SourceReconciliationCore.observations(
            tokens: inputSourceChangesSubject.eraseToAnyPublisher(),
            readActual: { InputSource.getCurrentInputSource() },
            observed: { InputSourceDiagnostics.record("inputSource.observed source=\($0.persistentIdentifier)") }
        ).filter { !$0.id.isEmpty }.eraseToAnyPublisher()

        watchSystemNotification()

        // Requests perform selection; they never reset the read-only heartbeat.
        SourceReconciliationCore.connectHeartbeat(
            tokens: Timer.interval(seconds: 1),
            deliver: { [weak self] in
                InputSourceDiagnostics.record("inputSource.trigger reason=poll")
                self?.inputSourceChangesSubject.send(())
                self?.triggers.send(.heartbeat)
            }
        )
        .store(in: &subscriptions)

    }

    @discardableResult
    func select(
        inputSource: InputSource,
        app: NSRunningApplication? = nil,
        expected: InputSource? = nil,
        authorizeSelection: (() -> SelectionAuthorization)? = nil,
        onSelectionAttempt: () -> Void = {}
    ) -> InputSelectionResult {
        InputSourceDiagnostics.record("inputSource.select source=\(inputSource.persistentIdentifier) pid=\(app?.processIdentifier ?? 0)")
        let actual = InputSource.getCurrentInputSource()
        return Self.selectIfNeeded(inputSource, readActual: { actual }, isIdentified: { !$0.id.isEmpty }) { source in
            guard expected == nil || expected == actual else { return .revoked }
            return InputSourceSwitcher.switchToInputSource(
                source, expected: actual, authorizeSelection: authorizeSelection,
                onSelectionAttempt: onSelectionAttempt
            )
        }
    }

    static func selectIfNeeded<Source: Equatable>(
        _ source: Source,
        readActual: () -> Source,
        isIdentified: (Source) -> Bool = { _ in true },
        performSelection: (Source) -> InputSelectionResult
    ) -> InputSelectionResult {
        let actual = readActual()
        guard isIdentified(source), isIdentified(actual) else { return .revoked }
        guard source != actual else { return .unchanged }
        return performSelection(source)
    }

    private func watchSystemNotification() {
        DistributedNotificationCenter.default()
            .publisher(for: Notification.Name(rawValue: kTISNotifySelectedKeyboardInputSourceChanged as String))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                InputSourceDiagnostics.record("inputSource.trigger reason=TIS-notification")
                self?.inputSourceChangesSubject.send(())
                self?.triggers.send(.notification)
            }
            .store(in: &subscriptions)
    }
}
