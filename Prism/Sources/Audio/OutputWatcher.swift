import CoreAudio
import Foundation

/// Notices when the speakers aren't the ones the engine was built for any more: another output device, or the same
/// one at another sample rate (AirPods switching to a call).
///
/// Connecting AirPods and the like sends several notifications in a row. This waits for them to settle and speaks up
/// once, or not at all if nothing changed: a rebuild cuts off the song being saved.
final class OutputWatcher {
    struct Output: Equatable {
        var device: AudioObjectID
        var rate: Double

        static var current: Output {
            let device = AudioObjects.defaultOutputDevice
            return Output(device: device, rate: AudioObjects.sampleRate(device))
        }
    }

    var onChange: (() -> Void)?
    private let current: () -> Output
    /// What the engine plays to; nil while there's no engine, when any change is worth a try.
    private var used: Output?
    private var rateListener: AudioListener?
    private var settling: Task<Void, Never>?

    init(current: @escaping () -> Output = { .current }) { self.current = current }

    /// The engine was built for `output` and runs on `device`.
    func use(_ output: Output, on device: AudioObjectID) {
        used = output
        rateListener = AudioObjects.listen(device, kAudioDevicePropertyNominalSampleRate) { [weak self] in
            MainActor.assumeIsolated { self?.changed() }
        }
    }

    /// The engine is gone.
    func release() {
        used = nil
        rateListener = nil
    }

    func changed() {
        settling?.cancel()
        settling = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, used != current() else { return }
            onChange?()
        }
    }
}
