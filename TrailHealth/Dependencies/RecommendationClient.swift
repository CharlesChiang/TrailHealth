import Foundation
import OSLog
import Dependencies
import DependenciesMacros

#if canImport(FoundationModels)
import FoundationModels
#endif

// Route recommendation, driven by Apple's on-device language model where the hardware
// and OS allow it, and by a deterministic scorer everywhere else.
//
// The deployment target is iOS 17 and FoundationModels is iOS 26, so the fallback is not
// a nicety — most devices this builds for cannot run the model at all. Both paths take
// the same inputs and produce the same output, and the result says which one ran, so the
// UI never implies a recommendation came from the model when it didn't.

private let recommendationLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "TrailHealth", category: "recommendation")

// MARK: - Result types

struct TrailRecommendation: Equatable, Sendable, Identifiable {
    var trailID: String
    /// One sentence on why this route suits this hiker.
    var reason: String

    var id: String { trailID }
}

enum RecommendationEngine: Equatable, Sendable {
    /// The companion service: server-side aggregation over a far larger candidate pool
    /// than the phone ever holds, plus real location filtering.
    case service
    /// Apple's on-device model, via guided generation.
    case onDevice
    /// The deterministic scorer, which needs no model and works offline on any device.
    case localScoring

    var label: String {
        switch self {
        case .service:      return "Chosen by the TrailAdvisor service"
        case .onDevice:     return "Chosen by the on-device model"
        case .localScoring: return "Ranked on this device"
        }
    }

    var symbol: String {
        switch self {
        case .service:      return "antenna.radiowaves.left.and.right"
        case .onDevice:     return "apple.intelligence"
        case .localScoring: return "function"
        }
    }
}

/// Which engine the hiker would like to use.
///
/// **A preference, not a guarantee.** Someone who picks `.service` and then walks into a
/// valley with no signal must still get a recommendation, so selection only decides which
/// engine is *attempted* — failure always degrades. The UI reports which engine actually
/// ran, never which one was selected.
enum EnginePreference: String, CaseIterable, Equatable, Sendable {
    case service
    case onDevice
    case localScoring

    var title: String {
        switch self {
        case .service:      return "Service"
        case .onDevice:     return "On-device model"
        case .localScoring: return "This device"
        }
    }

    var detail: String {
        switch self {
        case .service:
            return "Best results. Ranks against far more routes than the phone holds, and is the only engine that filters by location. Needs a network."
        case .onDevice:
            return "Apple Intelligence, no network needed. iOS 26 hardware only."
        case .localScoring:
            return "Always available. Deterministic scoring, no model involved."
        }
    }
}

struct RecommendationResult: Equatable, Sendable {
    var engine: RecommendationEngine
    var picks: [TrailRecommendation]
    /// Set when the model was available but its answer could not be used. Surfaced as a
    /// note beside the results, not as an error — the hiker still has a ranked list.
    var note: String?
}

enum ModelAvailability: Equatable, Sendable {
    case available
    /// iOS is older than 26, so the framework does not exist on this device.
    case unsupportedOS
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady

    var explanation: String? {
        switch self {
        case .available: return nil
        case .unsupportedOS: return "On-device model needs iOS 26. Ranked on this device instead."
        case .deviceNotEligible: return "This device can't run the on-device model. Ranked on this device instead."
        case .appleIntelligenceNotEnabled: return "Apple Intelligence is off. Ranked on this device instead."
        case .modelNotReady: return "The on-device model is still downloading. Ranked on this device instead."
        }
    }
}

// MARK: - Client

@DependencyClient
struct RecommendationClient: Sendable {
    var availability: @Sendable () -> ModelAvailability = { .unsupportedOS }
    var recommend: @Sendable (
        _ query: String,
        _ profile: FitnessProfile?,
        _ trails: [Trail],
        /// Whether the model may be tried at all. False when the hiker picked
        /// deterministic scoring by name — see the guard in `liveValue`.
        _ allowOnDevice: Bool
    ) async throws -> RecommendationResult
}

