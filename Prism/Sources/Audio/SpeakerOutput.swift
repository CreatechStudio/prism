import AVFoundation
import CoreAudio
import Foundation

/// What the engine runs on: a tap that also plays (`ProcessTap`), or just the speakers (`SpeakerOutput`).
nonisolated protocol AudioIO: AnyObject {
    var sampleRate: Double { get }
    var outputDeviceName: String { get }
    var outputDeviceID: AudioObjectID { get }
    /// The device the IO callback runs on.
    var deviceID: AudioObjectID { get }
    func start(_ render: @escaping ProcessTap.Render) throws
    func stop()
}

extension ProcessTap: AudioIO {}

/// Plays to the current output device without listening to anything, for local files. Always runs at the
/// model's 44.1 kHz; Core Audio converts to the device's rate.
nonisolated final class SpeakerOutput: AudioIO, @unchecked Sendable {
    let sampleRate = 44_100.0
    let outputDeviceID = AudioObjects.defaultOutputDevice
    let outputDeviceName: String
    var deviceID: AudioObjectID { outputDeviceID }
    private let engine = AVAudioEngine()

    init() { outputDeviceName = AudioObjects.name(outputDeviceID) ?? String(localized: "Output") }

    func start(_ render: @escaping ProcessTap.Render) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!
        let source = AVAudioSourceNode(format: format) { _, _, frames, output in
            render(nil, 1, output, Int(frames))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        try engine.start()
    }

    func stop() { engine.stop() }
}
