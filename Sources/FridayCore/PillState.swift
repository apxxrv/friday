import Foundation

/// Everything the pill can say, one short line each.
public enum PillMessage: Sendable, Hashable {
    case clipboard, micDenied, accessibilityMissing, secureField, audioFailed, slow, nothingSelected, fixFailed
    case modelLoadFailed

    public var text: String {
        switch self {
        case .clipboard: "Copied. Press ⌘V to paste."
        case .micDenied: "Friday needs microphone access."
        case .accessibilityMissing: "Turn on Accessibility for Friday."
        case .secureField: "Not recording in password fields."
        case .audioFailed: "Couldn't start the microphone."
        case .modelLoadFailed: "Couldn't load the speech model. Retrying."
        case .slow: "Taking longer than usual."
        case .nothingSelected: "Select some text, then double-tap Fn."
        case .fixFailed: "Couldn't fix that. Your text is unchanged."
        }
    }

    /// The clipboard message asks the user to do something, so it stays up longer.
    public var duration: Duration {
        self == .clipboard ? .seconds(4) : .milliseconds(2500)
    }
}

public enum PillState: Sendable, Hashable {
    case idle, listening, working
    case message(PillMessage)
}

/// The single source of truth for what the pill shows. Pure: the app feeds it events
/// and runs the one timer it asks for, so the pipeline never depends on the UI.
public struct PillMachine: Sendable {
    public enum Event: Sendable, Equatable {
        /// `dictation` names the hold, so a result from an older one can be told apart.
        case holdBegan(dictation: Int)
        case holdEnded
        /// A double tap of Fn started fixing the selected text; `dictation` names it like a hold.
        case fixBegan(dictation: Int)
        case inserted(InsertOutcome, dictation: Int)
        case nothingInserted(dictation: Int)
        case failed(PillMessage, dictation: Int)
        /// Not tied to a dictation, such as a missing permission at launch.
        case notice(PillMessage)
        case timeout(revision: Int)
        case messageExpired(revision: Int)
    }

    public static let giveUpAfter: Duration = .seconds(8)

    public private(set) var state: PillState = .idle
    /// Bumped on every state change. Timer events carry it, so one scheduled for an
    /// earlier state does nothing.
    public private(set) var revision = 0
    private var dictation: Int?

    public init() {}

    /// The one timer the current state needs. Idle and listening need none.
    public var timer: (after: Duration, event: Event)? {
        switch state {
        case .idle, .listening: nil
        case .working: (Self.giveUpAfter, .timeout(revision: revision))
        case .message(let message): (message.duration, .messageExpired(revision: revision))
        }
    }

    public mutating func handle(_ event: Event) {
        switch event {
        case .holdBegan(let id):
            dictation = id
            move(to: .listening)
        case .holdEnded:
            if state == .listening { move(to: .working) }
        case .fixBegan(let id):
            dictation = id
            move(to: .working)
        case .inserted(.clipboard, let id):
            if id == dictation { move(to: .message(.clipboard)) }
        case .inserted(_, let id), .nothingInserted(let id):
            // A result that lands after the give-up message also clears that message.
            if id == dictation, state == .working || state == .message(.slow) { move(to: .idle) }
        case .failed(let message, let id):
            if id == dictation { move(to: .message(message)) }
        case .notice(let message):
            move(to: .message(message))
        case .timeout(let scheduled):
            if scheduled == revision, state == .working { move(to: .message(.slow)) }
        case .messageExpired(let scheduled):
            if scheduled == revision, case .message = state { move(to: .idle) }
        }
    }

    private mutating func move(to next: PillState) {
        state = next
        revision += 1
    }
}
