import Foundation

// Questionnaires in-app Eloko, contrat `/api/v1/runtime/surveys` (le même pour tous les SDK).
// Le serveur décide du ciblage et de la pression ; le SDK choisit le moment : écran, `track`, délai.

public struct SurveyChoice: Equatable {
    public let id: String
    public let label: String
}

public struct SurveyScale: Equatable {
    public let min: Int
    public let max: Int
    public let minLabel: String?
    public let maxLabel: String?
}

public struct SurveyQuestion: Equatable {
    public let id: String
    public let type: String
    public let label: String
    public let required: Bool
    public let choices: [SurveyChoice]
    public let scale: SurveyScale?
}

public struct SurveyTrigger: Equatable {
    public let event: String?
    public let pages: [String]
    public let delaySeconds: Int
}

public struct InAppSurvey: Equatable {
    public let distributionId: String
    public let campaignId: String
    public let surveyVersion: Int
    public let title: String
    public let description: String?
    public let consentRequired: Bool
    public let consentPolicyVersion: String?
    public let questions: [SurveyQuestion]
    public let trigger: SurveyTrigger
    public let position: String
}

/// Valeur d'une réponse : texte, nombre, booléen ou liste d'identifiants de choix.
public enum SurveyAnswerValue: Equatable {
    case text(String)
    case number(Int)
    case bool(Bool)
    case choices([String])

    var isEmpty: Bool {
        switch self {
        case .text(let value): return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .choices(let value): return value.isEmpty
        default: return false
        }
    }

    var json: Any {
        switch self {
        case .text(let value): return value
        case .number(let value): return value
        case .bool(let value): return value
        case .choices(let value): return value
        }
    }
}

public struct SurveyAnswer: Equatable {
    public let questionId: String
    public let value: SurveyAnswerValue

    public init(questionId: String, value: SurveyAnswerValue) {
        self.questionId = questionId
        self.value = value
    }
}

public struct SurveyReceipt: Equatable {
    public let receiptId: String
    public let submittedAt: String
}

public enum SurveyError: Error, Equatable {
    case missingRequired([String])
    case http(Int)
}

/// Questionnaire à afficher, remis au rendu (vue SwiftUI Eloko ou interface de l'application).
public final class SurveyPrompt {
    public let survey: InAppSurvey
    private weak var engine: ElokoSurveys?
    private let submissionId = UUID().uuidString.lowercased()
    private let lock = NSLock()
    private var shownSent = false
    private var closed = false

    init(survey: InAppSurvey, engine: ElokoSurveys) {
        self.survey = survey
        self.engine = engine
    }

    /// À appeler quand le questionnaire est réellement visible (compte un affichage).
    public func shown() {
        lock.lock()
        if shownSent || closed { lock.unlock(); return }
        shownSent = true
        lock.unlock()
        engine?.impression(self, kind: "SHOWN")
    }

    public func dismiss() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        lock.unlock()
        engine?.finish(self)
        engine?.impression(self, kind: "DISMISSED")
    }

    /// Bloquant (réseau) : ne pas appeler sur le thread principal.
    @discardableResult
    public func submit(_ answers: [SurveyAnswer], consentAccepted: Bool = false) throws -> SurveyReceipt {
        guard let engine else { throw SurveyError.http(0) }
        let receipt = try engine.submit(self, answers: answers, consentAccepted: consentAccepted, submissionId: submissionId)
        lock.lock()
        closed = true
        lock.unlock()
        engine.finish(self)
        return receipt
    }
}

/// Planification des délais d'affichage. Remplaçable en test.
public protocol SurveyScheduler {
    func schedule(after seconds: TimeInterval, _ task: @escaping () -> Void) -> () -> Void
}

public struct DispatchSurveyScheduler: SurveyScheduler {
    public init() {}
    public func schedule(after seconds: TimeInterval, _ task: @escaping () -> Void) -> () -> Void {
        let item = DispatchWorkItem(block: task)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: item)
        return { item.cancel() }
    }
}

/// Moteur headless. `refresh` et `submit` sont bloquants. Les écouteurs `onSurvey` sont appelés
/// sur le thread qui a déclenché : le rendu doit repasser sur le thread principal.
public final class ElokoSurveys {
    private let client: ElokoClient
    private let platform: String
    private let locale: String?
    private let scheduler: SurveyScheduler
    private let onError: (Error) -> Void
    private let lock = NSLock()
    private var surveys: [InAppSurvey] = []
    private var screen: String?
    private var active: SurveyPrompt?
    private var pending: (() -> Void)?
    private var presented = Set<String>()
    private var listeners: [UUID: (SurveyPrompt) -> Void] = [:]
    private var stopTracking: (() -> Void)?

