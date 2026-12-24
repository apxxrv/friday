@preconcurrency import CoreML
import FluidAudio
import FridayCore

/// Silero VAD at 32 ms per frame. FluidAudio's `VadManager` only runs the 256 ms
/// model, too coarse for a 500 ms pause and a 150 ms pad, so FluidAudio fetches the
/// 32 ms model from the same repo and this runs it directly.
actor SileroDetector: SpeechDetector {
    nonisolated let frameSamples = 512
    private static let modelFile = "silero-vad-unified-v6.0.0.mlmodelc"
    private static let contextSamples = 64
    private static let stateSize = 128

    private let model: MLModel
    private let input: MLMultiArray
    private let hidden: MLMultiArray
    private let cell: MLMultiArray

    init() async throws {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let models = try await ModelHub.loadModels(.vad, modelNames: [Self.modelFile], directory: directory)
        guard let model = models[Self.modelFile] else { throw VadError.modelLoadingFailed }
        self.model = model
        input = try MLMultiArray(shape: [1, NSNumber(value: 512 + Self.contextSamples)], dataType: .float32)
        hidden = try MLMultiArray(shape: [1, NSNumber(value: Self.stateSize)], dataType: .float32)
        cell = try MLMultiArray(shape: [1, NSNumber(value: Self.stateSize)], dataType: .float32)
        clear()
    }

    func speechProbability(_ frame: [Float]) async throws -> Float {
        let audio = input.dataPointer.assumingMemoryBound(to: Float.self)
        let context = Self.contextSamples
        // The previous frame's tail is the model's left context.
        audio.update(from: audio + frameSamples, count: context)
        let count = min(frame.count, frameSamples)
        frame.withUnsafeBufferPointer { audio.advanced(by: context).update(from: $0.baseAddress!, count: count) }
        if count < frameSamples {
            (audio + context + count).update(repeating: frame.last ?? 0, count: frameSamples - count)
        }
        let output = try await model.prediction(from: MLDictionaryFeatureProvider(dictionary: [
            "audio_input": input, "hidden_state": hidden, "cell_state": cell,
        ]))
        guard let probability = output.featureValue(for: "vad_output")?.multiArrayValue,
              let newHidden = output.featureValue(for: "new_hidden_state")?.multiArrayValue,
              let newCell = output.featureValue(for: "new_cell_state")?.multiArrayValue
        else { throw VadError.modelProcessingFailed("missing output") }
        copy(newHidden, into: hidden)
        copy(newCell, into: cell)
        return probability[0].floatValue
    }

    func reset() async {
        clear()
    }

    private func clear() {
        for array in [input, hidden, cell] {
            array.dataPointer.assumingMemoryBound(to: Float.self).update(repeating: 0, count: array.count)
        }
    }

    private func copy(_ source: MLMultiArray, into target: MLMultiArray) {
        target.dataPointer.assumingMemoryBound(to: Float.self)
            .update(from: source.dataPointer.assumingMemoryBound(to: Float.self), count: target.count)
    }
}
