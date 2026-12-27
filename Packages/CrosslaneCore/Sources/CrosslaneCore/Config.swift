import Foundation

public enum ConfigError: LocalizedError, Equatable {
    case unsupportedVersion(Int)
    case invalidValue(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            return "Unsupported CrossLane configuration version \(version)."
        case .invalidValue(let value):
            return "Invalid CrossLane configuration: \(value)."
        }
    }
}

/// Versioned, JSON-safe settings shared by the app, extension, and CLI.
public struct Config: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    /// Leaves room for the IPC envelope beneath its 64 KiB message limit.
    public static let maximumEncodedBytes = 48 * 1024
    public static let defaultStickyDomains = [
        "*bank*", "login.*", "accounts.*", "auth.*", "sso.*", "*.paypal.com"
    ]

    public enum Mode: String, Codable, CaseIterable, Hashable, Sendable {
        case balanced
        case preferWiFi
        case preferPhone

        public var displayName: String {
            switch self {
            case .balanced: return "Balanced"
            case .preferWiFi: return "Prefer Wi-Fi"
            case .preferPhone: return "Prefer Phone"
            }
        }
    }

    public var version: Int
    public var mode: Mode
    public var wifiEnabled: Bool
    public var tetherEnabled: Bool
    public var strictSessionSafety: Bool
    public var stickyTTLSeconds: TimeInterval
    public var excludedApps: [String]
    public var excludedDomains: [String]
    public var stickyDomains: [String]
    /// Optional user confirmation from onboarding.  Automatic role detection
    /// remains the default; this is not a hard-coded en5/en0 assumption.
    public var tetherInterfaceName: String?
    public var maxConcurrentFlows: Int
    public var connectTimeoutSeconds: TimeInterval
    public var udpIdleTimeoutSeconds: TimeInterval

    private enum CodingKeys: String, CodingKey {
        case version, mode, wifiEnabled, tetherEnabled, strictSessionSafety
        case stickyTTLSeconds, excludedApps, excludedDomains, stickyDomains
        case tetherInterfaceName, maxConcurrentFlows, connectTimeoutSeconds
        case udpIdleTimeoutSeconds
    }

    public init(
        version: Int = Config.currentVersion,
        mode: Mode = .balanced,
        wifiEnabled: Bool = true,
        tetherEnabled: Bool = true,
        strictSessionSafety: Bool = false,
        stickyTTLSeconds: TimeInterval = 600,
        excludedApps: [String] = [],
        excludedDomains: [String] = [],
        stickyDomains: [String] = Config.defaultStickyDomains,
        tetherInterfaceName: String? = nil,
        maxConcurrentFlows: Int = 2_000,
        connectTimeoutSeconds: TimeInterval = 5,
        udpIdleTimeoutSeconds: TimeInterval = 60
    ) {
        self.version = version
        self.mode = mode
        self.wifiEnabled = wifiEnabled
        self.tetherEnabled = tetherEnabled
        self.strictSessionSafety = strictSessionSafety
        self.stickyTTLSeconds = stickyTTLSeconds
        self.excludedApps = excludedApps
        self.excludedDomains = excludedDomains
        self.stickyDomains = stickyDomains
        self.tetherInterfaceName = tetherInterfaceName
        self.maxConcurrentFlows = maxConcurrentFlows
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.udpIdleTimeoutSeconds = udpIdleTimeoutSeconds
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // decodeIfPresent is intentional: version-0 and early development
        // files did not contain every newly added setting.
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        mode = try container.decodeIfPresent(Mode.self, forKey: .mode) ?? .balanced
        wifiEnabled = try container.decodeIfPresent(Bool.self, forKey: .wifiEnabled) ?? true
        tetherEnabled = try container.decodeIfPresent(Bool.self, forKey: .tetherEnabled) ?? true
        strictSessionSafety = try container.decodeIfPresent(Bool.self, forKey: .strictSessionSafety) ?? false
        stickyTTLSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .stickyTTLSeconds) ?? 600
        excludedApps = try container.decodeIfPresent([String].self, forKey: .excludedApps) ?? []
        excludedDomains = try container.decodeIfPresent([String].self, forKey: .excludedDomains) ?? []
        stickyDomains = try container.decodeIfPresent([String].self, forKey: .stickyDomains) ?? Config.defaultStickyDomains
        tetherInterfaceName = try container.decodeIfPresent(String.self, forKey: .tetherInterfaceName)
        maxConcurrentFlows = try container.decodeIfPresent(Int.self, forKey: .maxConcurrentFlows) ?? 2_000
        connectTimeoutSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .connectTimeoutSeconds) ?? 5
        udpIdleTimeoutSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .udpIdleTimeoutSeconds) ?? 60
    }

    public static func decode(from data: Data) throws -> Config {
        struct VersionProbe: Decodable { let version: Int? }
        let probe = try JSONDecoder().decode(VersionProbe.self, from: data)
        let version = probe.version ?? 0
        guard version >= 0 && version <= Config.currentVersion else {
            throw ConfigError.unsupportedVersion(version)
        }
        let config = try JSONDecoder().decode(Config.self, from: data)
        return try config.migrated(to: Config.currentVersion).validated()
    }

    public func jsonData() throws -> Data {
        try JSONEncoder().encode(validated())
    }

    public func migrated(to targetVersion: Int) -> Config {
        var copy = self
        // Version 0 is the pre-release shape.  All new fields already have
        // backwards-compatible defaults in init(from:).
        copy.version = targetVersion
        return copy
    }

    public func normalized() -> Config {
        var copy = self
        copy.excludedApps = Self.cleanList(excludedApps, lowercase: true)
        copy.excludedDomains = Self.cleanList(excludedDomains, lowercase: true)
        copy.stickyDomains = Self.cleanList(stickyDomains, lowercase: true)
        if let name = tetherInterfaceName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            copy.tetherInterfaceName = name
        } else {
            copy.tetherInterfaceName = nil
        }
        return copy
    }

    public func validated() throws -> Config {
        let copy = normalized()
        guard copy.version == Config.currentVersion else {
            throw ConfigError.unsupportedVersion(copy.version)
        }
        guard copy.stickyTTLSeconds >= 1 && copy.stickyTTLSeconds <= 86_400 else {
            throw ConfigError.invalidValue("stickyTTLSeconds must be between 1 and 86400")
        }
        guard copy.maxConcurrentFlows >= 1 && copy.maxConcurrentFlows <= 10_000 else {
            throw ConfigError.invalidValue("maxConcurrentFlows must be between 1 and 10000")
        }
        guard copy.connectTimeoutSeconds >= 0.1 && copy.connectTimeoutSeconds <= 60 else {
            throw ConfigError.invalidValue("connectTimeoutSeconds must be between 0.1 and 60")
        }
        guard copy.udpIdleTimeoutSeconds >= 1 && copy.udpIdleTimeoutSeconds <= 3_600 else {
            throw ConfigError.invalidValue("udpIdleTimeoutSeconds must be between 1 and 3600")
        }
        guard copy.excludedApps.count <= 500, copy.excludedDomains.count <= 1_000,
              copy.stickyDomains.count <= 1_000 else {
            throw ConfigError.invalidValue("too many exclusion or stickiness entries")
        }
        let encoded = try JSONEncoder().encode(copy)
        guard encoded.count <= Self.maximumEncodedBytes else {
            throw ConfigError.invalidValue("configuration exceeds the 48 KiB IPC-safe size limit")
        }
        return copy
    }

    private static func cleanList(_ values: [String], lowercase: Bool) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values {
            var item = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if lowercase { item = item.lowercased() }
            guard !item.isEmpty, item.count <= 512, seen.insert(item).inserted else { continue }
            result.append(item)
        }
        return result
    }
}
