import AppKit
import Carbon
import Combine
import Foundation
import CombineExt

@MainActor
class InputSourceVM: ObservableObject {
    private var cancelBag = CancelBag()

    private let selectInputSourceSubject = PassthroughSubject<InputSource, Never>()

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
        selectInputSourceSubject
            .sink { $0.select() }
            .store(in: cancelBag)

        SourceReconciliationCore.connectHeartbeat(
            tokens: Timer.interval(seconds: 1).map { _ in () }.eraseToAnyPublisher(),
            deliver: { [weak self] in
                InputSourceDiagnostics.record("inputSource.trigger reason=poll")
                self?.inputSourceChangesSubject.send(())
            }
        )
        .store(in: cancelBag)

    }

    func select(inputSource: InputSource, app: NSRunningApplication? = nil) {
        InputSourceDiagnostics.record("inputSource.select source=\(inputSource.persistentIdentifier) pid=\(app?.processIdentifier ?? 0)")
        selectInputSourceSubject.send(inputSource)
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
