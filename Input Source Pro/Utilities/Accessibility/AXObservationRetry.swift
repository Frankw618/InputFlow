import ApplicationServices
import Combine
import Foundation

struct AXObservationRegistration {
    let token: AnyCancellable?
    let needsRetry: Bool
    var retryMissing: (() -> Self)?
    var gainedNotification = true

    var isRegistered: Bool { token != nil }

    static var unavailable: Self { Self(token: nil, needsRetry: false) }
    static var retry: Self { Self(token: nil, needsRetry: true) }

    static func connected(_ cancel: @escaping () -> Void = {}) -> Self {
        Self(token: AnyCancellable(cancel), needsRetry: false)
    }

    static func isTransient(_ error: Error) -> Bool {
        guard let error = error as? AXError else { return true }
        return error != .notificationUnsupported && error != .illegalArgument && error != .notImplemented
    }

    func cancel() { token?.cancel() }
}

/// Each failing connection owns at most one cancellable retry. After the setup
/// burst the timer backs off, even when the observer has never sent a callback.
final class AXObservationRetry {
    typealias Schedule = (TimeInterval, @escaping () -> Void) -> AnyCancellable

    private let schedule: Schedule
    private let attempt: () throws -> AXObservationRegistration
    private let completed: (AXObservationRegistration) -> Void
    private let delays: [TimeInterval]
    private var nextDelay = 0
    private var scheduled: AnyCancellable?
    private var registration = AXObservationRegistration.unavailable
    private var generation: UInt = 0
    private var hasStarted = false
    private var isCancelled = false

    var isRegistered: Bool { registration.isRegistered }

    init(
        delays: [TimeInterval] = [0.1, 0.3, 0.8, 5, 15, 60],
        schedule: @escaping Schedule = AXObservationRetry.scheduleOnMain,
        completed: @escaping (AXObservationRegistration) -> Void = { _ in },
        attempt: @escaping () throws -> AXObservationRegistration
    ) {
        self.delays = delays
        self.completed = completed
        self.schedule = schedule
        self.attempt = attempt
    }

    static func scheduleOnMain(after delay: TimeInterval, action: @escaping () -> Void) -> AnyCancellable {
        let work = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return AnyCancellable { work.cancel() }
    }

    func start(afterFailure: Bool = false) {
        guard !hasStarted, !isCancelled else { return }
        hasStarted = true
        if afterFailure { scheduleNext() } else { runAttempt() }
    }

    private func runAttempt() {
        guard !isCancelled else { return }
        generation &+= 1
        let attemptedGeneration = generation
        scheduled?.cancel()
        scheduled = nil

        let result: AXObservationRegistration
        do {
            if let retry = registration.retryMissing {
                result = retry()
            } else {
                registration.cancel()
                registration = .unavailable
                result = try attempt()
            }
        }
        catch { result = AXObservationRegistration(token: nil, needsRetry: AXObservationRegistration.isTransient(error)) }
        guard !isCancelled, generation == attemptedGeneration else {
            result.cancel()
            return
        }
        registration = result
        completed(result)
        if generation == attemptedGeneration && result.needsRetry { scheduleNext() }
    }

    private func scheduleNext() {
        guard !isCancelled, !delays.isEmpty else { return }
        let attemptedGeneration = generation
        let delay = delays[nextDelay]
        nextDelay = min(nextDelay + 1, delays.count - 1)
        scheduled = schedule(delay) { [weak self] in
            guard let self, !self.isCancelled, self.generation == attemptedGeneration else { return }
            self.runAttempt()
        }
    }

    func cancel() {
        isCancelled = true
        generation &+= 1
        scheduled?.cancel()
        scheduled = nil
        registration.cancel()
        registration = .unavailable
    }

    deinit { cancel() }
}

/// Successful notifications stay installed while only transient failures retry.
/// Each additional cleanup token owns at least one new registration, so the
/// ownership chain cannot grow beyond the number of distinct notifications.
enum AXNotificationRegistrations {
    static func register<Notification: Equatable>(
        _ notifications: [Notification],
        add: @escaping (Notification) throws -> Void,
        remove: @escaping (Notification) throws -> Void,
        previous: AnyCancellable? = nil
    ) -> AXObservationRegistration {
        var attempted: [Notification] = []
        var added: [Notification] = []
        var pending: [Notification] = []
        for notification in notifications where !attempted.contains(notification) {
            attempted.append(notification)
            do {
                try add(notification)
                added.append(notification)
            } catch {
                if AXObservationRegistration.isTransient(error) { pending.append(notification) }
            }
        }
        let token = added.isEmpty ? previous : AnyCancellable { [added] in
            previous?.cancel()
            for notification in added { try? remove(notification) }
        }
        var result = AXObservationRegistration(token: token, needsRetry: !pending.isEmpty)
        result.gainedNotification = !added.isEmpty
        if !pending.isEmpty {
            result.retryMissing = { [pending] in
                register(pending, add: add, remove: remove, previous: token)
            }
        }
        return result
    }
}
