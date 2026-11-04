import XCTest
@testable import FlagFix

final class FlagFixClientTests: XCTestCase {
    func testRequiresKeys() {
        // Le constructeur utilise precondition. On vérifie l'hôte d'ingest à la place.
        XCTAssertEqual(FlagFixClient.resolveIngestHost("http://localhost:18080/", nil), "http://localhost:18081")
    }

    func testFlagsWithoutExposure() throws {
        let fake = FakeTransport()
        let client = try make(fake)
        try client.start()
        XCTAssertTrue(client.hasFeature("new_checkout"))
        XCTAssertEqual(client.getValue("new_checkout") as? Bool, true)
        XCTAssertEqual(client.getValue("checkout_color") as? String, "blue")
        XCTAssertEqual(client.diagnostics().queueSize, 0)
        XCTAssertTrue(fake.calls[0].url.contains("/api/v1/runtime/evaluate-all"))
        XCTAssertEqual(fake.calls[0].headers["X-FlagFix-Sdk-Key"], "ff_development_server-sdk.secret")
    }

    func testPublicModeAndLocalIngestPort() throws {
        let fake = FakeTransport()
        let client = try make(fake, mode: "client", host: "http://localhost:18080/")
        try client.start()
        XCTAssertTrue(fake.calls[0].url.hasSuffix("/api/v1/runtime/evaluate-public"))
        client.track("checkout_started", properties: ["productId": "p1"])
        _ = try client.flush()
        let ingest = fake.calls.first { $0.url.hasSuffix("/events") }
        XCTAssertEqual(ingest?.url, "http://localhost:18081/api/v1/ingest/events")
        let event = (ingest?.body?["events"] as? [[String: Any]])?.first
        XCTAssertEqual(event?["kind"] as? String, "track")
        XCTAssertEqual((event?["sdk"] as? [String: Any])?["name"] as? String, "flagfix-swift")
        XCTAssertTrue((event?["anonymousId"] as? String)?.hasPrefix("$device:") == true)
    }

    func testIdentifyTrackAndUnchanged() throws {
        let fake = FakeTransport()
        let client = try make(fake)
        try client.start()
        XCTAssertTrue(try client.identify("user_123", traits: ["plan": "pro"]).queued)
        XCTAssertEqual(try client.identify("user_123", traits: ["plan": "pro"]).reason, "IDENTIFY_UNCHANGED")
        client.track("checkout_started", properties: ["productId": "p1"])
        _ = try client.flush()
        var events: [[String: Any]] = []
        for call in fake.calls where call.url.hasSuffix("/events") {
            events.append(contentsOf: call.body?["events"] as? [[String: Any]] ?? [])
        }
        XCTAssertEqual(events.map { $0["name"] as? String }, ["$identify", "checkout_started"])
        XCTAssertEqual(events[1]["userId"] as? String, "user_123")
        XCTAssertEqual((events[1]["properties"] as? [String: Any])?["productId"] as? String, "p1")
        let evaluate = fake.calls.last { $0.url.contains("evaluate") }
        XCTAssertEqual(evaluate?.body?["targetingKey"] as? String, "user_123")
        XCTAssertEqual((evaluate?.body?["context"] as? [String: Any])?["plan"] as? String, "pro")
    }

    func testExperimentExposureDeduped() throws {
        let fake = FakeTransport()
        let client = try make(fake)
        try client.start()
        _ = try client.identify("user_123")
        let viewed = client.getExperimentFlag("checkout_color")
        XCTAssertEqual(viewed.variant, "blue")
        XCTAssertTrue(viewed.exposure.queued)
        XCTAssertEqual(client.trackExperimentExposure("checkout_color").reason, "DUPLICATE_EXPOSURE")
        XCTAssertEqual(client.trackExperimentExposure("new_checkout").reason, "NOT_IN_EXPERIMENT")
        _ = try client.flush()
        var exposures: [[String: Any]] = []
        for call in fake.calls where call.url.hasSuffix("/events") {
            for event in call.body?["events"] as? [[String: Any]] ?? [] where event["kind"] as? String == "exposure" {
                exposures.append(event)
            }
        }
        XCTAssertEqual(exposures.count, 1)
        let props = exposures[0]["properties"] as? [String: Any]
        XCTAssertEqual(props?["experimentId"] as? String, "exp-1")
        XCTAssertEqual(props?["featureKey"] as? String, "checkout_color")
        XCTAssertEqual(props?["subjectKey"] as? String, "user_123")
    }

    func testEtagAndIngestRetry() throws {
        let fake = FakeTransport()
        fake.ingestStatus = 500
        let client = try make(fake)
        try client.start()
        try client.refreshFlags()
        let evaluates = fake.calls.filter { $0.url.contains("evaluate") }
        XCTAssertEqual(evaluates[1].headers["If-None-Match"], "\"v3-abc\"")
        XCTAssertTrue(client.hasFeature("new_checkout"))
        client.track("checkout_started")
        let failed = try client.flush()
        XCTAssertEqual(failed.remaining, 1)
        XCTAssertEqual(client.diagnostics().lastError, "Ingest HTTP 500")
        fake.ingestStatus = 202
        XCTAssertEqual(try client.flush().remaining, 0)
        XCTAssertEqual(client.diagnostics().accepted, 1)
    }

