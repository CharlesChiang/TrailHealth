import Foundation
import Testing
import ComposableArchitecture
@testable import TrailHealth

// MARK: - Fixtures

/// A completed hike of a known shape. Distance comes out of the same Haversine the app
/// uses, by separating two fixes along a meridian, so these are real derived values
/// rather than numbers written into the model.
private func hike(
    km: Double,
    ascent: Double,
    minutes: Double = 60,
    heartRate: Double? = nil,
    completed: Bool = true
) -> HikingSession {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    // One degree of latitude is R * (π/180) metres for the app's earth radius.
    let metresPerDegree = 6_371_008.8 * .pi / 180
    var session = HikingSession(id: UUID(), startDate: start)
    session.status = completed ? .completed : .recording
    session.endDate = completed ? start.addingTimeInterval(minutes * 60) : nil
    session.locationPoints = [
        LocationPoint(timestamp: start, latitude: 0, longitude: 0,
                      altitude: 0, horizontalAccuracy: 5, speed: 1),
        LocationPoint(timestamp: start.addingTimeInterval(minutes * 60),
                      latitude: km * 1000 / metresPerDegree, longitude: 0,
                      altitude: ascent, horizontalAccuracy: 5, speed: 1),
    ]
    if let heartRate {
        session.heartRateSamples = [HeartRateSample(timestamp: start, bpm: heartRate)]
    }
    return session
}

private func trail(
    _ id: String,
    km: Double,
    ascent: Int,
    difficulty: Int = 2
) -> Trail {
    Trail(id: id, title: "Route \(id)", summary: "", lengthMeters: km * 1000,
          ascentMeters: ascent, descentMeters: ascent, difficulty: difficulty,
          coordinates: [[11, 47, 500], [11.01, 47.01, 600]], imageURL: nil,
          categoryName: "Hiking Route")
}

// MARK: - Fitness profile

struct FitnessProfileTests {

    @Test("A single long outing does not redefine the hiker's usual distance")
    func medianResistsOutliers() {
        let profile = FitnessProfile.derive(from: [
            hike(km: 5, ascent: 200),
            hike(km: 6, ascent: 250),
            hike(km: 5.5, ascent: 220),
            hike(km: 42, ascent: 2_500),
        ])

        let unwrapped = try! #require(profile)
        // The mean would be about 14.6 km; the median stays where the hiker actually lives.
        #expect(abs(unwrapped.typicalDistanceKm - 5.75) < 0.1)
        #expect(abs(unwrapped.longestDistanceKm - 42) < 0.1)
    }

    @Test("Aborted recordings and hikes still in progress are excluded")
    func excludesUnusableSessions() {
        let profile = FitnessProfile.derive(from: [
            hike(km: 0.2, ascent: 0),                    // below the 500 m floor
            hike(km: 8, ascent: 400, completed: false),  // still recording
            hike(km: 6, ascent: 300),
        ])

        let unwrapped = try! #require(profile)
        #expect(unwrapped.hikeCount == 1)
        #expect(abs(unwrapped.typicalDistanceKm - 6) < 0.1)
    }

    @Test("No usable history yields no profile rather than invented averages")
    func noHistory() {
        #expect(FitnessProfile.derive(from: []) == nil)
        #expect(FitnessProfile.derive(from: [hike(km: 0.1, ascent: 0)]) == nil)
    }

    @Test("Pace is derived from distance and elapsed time")
    func pace() {
        let profile = try! #require(FitnessProfile.derive(from: [hike(km: 6, ascent: 200, minutes: 90)]))
        // 90 minutes over 6 km is 15 min/km.
        #expect(abs(try! #require(profile.typicalPaceMinPerKm) - 15) < 0.2)
    }

