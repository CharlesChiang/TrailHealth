import Foundation
import HealthKit
import Dependencies
import DependenciesMacros

@DependencyClient
struct HealthKitClient: Sendable {
    var requestAuthorization: @Sendable () async throws -> Void
    var startHeartRateStream: @Sendable () -> AsyncStream<HeartRateSample> = { .finished }
    /// Cumulative active energy in kilocalories since the workout began.
    var startActiveEnergyStream: @Sendable () -> AsyncStream<Double> = { .finished }
    var beginWorkout: @Sendable (_ startDate: Date) async throws -> Void
    var endWorkout: @Sendable (_ session: HikingSession) async throws -> Void
}

// MARK: - DependencyKey

extension HealthKitClient: DependencyKey {

    #if os(watchOS)
    /// On the watch a hike is an `HKWorkoutSession`, not a set of queries.
    ///
    /// The difference is not stylistic. A workout session is what keeps the app running
    /// with the wrist down, what puts the hike on the workout screen, and what makes the
    /// watch sample heart rate at workout frequency instead of its idle every-few-minutes
    /// cadence. Polling with anchored queries the way the phone does would return the
    /// sparse background data and quietly record a worse hike.
    ///
    /// So heart rate and energy arrive through `HKLiveWorkoutBuilder`'s delegate and are
    /// bridged into the same `AsyncStream`s the phone's implementation exposes. The
    /// interface is identical on both platforms, which is what lets `SessionFeature` be
    /// one state machine rather than two.
    static let liveValue: HealthKitClient = {
        let store = HKHealthStore()
        let workout = WatchWorkoutBox(store: store)

        return HealthKitClient(
            requestAuthorization: {
                guard HKHealthStore.isHealthDataAvailable() else {
                    throw HealthKitError.unavailable
                }
                let share: Set<HKSampleType> = [
                    HKWorkoutType.workoutType(),
                    HKSeriesType.workoutRoute(),
                ]
                let read: Set<HKObjectType> = [
                    HKQuantityType(.heartRate),
                    HKQuantityType(.activeEnergyBurned),
                    HKQuantityType(.distanceWalkingRunning),
                ]
                try await store.requestAuthorization(toShare: share, read: read)
            },
            startHeartRateStream: { workout.heartRates() },
            startActiveEnergyStream: { workout.activeEnergies() },
            beginWorkout: { startDate in try await workout.begin(at: startDate) },
            endWorkout: { session in try await workout.end(with: session) }
        )
    }()
    #else
    static let liveValue: HealthKitClient = {
        let store = HKHealthStore()
        let builder = WorkoutBuilderBox()

        return HealthKitClient(
            requestAuthorization: {
                guard HKHealthStore.isHealthDataAvailable() else {
                    throw HealthKitError.unavailable
                }
                let share: Set<HKSampleType> = [HKWorkoutType.workoutType()]
                let read: Set<HKObjectType> = [
                    HKQuantityType(.heartRate),
                    HKQuantityType(.activeEnergyBurned),
                ]
                try await store.requestAuthorization(toShare: share, read: read)
            },

            startHeartRateStream: {
                quantityStream(store: store, type: HKQuantityType(.heartRate)) { sample in
                    HeartRateSample(
                        timestamp: sample.startDate,
                        bpm: sample.quantity.doubleValue(for: .count().unitDivided(by: .minute()))
                    )
                }
            },

            startActiveEnergyStream: {
                // Active energy arrives as discrete deltas; accumulate into a running total.
                let raw = quantityStream(store: store, type: HKQuantityType(.activeEnergyBurned)) {
                    $0.quantity.doubleValue(for: .kilocalorie())
                }
                return AsyncStream { continuation in
                    let task = Task {
                        var total: Double = 0
                        for await delta in raw {
                            total += delta
                            continuation.yield(total)
                        }
                        continuation.finish()
                    }
                    continuation.onTermination = { _ in task.cancel() }
                }
            },

            beginWorkout: { startDate in
                let configuration = HKWorkoutConfiguration()
                configuration.activityType = .hiking
                configuration.locationType = .outdoor
                let workoutBuilder = HKWorkoutBuilder(
                    healthStore: store,
                    configuration: configuration,
                    device: .local()
                )
                try await workoutBuilder.beginCollection(at: startDate)
                await builder.set(workoutBuilder)
            },

            endWorkout: { session in
                guard let workoutBuilder = await builder.take() else {
                    throw HealthKitError.noActiveWorkout
                }
                let endDate = session.endDate ?? Date()

                if session.activeCalories > 0 {
                    let sample = HKQuantitySample(
                        type: HKQuantityType(.activeEnergyBurned),
                        quantity: HKQuantity(unit: .kilocalorie(), doubleValue: session.activeCalories),
                        start: session.startDate,
                        end: endDate
                    )
                    try await workoutBuilder.addSamples([sample])
                }

                if !session.heartRateSamples.isEmpty {
                    let unit = HKUnit.count().unitDivided(by: .minute())
                    let samples = session.heartRateSamples.map { sample in
                        HKQuantitySample(
                            type: HKQuantityType(.heartRate),
                            quantity: HKQuantity(unit: unit, doubleValue: sample.bpm),
                            start: sample.timestamp,
                            end: sample.timestamp
                        )
                    }
                    try await workoutBuilder.addSamples(samples)
                }

                let distance = session.totalDistanceMeters
                if distance > 0 {
                    let sample = HKQuantitySample(
                        type: HKQuantityType(.distanceWalkingRunning),
                        quantity: HKQuantity(unit: .meter(), doubleValue: distance),
                        start: session.startDate,
                        end: endDate
                    )
                    try await workoutBuilder.addSamples([sample])
                }

                try await workoutBuilder.endCollection(at: endDate)
                _ = try await workoutBuilder.finishWorkout()
            }
        )
    }()

