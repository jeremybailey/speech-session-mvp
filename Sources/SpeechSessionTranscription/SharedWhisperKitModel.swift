import Foundation
import WhisperKit

/// Share model preparation across Settings, imports and recordings. Retain one loaded
/// model and serialize decoding, because WhisperKit keeps mutable state per invocation.
actor SharedWhisperKitModel {
    static let shared = SharedWhisperKitModel()
    private var preparations: [String: Task<WhisperKit, Error>] = [:]
    private let loadedModels = NSCache<NSString, WhisperKit>()
    private var decoderTail: Task<Void, Never>?
    private let prepare: @Sendable (String, Bool) async throws -> WhisperKit

    init(prepare: @escaping @Sendable (String, Bool) async throws -> WhisperKit = { name, backgroundCompatible in
        // The iOS pilot has the Background Inference entitlement for the Neural
        // Engine. Use the CPU for mel spectrograms so it needs no GPU entitlement.
        let compute = backgroundCompatible ? ModelComputeOptions(melCompute: .cpuOnly) : ModelComputeOptions()
        if let folder = localModelFolder(name),
           let model = try? await WhisperKit(model: name, modelFolder: folder.path, computeOptions: compute,
                                             prewarm: false, load: true, download: false) {
            return model
        }
        return try await WhisperKit(model: name, computeOptions: compute, prewarm: false, load: true, download: true)
    }) {
        self.prepare = prepare
        loadedModels.countLimit = 1
    }

    nonisolated static func localModelFolder(_ name: String, documents: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first) -> URL? {
        guard let documents, !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
        let folder = documents.appendingPathComponent("huggingface/models/argmaxinc/whisperkit-coreml", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
        let files = FileManager.default
        for component in ["MelSpectrogram", "AudioEncoder", "TextDecoder"] {
            let present = ["mlmodelc", "mlpackage"].contains { ext in
                var directory: ObjCBool = false
                return files.fileExists(atPath: folder.appendingPathComponent(component + "." + ext).path, isDirectory: &directory)
                    && directory.boolValue
            }
            guard present else { return nil }
        }
        return folder
    }

    func load(_ name: String, backgroundCompatible: Bool = false) async throws -> WhisperKit {
        let key = (backgroundCompatible ? "background:" : "standard:") + name
        if let loaded = loadedModels.object(forKey: key as NSString) { return loaded }
        if let existing = preparations[key] {
            do { return try await existing.value }
            catch { throw ModelPreparationError.unavailable }
        }
        let prepare = self.prepare
        let task = Task { try await prepare(name, backgroundCompatible) }
        preparations[key] = task
        do {
            let model = try await task.value
            loadedModels.setObject(model, forKey: key as NSString)
            preparations[key] = nil
            return model
        } catch {
            preparations[key] = nil
            throw ModelPreparationError.unavailable
        }
    }

    func useDecoder<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let preceding = decoderTail
        let task = Task {
            await preceding?.value
            try Task.checkCancellation()
            return try await operation()
        }
        decoderTail = Task { _ = await task.result }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private enum ModelPreparationError: LocalizedError {
        case unavailable
        var errorDescription: String? {
            "The on-device transcription model could not be prepared. Check your connection and available storage, then download the model again in Settings."
        }
    }
}