extension RecommendationClient: DependencyKey {
    static let liveValue = RecommendationClient(
        availability: {
            if #available(iOS 26.0, *) { return OnDeviceRecommender.availability() }
            return .unsupportedOS
        },
        recommend: { query, profile, trails, allowOnDevice in
            guard !trails.isEmpty else {
                return RecommendationResult(engine: .localScoring, picks: [])
            }

            // The hiker asked for this tier by name. Ranking here is the answer, not a
            // fallback, so it runs no model and carries no note explaining a degradation
            // that never happened.
            guard allowOnDevice else {
                return RecommendationResult(
                    engine: .localScoring,
                    picks: HeuristicRecommender.recommend(query: query, profile: profile, trails: trails))
            }

            if #available(iOS 26.0, *), OnDeviceRecommender.availability() == .available {
                do {
                    let picks = try await OnDeviceRecommender.recommend(
                        query: query, profile: profile, trails: trails)
                    // The model can answer with ids that aren't in the candidate list, or
                    // with nothing usable at all. An empty shortlist is a failure, not an
                    // answer, so it falls through rather than showing the hiker a blank.
                    if !picks.isEmpty {
                        return RecommendationResult(engine: .onDevice, picks: picks)
                    }
                    return RecommendationResult(
                        engine: .localScoring,
                        picks: HeuristicRecommender.recommend(query: query, profile: profile, trails: trails),
                        note: "The on-device model didn't return a usable answer. Ranked on this device instead.")
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // The framework's own message is a diagnostic, not a sentence — the
                    // Simulator's reads "GenerationError error -1". It belongs in the log,
                    // where a developer can find it, not on screen in front of a hiker who
                    // has working recommendations either way.
                    recommendationLog.error(
                        "on-device generation failed, falling back: \(error, privacy: .public)")
                    return RecommendationResult(
                        engine: .localScoring,
                        picks: HeuristicRecommender.recommend(query: query, profile: profile, trails: trails),
                        note: "The on-device model couldn't answer just now. Ranked on this device instead.")
                }
            }

            let availability: ModelAvailability = {
                if #available(iOS 26.0, *) { return OnDeviceRecommender.availability() }
                return .unsupportedOS
            }()
            return RecommendationResult(
                engine: .localScoring,
                picks: HeuristicRecommender.recommend(query: query, profile: profile, trails: trails),
                note: availability.explanation)
        }
    )

    /// Previews and the Simulator get the deterministic path, which needs no model and
    /// produces the same shape of answer.
    static let previewValue = RecommendationClient(
        availability: { .unsupportedOS },
        recommend: { query, profile, trails, allowOnDevice in
            try await Task.sleep(for: .milliseconds(600))
            return RecommendationResult(
                engine: .localScoring,
                picks: HeuristicRecommender.recommend(query: query, profile: profile, trails: trails),
                note: allowOnDevice ? ModelAvailability.unsupportedOS.explanation : nil)
        }
    )

    static let testValue = RecommendationClient()
}

extension DependencyValues {
    var recommendationClient: RecommendationClient {
        get { self[RecommendationClient.self] }
        set { self[RecommendationClient.self] = newValue }
    }
}

// MARK: - On-device model

#if canImport(FoundationModels)

@available(iOS 26.0, *)
enum OnDeviceRecommender {

    /// How many candidates to describe to the model. The on-device model has a small
    /// context window and the whole prompt has to fit alongside its answer.
    static let candidateLimit = 12

    @Generable(description: "A shortlist of routes chosen for one hiker")
    struct Shortlist {
        @Guide(description: "The best matches, strongest first", .maximumCount(3))
        var picks: [Pick]
    }

    @Generable(description: "One recommended route")
    struct Pick {
        @Guide(description: "The id of the route, copied exactly from the candidate list")
        var id: String
        @Guide(description: "One sentence, at most 20 words, on why this route suits this hiker")
        var reason: String
    }

