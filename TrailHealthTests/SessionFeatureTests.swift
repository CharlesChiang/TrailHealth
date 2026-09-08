import Foundation
import Testing
import ComposableArchitecture
@testable import TrailHealth

/// Exercises the full recording state machine with fake dependencies — no
/// CoreLocation, HealthKit, or disk involved.
@MainActor
struct SessionFeatureTests {

    // MARK: Authorization

    @Test("Granting location authorization enables Start")
    func authorizationGranted() async {
        let store = makeStore()

        await store.send(.locationUpdate(.authorizationChanged(.authorizedAlways))) {
            $0.locationAuthStatus = .authorized
        }

        #expect(store.state.canStart)
    }

    @Test("Denied location authorization keeps Start disabled")
    func authorizationDenied() async {
        let store = makeStore()

        await store.send(.locationUpdate(.authorizationChanged(.denied))) {
            $0.locationAuthStatus = .denied
        }

        #expect(!store.state.canStart)
    }

    @Test("Start is refused while authorization is unknown")
    func startRefusedWithoutAuthorization() async {
        let store = makeStore()

        await store.send(.startTapped)

        #expect(store.state.currentSession == nil)
        #expect(store.state.status == .idle)
    }

    // MARK: Lifecycle

    @Test("Start creates a session with the injected id and timestamp")
    func startCreatesSession() async {
        let store = makeStore(state: authorizedState())

        await store.send(.startTapped) {
            $0.status = .recording
            $0.elapsedSeconds = 0
            $0.currentSession = HikingSession(id: UUID(0), startDate: .fixture)
        }

        await store.send(.stopTapped) {
            $0.status = .saving
            $0.currentSession?.endDate = .fixture
            $0.currentSession?.status = .completed
            // No HealthKit energy arrived, so the MET estimate stands in.
            let estimate = $0.currentSession?.estimatedActiveCalories ?? 0
            $0.currentSession?.activeCalories = estimate
        }
        await store.receive(\.sessionCompleted) {
            $0.status = .completed
            $0.currentSession = nil
        }
    }

    @Test("Pause stops the clock and Resume restarts it, keeping the session")
    func pauseAndResume() async {
        var state = authorizedState()
        state.status = .recording
        state.currentSession = HikingSession(id: UUID(0), startDate: .fixture)
        state.elapsedSeconds = 120

        let clock = TestClock()
        let store = makeStore(state: state) { $0.continuousClock = clock }

        await store.send(.pauseTapped) {
            $0.status = .paused
            $0.currentSession?.status = .paused
        }
        #expect(store.state.currentSession != nil)
        #expect(store.state.elapsedSeconds == 120)

        // The clock keeps running, but pausing cancelled the timer effect, so no
        // tick arrives and the elapsed count holds.
        await clock.advance(by: .seconds(3))
        #expect(store.state.elapsedSeconds == 120)

        // A tick that somehow arrived while paused would still be ignored.
        await store.send(.timerTick)

        await store.send(.resumeTapped) {
            $0.status = .recording
            $0.currentSession?.status = .recording
        }

        // Resume restarts the timer effect, so the clock drives the count again.
        await clock.advance(by: .seconds(1))
        await store.receive(\.timerTick) { $0.elapsedSeconds = 121 }

        await store.send(.stopTapped) {
            $0.status = .saving
            $0.currentSession?.endDate = .fixture
            $0.currentSession?.status = .completed
            let estimate = $0.currentSession?.estimatedActiveCalories ?? 0
            $0.currentSession?.activeCalories = estimate
        }
        await store.receive(\.sessionCompleted) {
            $0.status = .completed
            $0.currentSession = nil
            $0.elapsedSeconds = 0
        }
    }

    // MARK: Data capture

    @Test("Location fixes are appended while recording")
    func locationFixesAppended() async {
        let store = makeStore(state: recordingState())
        let point = LocationPoint.fixture(altitude: 1_200)

        await store.send(.locationUpdate(.location(point))) {
            $0.currentSession?.locationPoints = [point]
        }
    }