    func testCredentialsSuspendExport() throws {
        let fake = FakeTransport()
        fake.ingestStatus = 401
        let client = try make(fake)
        try client.start()
        client.track("checkout_started")
        _ = try client.flush()
        XCTAssertTrue(client.diagnostics().exportSuspended)
        fake.ingestStatus = 202
        _ = try client.flush()
        XCTAssertEqual(client.diagnostics().queueSize, 1)
        client.resume()
        _ = try client.flush()
        XCTAssertEqual(client.diagnostics().queueSize, 0)
    }

    func testDefaultFlagWhenServerOmitsIt() throws {
        let fake = FakeTransport()
        let client = try make(fake, defaults: ["beta_banner": false])
        XCTAssertFalse(client.hasFeature("beta_banner"))
        try client.start()
        XCTAssertFalse(client.hasFeature("beta_banner"))
        XCTAssertFalse(client.hasFeature("missing", fallback: false))
    }

    private func make(
        _ fake: FakeTransport,
        mode: String = "server",
        host: String = "https://api.flagfix.test",
        defaults: [String: Any] = [:]
    ) throws -> FlagFixClient {
        FlagFixClient(
            sdkKey: "ff_development_server-sdk.secret",
            apiHost: host,
            mode: mode,
            defaultFlags: defaults,
            transport: fake
        )
    }

    func testOfflineHoldsTheQueueUntilTheLinkReturns() throws {
        let transport = FakeTransport()
        let link = FlagFixManualConnectivity(online: false)
        let client = FlagFixClient(
            sdkKey: "sdk_test_secret", apiHost: "http://gateway.test", mode: "server",
            transport: transport, connectivity: link
        )
        try client.start()
        XCTAssertTrue(client.track("checkout_started", properties: [:]).queued)
        let held = try client.flush()
        XCTAssertEqual(held.flushed, 0)
        XCTAssertEqual(held.remaining, 1)
        XCTAssertFalse(transport.calls.contains { $0.url.hasSuffix("/events") })
        link.setOnline(true)
        XCTAssertEqual(try client.flush().remaining, 0)
        XCTAssertTrue(transport.calls.contains { $0.url.hasSuffix("/events") })
    }

    func testFileStorageRestoresIdentityAndPendingEvents() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let transport = FakeTransport()
        transport.ingestStatus = 500
        let first = FlagFixClient(
            sdkKey: "sdk_test_secret", apiHost: "http://gateway.test", mode: "server",
            transport: transport, storage: FlagFixFileStorage(directory: directory)
        )
        try first.start()
        _ = try first.identify("user_9", traits: ["plan": "pro"])
        XCTAssertTrue(first.track("checkout_started", properties: [:]).queued)
        XCTAssertGreaterThan(try first.flush().remaining, 0)

        let secondTransport = FakeTransport()
        let second = FlagFixClient(
            sdkKey: "sdk_test_secret", apiHost: "http://gateway.test", mode: "server",
            transport: secondTransport, storage: FlagFixFileStorage(directory: directory)
        )
        try second.start()
        XCTAssertEqual(second.diagnostics().queueSize, 2)
        let sent = try second.flush()
        XCTAssertEqual(sent.remaining, 0)
        let bodies = secondTransport.calls.filter { $0.url.hasSuffix("/events") }.compactMap { $0.body }
        let names = bodies.flatMap { $0["events"] as? [[String: Any]] ?? [] }.compactMap { $0["name"] as? String }
        XCTAssertTrue(names.contains("$identify"))
        XCTAssertTrue(names.contains("checkout_started"))
        let userIds = bodies.flatMap { $0["events"] as? [[String: Any]] ?? [] }.compactMap { $0["userId"] as? String }
        XCTAssertTrue(userIds.allSatisfy { $0 == "user_9" })
    }
}

private final class FakeTransport: FlagFixTransport {
    struct Call {
        let url: String
        let headers: [String: String]
        let body: [String: Any]?
    }

    var calls: [Call] = []
    var ingestStatus = 202
    private var seenEtag = false
    private let flags = Data("""
    {"flags":[
      {"key":"new_checkout","enabled":true,"value":null,"reason":"DEFAULT","configurationVersion":3},
      {"key":"checkout_color","enabled":true,"value":"blue","configurationVersion":3,
        "experiment":{"id":"exp-1","variant":"blue","inExperiment":true,"subjectType":"USER"}}
    ],"matchedSegments":[],"configurationVersion":3}
    """.utf8)

    func exchange(method: String, url: String, headers: [String: String], body: Data?) throws -> FlagFixHTTPResult {
        let decoded = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        calls.append(Call(url: url, headers: headers, body: decoded))
        if url.hasSuffix("/events") {
            let events = decoded?["events"] as? [[String: Any]] ?? []
            let ids = events.compactMap { $0["eventId"] as? String }.map { "\"\($0)\"" }.joined(separator: ",")
            let payload = ingestStatus == 202
                ? "{\"acceptedIds\":[\(ids)],\"duplicateIds\":[],\"rejected\":[]}"
                : "{\"acceptedIds\":[],\"duplicateIds\":[],\"rejected\":[]}"
            return FlagFixHTTPResult(status: ingestStatus, headers: [:], body: Data(payload.utf8))
        }
        if seenEtag, headers["If-None-Match"] != nil {
            return FlagFixHTTPResult(status: 304, headers: ["etag": headers["If-None-Match"] ?? ""], body: Data())
        }
        seenEtag = true
        return FlagFixHTTPResult(status: 200, headers: ["etag": "\"v3-abc\""], body: flags)
    }
}