    static func availability() -> ModelAvailability {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .available
        case .unavailable(.deviceNotEligible):
            return .deviceNotEligible
        case .unavailable(.appleIntelligenceNotEnabled):
            return .appleIntelligenceNotEnabled
        case .unavailable(.modelNotReady):
            return .modelNotReady
        case .unavailable:
            return .modelNotReady
        }
    }

    static func recommend(
        query: String,
        profile: FitnessProfile?,
        trails: [Trail]
    ) async throws -> [TrailRecommendation] {
        let candidates = Array(trails.prefix(candidateLimit))
        let session = LanguageModelSession(instructions: instructions)

        let response = try await session.respond(
            to: prompt(query: query, profile: profile, candidates: candidates),
            generating: Shortlist.self,
            options: GenerationOptions(temperature: 0.3)
        )

        return ModelOutputResolver.resolve(
            rawPicks: response.content.picks.map { (id: $0.id, reason: $0.reason) },
            against: candidates)
    }

    private static let instructions = """
        You help a hiker pick a route for today.

        You are given the hiker's own recorded hiking history and a list of candidate \
        routes. Each candidate has an id, a name, its distance, its total ascent, a \
        difficulty label, and a short description which may be in German.

        Choose at most three candidates that match what the hiker asked for and suit the \
        fitness their history shows. Prefer routes near what they already do; suggest \
        something harder only if they asked for it.

        Copy each id exactly as given. Never invent a route or an id. Every reason must \
        cite a concrete number from the route or from the hiker's history, and must be \
        written in English.
        """

    private static func prompt(query: String, profile: FitnessProfile?, candidates: [Trail]) -> String {
        let history = profile?.promptSummary ?? "No recorded hikes yet, so assume a moderate walker."
        let list = candidates.map { trail in
            let summary = trail.summary
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(120)
            return String(
                format: "id=%@ | %@ | %.1f km | +%d m | %@%@",
                trail.id, trail.title, trail.lengthKm, trail.ascentMeters,
                trail.difficultyLabel,
                summary.isEmpty ? "" : " | \(summary)")
        }.joined(separator: "\n")

        return """
            Hiker's history: \(history)

            What they asked for: \(query)

            Candidates:
            \(list)
            """
    }
}

#endif

// MARK: - Making the model's answer safe to show

/// Turns whatever the model said into rows that are guaranteed to name real candidates.
///
/// Deliberately outside the `@available(iOS 26)` wall and free of any FoundationModels
/// type, because this is the riskiest part of the model path and it has to be testable
/// on machines and simulators where the model itself cannot run — as the Simulator
/// cannot, having no Apple Intelligence assets installed.
enum ModelOutputResolver {

    static func resolve(
        rawPicks: [(id: String, reason: String)],
        against candidates: [Trail]
    ) -> [TrailRecommendation] {
        let known = Set(candidates.map(\.id))
        var seen = Set<String>()
        return rawPicks.compactMap { pick in
            let id = pick.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = pick.reason.trimmingCharacters(in: .whitespacesAndNewlines)
            // An invented route is worse than a shorter list, and a repeated one reads as
            // a bug. Both are dropped rather than cleaned up into something plausible.
            guard known.contains(id), !reason.isEmpty, seen.insert(id).inserted else { return nil }
            return TrailRecommendation(trailID: id, reason: reason)
        }
    }
}

// MARK: - Deterministic scorer

/// Ranks routes without a model: it reads a few intents out of the query, then scores
/// every candidate on how far it sits from what the hiker asked for and from what their
/// history says they actually do.
///
/// Being deterministic is the point — it can be asserted on in tests, it runs offline on
/// any device, and it is what the app falls back to whenever the model cannot answer.
enum HeuristicRecommender {