    /// Simulator-friendly values: a heart rate that drifts realistically and
    /// energy that accrues at roughly a hiking pace.
    #endif

    static let previewValue = HealthKitClient(
        requestAuthorization: {},
        startHeartRateStream: {
            AsyncStream { continuation in
                let task = Task {
                    var bpm: Double = 110
                    var direction = 1.0
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(2))
                        bpm += direction * Double.random(in: 1...4)
                        if bpm > 158 { direction = -1 }
                        if bpm < 88 { direction = 1 }
                        continuation.yield(HeartRateSample(timestamp: Date(), bpm: bpm))
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        },
        startActiveEnergyStream: {
            AsyncStream { continuation in
                let task = Task {
                    var total: Double = 0
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(5))
                        total += Double.random(in: 4...8)
                        continuation.yield(total)
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        },
        beginWorkout: { _ in },
        endWorkout: { _ in }
    )

    static let testValue = HealthKitClient()
}

extension DependencyValues {
    var healthKitClient: HealthKitClient {
        get { self[HealthKitClient.self] }
        set { self[HealthKitClient.self] = newValue }
    }
}

// MARK: - Errors

enum HealthKitError: LocalizedError {
    case unavailable
    case noActiveWorkout
    /// `finishWorkout()` did not return in time — see `SessionFeature.stopTapped`.
    case exportTimedOut

    var errorDescription: String? {
        switch self {
        case .exportTimedOut:  return "The Health app didn't respond in time."
        case .unavailable:     return "HealthKit is not available on this device."
        case .noActiveWorkout: return "No workout was in progress to save."
        }
    }
}

// MARK: - Internals

/// Bridges `HKAnchoredObjectQuery`'s callback API to an `AsyncStream`, mapping each
/// incoming sample with `transform`. Cancelling the stream stops the query.
private func quantityStream<T: Sendable>(
    store: HKHealthStore,
    type: HKQuantityType,
    transform: @escaping @Sendable (HKQuantitySample) -> T
) -> AsyncStream<T> {
    AsyncStream { continuation in
        let handler: @Sendable (HKAnchoredObjectQuery, [HKSample]?, [HKDeletedObject]?, HKQueryAnchor?, Error?) -> Void = { _, samples, _, _, error in
            guard error == nil else {
                continuation.finish()
                return
            }
            for sample in samples?.compactMap({ $0 as? HKQuantitySample }) ?? [] {
                continuation.yield(transform(sample))
            }
        }

        let query = HKAnchoredObjectQuery(
            type: type,
            predicate: HKQuery.predicateForSamples(withStart: Date(), end: nil),
            anchor: nil,
            limit: HKObjectQueryNoLimit,
            resultsHandler: handler
        )
        query.updateHandler = handler

        store.execute(query)
        continuation.onTermination = { _ in store.stop(query) }
    }
}

/// Holds the in-flight `HKWorkoutBuilder` between `beginWorkout` and `endWorkout`.
private actor WorkoutBuilderBox {
    private var builder: HKWorkoutBuilder?

    func set(_ builder: HKWorkoutBuilder) { self.builder = builder }

    func take() -> HKWorkoutBuilder? {
        defer { builder = nil }
        return builder
    }
}
