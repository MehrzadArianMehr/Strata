import Foundation

/// Counts what holds and prints what doesn't.
final class Tally: @unchecked Sendable {
    static let shared = Tally()
    private let lock = NSLock()
    private(set) var passed = 0, failed = 0

    func note(_ name: String, _ holds: Bool, _ detail: String) {
        lock.withLock {
            if holds { passed += 1 } else {
                failed += 1
                print("FAILED: \(name)\(detail.isEmpty ? "" : " (\(detail))")")
            }
        }
    }
}

func expect(_ name: String, _ holds: Bool, _ detail: String = "") { Tally.shared.note(name, holds, detail) }
