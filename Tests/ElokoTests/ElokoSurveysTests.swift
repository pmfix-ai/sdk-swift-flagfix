import XCTest
@testable import Eloko

final class ElokoSurveysTests: XCTestCase {
    func testPageMatching() {
        XCTAssertTrue(ElokoSurveys.pageMatches([], nil))
        XCTAssertTrue(ElokoSurveys.pageMatches(["Checkout*"], "checkoutSuccess"))
        XCTAssertFalse(ElokoSurveys.pageMatches(["Checkout"], "CheckoutSuccess"))
        XCTAssertFalse(ElokoSurveys.pageMatches(["/app/*"], nil))
        XCTAssertTrue(ElokoSurveys.pageMatches(["/a.b/*"], "/a.b/c"))
        XCTAssertFalse(ElokoSurveys.pageMatches(["/a.b/*"], "/axb/c"))
    }

    func testEventTriggerSubmitsWithConsentAndContext() throws {
        let fake = SurveyFakeTransport()
        let client = ElokoClient(sdkKey: "sdk_client", apiHost: "https://api.eloko.test", mode: "client", transport: fake)
        try client.start()
        let surveys = ElokoSurveys(client: client, platform: "IOS", locale: "fr", scheduler: ManualScheduler())
        surveys.start()
        var prompts: [SurveyPrompt] = []
        surveys.onSurvey { prompts.append($0) }

        XCTAssertEqual(surveys.refresh().count, 2)
        let eligible = try XCTUnwrap(fake.calls.first { $0.url.hasSuffix("/eligible") })
        XCTAssertEqual(eligible.body?["platform"] as? String, "IOS")
        XCTAssertEqual(eligible.body?["targetingKey"] as? String, client.targetingKey)
        XCTAssertEqual(eligible.headers["X-Eloko-Sdk-Key"], "sdk_client")

        client.track("checkout_done")
        XCTAssertTrue(prompts.isEmpty)
        surveys.setScreen("CheckoutSuccess")
        client.track("checkout_done")
        XCTAssertEqual(prompts.count, 1)
        let prompt = prompts[0]
        XCTAssertEqual(prompt.survey.distributionId, "d-event")

        prompt.shown()
        prompt.shown()
        XCTAssertEqual(fake.calls.filter { $0.url.hasSuffix("/d-event/impressions") }.count, 1)

        XCTAssertThrowsError(try prompt.submit([SurveyAnswer(questionId: "q-why", value: .text("rien"))]))
        let receipt = try prompt.submit(
            [SurveyAnswer(questionId: "q-nps", value: .number(9)), SurveyAnswer(questionId: "q-why", value: .text("  "))],
            consentAccepted: true
        )
        XCTAssertEqual(receipt.receiptId, "r-1")
        let submitted = try XCTUnwrap(fake.calls.last { $0.url.hasSuffix("/d-event/responses") }?.body)
        XCTAssertEqual(submitted["surveyVersion"] as? Int, 2)
        XCTAssertEqual((submitted["answers"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((submitted["consent"] as? [String: Any])?["accepted"] as? Bool, true)
        XCTAssertEqual((submitted["context"] as? [String: Any])?["screen"] as? String, "CheckoutSuccess")

        client.track("checkout_done")
        XCTAssertEqual(prompts.count, 1)
        XCTAssertEqual(surveys.getSurveys().map(\.distributionId), ["d-screen"])
    }

    func testScreenTriggerWaitsForDelayAndDismissIsReported() throws {
        let fake = SurveyFakeTransport()
        let client = ElokoClient(sdkKey: "sdk_client", apiHost: "https://api.eloko.test", mode: "client", transport: fake)
        try client.start()
        let scheduler = ManualScheduler()
        let surveys = ElokoSurveys(client: client, scheduler: scheduler)
        var prompts: [SurveyPrompt] = []
        surveys.onSurvey { prompts.append($0) }
        surveys.refresh()

        surveys.setScreen("Profile")
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertEqual(scheduler.lastDelay, 5)
        scheduler.runAll()
        XCTAssertEqual(prompts.first?.survey.distributionId, "d-screen")

        prompts[0].dismiss()
        let impression = fake.calls.last { $0.url.hasSuffix("/d-screen/impressions") }
        XCTAssertEqual(impression?.body?["kind"] as? String, "DISMISSED")
        XCTAssertNil(surveys.getSurveys().first { $0.distributionId == "d-screen" })
    }

    func testLeavingTheScreenDuringDelayCancelsDisplay() throws {
        let fake = SurveyFakeTransport()
        let client = ElokoClient(sdkKey: "sdk_client", apiHost: "https://api.eloko.test", mode: "client", transport: fake)
        try client.start()
        let scheduler = ManualScheduler()
        let surveys = ElokoSurveys(client: client, scheduler: scheduler)
        var prompts: [SurveyPrompt] = []
        surveys.onSurvey { prompts.append($0) }
        surveys.refresh()
        surveys.setScreen("Profile")
        surveys.setScreen("Home")
        scheduler.runAll()
        XCTAssertTrue(prompts.isEmpty)
        XCTAssertTrue(surveys.show("c-2"))
        XCTAssertEqual(prompts.count, 1)
    }
}

private final class ManualScheduler: SurveyScheduler {
    private var tasks: [() -> Void] = []
    var lastDelay: TimeInterval = -1

    func schedule(after seconds: TimeInterval, _ task: @escaping () -> Void) -> () -> Void {
        lastDelay = seconds
        tasks.append(task)
        return {}
    }

    func runAll() {
        let snapshot = tasks
        tasks = []
        snapshot.forEach { $0() }
    }
}

private final class SurveyFakeTransport: ElokoTransport {
    struct Call {
        let url: String
        let headers: [String: String]
        let body: [String: Any]?
    }

    var calls: [Call] = []
    private let surveys = Data("""
    {"surveys":[
      {"distributionId":"d-event","campaignId":"c-1","surveyVersion":2,"title":"Votre avis",
       "consentRequired":true,"consentPolicyVersion":"v1",
       "questions":[
         {"id":"q-nps","type":"NPS_0_10","label":"Recommanderiez-vous ?","required":true,"scale":{"min":0,"max":10}},
         {"id":"q-why","type":"LONG_TEXT","label":"Pourquoi ?","required":false}
       ],
       "trigger":{"event":"checkout_done","pages":["Checkout*"],"delaySeconds":0},"position":"BOTTOM_SHEET"},
      {"distributionId":"d-screen","campaignId":"c-2","surveyVersion":1,"title":"Profil",
       "consentRequired":false,"questions":[{"id":"q-yes","type":"YES_NO","label":"Utile ?","required":true,
         "choices":[{"id":"yes","label":"Oui"},{"id":"no","label":"Non"}]}],
       "trigger":{"event":null,"pages":["Profile"],"delaySeconds":5},"position":"CENTER"}
    ]}
    """.utf8)

    func exchange(method: String, url: String, headers: [String: String], body: Data?) throws -> ElokoHTTPResult {
        let decoded = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        calls.append(Call(url: url, headers: headers, body: decoded))
        if url.hasSuffix("/surveys/eligible") { return ElokoHTTPResult(status: 200, headers: [:], body: surveys) }
        if url.hasSuffix("/impressions") { return ElokoHTTPResult(status: 202, headers: [:], body: Data()) }
        if url.hasSuffix("/responses") {
            return ElokoHTTPResult(status: 202, headers: [:], body: Data(#"{"receiptId":"r-1","submittedAt":"2026-12-30T10:00:00Z"}"#.utf8))
        }
        return ElokoHTTPResult(status: 200, headers: [:], body: Data(#"{"flags":[],"configurationVersion":1}"#.utf8))
    }
}
