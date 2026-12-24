import Foundation
import os

/// The only things the app may log: an event name, durations, counts, an error kind and a compose outcome.
/// There is deliberately no string parameter, so a transcript, device name or ID cannot be logged.
public struct Log: Sendable {
    public enum Event: String, Sendable {
        case dictationFinished, composeFinished, reviewFinished, screenRead, fixFinished
    }

    public enum ErrorKind: String, Sendable {
        case audioFailed, modelLoadFailed, micDenied, secureField, cleanupKeyMissing
        case reviewRejected, reviewUnreadable, reviewUnreachable, reviewTimedOut
        case nothingSelected, fixFailed
    }

    private let sink: @Sendable (String) -> Void

    public init(sink: @escaping @Sendable (String) -> Void) { self.sink = sink }

    /// The unified log, so a packaged app's outcomes can be read with `/usr/bin/log show`. Notice level:
    /// info lines are kept in memory only and are gone by the time anyone looks.
    public static let standard = Log { line in
        Logger(subsystem: "com.friday.app", category: "pipeline").notice("\(line, privacy: .public)")
    }

    public func record(
        _ event: Event, durationMs: Int? = nil, count: Int? = nil, error: ErrorKind? = nil,
        outcome: ComposeOutcome? = nil, reason: Faithfulness.Reason? = nil, candidates: Int? = nil, accepted: Int? = nil
    ) {
        var line = "event=\(event.rawValue)"
        if let durationMs { line += " ms=\(durationMs)" }
        if let count { line += " count=\(count)" }
        if let error { line += " error=\(error.rawValue)" }
        if let outcome { line += " outcome=\(outcome.rawValue)" }
        if let reason { line += " reason=\(reason.rawValue)" }
        if let candidates { line += " candidates=\(candidates)" }
        if let accepted { line += " accepted=\(accepted)" }
        sink(line)
    }
}
