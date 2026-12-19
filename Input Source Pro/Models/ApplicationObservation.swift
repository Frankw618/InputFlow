import Combine
import CombineExt
import Foundation

/// The observation pipeline is shared with injected, pure-value tests. A fresh
/// configuration cancels old observers and immediately seeds the current app.
@MainActor
enum ApplicationObservation {
    static func updates<Configuration: Equatable, Event, Application: Equatable, Context>(
        configurations: AnyPublisher<Configuration, Never>,
        events: @escaping (Configuration) -> AnyPublisher<Event, Never>,
        currentApplication: @escaping (Configuration, Event?) -> Application?,
        refreshExisting: ((Application) -> Void)? = nil,
        observe: @escaping (Application, Configuration) -> AnyPublisher<Context, Never>
    ) -> AnyPublisher<Context?, Never> {
        configurations.removeDuplicates()
            .flatMapLatest { configuration in
                events(configuration)
                    .map(Optional.some)
                    .prepend(nil)
                    .map { currentApplication(configuration, $0) }
                    .removeDuplicates { previous, current in
                        guard let current, previous == current, let refreshExisting else { return false }
                        refreshExisting(current)
                        return true
                    }
                    .flatMapLatest { app -> AnyPublisher<Context?, Never> in
                        guard let app else { return Just(nil).eraseToAnyPublisher() }
                        return observe(app, configuration).map(Optional.some).eraseToAnyPublisher()
                    }
            }
            .eraseToAnyPublisher()
    }

    static func independentChanges(
        triggers: AnyPublisher<InputSourceVM.Trigger, Never>, enabled: AnyPublisher<Bool, Never>
    ) -> AnyPublisher<InputSourceVM.Trigger, Never> {
        enabled.removeDuplicates()
            .flatMapLatest { eligible -> AnyPublisher<InputSourceVM.Trigger, Never> in
                guard eligible else { return Empty().eraseToAnyPublisher() }
                return coalescedChanges(triggers)
            }
            .eraseToAnyPublisher()
    }

    static func contexts<Context>(
        observations: AnyPublisher<Context?, Never>,
        forcedRefreshes: AnyPublisher<Context?, Never>,
        recordLatest: @escaping (Context?) -> Void = { _ in },
        sameContext: @escaping (Context, Context) -> Bool
    ) -> AnyPublisher<Context?, Never> {
        Publishers.Merge(
            observations.map { ContextSample(value: $0, isForced: false) },
            forcedRefreshes.map { ContextSample(value: $0, isForced: true) }
        )
            // The menu and final focus check need the latest verified metadata
            // even when the same address-bar session must not switch again.
            .handleEvents(receiveOutput: { recordLatest($0.value) })
            .removeDuplicates(by: { previous, current in
                // Rule changes must reapply even an unchanged URL, and must
                // update the baseline used by subsequent Accessibility samples.
                guard !current.isForced else { return false }
                switch (previous.value, current.value) {
                case (nil, nil): return true
                case let (previous?, current?): return sameContext(previous, current)
                default: return false
                }
            })
            .map(\.value)
            .eraseToAnyPublisher()
    }

    static func browserChanges<Application>(
        _ observations: AnyPublisher<(application: Application, isInitial: Bool), Never>,
        retaining owner: AnyObject? = nil
    ) -> AnyPublisher<Application, Never> {
        AnyPublisher.create { observer in
            // One upstream subscription makes cancellation reach the AX session.
            // Initial/recovery snapshots stay immediate; only real event bursts
            // are coalesced. Do not split the upstream through multicast.
            let changes = PassthroughSubject<Application, Never>()
            let coalesced = coalescedChanges(changes.eraseToAnyPublisher())
                .sink { observer.send($0) }
            let connection = observations.sink { sample in
                if sample.isInitial {
                    observer.send(sample.application)
                } else {
                    changes.send(sample.application)
                }
            }
            return AnyCancellable {
                // AX startup is deferred and uses weak application references.
                // Keep the temporary NSRunningApplication alive before the
                // first snapshot, throughout retries, and until cancellation.
                withExtendedLifetime(owner) {
                    connection.cancel()
                    coalesced.cancel()
                }
            }
        }
    }

    private struct ContextSample<Context> {
        let value: Context?
        let isForced: Bool
    }

    /// Keep the last event in a burst without delaying forever while a browser
    /// continuously updates its title. Cancellation discards pending old tabs.
    static func coalescedChanges<Event>(
        _ events: AnyPublisher<Event, Never>
    ) -> AnyPublisher<Event, Never> {
        events.throttle(for: .milliseconds(40), scheduler: RunLoop.main, latest: true)
            .eraseToAnyPublisher()
    }
}
