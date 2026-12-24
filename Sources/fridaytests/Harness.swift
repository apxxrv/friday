import Foundation

actor Checks {
    private(set) var count = 0
    private(set) var failures: [String] = []

    func record(_ ok: Bool, _ name: String) {
        count += 1
        if !ok { failures.append(name); print("FAIL: \(name)") }
    }
}

let checks = Checks()

func check(_ ok: Bool, _ name: String) async { await checks.record(ok, name) }

func check<T: Equatable>(_ actual: T, _ expected: T, _ name: String) async {
    let ok = actual == expected
    await checks.record(ok, ok ? name : "\(name): got \(actual), expected \(expected)")
}