    @Test("Location fixes are ignored when not recording")
    func locationFixesIgnoredWhenPaused() async {
        var state = recordingState()
        state.status = .paused

        let store = makeStore(state: state)
        await store.send(.locationUpdate(.location(.fixture(altitude: 900))))

        #expect(store.state.currentSession?.locationPoints.isEmpty == true)
    }

    @Test("Heart rate updates the live readout and the session")
    func heartRateCaptured() async {
        let store = makeStore(state: recordingState())
        let sample = HeartRateSample(timestamp: .fixture, bpm: 145)

        await store.send(.heartRateUpdate(sample)) {
            $0.liveHeartRate = 145
            $0.currentSession?.heartRateSamples = [sample]
        }
    }

    @Test("Active energy from HealthKit becomes the calorie total")
    func activeEnergyCaptured() async {
        let store = makeStore(state: recordingState())

        await store.send(.activeEnergyUpdate(240)) {
            $0.currentSession?.activeCalories = 240
        }
        await store.send(.activeEnergyUpdate(310)) {
            $0.currentSession?.activeCalories = 310
        }

        #expect(store.state.activeCalories == 310)
    }

    @Test("HealthKit energy is kept on stop rather than replaced by the estimate")
    func healthKitEnergyWins() async {
        let store = makeStore(state: recordingState())

        await store.send(.activeEnergyUpdate(512)) {
            $0.currentSession?.activeCalories = 512
        }
        await store.send(.stopTapped) {
            $0.status = .saving
            $0.currentSession?.endDate = .fixture
            $0.currentSession?.status = .completed
        }
        await store.receive(\.sessionCompleted) {
            $0.status = .completed
            $0.currentSession = nil
            $0.liveHeartRate = nil
        }
    }

    // MARK: Failure handling

    @Test("A storage failure surfaces instead of being swallowed")
    func storageFailureSurfaces() async {
        let store = makeStore(state: recordingState()) {
            $0.storageClient.appendLocationPoint = { _, _ in
                throw StorageError.statementFailed("disk full")
            }
        }

        await store.send(.locationUpdate(.location(.fixture(altitude: 1_000)))) {
            $0.currentSession?.locationPoints = [.fixture(altitude: 1_000)]
        }
        await store.receive(\.failed) {
            $0.errorMessage = StorageError.statementFailed("disk full").localizedDescription
        }

        await store.send(.dismissError) { $0.errorMessage = nil }
    }

    @Test("A HealthKit export failure still completes and keeps the hike")
    func healthKitFailureDoesNotLoseHike() async {
        let store = makeStore(state: recordingState()) {
            $0.healthKitClient.endWorkout = { _ in throw HealthKitError.noActiveWorkout }
        }

        await store.send(.stopTapped) {
            $0.status = .saving
            $0.currentSession?.endDate = .fixture
            $0.currentSession?.status = .completed
            let estimate = $0.currentSession?.estimatedActiveCalories ?? 0
            $0.currentSession?.activeCalories = estimate
        }
        // **Completion comes first, and the order is the point.** HealthKit used to be
        // awaited before `sessionCompleted`, which held the hike hostage to a call that
        // can hang rather than throw — on a watch whose workout session failed to start,
        // `finishWorkout()` never returns and the screen stays on "saving" for ever.
        await store.receive(\.sessionCompleted) {
            $0.status = .completed
            $0.currentSession = nil
        }
        // The export result still arrives, as an advisory about a hike already saved.
        await store.receive(\.exportFailed) {
            $0.errorMessage = "Your hike is saved on this device, but it couldn't be added "
                + "to the Health app: " + HealthKitError.noActiveWorkout.localizedDescription
            $0.errorIsAdvisory = true
        }
    }

