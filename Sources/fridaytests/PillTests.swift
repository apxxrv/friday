import Foundation
import FridayCore

private func machine(_ events: PillMachine.Event...) -> PillMachine {
    var m = PillMachine()
    for event in events { m.handle(event) }
    return m
}

func pillTests() async {
    // The normal loop, and idle asking for no timer at all.
    do {
        var m = PillMachine()
        await check(m.state, .idle, "pill starts idle")
        await check(m.timer == nil, "idle has no timer")
        m.handle(.holdBegan(dictation: 1))
        await check(m.state, .listening, "hold begins listening")
        await check(m.timer == nil, "listening has no timer")
        m.handle(.holdEnded)
        await check(m.state, .working, "release starts working")
        m.handle(.inserted(.inserted, dictation: 1))
        await check(m.state, .idle, "inserted text returns to idle")
        await check(machine(.holdBegan(dictation: 1), .holdEnded, .inserted(.typed, dictation: 1)).state, .idle,
                    "typed text returns to idle")
        await check(machine(.holdBegan(dictation: 1), .holdEnded, .nothingInserted(dictation: 1)).state, .idle,
                    "nothing heard collapses with no message")
        // A double tap's first press can start a tiny dictation; its empty result must not end the fix.
        m = machine(.holdBegan(dictation: 1), .holdEnded, .fixBegan(dictation: 2), .nothingInserted(dictation: 1))
        await check(m.state, .working, "the first tap's empty dictation leaves the fix working")
        m.handle(.inserted(.inserted, dictation: 2))
        await check(m.state, .idle, "a fixed selection returns to idle")
        await check(machine(.fixBegan(dictation: 1), .failed(.nothingSelected, dictation: 1)).state,
                    .message(.nothingSelected), "no selection is announced")
    }

    // Messages: the clipboard fallback, failures, and their expiry.
    do {
        var m = machine(.holdBegan(dictation: 1), .holdEnded, .inserted(.clipboard, dictation: 1))
        await check(m.state, .message(.clipboard), "clipboard fallback is announced")
        await check(m.timer?.after, .seconds(4), "clipboard message stays longer")
        if let timer = m.timer { m.handle(timer.event) }
        await check(m.state, .idle, "message expires to idle")

        m = machine(.holdBegan(dictation: 1), .failed(.secureField, dictation: 1))
        await check(m.state, .message(.secureField), "password field refusal shows while still holding")
        await check(m.timer?.after, .milliseconds(2500), "other messages last 2.5 s")
        m.handle(.holdEnded)
        await check(m.state, .message(.secureField), "release does not replace a message")

        await check(machine(.notice(.micDenied)).state, .message(.micDenied), "launch notice shows from idle")
    }

    // Rapid re-hold goes straight to listening and orphans the older dictation.
    do {
        var m = machine(.holdBegan(dictation: 1), .holdEnded, .holdBegan(dictation: 2))
        await check(m.state, .listening, "re-hold while working listens")
        m.handle(.inserted(.inserted, dictation: 1))
        await check(m.state, .listening, "older result does not end the new hold")
        m.handle(.inserted(.clipboard, dictation: 1))
        m.handle(.failed(.audioFailed, dictation: 1))
        await check(m.state, .listening, "older clipboard and failure are ignored too")
        m.handle(.holdEnded)
        m.handle(.nothingInserted(dictation: 1))
        await check(m.state, .working, "older result does not end the new work")
        m.handle(.inserted(.inserted, dictation: 2))
        await check(m.state, .idle, "current result ends it")

        m = machine(.holdBegan(dictation: 1), .holdEnded, .inserted(.clipboard, dictation: 1), .holdBegan(dictation: 2))
        await check(m.state, .listening, "re-hold while a message shows listens")
    }

    // Working gives up after 8 s; the text can still land afterwards.
    do {
        var m = machine(.holdBegan(dictation: 1), .holdEnded)
        await check(m.timer?.after, .seconds(8), "working gives up after 8 s")
        guard let giveUp = m.timer?.event else { return await check(false, "working has a timer") }
        m.handle(giveUp)
        await check(m.state, .message(.slow), "give-up shows a message")
        m.handle(.inserted(.inserted, dictation: 1))
        await check(m.state, .idle, "late result clears the give-up message")

        m = machine(.holdBegan(dictation: 1), .holdEnded)
        m.handle(giveUp)
        m.handle(.inserted(.clipboard, dictation: 1))
        await check(m.state, .message(.clipboard), "late clipboard fallback is still announced")
    }

    // Timers scheduled for an earlier state do nothing.
    do {
        var m = machine(.holdBegan(dictation: 1), .holdEnded)
        guard let oldGiveUp = m.timer?.event else { return await check(false, "working has a timer") }
        m.handle(.holdBegan(dictation: 2))
        m.handle(.holdEnded)
        m.handle(oldGiveUp)
        await check(m.state, .working, "give-up from an older dictation is ignored")

        m = machine(.notice(.micDenied))
        guard let oldExpiry = m.timer?.event else { return await check(false, "message has a timer") }
        m.handle(.notice(.accessibilityMissing))
        m.handle(oldExpiry)
        await check(m.state, .message(.accessibilityMissing), "expiry of a replaced message is ignored")
    }
}
