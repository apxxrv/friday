import Foundation

// The boundary between the pure pipeline (FridayCore) and the Mac-specific parts
// (the `friday` target). All audio crossing it is 16 kHz mono Float32.

public enum Audio {
    public static let sampleRate = 16_000
}

extension Duration {
    public var ms: Int {
        Int(components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000)
    }
}

public struct Token: Sendable, Equatable {
    public var text: String
    /// Seconds from the start of the samples that were transcribed.
    public var start: Double
    public var end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

public struct Transcript: Sendable, Equatable {
    public var text: String
    /// Token timings feed the safety net that spots speech no token covers.
    public var tokens: [Token]

    public init(text: String, tokens: [Token]) {
        self.text = text
        self.tokens = tokens
    }
}

public protocol Transcriber: Sendable {
    /// Silence returns an empty transcript rather than throwing.
    func transcribe(_ samples: [Float]) async throws -> Transcript
}

public protocol SpeechDetector: Sendable {
    /// Samples per frame the model expects.
    var frameSamples: Int { get }
    /// Probability (0...1) that the frame holds speech. Frames arrive in order.
    func speechProbability(_ frame: [Float]) async throws -> Float
    /// Clears model state between dictations.
    func reset() async
}

public enum InsertOutcome: Sendable, Equatable {
    case inserted
    case typed
    /// Neither path worked; the text is on the clipboard and the user must be told.
    case clipboard
}

public protocol TextInserter: Sendable {
    /// Called at key-down: remembers the focused element so text lands where the
    /// user started, even if focus moves. False means refuse to record (password field).
    func captureTarget() async -> Bool
    /// Delivers the text exactly once.
    func insert(_ text: String) async -> InsertOutcome
}