    @Test("A storage failure on stop keeps the hike recoverable instead of completing")
    func storageFailureOnStopBlocksCompletion() async {
        let store = makeStore(state: recordingState()) {
            $0.storageClient.saveSession = { _ in throw StorageError.statementFailed("disk full") }
        }

        await store.send(.stopTapped) {
            $0.status = .saving
            $0.currentSession?.endDate = .fixture
            $0.currentSession?.status = .completed
            let estimate = $0.currentSession?.estimatedActiveCalories ?? 0
            $0.currentSession?.activeCalories = estimate
        }
        await store.receive(\.failed) {
            $0.errorMessage = StorageError.statementFailed("disk full").localizedDescription
            $0.status = .recording
        }

        // The session is still in hand, so the user can try finishing again.
        #expect(store.state.currentSession != nil)
    }

    @Test("A location error is reported without ending the hike")
    func locationErrorReported() async {
        let store = makeStore(state: recordingState())

        await store.send(.locationUpdate(.failed("GPS signal lost"))) {
            $0.errorMessage = "GPS signal lost"
            $0.errorIsAdvisory = true
        }

        #expect(store.state.status == .recording)
        #expect(store.state.currentSession != nil)
    }
}

// MARK: - Fixtures

private extension SessionFeatureTests {
    func makeStore(
        state: SessionFeature.State = SessionFeature.State(),
        overrides: (inout DependencyValues) -> Void = { _ in }
    ) -> TestStoreOf<SessionFeature> {
        TestStore(initialState: state) {
            SessionFeature()
        } withDependencies: {
            $0.continuousClock = TestClock()
            $0.uuid = .incrementing
            $0.date = .constant(.fixture)
            $0.locationClient = .quiet
            $0.healthKitClient = .quiet
            $0.storageClient = .quiet
            overrides(&$0)
        }
    }

    func authorizedState() -> SessionFeature.State {
        var state = SessionFeature.State()
        state.locationAuthStatus = .authorized
        return state
    }

    func recordingState() -> SessionFeature.State {
        var state = authorizedState()
        state.status = .recording
        state.currentSession = HikingSession(id: UUID(0), startDate: .fixture)
        return state
    }
}

extension Date {
    static let fixture = Date(timeIntervalSince1970: 1_700_000_000)
}

extension LocationPoint {
    static func fixture(altitude: Double, offset: Double = 0) -> LocationPoint {
        LocationPoint(
            timestamp: .fixture,
            latitude: 47.42 + offset,
            longitude: 10.99,
            altitude: altitude,
            horizontalAccuracy: 8,
            speed: 1.2
        )
    }
}

// Neutral doubles that never emit; each test overrides only what it cares about.

extension LocationClient {
    static let quiet = LocationClient(
        requestAlwaysAuthorization: {},
        startUpdating: { .finished },
        stopUpdating: {}
    )
}

extension HealthKitClient {
    static let quiet = HealthKitClient(
        requestAuthorization: {},
        startHeartRateStream: { .finished },
        startActiveEnergyStream: { .finished },
        beginWorkout: { _ in },
        endWorkout: { _ in }
    )
}

extension StorageClient {
    static let quiet = StorageClient(
        loadSessions: { [] },
        loadSession: { _ in nil },
        saveSession: { _ in },
        importSession: { _ in },
        deleteSession: { _ in },
        appendLocationPoint: { _, _ in },
        appendHeartRateSample: { _, _ in },
        updateSessionEnergy: { _, _ in },
        finishSession: { _, _ in },
        loadTile: { _ in nil },
        saveTile: { _, _ in },
        tileExists: { _ in false },
        tileCacheBytes: { 0 },
        clearTileCache: {}
    )
    /// A finished hike must not end the app's ability to record.
    ///
    /// `sessionCompleted` leaves the status at `.completed`, and `canStart` used to
    /// require `.idle` — so one hike per launch, with no error and nothing on screen to
    /// explain it. On the phone the tab switch to History hid it; on the watch, where the
    /// same reducer runs with no tabs, it was the first thing that happened.
    @Test("A second hike can be started after the first one finishes")
    func canRecordAgainAfterCompleting() async {
        let store = await TestStore(
            initialState: SessionFeature.State(
                status: .completed, locationAuthStatus: .authorized)
        ) {
            SessionFeature()
        }
        #expect(store.state.canStart)
    }

}
