import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ElokoHTTPResult {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public protocol ElokoTransport {
    func exchange(method: String, url: String, headers: [String: String], body: Data?) throws -> ElokoHTTPResult
}

public struct Flag {
    public let key: String
    public let enabled: Bool
    public let value: Any?
    public let reason: String?
    public let variant: String?
    public let configurationVersion: Int
    public let experiment: Experiment?
}

public struct Experiment {
    public let id: String?
    public let variant: String?
    public let inExperiment: Bool
    public let subjectType: String?
}

public struct TrackReceipt {
    public let eventId: String
    public let queued: Bool
    public let reason: String?
}

public struct FlushResult {
    public let flushed: Int
    public let remaining: Int
    public let timedOut: Bool
}

public struct ExperimentView {
    public let flag: Flag
    public let value: Any?
    public let enabled: Bool
    public let variant: String?
    public let experiment: Experiment?
    public let exposure: TrackReceipt
}

public struct Diagnostics {
    public let started: Bool
    public let shuttingDown: Bool
    public let queueSize: Int
    public let accepted: Int
    public let duplicates: Int
    public let rejected: Int
    public let exportSuspended: Bool
    public let lastError: String?
    public let configurationVersion: Int
}

/// Client Apple (iOS, macOS, tvOS, watchOS). La file est en mémoire.
/// `URLSession` est appelé de façon bloquante : appeler hors du thread principal.
public final class ElokoClient {
    public static let sdkName = "eloko-swift"
    public static let sdkVersion = "0.1.0"
    private static let header = "X-Eloko-Sdk-Key"
    private static let maxQueue = 1000
    private static let maxBatchBytes = 256 * 1024

    private let sdkKey: String
    private let apiHost: String
    private let mode: String
    private let ingestHost: String
    private let maxEvents: Int
    private let transport: ElokoTransport
    private let storage: ElokoStorage
    private let connectivity: ElokoConnectivity
    private let defaults: [String: Any]
    private let lock = NSLock()

    private var anonymousId = "$device:\(UUID().uuidString.lowercased())"
    private var userId: String?
    private var traits: [String: Any] = [:]
    private var flags: [String: Flag] = [:]
    private var version = 0
    private var etag: String?
    private var queue: [[String: Any]] = []
    private var sequence = 0
    private let sourceId = "src_\(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12))"
    private var started = false
    private var shuttingDown = false
    private var suspended = false
    private var online = true
    private var stopObserving: (() -> Void)?
    private var generation = 0
    private var exposureSeen = Set<String>()
    private var accepted = 0
    private var duplicates = 0
    private var rejected = 0
    private var lastError: String?
    private var listeners: [( [String: Flag]) -> Void] = []
    private var trackListeners: [UUID: (String) -> Void] = [:]

    public init(
        sdkKey: String,
        apiHost: String,
        mode: String = "server",
        ingestHost: String? = nil,
        maxEvents: Int = 20,
        defaultFlags: [String: Any] = [:],
        transport: ElokoTransport? = nil,
        storage: ElokoStorage? = nil,
        connectivity: ElokoConnectivity? = nil
    ) {
        precondition(!sdkKey.isEmpty, "sdkKey is required")
        precondition(!apiHost.isEmpty, "apiHost is required")
        precondition(mode == "server" || mode == "client", "mode must be server or client")
        self.sdkKey = sdkKey
        self.apiHost = ElokoClient.strip(apiHost)
        self.mode = mode
        self.ingestHost = ElokoClient.resolveIngestHost(apiHost, ingestHost)
        self.maxEvents = maxEvents
        self.defaults = defaultFlags
        self.transport = transport ?? URLSessionTransport()
        self.storage = storage ?? ElokoMemoryStorage()
        self.connectivity = connectivity ?? ElokoAlwaysOnline()
        self.flags = ElokoClient.defaultFlags(defaultFlags)
        self.online = self.connectivity.isOnline
    }

    public static func forServer(serverKey: String, apiHost: String) -> ElokoClient {
        ElokoClient(sdkKey: serverKey, apiHost: apiHost, mode: "server")
    }

    public static func forClient(clientKey: String, apiHost: String) -> ElokoClient {
        ElokoClient(sdkKey: clientKey, apiHost: apiHost, mode: "client")
    }

    public func start() throws {
        lock.lock()
        let stopping = shuttingDown
        let already = started
        lock.unlock()
        if stopping { throw ElokoError.shuttingDown }
        if already { return }
        if let snapshot = try storage.load(), !snapshot.anonymousId.isEmpty {
            lock.lock()
            anonymousId = snapshot.anonymousId
            userId = snapshot.userId
            traits = snapshot.traits
            queue = snapshot.events
            lock.unlock()
        }
        stopObserving = connectivity.observe { [weak self] online in
            self?.setOnline(online)
        }
        try refreshFlags()
        lock.lock()
        started = true
        lock.unlock()
    }

    /// Met à jour la connectivité. Un passage à `true` relance `flush`.
    public func setOnline(_ online: Bool) {
        lock.lock()
        let was = self.online
        self.online = online
        lock.unlock()
        if online && !was {
            _ = try? flush()
        }
    }

    public func shutdown() -> FlushResult {
        stopObserving?()
        stopObserving = nil
        lock.lock()
        shuttingDown = true
        lock.unlock()
        let result = (try? flush(timeout: 5)) ?? FlushResult(flushed: 0, remaining: 0, timedOut: true)
        lock.lock()
        started = false
        lock.unlock()
        return result
    }

    @discardableResult
    public func identify(_ userId: String, traits: [String: Any] = [:]) throws -> TrackReceipt {
        lock.lock()
        var next = self.traits
        for (key, value) in traits { next[key] = value }
        if self.userId == userId && jsonEqual(self.traits, next) {
            lock.unlock()
            return TrackReceipt(eventId: "", queued: false, reason: "IDENTIFY_UNCHANGED")
        }
        self.userId = userId
        self.traits = next
        exposureSeen.removeAll()
        flags = ElokoClient.defaultFlags(defaults)
        etag = nil
        generation += 1
        lock.unlock()
        try refreshFlags()
        return capture(kind: "identify", name: "$identify", properties: traits, eventId: nil)
    }

    public func bindUser(_ userId: String, traits: [String: Any] = [:]) throws {
        lock.lock()
        self.userId = userId
        for (key, value) in traits { self.traits[key] = value }
        exposureSeen.removeAll()
        flags = ElokoClient.defaultFlags(defaults)
        etag = nil
        generation += 1
        let running = started
        lock.unlock()
        persist()
        if running { try refreshFlags() }
    }

    public func setTraits(_ traits: [String: Any]) throws {
        lock.lock()
        for (key, value) in traits { self.traits[key] = value }
        flags = ElokoClient.defaultFlags(defaults)
        etag = nil
        generation += 1
        let running = started
        lock.unlock()
        persist()
        if running { try refreshFlags() }
    }

    public func reset() throws {
        lock.lock()
        anonymousId = "$device:\(UUID().uuidString.lowercased())"
        userId = nil
        traits = [:]
        exposureSeen.removeAll()
        flags = ElokoClient.defaultFlags(defaults)
        etag = nil
        generation += 1
        let running = started
        lock.unlock()
        persist()
        if running { try refreshFlags() }
    }

    @discardableResult
    public func track(_ name: String, properties: [String: Any] = [:]) -> TrackReceipt {
        let receipt = capture(kind: "track", name: name, properties: properties, eventId: nil)
        if receipt.queued {
            lock.lock()
            let current = Array(trackListeners.values)
            lock.unlock()
            current.forEach { $0(name) }
        }
        return receipt
    }

    /// Clé de ciblage courante : l'utilisateur identifié, sinon l'appareil anonyme.
    public var targetingKey: String {
        lock.lock()
        defer { lock.unlock() }
        return userId ?? anonymousId
    }

    /// Traits courants, envoyés au ciblage des questionnaires.
    public func currentTraits() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return traits
    }

    /// Appelé après chaque `track` accepté (utilisé par `ElokoSurveys`). Retourne le désabonnement.
    @discardableResult
    public func addTrackListener(_ listener: @escaping (String) -> Void) -> () -> Void {
        lock.lock()
        let id = UUID()
        trackListeners[id] = listener
        lock.unlock()
        return { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.trackListeners[id] = nil
            self.lock.unlock()
        }
    }

    /// POST JSON vers l'API runtime avec la clé SDK (questionnaires in-app).
    public func runtimePost(_ path: String, body: [String: Any]) throws -> ElokoHTTPResult {
        let data = try JSONSerialization.data(withJSONObject: body)
        return try transport.exchange(
            method: "POST",
            url: apiHost + path,
            headers: [ElokoClient.header: sdkKey, "Content-Type": "application/json"],
            body: data
        )
    }

    @discardableResult
    public func trackExposure(_ key: String, details: [String: Any] = [:]) -> TrackReceipt {
        emitExposure(key: key, details: details, requireExperiment: false)
    }

    @discardableResult
    public func trackExperimentExposure(_ key: String, details: [String: Any] = [:]) -> TrackReceipt {
        let flag = getFlag(key)
        if flag?.experiment?.inExperiment != true || (flag?.experiment?.id ?? "").isEmpty {
            return TrackReceipt(eventId: "", queued: false, reason: "NOT_IN_EXPERIMENT")
        }
        return emitExposure(key: key, details: details, requireExperiment: true)
    }

    public func getExperimentFlag(_ key: String, fallback: Any? = nil, hasFallback: Bool = false) -> ExperimentView {
        let flag = getFlag(key) ?? Flag(key: key, enabled: false, value: nil, reason: nil, variant: nil, configurationVersion: 0, experiment: nil)
        let value = getValue(key, fallback: fallback, hasFallback: hasFallback)
        let exposure: TrackReceipt
        if flag.experiment?.inExperiment == true, let id = flag.experiment?.id, !id.isEmpty {
            exposure = emitExposure(key: key, details: [:], requireExperiment: true)
        } else {
            exposure = TrackReceipt(eventId: "", queued: false, reason: "NOT_IN_EXPERIMENT")
        }
        let variant = (flag.variant?.isEmpty == false ? flag.variant : nil) ?? flag.experiment?.variant
        return ExperimentView(flag: flag, value: value, enabled: flag.enabled, variant: variant, experiment: flag.experiment, exposure: exposure)
    }

    public func hasFeature(_ key: String, fallback: Bool? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let flag = flags[key] { return flag.enabled }
        if let fallback { return fallback }
        guard let value = defaults[key] else { return false }
        if let bool = value as? Bool { return bool }
        return true
    }

    public func getValue(_ key: String, fallback: Any? = nil, hasFallback: Bool = false) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        if let flag = flags[key] {
            return flag.value ?? flag.enabled
        }
        if hasFallback { return fallback }
        return defaults[key]
    }

    public func getFlag(_ key: String) -> Flag? {
        lock.lock()
        defer { lock.unlock() }
        return flags[key]
    }

    public func refreshFlags() throws {
        lock.lock()
        let seenGeneration = generation
        let seenEtag = etag
        var context: [String: Any] = ["anonymousId": anonymousId]
        if let userId { context["userId"] = userId }
        for (key, value) in traits { context[key] = value }
        let payload: [String: Any] = ["targetingKey": userId ?? anonymousId, "context": context]
        let path = mode == "server" ? "/api/v1/runtime/evaluate-all" : "/api/v1/runtime/evaluate-public"
        let url = apiHost + path
        lock.unlock()
        let body = try JSONSerialization.data(withJSONObject: payload)
        var headers = [ElokoClient.header: sdkKey, "Content-Type": "application/json"]
        if let seenEtag { headers["If-None-Match"] = seenEtag }
        let response: ElokoHTTPResult
        do {
            response = try transport.exchange(method: "POST", url: url, headers: headers, body: body)
        } catch {
            fail(error.localizedDescription)
            return
        }
        if response.status == 304 {
            lock.lock()
            if seenGeneration == generation { lastError = nil }
            lock.unlock()
            return
        }
        guard (200..<300).contains(response.status) else {
            fail("Flags HTTP \(response.status)")
            return
        }
        let root = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
        var next: [String: Flag] = [:]
        for item in root["flags"] as? [Any] ?? [] {
            if let raw = item as? [String: Any] {
                let flag = ElokoClient.parseFlag(raw)
                next[flag.key] = flag
            }
        }
        lock.lock()
        if seenGeneration != generation {
            lock.unlock()
            return
        }
        for (key, flag) in ElokoClient.defaultFlags(defaults) where next[key] == nil {
            next[key] = flag
        }
        flags = next
        if let config = root["configurationVersion"] as? NSNumber {
            version = config.intValue
        }
        if let nextEtag = headerValue(response.headers, "etag") { etag = nextEtag }
        lastError = nil
        lock.unlock()
    }

    @discardableResult
    public func flush(timeout: TimeInterval = 5) throws -> FlushResult {
        lock.lock()
        let connected = online
        let waiting = queue.count
        lock.unlock()
        if !connected {
            persist()
            return FlushResult(flushed: 0, remaining: waiting, timedOut: false)
        }
        let deadline = Date().addingTimeInterval(timeout)
        var flushed = 0
        defer { persist() }
        while true {
            if Date() > deadline {
                return FlushResult(flushed: flushed, remaining: queueCount(), timedOut: true)
            }
            lock.lock()
            if suspended || queue.isEmpty {
                let remaining = queue.count
                lock.unlock()
                return FlushResult(flushed: flushed, remaining: remaining, timedOut: false)
            }
            let batch = takeBatchLocked()
            lock.unlock()
            let payload = try JSONSerialization.data(withJSONObject: ["events": batch])
            let response: ElokoHTTPResult
            do {
                response = try transport.exchange(
                    method: "POST",
                    url: ingestHost + "/api/v1/ingest/events",
                    headers: [ElokoClient.header: sdkKey, "Content-Type": "application/json"],
                    body: payload
                )
            } catch {
                requeue(batch)
                fail(error.localizedDescription)
                return FlushResult(flushed: flushed, remaining: queueCount(), timedOut: false)
            }
            if response.status == 401 || response.status == 403 {
                requeue(batch)
                lock.lock()
                suspended = true
                lastError = "Ingest HTTP \(response.status)"
                let remaining = queue.count
                lock.unlock()
                return FlushResult(flushed: flushed, remaining: remaining, timedOut: false)
            }
            if response.status == 202 || (200..<300).contains(response.status) {
                let body = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
                let kept = reconcile(batch, body)
                lock.lock()
                accepted += (body["acceptedIds"] as? [Any])?.count ?? 0
                duplicates += (body["duplicateIds"] as? [Any])?.count ?? 0
                rejected += (body["rejected"] as? [Any])?.count ?? 0
                lastError = nil
                queue.insert(contentsOf: kept, at: 0)
                flushed += batch.count - kept.count
                let stop = !kept.isEmpty
                let remaining = queue.count
                lock.unlock()
                if stop { return FlushResult(flushed: flushed, remaining: remaining, timedOut: false) }
                continue
            }
            requeue(batch)
            fail("Ingest HTTP \(response.status)")
            return FlushResult(flushed: flushed, remaining: queueCount(), timedOut: false)
        }
    }

    public func resume() {
        lock.lock()
        suspended = false
        lock.unlock()
    }

    public func diagnostics() -> Diagnostics {
        lock.lock()
        defer { lock.unlock() }
        return Diagnostics(
            started: started, shuttingDown: shuttingDown, queueSize: queue.count,
            accepted: accepted, duplicates: duplicates, rejected: rejected,
            exportSuspended: suspended, lastError: lastError, configurationVersion: version
        )
    }

    public static func resolveIngestHost(_ apiHost: String, _ ingestHost: String?) -> String {
        if let ingestHost, !ingestHost.trimmingCharacters(in: .whitespaces).isEmpty {
            return strip(ingestHost)
        }
        guard let url = URL(string: strip(apiHost)), url.port == 18080, let host = url.host, let scheme = url.scheme else {
            return strip(apiHost)
        }
        return "\(scheme)://\(host):18081"
    }

    private func capture(kind: String, name: String, properties: [String: Any], eventId: String?) -> TrackReceipt {
        let id = eventId ?? "evt_\(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""))"
        if name.isEmpty { return TrackReceipt(eventId: id, queued: false, reason: "INVALID_EVENT") }
        if (try? JSONSerialization.data(withJSONObject: properties)) == nil && !properties.isEmpty {
            return TrackReceipt(eventId: id, queued: false, reason: "INVALID_EVENT")
        }
        lock.lock()
        if shuttingDown {
            lock.unlock()
            return TrackReceipt(eventId: id, queued: false, reason: "SHUTTING_DOWN")
        }
        if !started {
            lock.unlock()
            return TrackReceipt(eventId: id, queued: false, reason: "NOT_STARTED")
        }
        if queue.count >= ElokoClient.maxQueue {
            lock.unlock()
            return TrackReceipt(eventId: id, queued: false, reason: "QUEUE_FULL")
        }
        sequence += 1
        var event: [String: Any] = [
            "schemaVersion": 1,
            "eventId": id,
            "kind": kind,
            "name": name,
            "occurredAt": ElokoClient.isoNow(),
            "anonymousId": anonymousId,
            "properties": properties,
            "context": ["library": ["name": ElokoClient.sdkName, "version": ElokoClient.sdkVersion]],
            "sdk": ["name": ElokoClient.sdkName, "version": ElokoClient.sdkVersion],
            "sourceInstanceId": sourceId,
            "sequence": sequence,
        ]
        if let userId { event["userId"] = userId }
        queue.append(event)
        lock.unlock()
        persist()
        return TrackReceipt(eventId: id, queued: true, reason: nil)
    }

    private func persist() {
        lock.lock()
        let snapshot = ElokoSnapshot(
            anonymousId: anonymousId,
            userId: userId,
            traits: traits,
            events: queue
        )
        lock.unlock()
        try? storage.save(snapshot)
    }

    private func emitExposure(key: String, details: [String: Any], requireExperiment: Bool) -> TrackReceipt {
        lock.lock()
        let flag = flags[key]
        let experiment = flag?.experiment
        if requireExperiment && (experiment?.inExperiment != true || (experiment?.id ?? "").isEmpty) {
            lock.unlock()
            return TrackReceipt(eventId: "", queued: false, reason: "NOT_IN_EXPERIMENT")
        }
        let identity = userId ?? anonymousId
        let experimentId = experiment?.id ?? ""
        let dedupe = experimentId.isEmpty ? "\(identity):\(key)" : "\(identity):exp:\(experimentId)"
        if exposureSeen.contains(dedupe) {
            lock.unlock()
            return TrackReceipt(eventId: "", queued: false, reason: "DUPLICATE_EXPOSURE")
        }
        exposureSeen.insert(dedupe)
        var variant = experiment?.variant
        if variant == nil || variant?.isEmpty == true { variant = flag?.variant }
        if variant == nil || variant?.isEmpty == true { variant = (flag?.enabled == true) ? "on" : "off" }
        var properties: [String: Any] = [
            "featureKey": key,
            "variant": variant ?? "off",
            "configurationVersion": version != 0 ? version : (flag?.configurationVersion ?? 0),
        ]
        for (name, value) in details { properties[name] = value }
        if !experimentId.isEmpty {
            let subjectType = (experiment?.subjectType?.isEmpty == false) ? experiment!.subjectType! : "USER"
            properties["experimentId"] = experimentId
            properties["subjectType"] = subjectType
            properties["subjectKey"] = ElokoClient.subjectKey(subjectType, traits, userId, anonymousId)
        }
        lock.unlock()
        let receipt = capture(kind: "exposure", name: "$exposure", properties: properties, eventId: UUID().uuidString.lowercased())
        if !receipt.queued {
            lock.lock()
            exposureSeen.remove(dedupe)
            lock.unlock()
        }
        return receipt
    }

    private func takeBatchLocked() -> [[String: Any]] {
        var batch: [[String: Any]] = []
        for event in queue {
            var candidate = batch
            candidate.append(event)
            if !batch.isEmpty, let data = try? JSONSerialization.data(withJSONObject: ["events": candidate]), data.count > ElokoClient.maxBatchBytes {
                break
            }
            batch.append(event)
            if batch.count >= maxEvents { break }
        }
        queue.removeFirst(batch.count)
        return batch
    }

    private func requeue(_ batch: [[String: Any]]) {
        lock.lock()
        queue.insert(contentsOf: batch, at: 0)
        lock.unlock()
    }

    private func fail(_ message: String) {
        lock.lock()
        lastError = message
        lock.unlock()
    }

    private func queueCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return queue.count
    }

    private static func defaultFlags(_ defaults: [String: Any]) -> [String: Flag] {
        var flags: [String: Flag] = [:]
        for (key, value) in defaults {
            if let enabled = value as? Bool {
                flags[key] = Flag(key: key, enabled: enabled, value: nil, reason: nil, variant: nil, configurationVersion: 0, experiment: nil)
            } else {
                flags[key] = Flag(key: key, enabled: true, value: value, reason: nil, variant: nil, configurationVersion: 0, experiment: nil)
            }
        }
        return flags
    }

    private static func parseFlag(_ raw: [String: Any]) -> Flag {
        var experiment: Experiment?
        if let node = raw["experiment"] as? [String: Any] {
            experiment = Experiment(
                id: node["id"] as? String,
                variant: node["variant"] as? String,
                inExperiment: (node["inExperiment"] as? Bool) ?? false,
                subjectType: node["subjectType"] as? String
            )
        }
        let value = raw["value"]
        return Flag(
            key: raw["key"] as? String ?? "",
            enabled: (raw["enabled"] as? Bool) ?? false,
            value: value is NSNull ? nil : value,
            reason: raw["reason"] as? String,
            variant: raw["variant"] as? String,
            configurationVersion: (raw["configurationVersion"] as? NSNumber)?.intValue ?? 0,
            experiment: experiment
        )
    }

    private static func subjectKey(_ subjectType: String, _ traits: [String: Any], _ userId: String?, _ anonymousId: String) -> String {
        func pick(_ keys: String...) -> String? {
            for key in keys {
                if let value = traits[key] as? String {
                    let trimmed = value.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty && trimmed != "null" { return trimmed }
                }
            }
            return nil
        }
        switch subjectType.uppercased() {
        case "ACCOUNT":
            if let value = pick("accountId", "account_id") { return value }
        case "ORGANIZATION":
            if let value = pick("organizationId", "organization_id", "orgId") { return value }
        case "DEVICE":
            if let value = pick("deviceId", "device_id") { return value }
            return anonymousId.replacingOccurrences(of: "$device:", with: "")
        default:
            if let value = pick("userId", "user_id", "anonymousId", "anonymous_id") { return value }
        }
        return userId ?? anonymousId
    }

    private func reconcile(_ batch: [[String: Any]], _ body: [String: Any]) -> [[String: Any]] {
        var confirmed = Set<String>()
        for id in (body["acceptedIds"] as? [String] ?? []) { confirmed.insert(id) }
        for id in (body["duplicateIds"] as? [String] ?? []) { confirmed.insert(id) }
        for item in body["rejected"] as? [[String: Any]] ?? [] {
            if (item["retryable"] as? Bool) != true, let id = item["eventId"] as? String {
                confirmed.insert(id)
            }
        }
        return batch.filter { event in
            guard let id = event["eventId"] as? String else { return true }
            return !confirmed.contains(id)
        }
    }

    private static func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    private static func strip(_ value: String) -> String {
        value.hasSuffix("/") ? String(value.dropLast()) : value
    }

    private func headerValue(_ headers: [String: String], _ name: String) -> String? {
        for (key, value) in headers where key.lowercased() == name.lowercased() {
            return value
        }
        return nil
    }

    private func jsonEqual(_ lhs: [String: Any], _ rhs: [String: Any]) -> Bool {
        let left = try? JSONSerialization.data(withJSONObject: lhs, options: [.sortedKeys])
        let right = try? JSONSerialization.data(withJSONObject: rhs, options: [.sortedKeys])
        return left == right
    }
}

public enum ElokoError: Error {
    case shuttingDown
}

final class URLSessionTransport: ElokoTransport {
    func exchange(method: String, url: String, headers: [String: String], body: Data?) throws -> ElokoHTTPResult {
        guard let target = URL(string: url) else { throw URLError(.badURL) }
        var request = URLRequest(url: target)
        request.httpMethod = method
        request.httpBody = body
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<ElokoHTTPResult, Error>!
        URLSession.shared.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            if let error {
                outcome = .failure(error)
                return
            }
            let http = response as? HTTPURLResponse
            var responseHeaders: [String: String] = [:]
            http?.allHeaderFields.forEach { key, value in
                responseHeaders["\(key)".lowercased()] = "\(value)"
            }
            outcome = .success(ElokoHTTPResult(status: http?.statusCode ?? 0, headers: responseHeaders, body: data ?? Data()))
        }.resume()
        semaphore.wait()
        return try outcome.get()
    }
}
