import Foundation
import ComposableArchitecture
import CoreLocation

@Reducer
struct SessionFeature {
    @ObservableState
    struct State: Equatable {
        var status: Status = .idle
        var currentSession: HikingSession?
        var liveHeartRate: Double?
        var locationAuthStatus: LocationAuthStatus = .unknown
        var elapsedSeconds: Int = 0
        var errorMessage: String?
        /// True when `errorMessage` reports something the hike survived, so the alert
        /// can say so instead of implying the recording was lost.
        var errorIsAdvisory = false

        enum Status: Equatable { case idle, recording, paused, saving, completed }
        enum LocationAuthStatus: Equatable { case unknown, denied, authorized }

        /// `.completed` counts as ready.
        ///
        /// It did not, and the result was that a hike could only be recorded once per
        /// launch: `.sessionCompleted` leaves the status at `.completed` and nothing ever
        /// moved it back. On the phone the bug hid behind the tab switch to History — the
        /// dead Record screen was one tab away and said "Hike Saved", which reads like a
        /// destination rather than a dead end. On the watch there is no tab to hide it.
        ///
        /// `startTapped` itself never checked the status, so this is the whole fix.
        var canStart: Bool {
            (status == .idle || status == .completed) && locationAuthStatus == .authorized
        }
        var distanceKm: Double { (currentSession?.totalDistanceMeters ?? 0) / 1000 }
        var ascentMeters: Double { currentSession?.elevationGainMeters ?? 0 }
        var activeCalories: Double { currentSession?.activeCalories ?? 0 }
    }

    enum Action {
        // User intent
        case startTapped
        case pauseTapped
        case resumeTapped
        case stopTapped
        case dismissError

        // Effect feedback
        case timerTick
        case locationUpdate(LocationUpdate)
        case heartRateUpdate(HeartRateSample)
        case activeEnergyUpdate(Double)
        case sessionCompleted
        /// A fatal problem — the hike could not be persisted.
        case failed(String)
        /// The hike is safely stored, but copying it to the Health app failed.
        case exportFailed(String)

        // Lifecycle
        case task
    }

    @Dependency(\.locationClient) var locationClient
    @Dependency(\.healthKitClient) var healthKitClient
    @Dependency(\.storageClient) var storageClient
    @Dependency(\.continuousClock) var clock
    // Injected so session IDs and timestamps are deterministic under test.
    @Dependency(\.uuid) var uuid
    @Dependency(\.date.now) var now