    @Test("An impossible pace is discarded rather than believed")
    func implausiblePaceRejected() {
        // 3.3 km in 100 seconds is 0.5 min/km — GPS drift, a car, or `simctl location set`.
        // Believing it would turn "a gentle 2 hours" into a 240 km target.
        let profile = try! #require(
            FitnessProfile.derive(from: [hike(km: 3.3, ascent: 0, minutes: 100.0 / 60)]))
        #expect(profile.typicalPaceMinPerKm == nil)

        // A standing-still recording is equally impossible in the other direction.
        let crawling = try! #require(
            FitnessProfile.derive(from: [hike(km: 1, ascent: 0, minutes: 300)]))
        #expect(crawling.typicalPaceMinPerKm == nil)
    }

    @Test("An implausible outing does not poison the pace of plausible ones")
    func implausiblePaceDoesNotSkewMedian() {
        let profile = try! #require(FitnessProfile.derive(from: [
            hike(km: 6, ascent: 200, minutes: 90),          // 15 min/km
            hike(km: 6, ascent: 200, minutes: 78),          // 13 min/km
            hike(km: 3.3, ascent: 0, minutes: 100.0 / 60),  // 0.5 min/km — rejected
        ]))
        #expect(abs(try! #require(profile.typicalPaceMinPerKm) - 14) < 0.2)
        #expect(profile.hikeCount == 3)
    }

    @Test("One hike reads as a hike, not as hikes")
    func summaryPluralisation() {
        let one = try! #require(FitnessProfile.derive(from: [hike(km: 6, ascent: 200)]))
        #expect(one.displaySummary.hasPrefix("1 hike ·"))

        let several = try! #require(
            FitnessProfile.derive(from: [hike(km: 6, ascent: 200), hike(km: 7, ascent: 250)]))
        #expect(several.displaySummary.hasPrefix("2 hikes ·"))
    }

    @Test("Heart rate is omitted when no hike recorded one")
    func heartRateOptional() {
        let without = try! #require(FitnessProfile.derive(from: [hike(km: 6, ascent: 200)]))
        #expect(without.averageHeartRate == nil)

        let with = try! #require(FitnessProfile.derive(from: [hike(km: 6, ascent: 200, heartRate: 132)]))
        #expect(abs(try! #require(with.averageHeartRate) - 132) < 0.1)
    }
}

// MARK: - Query parsing

struct QueryIntentTests {

    private let profile = FitnessProfile(
        hikeCount: 10, typicalDistanceKm: 8, typicalAscentMeters: 400,
        longestDistanceKm: 15, largestAscentMeters: 900,
        typicalPaceMinPerKm: 12, averageHeartRate: 130)

    @Test("A duration becomes a distance at the hiker's own recorded pace")
    func durationUsesRecordedPace() {
        let intent = QueryIntent(query: "a gentle 2 hours", profile: profile)
        // 120 minutes at 12 min/km.
        #expect(abs(try! #require(intent.targetDistanceKm) - 10) < 0.01)
    }

    @Test("Without a recorded pace the duration falls back to a default walking pace")
    func durationWithoutProfile() {
        let intent = QueryIntent(query: "2h", profile: nil)
        #expect(abs(try! #require(intent.targetDistanceKm) - 120 / QueryIntent.defaultPaceMinPerKm) < 0.01)
    }

    @Test("An explicit distance is taken literally")
    func explicitDistance() {
        #expect(abs(try! #require(QueryIntent(query: "an easy 5 km walk", profile: profile).targetDistanceKm) - 5) < 0.01)
    }

    @Test("Minutes are understood as well as hours")
    func minutes() {
        let intent = QueryIntent(query: "90 minutes please", profile: profile)
        #expect(abs(try! #require(intent.targetDistanceKm) - 7.5) < 0.01)
    }

    @Test("Gradient words move the ascent target in the right direction")
    func gradient() {
        #expect(QueryIntent(query: "somewhere flat", profile: profile).targetAscentMeters == 50)
        let steep = try! #require(QueryIntent(query: "something steep to climb", profile: profile).targetAscentMeters)
        #expect(steep >= 600)
    }

