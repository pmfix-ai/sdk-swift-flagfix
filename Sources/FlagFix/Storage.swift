import Foundation

/// Instantané file + identité. Même rôle que `StorageAdapter` du SDK TypeScript.
public struct FlagFixSnapshot {
    public var anonymousId: String
    public var userId: String?
    public var traits: [String: Any]
    public var events: [[String: Any]]

    public init(
        anonymousId: String,
        userId: String? = nil,
        traits: [String: Any] = [:],
        events: [[String: Any]] = []
    ) {
        self.anonymousId = anonymousId
        self.userId = userId
        self.traits = traits
        self.events = events
    }
}

public protocol FlagFixStorage: AnyObject {
    func load() throws -> FlagFixSnapshot?
    func save(_ snapshot: FlagFixSnapshot) throws
}

public protocol FlagFixConnectivity: AnyObject {
    var isOnline: Bool { get }
    /// Retourne une fermeture qui arrête l’observation.
    func observe(_ listener: @escaping (Bool) -> Void) -> () -> Void
}

public final class FlagFixMemoryStorage: FlagFixStorage {
    private var snapshot: FlagFixSnapshot?
    private let lock = NSLock()

    public init() {}

    public func load() throws -> FlagFixSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    public func save(_ snapshot: FlagFixSnapshot) throws {
        lock.lock()
        defer { lock.unlock() }
        self.snapshot = snapshot
    }
}

public final class FlagFixFileStorage: FlagFixStorage {
    private let fileURL: URL
    private let lock = NSLock()

    public init(directory: URL, filename: String = "flagfix-session.json") {
        self.fileURL = directory.appendingPathComponent(filename)
    }

    public func load() throws -> FlagFixSnapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        let data = try Data(contentsOf: fileURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let traits = root["traits"] as? [String: Any] ?? [:]
        let events = root["events"] as? [[String: Any]] ?? []
        return FlagFixSnapshot(
            anonymousId: root["anonymousId"] as? String ?? "",
            userId: root["userId"] as? String,
            traits: traits,
            events: events
        )
    }

    public func save(_ snapshot: FlagFixSnapshot) throws {
        lock.lock()
        defer { lock.unlock() }
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var root: [String: Any] = [
            "anonymousId": snapshot.anonymousId,
            "traits": snapshot.traits,
            "events": snapshot.events,
        ]
        if let userId = snapshot.userId { root["userId"] = userId }
        let data = try JSONSerialization.data(withJSONObject: root)
        try data.write(to: fileURL, options: .atomic)
    }
}

/// Connecté en permanence. Les plugins iOS et Android remplacent cette implémentation.
public final class FlagFixAlwaysOnline: FlagFixConnectivity {
    public init() {}
    public var isOnline: Bool { true }
    public func observe(_ listener: @escaping (Bool) -> Void) -> () -> Void {
        listener(true)
        return {}
    }
}

/// Connectivité pilotée par l’application ou un plugin (`setOnline`).
public final class FlagFixManualConnectivity: FlagFixConnectivity {
    private let lock = NSLock()
    private var online: Bool
    private var listeners: [(Bool) -> Void] = []

    public init(online: Bool = true) {
        self.online = online
    }

    public var isOnline: Bool {
        lock.lock()
        defer { lock.unlock() }
        return online
    }

    public func setOnline(_ online: Bool) {
        lock.lock()
        self.online = online
        let current = listeners
        lock.unlock()
        current.forEach { $0(online) }
    }

    public func observe(_ listener: @escaping (Bool) -> Void) -> () -> Void {
        lock.lock()
        listeners.append(listener)
        let value = online
        lock.unlock()
        listener(value)
        return { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.listeners.removeAll { $0 as AnyObject === listener as AnyObject }
            self.lock.unlock()
        }
    }
}
