import Foundation

/// Runs a blocking call into the Rust core away from the main thread.
func inBackground<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result(catching: work))
        }
    }
}

final class SyncProgress: SyncObserver, @unchecked Sendable {
    private let report: @Sendable (UInt32, UInt32) -> Void

    init(_ report: @escaping @Sendable (UInt32, UInt32) -> Void) {
        self.report = report
    }

    func progress(events: UInt32, bytesLeft: UInt32) {
        report(events, bytesLeft)
    }
}

final class HeartbeatListener: LiveHeartRateObserver, @unchecked Sendable {
    private let onBeat: @Sendable (Int, Heartbeat) -> Void

    init(_ onBeat: @escaping @Sendable (Int, Heartbeat) -> Void) {
        self.onBeat = onBeat
    }

    func beat(bpm: UInt16, intervalMs: UInt16) {
        onBeat(Int(bpm), Heartbeat(atMs: Date.now.ms, intervalMs: Double(intervalMs)))
    }
}

extension Date {
    init(ms: Int64) {
        self.init(timeIntervalSince1970: Double(ms) / 1000)
    }

    var ms: Int64 { Int64(timeIntervalSince1970 * 1000) }
}

extension Night: Identifiable {
    var start: Date { Date(ms: startMs) }
    var end: Date { Date(ms: endMs) }
}

extension Sample {
    var start: Date { Date(ms: startMs) }
    var end: Date { Date(ms: endMs) }
}