    public init(
        client: ElokoClient,
        platform: String = "IOS",
        locale: String? = nil,
        scheduler: SurveyScheduler = DispatchSurveyScheduler(),
        onError: @escaping (Error) -> Void = { _ in }
    ) {
        self.client = client
        self.platform = platform
        self.locale = locale
        self.scheduler = scheduler
        self.onError = onError
    }

    /// Écoute les `track` du client.
    public func start() {
        lock.lock()
        let already = stopTracking != nil
        lock.unlock()
        if already { return }
        let stop = client.addTrackListener { [weak self] name in self?.onEvent(name) }
        lock.lock()
        stopTracking = stop
        lock.unlock()
    }

    public func stop() {
        lock.lock()
        let stop = stopTracking
        let cancel = pending
        stopTracking = nil
        pending = nil
        lock.unlock()
        stop?()
        cancel?()
    }

    /// Recharge les questionnaires éligibles. Bloquant.
    @discardableResult
    public func refresh() -> [InAppSurvey] {
        var body: [String: Any] = [
            "targetingKey": client.targetingKey,
            "traits": client.currentTraits(),
            "platform": platform,
        ]
        if let locale { body["locale"] = locale }
        do {
            let response = try client.runtimePost("/api/v1/runtime/surveys/eligible", body: body)
            guard (200..<300).contains(response.status) else { throw SurveyError.http(response.status) }
            let root = (try JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
            let next = ElokoSurveys.parseSurveys(root["surveys"] as? [[String: Any]] ?? [])
            lock.lock()
            surveys = next
            lock.unlock()
        } catch {
            onError(error)
        }
        evaluate(event: nil)
        return getSurveys()
    }

    public func getSurveys() -> [InAppSurvey] {
        lock.lock()
        defer { lock.unlock() }
        return surveys
    }

    /// Écran courant (nom de vue ou de route), comparé aux motifs `pages`.
    public func setScreen(_ name: String?) {
        lock.lock()
        if name == screen { lock.unlock(); return }
        screen = name
        lock.unlock()
        evaluate(event: nil)
    }

    public func onEvent(_ name: String) {
        evaluate(event: name)
    }

    @discardableResult
    public func onSurvey(_ listener: @escaping (SurveyPrompt) -> Void) -> () -> Void {
        let id = UUID()
        lock.lock()
        listeners[id] = listener
        lock.unlock()
        return { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.listeners[id] = nil
            self.lock.unlock()
        }
    }

    /// Affiche tout de suite un questionnaire éligible (id de campagne ou de diffusion).
    @discardableResult
    public func show(_ id: String) -> Bool {
        lock.lock()
        let survey = active == nil ? surveys.first { $0.campaignId == id || $0.distributionId == id } : nil
        lock.unlock()
        guard let survey else { return false }
        present(survey)
        return true
    }

    private func evaluate(event: String?) {
        lock.lock()
        guard active == nil, pending == nil else { lock.unlock(); return }
        let currentScreen = screen
        guard let survey = surveys.first(where: {
            !presented.contains($0.distributionId) && ElokoSurveys.shouldTrigger($0, event: event, page: currentScreen)
        }) else { lock.unlock(); return }
        let delay = max(0, survey.trigger.delaySeconds)
        if delay == 0 {
            lock.unlock()
            present(survey)
            return
        }
        pending = scheduler.schedule(after: TimeInterval(delay)) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.pending = nil
            let moved = self.screen != currentScreen && !survey.trigger.pages.isEmpty
            self.lock.unlock()
            if moved { self.evaluate(event: nil) } else { self.present(survey) }
        }
        lock.unlock()
    }

    private func present(_ survey: InAppSurvey) {
        lock.lock()
        guard !presented.contains(survey.distributionId), active == nil, !listeners.isEmpty else {
            lock.unlock()
            return
        }
        presented.insert(survey.distributionId)
        let prompt = SurveyPrompt(survey: survey, engine: self)
        active = prompt
        let current = Array(listeners.values)
        lock.unlock()
        current.forEach { $0(prompt) }
    }

    func finish(_ prompt: SurveyPrompt) {
        lock.lock()
        if active === prompt { active = nil }
        surveys.removeAll { $0.distributionId == prompt.survey.distributionId }
        lock.unlock()
    }

    func impression(_ prompt: SurveyPrompt, kind: String) {
        do {
            let response = try client.runtimePost(
                "/api/v1/runtime/surveys/\(prompt.survey.distributionId)/impressions",
                body: ["targetingKey": client.targetingKey, "kind": kind]
            )
            guard (200..<300).contains(response.status) else { throw SurveyError.http(response.status) }
        } catch {
            onError(error)
        }
    }

