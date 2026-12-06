import Foundation

public enum AudioRecordingError: LocalizedError, Equatable {
    case unsupportedPlatform
    case engineStartFailed
    case inputUnavailable

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "Recording is only supported on iOS."
        case .engineStartFailed:
            return "Could not start audio capture. Please try again."
        case .inputUnavailable:
            return "The microphone isn’t ready. Check your audio input and try recording again."
        }
    }
}
