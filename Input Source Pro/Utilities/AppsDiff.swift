import AppKit
import Combine

@MainActor
struct AppsDiff<Application: Hashable> {
    let removed: Set<Application>
    let added: Set<Application>
    let all: Set<Application>

    func diff(_ runningApps: Set<Application>) -> AppsDiff {
        let removedApps = all.subtracting(runningApps)
        let addedApps = runningApps.subtracting(all)

        return AppsDiff(removed: removedApps, added: addedApps, all: runningApps)
    }

    func exitedBundleIDs(bundleIdentifier: (Application) -> String?) -> Set<String> {
        // History belongs to a bundle, so one instance leaving must not erase
        // another surviving instance's history. Newly added instances do not
        // preserve the old session when a restart occurs in one snapshot.
        let survivors = all.subtracting(added)
        let survivingBundleIDs = Set(survivors.compactMap(bundleIdentifier))
        return Set(removed.compactMap(bundleIdentifier)).subtracting(survivingBundleIDs)
    }
}

extension AppsDiff {
    static var empty: AppsDiff { AppsDiff(removed: [], added: [], all: []) }

    static func publisher(
        snapshots: AnyPublisher<[Application], Never>
    ) -> AnyPublisher<AppsDiff, Never> {
        snapshots
            .map(Set.init)
            .scan(Self.empty) { appsDiff, runningApps -> AppsDiff in
                appsDiff.diff(runningApps)
            }
            .eraseToAnyPublisher()
    }
}

extension AppsDiff where Application == NSRunningApplication {
    static func publisher() -> AnyPublisher<AppsDiff, Never> {
        // UI visibility and Accessibility grants do not determine process lifetime.
        // Track the unfiltered application list from the first snapshot.
        publisher(
            snapshots: NSWorkspace.shared.publisher(for: \.runningApplications).eraseToAnyPublisher()
        )
    }
}
