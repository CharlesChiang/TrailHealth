import Foundation
import CoreLocation
import OSLog
import ComposableArchitecture

private let recommendLog = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "TrailHealth", category: "recommend")

@Reducer
struct RecommendFeature {
    @ObservableState
    struct State: Equatable {
        var query: String = ""
        /// The pool the on-device model and the deterministic ranker choose from. Normally
        /// handed over by `AppFeature` when Explore finishes its search; fetched here only
        /// if the hiker gets to this tab first.
        var trails: [Trail] = []

        /// The routes the current result names.
        ///
        /// Deliberately not merged into `trails`. The service answers with only the routes
        /// it picked, so writing that over the pool would leave the next local run three
        /// routes to rank and return all three — which reads as two engines agreeing and
        /// is really an absence of choice.
        var resultTrails: [Trail] = []

        var profile: FitnessProfile?
        var result: RecommendationResult?
        var isThinking = false
        var availability: ModelAvailability = .unsupportedOS
        var errorMessage: String?

        /// How many routes to pull if Explore hasn't already loaded some. Not a radius —
        /// the Data API applies no location filter.
        var routeLimit: Int = 25

        /// Which engine to *attempt*. Persisted, and never a guarantee — see
        /// `EnginePreference`.
        @Shared(.appStorage("recommendationEngine")) var enginePreference: EnginePreference = .service

        /// Where to ask the service about.
        ///
        /// Not the device's location, deliberately: the Outdooractive test project's data
        /// is scattered across Europe with nothing near most users, so a real location
        /// would return an honest empty result and demonstrate nothing. This is the Val
        /// d'Aran valley, the densest cell in the test data.
        var serviceArea = CLLocationCoordinate2D(latitude: 42.75, longitude: 0.75)
        var serviceRadiusKm: Double = 40

        /// Every route this feature can name, the current result's first. Neither list
        /// alone is enough: the service can answer with routes that were never in the pool,
        /// and the pool holds routes no result has mentioned.
        var knownTrails: [Trail] {
            let named = Set(resultTrails.map(\.id))
            return resultTrails + trails.filter { !named.contains($0.id) }
        }

        /// Recommendations joined back to the routes they name. A pick whose route is no
        /// longer known is dropped rather than shown as an empty row.
        var rows: [Row] {
            guard let result else { return [] }
            let known = knownTrails
            return result.picks.compactMap { pick in
                known.first { $0.id == pick.trailID }.map { Row(trail: $0, reason: pick.reason) }
            }
        }

        struct Row: Equatable, Identifiable {
            var trail: Trail
            var reason: String
            var id: String { trail.id }
        }
    }

    /// Both halves of a run, so the routes that produced a result land in state alongside
    /// it — the rows cannot be resolved without them.
    struct Outcome: Equatable, Sendable {
        /// The routes the result names.
        var candidates: [Trail]
        /// The pool this run ranked over, when it established one. `nil` after a service
        /// answer, which ranks against routes the app never held and so says nothing about
        /// what the pool should be.
        var pool: [Trail]?
        var result: RecommendationResult
    }

    enum Action {
        case task
        case queryChanged(String)
        case enginePreferenceChanged(EnginePreference)
        case presetTapped(String)
        case submitTapped
        case profileResponse(FitnessProfile?)
        case recommendationResponse(Result<Outcome, Error>)
        case trailSelected(Trail)
        case dismissError
    }

    @Dependency(\.recommendationClient) var recommendationClient
    @Dependency(\.trailAdvisorClient) var trailAdvisorClient
    @Dependency(\.trailAPIClient) var trailAPIClient
    @Dependency(\.storageClient) var storageClient

    private enum CancelID { case recommend }

    /// Offered as taps so the feature is usable without typing, and so the demo shows
    /// the three kinds of request the parser actually understands.
    /// Written with digits on purpose: the local parser reads numerals, not words, and a
    /// preset it cannot parse would quietly fall back to the hiker's usual distance.
    static let presets = [
        "A gentle 2 hours",
        "Something steep to climb",
        "An easy 5 km recovery walk",
    ]

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {

            case .task:
                state.availability = recommendationClient.availability()
                return .run { send in
                    // A missing or unreadable history is not an error here: it just means
                    // recommendations fall back to the query alone.
                    let sessions = (try? await storageClient.loadSessions()) ?? []
                    await send(.profileResponse(FitnessProfile.derive(from: sessions)))
                }

            case let .profileResponse(profile):
                state.profile = profile
                return .none

            case let .queryChanged(query):
                state.query = query
                return .none

            case let .enginePreferenceChanged(preference):
                state.$enginePreference.withLock { $0 = preference }
                return .none

            case let .presetTapped(preset):
                state.query = preset
                return .send(.submitTapped)

            case .submitTapped:
                let query = state.query.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else { return .none }
                state.isThinking = true
                state.errorMessage = nil
                state.result = nil

                let profile = state.profile
                let known = state.trails
                let limit = state.routeLimit
                let preference = state.enginePreference
                let area = state.serviceArea
                let radiusKm = state.serviceRadiusKm

                return .run { send in
                    await send(.recommendationResponse(Result {
                        // Whether tier 1 was even tried. "The service was unreachable" is
                        // only true if we reached for it; with no service configured the
                        // honest note is the one the lower tiers write themselves.
                        let attemptedService = preference == .service
                            && trailAdvisorClient.isConfigured()

                        // Tier 1 — the service, when it is the preference and reachable.
                        // Any failure degrades rather than surfacing: someone in a valley
                        // with no signal still gets a recommendation.
                        if attemptedService {
                            do {
                                let response = try await trailAdvisorClient.recommend(
                                    query: query, constraints: profile?.serviceConstraints,
                                    center: area, radiusKm: radiusKm, limit: 3)
                                if !response.picks.isEmpty {
                                    return Outcome(
                                        candidates: response.candidates,
                                        pool: nil,
                                        result: RecommendationResult(
                                            engine: .service, picks: response.picks))
                                }
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                recommendLog.error(
                                    "service unreachable, falling back: \(error, privacy: .public)")
                            }
                        }

                        // Tiers 2 and 3 — on-device model, then deterministic scoring.
                        // `recommendationClient` already routes between those two.
                        let candidates = known.isEmpty
                            ? try await trailAPIClient.fetchRoutes(limit: limit)
                            : known
                        var result = try await recommendationClient.recommend(
                            query: query, profile: profile, trails: candidates,
                            // Picking deterministic scoring by name means exactly that. It
                            // stays reachable as a fallback for the two tiers above it.
                            allowOnDevice: preference != .localScoring)
                        if attemptedService {
                            result.note = "The service was unreachable. "
                                + (result.note ?? "Ranked on this device instead.")
                        }
                        return Outcome(candidates: candidates, pool: candidates, result: result)
                    }))
                }
                .cancellable(id: CancelID.recommend, cancelInFlight: true)

            case let .recommendationResponse(.success(outcome)):
                state.isThinking = false
                state.resultTrails = outcome.candidates
                // Only a run that established a pool replaces it — see `Outcome.pool`.
                if let pool = outcome.pool { state.trails = pool }
                state.result = outcome.result
                return .none

            case let .recommendationResponse(.failure(error)):
                state.isThinking = false
                state.errorMessage = error.localizedDescription
                return .none

            // Handled by AppFeature, which hands the route to the map and switches tabs.
            case .trailSelected:
                return .none

            case .dismissError:
                state.errorMessage = nil
                return .none
            }
        }
    }
}