    @Test("Difficulty words set a ceiling or a floor, not both")
    func difficulty() {
        let easy = QueryIntent(query: "easy recovery walk", profile: profile)
        #expect(easy.maximumDifficulty == 2)
        #expect(easy.minimumDifficulty == nil)

        let hard = QueryIntent(query: "something challenging", profile: profile)
        #expect(hard.minimumDifficulty == 3)
        #expect(hard.maximumDifficulty == nil)
    }

    @Test("A request with no recognisable signal leaves every target unset")
    func nothingRecognised() {
        let intent = QueryIntent(query: "somewhere with a nice view", profile: profile)
        #expect(intent.targetDistanceKm == nil)
        #expect(intent.targetAscentMeters == nil)
        #expect(intent.maximumDifficulty == nil)
        #expect(intent.minimumDifficulty == nil)
    }
}

// MARK: - Deterministic scorer

struct HeuristicRecommenderTests {

    private let candidates = [
        trail("far",   km: 25, ascent: 1_800, difficulty: 5),
        trail("close", km: 5,  ascent: 250,   difficulty: 2),
        trail("mid",   km: 12, ascent: 700,   difficulty: 3),
    ]

    @Test("The closest match to the asked-for distance ranks first")
    func ranksByCloseness() {
        let picks = HeuristicRecommender.recommend(
            query: "5 km", profile: nil, trails: candidates)

        #expect(picks.first?.trailID == "close")
        #expect(picks.count == 3)
    }

    @Test("A difficulty ceiling pushes harder routes down the list")
    func difficultyCeiling() {
        let picks = HeuristicRecommender.recommend(
            query: "an easy 25 km", profile: nil, trails: candidates)

        // 25 km matches "far" exactly, but it is graded 5 against a ceiling of 2.
        #expect(picks.first?.trailID != "far")
    }

    @Test("With no query signal it falls back to what the hiker usually does")
    func fallsBackToProfile() {
        let profile = FitnessProfile(
            hikeCount: 8, typicalDistanceKm: 12, typicalAscentMeters: 700,
            longestDistanceKm: 20, largestAscentMeters: 1_200,
            typicalPaceMinPerKm: 13, averageHeartRate: nil)

        let picks = HeuristicRecommender.recommend(
            query: "somewhere nice", profile: profile, trails: candidates)

        #expect(picks.first?.trailID == "mid")
    }

    @Test("Ranking is stable — equal candidates always come back in the same order")
    func deterministicTieBreak() {
        let tied = [trail("b", km: 5, ascent: 250), trail("a", km: 5, ascent: 250)]

        let first = HeuristicRecommender.recommend(query: "5 km", profile: nil, trails: tied)
        let second = HeuristicRecommender.recommend(query: "5 km", profile: nil, trails: tied)

        #expect(first.map(\.trailID) == ["a", "b"])
        #expect(first == second)
    }

    @Test("Every reason cites concrete numbers from the route")
    func reasonsAreConcrete() {
        let picks = HeuristicRecommender.recommend(query: "5 km", profile: nil, trails: candidates)

        for pick in picks {
            #expect(pick.reason.contains("km"))
            #expect(pick.reason.contains("m of ascent"))
        }
    }

    @Test("No candidates yields no picks rather than an empty-shaped answer")
    func noCandidates() {
        #expect(HeuristicRecommender.recommend(query: "5 km", profile: nil, trails: []).isEmpty)
    }
}

// MARK: - Making the model's answer safe to show

struct ModelOutputResolverTests {

    private let candidates = [trail("a", km: 5, ascent: 200), trail("b", km: 9, ascent: 500)]

    @Test("A route the model invented is dropped")
    func dropsInventedRoutes() {
        let picks = ModelOutputResolver.resolve(
            rawPicks: [("a", "real"), ("does-not-exist", "invented")],
            against: candidates)

        #expect(picks.map(\.trailID) == ["a"])
    }

