import Combine
import Foundation

extension Timer {
    static func interval(seconds: TimeInterval) -> AnyPublisher<Void, Never> {
        Timer.publish(every: seconds, tolerance: seconds * 0.1, on: .main, in: .common)
            .autoconnect()
            .map { _ in () }
            .eraseToAnyPublisher()
    }
}
