import Accelerate

/// Takes what the speakers play back out of your voice: without headphones, your microphone hears Unsung's mix as well,
/// and the meeting would get it twice.
///
/// Unsung knows exactly what it played, so all that has to be learned is how it sounds by the time the microphone
/// hears it. macOS can do this too, but it turns down everything else on the Mac meanwhile, music included.
nonisolated final class EchoCanceller {
    /// The microphone's and the speakers' sound arrive by different ways, so one may have to wait for the other.
    private static let longestWait = Int(MicrophoneSound.rate / 10)
    /// How long the voice is held back, so that an echo never arrives before the sound it's an echo of.
    private static let headStart = Int(MicrophoneSound.rate / 50)

    /// What the speakers play.
    private let mix: RingBuffer
    private var filter: EchoFilter?
    private var waiting: [Float] = []
    /// Frames of the mix still to leave out.
    private var toSkip = 0
    private var lastWritten: Int

    init(mix: RingBuffer) {
        self.mix = mix
        lastWritten = mix.writePosition
    }

    /// Returns the voice without the echo, a little later than it came in.
    func process(_ voice: UnsafeBufferPointer<Float>) -> [Float] {
        let written = mix.writePosition, isPlaying = written != lastWritten
        lastWritten = written
        if filter == nil {
            mix.discard(upTo: written)
            guard isPlaying else { return Array(voice) }   // Unsung is off
            filter = EchoFilter()
            toSkip = Self.headStart
        }
        waiting += voice
        let skipped = min(toSkip, mix.available)
        mix.consume(skipped)
        toSkip -= skipped

        var cleaned: [Float] = []
        let block = EchoFilter.block
        while toSkip == 0, waiting.count >= block, mix.available >= block, let filter {
            for side in 0..<2 { mix.peek(channel: side, into: filter.played[side] + block, frames: block) }
            mix.consume(block)
            cleaned += filter.process(waiting[..<block])
            waiting.removeFirst(block)
        }
        // Unsung was turned off, or one of the clocks is ahead by now: line them up afresh.
        if waiting.count > Self.longestWait || mix.available > Self.longestWait {
            cleaned += waiting
            waiting = []
            filter = nil
        }
        return cleaned
    }
}

