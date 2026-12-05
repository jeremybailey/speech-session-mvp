import Foundation
import SpeechSessionTranscription

/// Thin public wrapper around `WhisperKitTranscriptionService` model-management APIs.
/// Exposed here so app-layer views only need to import `SpeechSessionFeatures`.
public enum WhisperKitModelSetup {
    /// Downloads missing weights and loads the requested compute configuration.
    public static func downloadModel(_ modelName: String, backgroundCompatible: Bool = false) async throws {
        try await WhisperKitTranscriptionService.downloadModel(modelName, backgroundCompatible: backgroundCompatible)
    }

    /// Returns `true` if the model is already cached on-device (no network needed).
    public static func isModelCached(_ modelName: String) async -> Bool {
        await WhisperKitTranscriptionService.isModelCached(modelName)
    }
}