    @Test("The same route named twice appears once")
    func dropsDuplicates() {
        let picks = ModelOutputResolver.resolve(
            rawPicks: [("a", "first"), ("a", "second")],
            against: candidates)

        #expect(picks.map(\.trailID) == ["a"])
        #expect(picks.first?.reason == "first")
    }

    @Test("Surrounding whitespace in an id still matches")
    func trimsWhitespace() {
        let picks = ModelOutputResolver.resolve(
            rawPicks: [("  b\n", "  spaced out  ")],
            against: candidates)

        #expect(picks.map(\.trailID) == ["b"])
        #expect(picks.first?.reason == "spaced out")
    }

    @Test("A pick with no reason is dropped rather than shown with a blank line")
    func dropsEmptyReasons() {
        let picks = ModelOutputResolver.resolve(
            rawPicks: [("a", "   "), ("b", "has a reason")],
            against: candidates)

        #expect(picks.map(\.trailID) == ["b"])
    }

    @Test("The model's ordering is preserved — it is the ranking")
    func preservesOrder() {
        let picks = ModelOutputResolver.resolve(
            rawPicks: [("b", "second best first"), ("a", "then this")],
            against: candidates)

        #expect(picks.map(\.trailID) == ["b", "a"])
    }

    @Test("An answer that names nothing real yields no picks, so the caller can fall back")
    func allInvented() {
        let picks = ModelOutputResolver.resolve(
            rawPicks: [("x", "nope"), ("y", "also nope")],
            against: candidates)

        #expect(picks.isEmpty)
    }
}

// MARK: - Reducer

@MainActor
struct RecommendFeatureTests {

    private let candidates = [
        trail("close", km: 5, ascent: 250),
        trail("mid", km: 12, ascent: 700, difficulty: 3),
    ]

    @Test("Appearing reads the model's availability and derives a profile from stored hikes")
    func taskLoadsProfile() async {
        let stored = [hike(km: 6, ascent: 300), hike(km: 7, ascent: 350)]
        let store = TestStore(initialState: RecommendFeature.State()) {
            RecommendFeature()
        } withDependencies: {
            $0.recommendationClient.availability = { .appleIntelligenceNotEnabled }
            $0.storageClient.loadSessions = { stored }
        }

        await store.send(.task) {
            $0.availability = .appleIntelligenceNotEnabled
        }
        await store.receive(\.profileResponse) {
            $0.profile = FitnessProfile.derive(from: stored)
        }
    }

    @Test("An unreadable history is not an error — it just leaves the profile empty")
    func storageFailureIsNotFatal() async {
        struct Boom: Error {}
        let store = TestStore(initialState: RecommendFeature.State()) {
            RecommendFeature()
        } withDependencies: {
            $0.recommendationClient.availability = { .unsupportedOS }
            $0.storageClient.loadSessions = { throw Boom() }
        }

        await store.send(.task)
        await store.receive(\.profileResponse)
        #expect(store.state.profile == nil)
        #expect(store.state.errorMessage == nil)
    }

    @Test("A preset fills the field and asks straight away")
    func presetSubmits() async {
        let candidates = candidates
        let store = TestStore(initialState: RecommendFeature.State(trails: candidates)) {
            RecommendFeature()
        } withDependencies: {
            // These exercise the on-device/local tiers; no service configured.
            $0.trailAdvisorClient.isConfigured = { false }
            $0.recommendationClient.recommend = { query, profile, trails, _ in
                RecommendationResult(
                    engine: .localScoring,
                    picks: HeuristicRecommender.recommend(query: query, profile: profile, trails: trails))
            }
        }

        await store.send(.presetTapped("An easy 5 km recovery walk")) {
            $0.query = "An easy 5 km recovery walk"
        }
        await store.receive(\.submitTapped) {
            $0.isThinking = true
        }
        await store.receive(\.recommendationResponse.success) {
            $0.isThinking = false
            $0.resultTrails = candidates
            $0.result = RecommendationResult(
                engine: .localScoring,
                picks: HeuristicRecommender.recommend(
                    query: "An easy 5 km recovery walk", profile: nil, trails: candidates))
        }

        #expect(store.state.rows.first?.trail.id == "close")
        #expect(store.state.rows.count == 2)
    }