    private enum CancelID { case location, heartRate, energy, timer }


    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {

            case .task:
                locationClient.requestAlwaysAuthorization()
                return .run { send in
                    for await update in locationClient.startUpdating() {
                        await send(.locationUpdate(update))
                    }
                }
                .cancellable(id: CancelID.location, cancelInFlight: true)

            case .startTapped:
                guard state.locationAuthStatus == .authorized else { return .none }
                let session = HikingSession(id: uuid(), startDate: now)
                state.currentSession = session
                state.status = .recording
                state.elapsedSeconds = 0
                state.errorMessage = nil

                return .merge(
                    .run { send in
                        do {
                            try await storageClient.saveSession(session: session)
                            try await healthKitClient.requestAuthorization()
                            try await healthKitClient.beginWorkout(startDate: session.startDate)
                        } catch {
                            // The hike keeps recording locally even if HealthKit is
                            // unavailable — surfaced, never silently swallowed.
                            await send(.failed(error.localizedDescription))
                        }
                    },
                    timerEffect(),
                    .run { send in
                        for await sample in healthKitClient.startHeartRateStream() {
                            await send(.heartRateUpdate(sample))
                        }
                    }
                    .cancellable(id: CancelID.heartRate, cancelInFlight: true),
                    .run { send in
                        for await kilocalories in healthKitClient.startActiveEnergyStream() {
                            await send(.activeEnergyUpdate(kilocalories))
                        }
                    }
                    .cancellable(id: CancelID.energy, cancelInFlight: true)
                )

            case .pauseTapped:
                guard state.status == .recording else { return .none }
                state.status = .paused
                state.currentSession?.status = .paused
                return .cancel(id: CancelID.timer)

            case .resumeTapped:
                guard state.status == .paused else { return .none }
                state.status = .recording
                state.currentSession?.status = .recording
                return timerEffect()

            case .stopTapped:
                guard var session = state.currentSession else { return .none }
                let endDate = now
                session.endDate = endDate
                session.status = .completed
                // No HealthKit energy (typical without a paired Watch) — fall back
                // to the MET estimate rather than reporting a hike that burned zero.
                if session.activeCalories == 0 {
                    session.activeCalories = session.estimatedActiveCalories
                }
                state.currentSession = session
                state.status = .saving

                return .merge(
                    .cancel(id: CancelID.timer),
                    .cancel(id: CancelID.heartRate),
                    .cancel(id: CancelID.energy),
                    .run { [session] send in
                        // Local persistence is the source of truth. If this fails the
                        // hike really is at risk, so the save stays open and reportable.
                        do {
                            try await storageClient.saveSession(session: session)
                            try await storageClient.finishSession(
                                sessionID: session.id,
                                endDate: session.endDate ?? Date()
                            )
                        } catch {
                            await send(.failed(error.localizedDescription))
                            return
                        }

                        // The hike is safe from here, so the screen moves on **before**
                        // HealthKit is asked for anything.
                        await send(.sessionCompleted)

                        // HealthKit is a secondary destination and is no longer waited on.
                        // Authorization can be declined or revoked, and — the reason this
                        // moved below `sessionCompleted` — `finishWorkout()` can simply
                        // never return. On a watch whose workout session failed to start
                        // it does exactly that, and awaiting it left the hike sitting in
                        // `.saving` for ever: both buttons disabled, no error, no way out.
                        //
                        // A timeout was the obvious fix and the wrong one. A task group
                        // still awaits its children when the scope ends, and the hung call
                        // ignores cancellation, so the group hangs exactly as before.
                        // Not waiting is the only thing that actually works, and it costs
                        // nothing: a hike already on disk gains nothing from the hiker
                        // watching a spinner while a daemon decides whether to answer.
                        do {
                            try await healthKitClient.endWorkout(session: session)
                        } catch {
                            await send(.exportFailed(error.localizedDescription))
                        }
                    }
                )

            case .sessionCompleted:
                state.status = .completed
                state.currentSession = nil
                state.liveHeartRate = nil
                state.elapsedSeconds = 0
                return .none

            case .timerTick:
                guard state.status == .recording else { return .none }
                state.elapsedSeconds += 1
                return .none

            case let .locationUpdate(.location(point)):
                guard state.status == .recording,
                      let sessionID = state.currentSession?.id else { return .none }
                state.currentSession?.locationPoints.append(point)
                return .run { send in
                    do {
                        try await storageClient.appendLocationPoint(sessionID: sessionID, point: point)
                    } catch {
                        await send(.failed(error.localizedDescription))
                    }
                }

            case let .locationUpdate(.authorizationChanged(status)):
                switch status {
                case .authorizedAlways, .authorizedWhenInUse:
                    state.locationAuthStatus = .authorized
                case .denied, .restricted:
                    state.locationAuthStatus = .denied
                default:
                    state.locationAuthStatus = .unknown
                }
                return .none

            case let .locationUpdate(.failed(message)):
                state.errorMessage = message
                state.errorIsAdvisory = true
                return .none

            case let .heartRateUpdate(sample):
                state.liveHeartRate = sample.bpm
                guard state.status == .recording,
                      let sessionID = state.currentSession?.id else { return .none }
                state.currentSession?.heartRateSamples.append(sample)
                return .run { send in
                    do {
                        try await storageClient.appendHeartRateSample(sessionID: sessionID, sample: sample)
                    } catch {
                        await send(.failed(error.localizedDescription))
                    }
                }

            case let .activeEnergyUpdate(kilocalories):
                guard state.status == .recording,
                      let sessionID = state.currentSession?.id else { return .none }
                state.currentSession?.activeCalories = kilocalories
                return .run { _ in
                    try? await storageClient.updateSessionEnergy(
                        sessionID: sessionID,
                        kilocalories: kilocalories
                    )
                }

            case let .failed(message):
                state.errorMessage = message
                state.errorIsAdvisory = false
                // Return to recording so the user can retry rather than lose the hike.
                if state.status == .saving { state.status = .recording }
                return .none

            case let .exportFailed(message):
                // Non-fatal: the hike is on disk. Surface it without unwinding the save.
                state.errorMessage = "Your hike is saved on this device, but it couldn't "
                    + "be added to the Health app: \(message)"
                state.errorIsAdvisory = true
                return .none

            case .dismissError:
                state.errorMessage = nil
                state.errorIsAdvisory = false
                return .none
            }
        }
    }

    private func timerEffect() -> Effect<Action> {
        .run { send in
            for await _ in clock.timer(interval: .seconds(1)) {
                await send(.timerTick)
            }
        }
        .cancellable(id: CancelID.timer, cancelInFlight: true)
    }
}
