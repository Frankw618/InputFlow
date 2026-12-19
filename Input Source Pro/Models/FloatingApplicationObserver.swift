import AppKit
import AXSwift
import Combine
import CombineExt

/// One ownership boundary per running instance. Dropping a different panel or
/// reordering the workspace snapshot must not cancel an in-progress handoff.
@MainActor
final class FloatingApplicationObserver<Application: Hashable> {
    enum Change {
        case membership
        case registration(Application)
        case event(Application, AXNotification)
        case check(Application, AXNotification, final: Bool)
    }

    private final class Connection {
        var token: AnyCancellable?
        var check: AnyCancellable?
        var generation: UInt = 0

        func cancelCheck() {
            generation &+= 1
            check?.cancel()
            check = nil
        }

        func cancel() {
            cancelCheck()
            token?.cancel()
            token = nil
        }
    }

    typealias Observe = (Application, [AXNotification]) -> AnyPublisher<AXNotification?, Never>
    private let observe: Observe
    private let send: (Change) -> Void
    private let settled: (Application, AXNotification) -> Bool
    private let schedule: AXObservationRetry.Schedule
    private let resized: (Application) -> Void
    private var connections: [Application: Connection] = [:]
    private var seeded = false

    init(
        observe: @escaping Observe,
        settled: @escaping (Application, AXNotification) -> Bool,
        schedule: @escaping AXObservationRetry.Schedule = AXObservationRetry.scheduleOnMain,
        resized: @escaping (Application) -> Void = { _ in },
        send: @escaping (Change) -> Void
    ) {
        self.observe = observe
        self.settled = settled
        self.schedule = schedule
        self.send = send
        self.resized = resized
    }

    func update(_ applications: [Application]) {
        let active = Set(applications)
        let changed = active != Set(connections.keys)
        for key in connections.keys.filter({ !active.contains($0) }) {
            connections.removeValue(forKey: key)?.cancel()
        }
        for app in applications where connections[app] == nil { connect(app) }
        if seeded && changed { send(.membership) }
        seeded = true
    }

    func repair(_ app: Application) {
        guard let old = connections.removeValue(forKey: app) else { return }
        old.cancel()
        connect(app)
    }

    private func connect(_ app: Application) {
        let connection = Connection()
        connections[app] = connection
        let source = observe(app, [.windowCreated, .uiElementDestroyed, .focusedWindowChanged,
                                   .mainWindowChanged, .focusedUIElementChanged, .windowResized])
        let real = PassthroughSubject<AXNotification, Never>()
        let changes = ApplicationObservation.coalescedChanges(real.eraseToAnyPublisher())
            .sink { [weak self, weak connection] notification in
                guard let self, let connection, self.connections[app] === connection else { return }
                connection.cancelCheck()
                self.send(.event(app, notification))
                self.followUp(app, connection, notification, step: 0)
            }
        let upstream = source.sink { [weak self, weak connection] notification in
            guard let self, let connection, self.connections[app] === connection else { return }
            // Resize is a hint, never an activation. Keeping it out of the
            // focus throttle also prevents a resize burst hiding a real edge.
            if notification == .windowResized { self.resized(app) }
            else if let notification { real.send(notification) }
            else { self.send(.registration(app)) }
        }
        connection.token = AnyCancellable {
            upstream.cancel()
            changes.cancel()
        }
    }

    private func followUp(_ app: Application, _ connection: Connection, _ notification: AXNotification, step: Int) {
        // Relative intervals produce samples at 80, 200 and 400 ms.
        let delays: [TimeInterval] = [0.08, 0.12, 0.20]
        guard connections[app] === connection, step < delays.count, !settled(app, notification) else { return }
        let generation = connection.generation
        connection.check = schedule(delays[step]) { [weak self, weak connection] in
            guard let self, let connection, connection.generation == generation,
                  self.connections[app] === connection else { return }
            connection.check = nil
            self.send(.check(app, notification, final: step == delays.count - 1))
            if generation == connection.generation {
                self.followUp(app, connection, notification, step: step + 1)
            }
        }
    }

    func cancel() {
        let active = connections
        connections.removeAll()
        active.values.forEach { $0.cancel() }
    }
}

extension ApplicationObservation {
    static func floatingWindowChanges<Application: Hashable>(
        applications: AnyPublisher<[Application], Never>,
        bundleIdentifier: @escaping (Application) -> String?,
        repairs: AnyPublisher<Application, Never> = Empty().eraseToAnyPublisher(),
        settled: @escaping (Application, AXNotification) -> Bool = { _, _ in false },
        resized: @escaping (Application) -> Void = { _ in },
        observe: @escaping FloatingApplicationObserver<Application>.Observe
    ) -> AnyPublisher<FloatingApplicationObserver<Application>.Change, Never> {
        AnyPublisher.create { observer in
            let sessions = FloatingApplicationObserver(
                observe: observe, settled: settled, resized: resized, send: { observer.send($0) }
            )
            let membership = applications.sink { apps in
                sessions.update(apps.filter { NSApplication.isFloatingApp(bundleIdentifier($0)) })
            }
            let health = repairs.sink { sessions.repair($0) }
            return AnyCancellable {
                membership.cancel()
                health.cancel()
                sessions.cancel()
            }
        }
    }
}