    @Test("A blank query does nothing at all")
    func blankQueryIgnored() async {
        let store = TestStore(initialState: RecommendFeature.State(query: "   ")) {
            RecommendFeature()
        }

        await store.send(.submitTapped)
    }

    @Test("Candidates are fetched when the hiker reaches this tab before Explore has loaded")
    func fetchesCandidatesWhenEmpty() async {
        let candidates = candidates
        let store = TestStore(initialState: RecommendFeature.State(query: "5 km")) {
            RecommendFeature()
        } withDependencies: {
            $0.trailAdvisorClient.isConfigured = { false }
            $0.trailAPIClient.fetchRoutes = { _ in candidates }
            $0.recommendationClient.recommend = { _, _, trails, _ in
                RecommendationResult(
                    engine: .localScoring,
                    picks: [TrailRecommendation(trailID: trails[0].id, reason: "because")])
            }
        }

        await store.send(.submitTapped) { $0.isThinking = true }
        await store.receive(\.recommendationResponse.success) {
            $0.isThinking = false
            $0.trails = candidates
            $0.resultTrails = candidates
            $0.result = RecommendationResult(
                engine: .localScoring,
                picks: [TrailRecommendation(trailID: "close", reason: "because")])
        }
    }

    @Test("A failed recommendation surfaces the reason and stops the spinner")
    func failureSurfaces() async {
        struct Boom: Error, LocalizedError { var errorDescription: String? { "model unavailable" } }
        let store = TestStore(initialState: RecommendFeature.State(query: "5 km", trails: candidates)) {
            RecommendFeature()
        } withDependencies: {
            // These exercise the on-device/local tiers; no service configured.
            $0.trailAdvisorClient.isConfigured = { false }
            $0.recommendationClient.recommend = { _, _, _, _ in throw Boom() }
        }

        await store.send(.submitTapped) { $0.isThinking = true }
        await store.receive(\.recommendationResponse.failure) {
            $0.isThinking = false
            $0.errorMessage = "model unavailable"
        }

        await store.send(.dismissError) { $0.errorMessage = nil }
    }

    @Test("A pick naming a route that is no longer a candidate is dropped, not shown blank")
    func unknownTrailIDDropped() async {
        let candidates = candidates
        let store = TestStore(initialState: RecommendFeature.State(query: "5 km", trails: candidates)) {
            RecommendFeature()
        } withDependencies: {
            // These exercise the on-device/local tiers; no service configured.
            $0.trailAdvisorClient.isConfigured = { false }
            $0.recommendationClient.recommend = { _, _, _, _ in
                RecommendationResult(engine: .onDevice, picks: [
                    TrailRecommendation(trailID: "close", reason: "real"),
                    TrailRecommendation(trailID: "invented-by-the-model", reason: "not real"),
                ])
            }
        }

        await store.send(.submitTapped) { $0.isThinking = true }
        await store.receive(\.recommendationResponse.success) {
            $0.isThinking = false
            $0.resultTrails = candidates
            $0.result = RecommendationResult(engine: .onDevice, picks: [
                TrailRecommendation(trailID: "close", reason: "real"),
                TrailRecommendation(trailID: "invented-by-the-model", reason: "not real"),
            ])
        }

        #expect(store.state.rows.map(\.id) == ["close"])
    }
}

// MARK: - The three engine tiers

@MainActor
struct EngineRoutingTests {

    private let candidates = [trail("close", km: 5, ascent: 250)]

