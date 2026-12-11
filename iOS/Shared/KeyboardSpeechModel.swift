import Foundation

enum KeyboardSpeechModel: String, CaseIterable, Codable, Hashable, Sendable {
    case redux
    case v3

    var displayName: String {
        switch self {
        case .redux: "Parakeet Redux"
        case .v3: "Parakeet v3"
        }
    }

    var modelID: String {
        switch self {
        case .redux: "parakeet-redux-coreml"
        case .v3: "parakeet-tdt-0.6b-v3-coreml"
        }
    }

    var repository: String { "FluidInference/\(modelID)" }

    var revision: String {
        switch self {
        case .redux: "8c5ef97a29cd120dc76b354b3f22b7fec3b486f9"
        case .v3: "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe"
        }
    }

    var manifestResource: String {
        switch self {
        case .redux: "ReduxModelManifest"
        case .v3: "ParakeetV3ModelManifest"
        }
    }

    var storageFolder: String {
        switch self {
        case .redux: "ParakeetRedux"
        case .v3: "ParakeetV3"
        }
    }

    var downloadBytes: Int64 {
        switch self {
        case .redux: 220_462_264
        case .v3: 483_105_645
        }
    }

    var sourceURL: URL { URL(string: "https://huggingface.co/\(repository)/tree/\(revision)")! }
}