/// Learns how a stereo sound gets from the speakers to the microphone, and subtracts it. It's a Kalman filter for each
/// frequency, so it learns fast while there's only music, and holds still while someone speaks
/// (Enzner and Vary, "Frequency-domain adaptive Kalman filter for acoustic echo control in hands-free telephones").
nonisolated final class EchoFilter {
    static let block = 512
    private static let size = 2 * block
    /// How many blocks an echo can take to die down: 0.2 s in all.
    private static let length = 20
    private static let paths = 2 * length

    /// The last two blocks of each side. The caller fills in the second half.
    let played: [UnsafeMutablePointer<Float>]
    private let spectra: [Spectrum]   // of what was played, both sides of one block together
    private let path: [Spectrum]
    private let doubt: [UnsafeMutablePointer<Float>]   // how wrong `path` may be
    private var newest = 0

    private let fft = vDSP_create_fftsetup(10, FFTRadix(kFFTRadix2))!
    private let sum = Spectrum(), change = Spectrum()
    private let time = UnsafeMutablePointer<Float>.allocate(capacity: size)
    private let power = UnsafeMutablePointer<Float>.allocate(capacity: block)
    private let noise = UnsafeMutablePointer<Float>.allocate(capacity: block)
    private let gain = UnsafeMutablePointer<Float>.allocate(capacity: block)
    private let energy = UnsafeMutablePointer<Float>.allocate(capacity: block)

    private struct Spectrum {
        let real = UnsafeMutablePointer<Float>.allocate(capacity: block)
        let imaginary = UnsafeMutablePointer<Float>.allocate(capacity: block)
        var split: DSPSplitComplex { DSPSplitComplex(realp: real, imagp: imaginary) }
        init() { clear() }
        func clear() {
            real.initialize(repeating: 0, count: block)
            imaginary.initialize(repeating: 0, count: block)
        }
        func deallocate() {
            real.deallocate()
            imaginary.deallocate()
        }
    }

    init() {
        played = (0..<2).map { _ in .allocate(capacity: Self.size) }
        for side in played { side.initialize(repeating: 0, count: Self.size) }
        spectra = (0..<Self.paths).map { _ in Spectrum() }
        path = (0..<Self.paths).map { _ in Spectrum() }
        doubt = (0..<Self.paths).map { _ in .allocate(capacity: Self.block) }
        for doubt in doubt { doubt.initialize(repeating: 1, count: Self.block) }
        noise.initialize(repeating: 0, count: Self.block)
    }

    deinit {
        vDSP_destroy_fftsetup(fft)
        for pointer in played + doubt + [time, power, noise, gain, energy] { pointer.deallocate() }
        for spectrum in spectra + path + [sum, change] { spectrum.deallocate() }
    }

    func process(_ voice: ArraySlice<Float>) -> [Float] {
        let block = Self.block
        newest = (newest + Self.length - 1) % Self.length
        for side in 0..<2 {
            transform(played[side], to: spectra[side * Self.length + newest])
            played[side].update(from: played[side] + block, count: block)
        }

        // What the microphone should hear of it.
        let count = vDSP_Length(block)
        var total = sum.split, step = change.split
        sum.clear()
        for index in 0..<Self.paths {
            var x = spectrum(for: index).split, w = path[index].split
            vDSP_zvma(&x, 1, &w, 1, &total, 1, &total, 1, count)
        }
        transformBack(sum)
        var cleaned = [Float](voice), before: Float = 0, after: Float = 0
        vDSP_svesq(cleaned, 1, &before, count)
        for i in 0..<block { cleaned[i] -= time[block + i] }
        vDSP_svesq(cleaned, 1, &after, count)

        // Whatever is left is either a voice or something still to be learned.
        time.update(repeating: 0, count: block)
        (time + block).update(from: cleaned, count: block)
        transform(time, to: sum)
        vDSP_zvmags(&total, 1, energy, 1, count)
        for k in 0..<block {
            noise[k] = 0.7 * noise[k] + 0.3 * energy[k]
            power[k] = 2 * noise[k] + 1e-6
        }
        for index in 0..<Self.paths {
            var x = spectrum(for: index).split
            vDSP_zvmags(&x, 1, energy, 1, count)
            vDSP_vma(energy, 1, doubt[index], 1, power, 1, power, 1, count)
        }
        var keep: Float = 0.9995   // the path changes slowly: someone moves, or turns the volume up
        var forget = 1 - keep, half: Float = -0.5, one: Float = 1
        for index in 0..<Self.paths {
            var x = spectrum(for: index).split, w = path[index].split
            let doubt = doubt[index]
            vDSP_vdiv(power, 1, doubt, 1, gain, 1, count)
            vDSP_zvcmul(&x, 1, &total, 1, &step, 1, count)
            vDSP_zrvmul(&step, 1, gain, 1, &step, 1, count)
            // What has just been learned makes it that much less doubtful.
            vDSP_zvmags(&x, 1, energy, 1, count)
            vDSP_vmul(energy, 1, gain, 1, energy, 1, count)
            vDSP_vsmsa(energy, 1, &half, &one, energy, 1, count)
            vDSP_vmul(doubt, 1, energy, 1, doubt, 1, count)
            // An echo of one block can't last longer than that: the rest belongs to the next one.
            transformBack(change)
            (time + block).update(repeating: 0, count: block)
            transform(time, to: change)
            vDSP_zvadd(&w, 1, &step, 1, &w, 1, count)
            vDSP_zvmags(&w, 1, energy, 1, count)
            vDSP_vsmsma(doubt, 1, &keep, energy, 1, &forget, doubt, 1, count)
        }
        // Better an echo than something worse.
        return after > before ? Array(voice) : cleaned
    }

    private func spectrum(for index: Int) -> Spectrum {
        spectra[index / Self.length * Self.length + (newest + index) % Self.length]
    }

    /// Leaves out 0 Hz and the very top, which vDSP keeps together in the first place and nobody hears.
    private func transform(_ sound: UnsafeMutablePointer<Float>, to spectrum: Spectrum) {
        var split = spectrum.split
        sound.withMemoryRebound(to: DSPComplex.self, capacity: Self.block) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(Self.block))
        }
        vDSP_fft_zrip(fft, &split, 1, 10, FFTDirection(FFT_FORWARD))
        var half: Float = 0.5
        vDSP_vsmul(spectrum.real, 1, &half, spectrum.real, 1, vDSP_Length(Self.block))
        vDSP_vsmul(spectrum.imaginary, 1, &half, spectrum.imaginary, 1, vDSP_Length(Self.block))
        spectrum.real[0] = 0
        spectrum.imaginary[0] = 0
    }

    /// Into `time`. Uses up `spectrum`.
    private func transformBack(_ spectrum: Spectrum) {
        var split = spectrum.split
        spectrum.real[0] = 0
        spectrum.imaginary[0] = 0
        vDSP_fft_zrip(fft, &split, 1, 10, FFTDirection(FFT_INVERSE))
        time.withMemoryRebound(to: DSPComplex.self, capacity: Self.block) {
            vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(Self.block))
        }
        var scale = 1 / Float(Self.size)
        vDSP_vsmul(time, 1, &scale, time, 1, vDSP_Length(Self.size))
    }
}