    static func recommend(
        query: String,
        profile: FitnessProfile?,
        trails: [Trail],
        limit: Int = 3
    ) -> [TrailRecommendation] {
        guard !trails.isEmpty else { return [] }
        let intent = QueryIntent(query: query, profile: profile)
        let targetKm = intent.targetDistanceKm ?? profile?.typicalDistanceKm ?? 8
        let targetAscent = intent.targetAscentMeters ?? profile?.typicalAscentMeters ?? 300

        let scored = trails.map { trail -> (trail: Trail, penalty: Double) in
            // Relative error, so a 1 km miss matters more on a 2 km walk than a 20 km one.
            var penalty = abs(trail.lengthKm - targetKm) / max(targetKm, 1) * 2
            penalty += abs(Double(trail.ascentMeters) - targetAscent) / max(targetAscent, 100)

            if let ceiling = intent.maximumDifficulty, trail.difficulty > ceiling {
                penalty += Double(trail.difficulty - ceiling)
            }
            if let floor = intent.minimumDifficulty, trail.difficulty < floor {
                penalty += Double(floor - trail.difficulty) * 0.5
            }
            // Beyond anything they have recorded is a real risk, not just a poor match.
            if let profile, Double(trail.ascentMeters) > profile.largestAscentMeters * 1.5 {
                penalty += 1
            }
            return (trail, penalty)
        }

        return scored
            // Ties broken by id so the order is stable across runs and assertable.
            .sorted { $0.penalty == $1.penalty ? $0.trail.id < $1.trail.id : $0.penalty < $1.penalty }
            .prefix(limit)
            .map { TrailRecommendation(trailID: $0.trail.id, reason: reason(for: $0.trail, profile: profile)) }
    }

    private static func reason(for trail: Trail, profile: FitnessProfile?) -> String {
        let shape = String(format: "%.1f km with %d m of ascent", trail.lengthKm, trail.ascentMeters)
        guard let profile else {
            return "\(shape), graded \(trail.difficultyLabel.lowercased())."
        }
        let ratio = trail.lengthKm / max(profile.typicalDistanceKm, 0.1)
        let comparison: String
        switch ratio {
        case ..<0.75:  comparison = String(format: "shorter than your usual %.1f km", profile.typicalDistanceKm)
        case ..<1.25:  comparison = String(format: "close to your usual %.1f km", profile.typicalDistanceKm)
        case ..<1.75:  comparison = String(format: "a step up from your usual %.1f km", profile.typicalDistanceKm)
        default:       comparison = String(format: "well beyond your usual %.1f km", profile.typicalDistanceKm)
        }
        return "\(shape) — \(comparison)."
    }
}

// MARK: - Query parsing

/// The handful of things worth reading out of a free-text request without a model.
/// Deliberately shallow: it recognises duration, distance, gradient and difficulty, and
/// ignores everything else rather than guessing.
struct QueryIntent: Equatable, Sendable {
    var targetDistanceKm: Double?
    var targetAscentMeters: Double?
    var maximumDifficulty: Int?
    var minimumDifficulty: Int?

    /// Walking pace used to turn a requested duration into a distance, when the hiker's
    /// own recorded pace isn't available.
    static let defaultPaceMinPerKm: Double = 15

    init(query: String, profile: FitnessProfile?) {
        let text = query.lowercased()
        let pace = profile?.typicalPaceMinPerKm ?? Self.defaultPaceMinPerKm

        if let hours = Self.number(in: text, matching: #"(\d+(?:\.\d+)?)\s*(?:h\b|hour|hours|hr)"#) {
            targetDistanceKm = hours * 60 / pace
        } else if let minutes = Self.number(in: text, matching: #"(\d+)\s*(?:min|minute|minutes)"#) {
            targetDistanceKm = minutes / pace
        } else if let km = Self.number(in: text, matching: #"(\d+(?:\.\d+)?)\s*(?:km|kilometre|kilometer)"#) {
            targetDistanceKm = km
        } else if let typical = profile?.typicalDistanceKm {
            if text.contains("short") || text.contains("quick") { targetDistanceKm = typical * 0.6 }
            if text.contains("long") { targetDistanceKm = typical * 1.5 }
        }

        if text.contains("flat") || text.contains("gentle") || text.contains("level") {
            targetAscentMeters = 50
        } else if text.contains("steep") || text.contains("climb") || text.contains("summit")
                    || text.contains("peak") || text.contains("ascent") {
            targetAscentMeters = max((profile?.largestAscentMeters ?? 600), 600)
        }

        if text.contains("easy") || text.contains("relaxed") || text.contains("recovery") {
            maximumDifficulty = 2
        }
        if text.contains("hard") || text.contains("challenging") || text.contains("difficult")
            || text.contains("tough") {
            minimumDifficulty = 3
        }
    }

    private static func number(in text: String, matching pattern: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text)
        else { return nil }
        return Double(text[range])
    }
}
