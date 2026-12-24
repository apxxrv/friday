import Foundation

/// Turns a stream of frames plus speech probabilities into speech segments while the
/// user is still talking, so each segment can be transcribed before the key is released.
public struct PauseSplitter: Sendable {
    public static let silenceToClose = 0.5
    public static let pad = 0.15
    public static let minSpeech = 0.25
    public static let maxSegment = 14.0
    public static let speechThreshold: Float = 0.5
    public static let onsetThreshold: Float = 0.2
    public static let maxOnset = 0.6

    public struct Segment: Sendable, Equatable {
        public var samples: [Float]
        /// Sample index of the first sample, counted from the start of the clip.
        public var startSample: Int
        public var speechSeconds: Double
        /// Detected speech in clip seconds; the safety net compares it with token timings.
        public var speech: [Range<Double>]

        public var startSeconds: Double { Double(startSample) / Double(Audio.sampleRate) }
    }

    private struct Frame {
        var samples: [Float]
        var start: Int
        var speech: Bool
        var probability: Float
        var energy: Float
    }

    private var frames: [Frame] = []
    private var consumed = 0
    private var open = false

    private static func samples(_ seconds: Double) -> Int { Int(seconds * Double(Audio.sampleRate)) }
    private static var padSamples: Int { samples(pad) }

    public init() {}

    /// Returns the segments this frame closed (usually none).
    public mutating func push(frame: [Float], probability: Float) -> [Segment] {
        let speech = probability >= Self.speechThreshold
        let energy = frame.isEmpty ? 0 : frame.reduce(0) { $0 + $1 * $1 } / Float(frame.count)
        frames.append(Frame(samples: frame, start: consumed, speech: speech, probability: probability, energy: energy))
        consumed += frame.count
        if !open {
            if speech { open = true } else { trimPreRoll() }
            return []
        }
        if trailingSilence() >= Self.samples(Self.silenceToClose) {
            return closeAtLastSpeech()
        }
        if total(frames[...]) > Self.samples(Self.maxSegment) {
            return cutAtQuietest()
        }
        return []
    }

    /// End of audio: flush whatever is open.
    public mutating func finish() -> [Segment] {
        defer { frames = []; open = false }
        return open ? closeAtLastSpeech() : []
    }

    /// The segment closing now would return, once the open segment ends in at least `seconds`
    /// of silence; nil otherwise. Lets its work start before the pause is long enough to close it.
    public func tentative(afterSilence seconds: Double) -> Segment? {
        guard open, trailingSilence() >= Self.samples(seconds) else { return nil }
        var copy = self
        return copy.closeAtLastSpeech().first
    }

    // MARK: - Internals

    private func total(_ slice: ArraySlice<Frame>) -> Int { slice.reduce(0) { $0 + $1.samples.count } }

    private func trailingSilence() -> Int {
        var count = 0
        for frame in frames.reversed() {
            if frame.speech { break }
            count += frame.samples.count
        }
        return count
    }

    /// While idle, keep only the lead-in for the next segment: the pad, plus any run of
    /// "maybe speech" just before it. A soft first word in a noisy room sits under the
    /// speech threshold, and cutting it loses the word.
    private mutating func trimPreRoll() {
        var keepFrom = frames.count
        var soft = 0
        while keepFrom > 0, frames[keepFrom - 1].probability >= Self.onsetThreshold, soft < Self.samples(Self.maxOnset) {
            keepFrom -= 1
            soft += frames[keepFrom].samples.count
        }
        var lead = 0
        while keepFrom > 0, lead < Self.padSamples {
            keepFrom -= 1
            lead += frames[keepFrom].samples.count
        }
        frames.removeFirst(keepFrom)
    }

    private mutating func closeAtLastSpeech() -> [Segment] {
        guard let lastSpeech = frames.lastIndex(where: \.speech) else {
            frames = []; open = false
            return []
        }
        var end = lastSpeech
        var after = 0
        while after < Self.padSamples, end + 1 < frames.count {
            end += 1
            after += frames[end].samples.count
        }
        let segment = makeSegment(frames[...end])
        frames = Array(frames[(end + 1)...])
        open = false
        trimPreRoll()
        return keep(segment)
    }

    /// A segment that hit the cap is cut at the quietest frame in its second half.
    private mutating func cutAtQuietest() -> [Segment] {
        let range = (frames.count / 2) ..< (frames.count - 1)
        guard let cut = range.min(by: { (frames[$0].probability, frames[$0].energy) < (frames[$1].probability, frames[$1].energy) })
        else { return [] }
        let segment = makeSegment(frames[...cut])
        frames = Array(frames[(cut + 1)...])
        open = frames.contains(where: \.speech)
        if !open { trimPreRoll() }
        return keep(segment)
    }

    private func keep(_ segment: Segment) -> [Segment] {
        segment.speechSeconds >= Self.minSpeech ? [segment] : []
    }

    private func makeSegment(_ slice: ArraySlice<Frame>) -> Segment {
        let rate = Double(Audio.sampleRate)
        var speech: [Range<Double>] = []
        var speechSamples = 0
        for frame in slice where frame.speech {
            let lo = Double(frame.start) / rate
            let hi = Double(frame.start + frame.samples.count) / rate
            speechSamples += frame.samples.count
            if let last = speech.last, abs(last.upperBound - lo) < 1e-9 {
                speech[speech.count - 1] = last.lowerBound ..< hi
            } else {
                speech.append(lo ..< hi)
            }
        }
        return Segment(
            samples: slice.flatMap(\.samples), startSample: slice.first?.start ?? 0,
            speechSeconds: Double(speechSamples) / rate, speech: speech
        )
    }
}
