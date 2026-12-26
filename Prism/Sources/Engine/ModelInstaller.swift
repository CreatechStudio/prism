import Foundation

/// First run: where the stem model download has got to, and about how long it has left.
nonisolated struct InstallProgress: Equatable, Sendable {
    enum Step: Equatable { case downloading, checking, preparing }
    private(set) var step = Step.downloading
    private(set) var received: Int64 = 0
    private(set) var total = ModelLocation.downloadBytes
    /// Smoothed estimate, once there's enough to go on.
    private(set) var secondsLeft: Double?
    var fraction: Double { total > 0 ? min(1, Double(received) / Double(total)) : 0 }

    private var started: Date
    private var sampled: Date?
    private var bytesPerSecond: Double?

    init(started: Date = Date()) { self.started = started }

    mutating func record(_ report: ModelLocation.Step, at now: Date = Date()) {
        switch report {
        case .checking: step = .checking; received = total; secondsLeft = nil
        case .preparing: step = .preparing; received = total; secondsLeft = nil
        case .downloading(let bytes, let expected):
            if step != .downloading {
                // Either a late update from the download that just finished, or a retry starting over.
                guard bytes < received else { return }
                step = .downloading
            }
            if bytes < received {
                // Starting over (a retry): the old speed no longer applies.
                secondsLeft = nil
                sampled = nil
                bytesPerSecond = nil
                started = now
            }
            if let sampled {
                let dt = now.timeIntervalSince(sampled)
                guard dt >= 0.25 || bytes >= expected else { return }   // a few updates a second is plenty
                // A slow average keeps the estimate from jumping with every burst of the connection.
                let instant = Double(bytes - received) / dt
                bytesPerSecond = bytesPerSecond.map { $0 * 0.94 + instant * 0.06 } ?? instant   // about a 4 s average
            }
            sampled = now
            received = bytes
            total = expected
            if let rate = bytesPerSecond, rate > 0, now.timeIntervalSince(started) > 2 {
                secondsLeft = Double(max(0, expected - bytes)) / rate
            }
        }
    }
}

/// Runs the first-run download. One at a time: starting or cancelling silences the one before.
final class ModelInstaller {
    private var task: Task<Void, Never>?
    /// Counts download attempts, so one that was cancelled can't act on the next one's behalf.
    private var generation = 0
    private var progress = InstallProgress()

    func start(report: @escaping @MainActor (InstallProgress) -> Void, finished: @escaping ((any Error)?) -> Void) {
        cancel()
        let current = generation
        progress = InstallProgress()
        report(progress)
        task = Task {
            do {
                try await ModelLocation.install { step in
                    Task { @MainActor in
                        guard current == self.generation else { return }
                        self.progress.record(step)
                        report(self.progress)
                    }
                }
                end(current) { finished(nil) }
            } catch {
                end(current) { finished(error) }
            }
        }
    }

    /// Progress is reported on its own way here, and mustn't arrive after the end.
    private func end(_ current: Int, _ finish: () -> Void) {
        guard current == generation else { return }
        generation += 1
        finish()
    }

    func cancel() {
        generation += 1
        task?.cancel()
        task = nil
    }
}
