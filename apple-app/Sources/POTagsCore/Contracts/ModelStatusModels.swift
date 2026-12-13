import Foundation

public struct DaemonModelPackStatus: Codable, Sendable, Equatable {
    public let installed: Bool
    public let enabled: Bool
    public let available: Bool
    public let loaded: Bool

    public init(installed: Bool, enabled: Bool, available: Bool, loaded: Bool) {
        self.installed = installed
        self.enabled = enabled
        self.available = available
        self.loaded = loaded
    }
}

public struct DaemonModelsStatus: Codable, Sendable, Equatable {
    public let modelDir: String?
    public let packs: [String: DaemonModelPackStatus]

    enum CodingKeys: String, CodingKey {
        case modelDir = "model_dir"
        case packs
    }

    public init(modelDir: String? = nil, packs: [String: DaemonModelPackStatus] = [:]) {
        self.modelDir = modelDir
        self.packs = packs
    }

    public func status(forKey key: String) -> DaemonModelPackStatus? {
        packs[key]
    }
}
