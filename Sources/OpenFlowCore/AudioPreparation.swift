import Foundation

/// What the recording sounds like, measured on 16 kHz mono samples. Used to drop silent clips before they reach a
/// speech model, which would otherwise invent text ("Thank you.") for silence.
public struct AudioAnalysis: Equatable, Sendable {
    public var duration: TimeInterval
    /// Peak absolute sample value, 0...1.
    public var peak: Float
    /// RMS over speech frames only, 0...1 (0 when no speech was found).
    public var speechRMS: Float
    /// Seconds of audio whose energy rises clearly above the clip's own noise floor.
    public var speechSeconds: TimeInterval
    /// Linear gain that `AudioPreparer.prepare` applied (1 = untouched).
    public var gain: Float

    public init(duration: TimeInterval, peak: Float, speechRMS: Float, speechSeconds: TimeInterval, gain: Float = 1) {
        self.duration = duration
        self.peak = peak
        self.speechRMS = speechRMS
        self.speechSeconds = speechSeconds
        self.gain = gain
    }

    public var speechRatio: Double { duration > 0 ? speechSeconds / duration : 0 }

    /// Nothing that sounds like speech: no model should be asked to transcribe this.
    public var isEffectivelySilent: Bool { peak < AudioPreparer.silencePeak || speechSeconds < AudioPreparer.minimumSpeechSeconds }
}

/// Gain, padding and voice-activity analysis applied to the recording before upload.
public enum AudioPreparer {
    public static let sampleRate = RecordingLimits.sampleRate
    /// 20 ms analysis frames.
    static let frameSize = sampleRate / 50
    /// Peak below this is treated as an unplugged or muted microphone.
    public static let silencePeak: Float = 0.012
    /// Less speech-like audio than this (a tap on the desk, a breath) is treated as silence.
    public static let minimumSpeechSeconds: TimeInterval = 0.12
    /// Silence added around the speech. Speech models drop or garble words that start or end abruptly at the file edge.
    public static let leadPadding: TimeInterval = 0.25
    public static let trailPadding: TimeInterval = 0.4
    /// Gain is only applied to quiet speech, up to this factor, and never lets the peak exceed `peakCeiling`.
    public static let maxGain: Float = 6
    static let targetSpeechRMS: Float = 0.08
    static let peakCeiling: Float = 0.95

    public static func analyze(_ samples: [Int16]) -> AudioAnalysis {
        let duration = WAVEncoder.duration(sampleCount: samples.count, sampleRate: sampleRate)
        guard !samples.isEmpty else { return AudioAnalysis(duration: 0, peak: 0, speechRMS: 0, speechSeconds: 0) }
        var peak: Float = 0
        var frameEnergy: [Float] = []   // mean square per frame
        frameEnergy.reserveCapacity(samples.count / frameSize + 1)
        var index = 0
        while index < samples.count {
            let end = min(samples.count, index + frameSize)
            var sum: Float = 0
            for i in index..<end {
                let v = Float(samples[i]) / 32768
                sum += v * v
                peak = max(peak, abs(v))
            }
            frameEnergy.append(sum / Float(end - index))
            index = end
        }
        // Noise floor: the quiet 10th percentile of the clip's own frames. Speech has to stand clearly above it.
        let sorted = frameEnergy.sorted()
        let floorEnergy = sorted[min(sorted.count - 1, sorted.count / 10)]
        let floorDB = decibels(floorEnergy)
        // Normally 10 dB above that floor. A clip that is almost all speech has a loud "floor", so the threshold never
        // rises above -40 dBFS: anything louder than that is speech-like whatever the floor says.
        let thresholdDB = max(min(floorDB + 10, -40), -55)
        let isSpeech = frameEnergy.map { decibels($0) > thresholdDB }

        // A speech run must last at least three frames (60 ms) so clicks and pops do not count.
        var speechFrames = 0
        var speechEnergySum: Float = 0
        var run: [Int] = []
        func flush() {
            if run.count >= 3 {
                speechFrames += run.count
                for frame in run { speechEnergySum += frameEnergy[frame] }
            }
            run = []
        }
        for (frame, speech) in isSpeech.enumerated() {
            if speech { run.append(frame) } else { flush() }
        }
        flush()
        let speechRMS = speechFrames > 0 ? (speechEnergySum / Float(speechFrames)).squareRoot() : 0
        return AudioAnalysis(
            duration: duration, peak: min(1, peak), speechRMS: speechRMS,
            speechSeconds: TimeInterval(speechFrames * frameSize) / TimeInterval(sampleRate)
        )
    }

    /// Amplifies quiet speech and adds a little silence on both ends. The returned analysis describes the original clip
    /// (with `gain` recording what was applied), so callers can still judge how loud the microphone really is.
    public static func prepare(_ samples: [Int16]) -> (samples: [Int16], analysis: AudioAnalysis) {
        var analysis = analyze(samples)
        guard !samples.isEmpty else { return (samples, analysis) }
        var gain: Float = 1
        if analysis.speechRMS > 0, analysis.speechRMS < targetSpeechRMS, analysis.peak > 0 {
            gain = min(maxGain, targetSpeechRMS / analysis.speechRMS, peakCeiling / analysis.peak)
            gain = max(1, gain)
        }
        analysis.gain = gain
        let lead = Int(leadPadding * Double(sampleRate))
        let trail = Int(trailPadding * Double(sampleRate))
        var output = [Int16](repeating: 0, count: lead)
        output.reserveCapacity(lead + samples.count + trail)
        if gain > 1.01 {
            for sample in samples {
                let scaled = Float(sample) * gain
                output.append(Int16(max(-32768, min(32767, scaled.rounded()))))
            }
        } else {
            output.append(contentsOf: samples)
        }
        output.append(contentsOf: [Int16](repeating: 0, count: trail))
        return (output, analysis)
    }

    private static func decibels(_ meanSquare: Float) -> Float {
        10 * log10(max(meanSquare, 1e-10))
    }
}
