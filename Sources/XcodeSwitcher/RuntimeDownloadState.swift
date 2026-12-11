import Combine
import Foundation

enum RuntimeOperationKind: Sendable {
    case download
    case export
    case archive
    case extract
    case importRuntime
}

/// Runtime operation progress changes on every line of `xcodebuild` output, so it
/// lives in its own observable object instead of republishing the whole view
/// model and invalidating every view that reads it.
@MainActor
final class RuntimeOperationState: ObservableObject {
    @Published private(set) var operation: RuntimeOperationKind?
    @Published private(set) var progress = ""

    var isBusy: Bool { operation != nil }

    func begin(_ operation: RuntimeOperationKind, message: String) {
        self.operation = operation
        progress = message
    }

    func change(to operation: RuntimeOperationKind, message: String) {
        self.operation = operation
        progress = message
    }

    func update(_ message: String) {
        progress = message
    }

    func finish(_ message: String) {
        operation = nil
        progress = message
    }
}
