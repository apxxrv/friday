import AppKit
import FluidAudio
import FridayCore
import os

private let log = Logger(subsystem: "com.friday.app", category: "parakeet")

enum SpeechModelState: Equatable, Sendable {
    /// The download's fraction, or nil while there is nothing to download.
    case loading(Double?)
    case ready, failed
}

/// Offline Parakeet, one instance for the whole app: the model is hundreds of MB
/// and the Neural Engine runs one transcription at a time anyway.
actor ParakeetTranscriber: Transcriber {
    /// v3 (multilingual) beat English-only v2 on recorded English clips once rules and cleanup ran
    /// (10.0% vs 11.9% word error), though v2's raw output was better. FRIDAY_ASR_MODEL=v2 switches.
    static let version: AsrModelVersion =
        ProcessInfo.processInfo.environment["FRIDAY_ASR_MODEL"] == "v2" ? .v2 : .v3

    private var manager: AsrManager?
    private var loading: Task<AsrManager, Error>?
    /// Calls run one after another; AsrManager reuses buffers between predictions.
    private var queue: Task<Void, Never> = Task {}
    private var lastUse = ContinuousClock.now
    private var keepWarm: Task<Void, Never>?

    private static let idleBeforePrewarm: Duration = .seconds(180)

    /// Concurrent callers share one load; a failed load is retried on the next call.
    func load(progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await prepared(progress: progress)
    }

    func transcribe(_ samples: [Float]) async throws -> Transcript {
        let manager = try await prepared()
        lastUse = .now
        return try await serialized {
            let minimum = ASRConstants.minimumRequiredSamples(forSampleRate: Audio.sampleRate)
            let input = samples.count >= minimum
                ? samples
                : samples + [Float](repeating: 0, count: minimum - samples.count)
            var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            let result = try await manager.transcribe(input, decoderState: &state)
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return Transcript(text: "", tokens: []) }
            let tokens = (result.tokenTimings ?? []).map {
                Token(text: $0.token, start: $0.startTime, end: $0.endTime)
            }
            return Transcript(text: text, tokens: tokens)
        }
    }

    /// One silent second through the full model, so the first real dictation after
    /// launch, wake, or a long idle does not pay the Neural Engine's cold start.
    func prewarm() async {
        let start = ContinuousClock.now
        do {
            _ = try await transcribe([Float](repeating: 0, count: Audio.sampleRate))
            log.info("prewarm \((ContinuousClock.now - start).ms, privacy: .public) ms")
        } catch {
            log.error("prewarm failed: \(String(describing: type(of: error)), privacy: .public)")
        }
    }

    /// Prewarms now, after every wake, and after ~3 minutes without a transcription.
    func startKeepingWarm() {
        guard keepWarm == nil else { return }
        let wakes = NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification)
        keepWarm = Task { [weak self] in
            await self?.prewarm()
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await _ in wakes.map({ _ in () }) { await self?.prewarm() }
                }
                group.addTask {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(30))
                        guard let self else { return }
                        if await self.idle() { await self.prewarm() }
                    }
                }
            }
        }
    }

    private func idle() -> Bool {
        ContinuousClock.now - lastUse >= Self.idleBeforePrewarm
    }

    private func prepared(progress: (@Sendable (Double) -> Void)? = nil) async throws -> AsrManager {
        if let manager { return manager }
        if let loading { return try await loading.value }
        let task = Task {
            let start = ContinuousClock.now
            // FluidAudio counts the download as the first half and compiling as the rest.
            let handler: ProgressHandler = {
                if case .downloading(_, let files) = $0.phase, files > 0 { progress?(min($0.fractionCompleted * 2, 1)) }
            }
            let models = try await AsrModels.downloadAndLoad(version: Self.version, progressHandler: handler)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            log.info("model loaded in \((ContinuousClock.now - start).ms, privacy: .public) ms")
            return manager
        }
        loading = task
        do {
            let ready = try await task.value
            manager = ready
            loading = nil
            return ready
        } catch {
            loading = nil
            throw error
        }
    }

    private func serialized<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = queue
        let job = Task {
            await previous.value
            return try await work()
        }
        queue = Task { _ = try? await job.value }
        return try await job.value
    }
}