    @Test("The service answers when it is the preference and it is reachable")
    func serviceWins() async {
        let store = TestStore(initialState: RecommendFeature.State(query: "5 km")) {
            RecommendFeature()
        } withDependencies: {
            $0.trailAdvisorClient.isConfigured = { true }
            $0.trailAdvisorClient.recommend = { _, _, _, _, _ in
                ServiceRecommendations(
                    picks: [TrailRecommendation(trailID: "close", reason: "from the service")],
                    candidates: [trail("close", km: 5, ascent: 250)],
                    serviceEngine: "localScoring")
            }
        }
        store.exhaustivity = .off

        await store.send(.submitTapped)
        await store.receive(\.recommendationResponse.success)

        #expect(store.state.result?.engine == .service)
        #expect(store.state.rows.first?.reason == "from the service")
    }

    @Test("An unreachable service degrades instead of failing")
    func serviceDegrades() async {
        struct Offline: Error {}
        let candidates = candidates
        let store = TestStore(initialState: RecommendFeature.State(query: "5 km", trails: candidates)) {
            RecommendFeature()
        } withDependencies: {
            $0.trailAdvisorClient.isConfigured = { true }
            $0.trailAdvisorClient.recommend = { _, _, _, _, _ in throw Offline() }
            $0.recommendationClient.recommend = { query, profile, trails, _ in
                RecommendationResult(
                    engine: .localScoring,
                    picks: HeuristicRecommender.recommend(query: query, profile: profile, trails: trails))
            }
        }
        store.exhaustivity = .off

        await store.send(.submitTapped)
        await store.receive(\.recommendationResponse.success)

        // The hiker still gets a recommendation, and is told what actually ran.
        #expect(store.state.result?.engine == .localScoring)
        #expect(store.state.errorMessage == nil)
        #expect(store.state.rows.count == 1)
        #expect(store.state.result?.note?.hasPrefix("The service was unreachable") == true)
    }

    @Test("A service that answers with nothing is a failure, not an answer")
    func emptyServiceAnswerDegrades() async {
        let candidates = candidates
        let store = TestStore(initialState: RecommendFeature.State(query: "5 km", trails: candidates)) {
            RecommendFeature()
        } withDependencies: {
            $0.trailAdvisorClient.isConfigured = { true }
            $0.trailAdvisorClient.recommend = { _, _, _, _, _ in
                ServiceRecommendations(picks: [], candidates: [], serviceEngine: "localScoring")
            }
            $0.recommendationClient.recommend = { query, profile, trails, _ in
                RecommendationResult(
                    engine: .localScoring,
                    picks: HeuristicRecommender.recommend(query: query, profile: profile, trails: trails))
            }
        }
        store.exhaustivity = .off

        await store.send(.submitTapped)
        await store.receive(\.recommendationResponse.success)

        #expect(store.state.rows.count == 1)
    }

    @Test("Choosing an on-device engine never reaches for the service")
    func preferenceIsHonoured() async {
        let candidates = candidates
        let store = TestStore(initialState: RecommendFeature.State(query: "5 km", trails: candidates)) {
            RecommendFeature()
        } withDependencies: {
            // Left unimplemented on purpose: touching it at all fails this test, which is
            // exactly the assertion — the preference must be honoured, not merely preferred.
            $0.recommendationClient.recommend = { _, _, _, _ in
                RecommendationResult(engine: .localScoring, picks: [])
            }
        }
        store.exhaustivity = .off

        await store.send(.enginePreferenceChanged(.localScoring))
        await store.send(.submitTapped)
        await store.receive(\.recommendationResponse.success)

        #expect(store.state.result?.engine == .localScoring)
        // No "service was unreachable" note: it was never reached for.
        #expect(store.state.result?.note == nil)
    }