    func submit(_ prompt: SurveyPrompt, answers: [SurveyAnswer], consentAccepted: Bool, submissionId: String) throws -> SurveyReceipt {
        let survey = prompt.survey
        let missing = ElokoSurveys.missingRequired(survey, answers)
        if !missing.isEmpty { throw SurveyError.missingRequired(missing) }
        lock.lock()
        let currentScreen = screen
        lock.unlock()
        var context: [String: Any] = ["platform": platform, "sdk": "\(ElokoClient.sdkName)/\(ElokoClient.sdkVersion)"]
        if let currentScreen { context["screen"] = currentScreen }
        if let locale { context["locale"] = locale }
        var body: [String: Any] = [
            "targetingKey": client.targetingKey,
            "surveyVersion": survey.surveyVersion,
            "answers": answers.filter { !$0.value.isEmpty }.map { ["questionId": $0.questionId, "value": $0.value.json] },
            "clientSubmissionId": submissionId,
            "context": context,
        ]
        if survey.consentRequired {
            var consent: [String: Any] = ["accepted": consentAccepted]
            if let version = survey.consentPolicyVersion { consent["policyVersion"] = version }
            body["consent"] = consent
        }
        let response = try client.runtimePost("/api/v1/runtime/surveys/\(survey.distributionId)/responses", body: body)
        guard (200..<300).contains(response.status) else { throw SurveyError.http(response.status) }
        let root = (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] ?? [:]
        return SurveyReceipt(
            receiptId: root["receiptId"] as? String ?? "",
            submittedAt: root["submittedAt"] as? String ?? ""
        )
    }

    // MARK: - Règles partagées

    /// Motif avec joker `*` (ex. `Checkout*`), sans casse. Liste vide = partout.
    public static func pageMatches(_ patterns: [String], _ page: String?) -> Bool {
        if patterns.isEmpty { return true }
        guard let page else { return false }
        let target = page.lowercased()
        return patterns.contains { raw in
            let pattern = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if pattern.isEmpty { return false }
            if !pattern.contains("*") { return target == pattern }
            let regex = "^" + pattern.components(separatedBy: "*").map(NSRegularExpression.escapedPattern(for:)).joined(separator: ".*") + "$"
            return target.range(of: regex, options: .regularExpression) != nil
        }
    }

    public static func shouldTrigger(_ survey: InAppSurvey, event: String?, page: String?) -> Bool {
        guard pageMatches(survey.trigger.pages, page) else { return false }
        guard let wanted = survey.trigger.event else { return event == nil }
        return event == wanted
    }

    public static func missingRequired(_ survey: InAppSurvey, _ answers: [SurveyAnswer]) -> [String] {
        var byId: [String: SurveyAnswerValue] = [:]
        for answer in answers { byId[answer.questionId] = answer.value }
        return survey.questions.filter { question in
            guard question.required else { return false }
            guard let value = byId[question.id] else { return true }
            return value.isEmpty
        }.map(\.id)
    }

    static func parseSurveys(_ raw: [[String: Any]]) -> [InAppSurvey] {
        raw.compactMap { item in
            guard let distributionId = item["distributionId"] as? String else { return nil }
            let trigger = item["trigger"] as? [String: Any] ?? [:]
            return InAppSurvey(
                distributionId: distributionId,
                campaignId: item["campaignId"] as? String ?? "",
                surveyVersion: item["surveyVersion"] as? Int ?? 1,
                title: item["title"] as? String ?? "",
                description: item["description"] as? String,
                consentRequired: item["consentRequired"] as? Bool ?? false,
                consentPolicyVersion: item["consentPolicyVersion"] as? String,
                questions: (item["questions"] as? [[String: Any]] ?? []).compactMap(parseQuestion),
                trigger: SurveyTrigger(
                    event: trigger["event"] as? String,
                    pages: trigger["pages"] as? [String] ?? [],
                    delaySeconds: trigger["delaySeconds"] as? Int ?? 0
                ),
                position: item["position"] as? String ?? "BOTTOM_SHEET"
            )
        }
    }

    private static func parseQuestion(_ raw: [String: Any]) -> SurveyQuestion? {
        guard let id = raw["id"] as? String else { return nil }
        let scale = (raw["scale"] as? [String: Any]).map {
            SurveyScale(
                min: $0["min"] as? Int ?? 0,
                max: $0["max"] as? Int ?? 0,
                minLabel: $0["minLabel"] as? String,
                maxLabel: $0["maxLabel"] as? String
            )
        }
        let choices = (raw["choices"] as? [[String: Any]] ?? []).map {
            SurveyChoice(id: $0["id"] as? String ?? "", label: $0["label"] as? String ?? "")
        }
        return SurveyQuestion(
            id: id,
            type: raw["type"] as? String ?? "",
            label: raw["label"] as? String ?? "",
            required: raw["required"] as? Bool ?? false,
            choices: choices,
            scale: scale
        )
    }
}
