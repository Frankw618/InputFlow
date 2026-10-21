import AppKit
import AXSwift
import Combine
import CombineExt

extension ApplicationVM {
    static func createWindowAXNotificationPublisher(
        isEnabled: Bool
    ) -> AnyPublisher<NSRunningApplication.WatchAXOutput, Never> {
        guard isEnabled else { return Empty().eraseToAnyPublisher() }
        return NSWorkspace.shared.publisher(for: \.runningApplications)
            .map { $0.filter { NSApplication.isFloatingApp($0.bundleIdentifier) } }
            .removeDuplicates()
            .flatMapLatest { apps in
                Publishers.MergeMany(apps.map {
                    $0.watchAX([.windowCreated, .uiElementDestroyed], [.application, .window])
                })
            }
            .eraseToAnyPublisher()
    }
}