    @Test("Choosing this device means no model runs, and no note claims one failed")
    func localScoringRunsNoModel() async {
        let candidates = candidates
        let store = TestStore(initialState: RecommendFeature.State(query: "5 km", trails: candidates)) {
            RecommendFeature()
        } withDependencies: {
            $0.trailAdvisorClient.isConfigured = { false }
            $0.recommendationClient.recommend = { query, profile, trails, allowOnDevice in
                // The whole point: the tier below must be told not to reach upward. The
                // live client would otherwise run the model on iOS 26 and, below it,
                // apologise for an unavailability nobody asked about.
                #expect(allowOnDevice == false)
                return RecommendationResult(
                    engine: .localScoring,
                    picks: HeuristicRecommender.recommend(query: query, profile: profile, trails: trails),
                    note: allowOnDevice ? ModelAvailability.unsupportedOS.explanation : nil)
            }
        }
        store.exhaustivity = .off

        await store.send(.enginePreferenceChanged(.localScoring))
        await store.send(.submitTapped)
        await store.receive(\.recommendationResponse.success)

        #expect(store.state.result?.engine == .localScoring)
        #expect(store.state.result?.note == nil)
    }

    @Test("A service answer names routes without becoming the pool the next run ranks")
    func serviceAnswerDoesNotNarrowThePool() async {
        let pool = candidates
        let store = TestStore(initialState: RecommendFeature.State(query: "5 km", trails: pool)) {
            RecommendFeature()
        } withDependencies: {
            $0.trailAdvisorClient.isConfigured = { true }
            $0.trailAdvisorClient.recommend = { _, _, _, _, _ in
                ServiceRecommendations(
                    picks: [TrailRecommendation(trailID: "elsewhere", reason: "from the service")],
                    candidates: [trail("elsewhere", km: 9, ascent: 60)],
                    serviceEngine: "localScoring")
            }
        }
        store.exhaustivity = .off

        await store.send(.submitTapped)
        await store.receive(\.recommendationResponse.success)

        // The pick renders even though it was never in the pool…
        #expect(store.state.rows.map(\.id) == ["elsewhere"])
        // …and the pool survives intact. Letting a one-route answer replace it would leave
        // the next local run one route to rank, which looks like agreement between engines
        // and is really no choice at all.
        #expect(store.state.trails == pool)
        #expect(store.state.knownTrails.count == pool.count + 1)
    }

    @Test("The constraint envelope carries no health data off the device")
    func privacyBoundary() {
        let profile = FitnessProfile(
            hikeCount: 12, typicalDistanceKm: 7.5, typicalAscentMeters: 380,
            longestDistanceKm: 16, largestAscentMeters: 1_100,
            typicalPaceMinPerKm: 13, averageHeartRate: 128)

        let constraints = profile.serviceConstraints
        let json = String(data: try! JSONEncoder().encode(constraints), encoding: .utf8)!

        // Heart rate is the clearest health signal in the profile; it must not appear.
        #expect(!json.contains("128"))
        #expect(!json.lowercased().contains("heart"))
        // What does go out: the two reference scalars and a ceiling.
        #expect(constraints.referenceDistanceKm == 7.5)
        #expect(constraints.referenceAscentMeters == 380)
        #expect(constraints.paceMinPerKm == 13)
    }
}

// MARK: - Routing

@MainActor
struct RecommendHandoffTests {

    @Test("Choosing a recommendation opens it on the map")
    func recommendationOpensMap() async {
        let picked = trail("close", km: 5, ascent: 250)
        let store = TestStore(initialState: AppFeature.State()) {
            AppFeature()
        }
        store.exhaustivity = .off

        await store.send(.recommend(.trailSelected(picked)))

        #expect(store.state.selectedTab == .map)
        #expect(store.state.map.selectedTrail == picked)
    }

    @Test("Trails loaded by Explore become the pool the recommender chooses from")
    func exploreFeedsRecommender() async {
        let loaded = [trail("a", km: 4, ascent: 100), trail("b", km: 9, ascent: 500)]
        let store = TestStore(initialState: AppFeature.State()) {
            AppFeature()
        }
        store.exhaustivity = .off

        await store.send(.trailList(.searchResponse(.success(loaded))))

        #expect(store.state.recommend.trails == loaded)
        #expect(store.state.map.trails == loaded)
    }
}
