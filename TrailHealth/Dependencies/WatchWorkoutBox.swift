#if os(watchOS)
import Foundation
import HealthKit
import CoreLocation

/// Owns the `HKWorkoutSession` for a hike recorded on the watch.
///
/// It exists because the watch's HealthKit story is push, not pull. The phone asks
/// HealthKit for heart-rate samples with an anchored query; the watch is *given* them by
/// `HKLiveWorkoutBuilder` through a delegate, at workout sampling frequency, and only
/// while a session is running. This class receives those callbacks and republishes them
/// as the same `AsyncStream`s the phone's client exposes, so `SessionFeature` sees one
/// interface and stays a single state machine.
///
/// `@unchecked Sendable`: every mutable field is guarded by `lock`. The delegate callbacks
/// arrive on HealthKit's own queue, the continuations are resumed from there, and the
/// reducer touches this from the main actor.
final class WatchWorkoutBox: NSObject, @unchecked Sendable {

    private let store: HKHealthStore
    private let lock = NSLock()

    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var routeBuilder: HKWorkoutRouteBuilder?

    private var heartRateContinuation: AsyncStream<HeartRateSample>.Continuation?
    private var energyContinuation: AsyncStream<Double>.Continuation?

    init(store: HKHealthStore) {
        self.store = store
        super.init()
    }

    // MARK: Streams

    func heartRates() -> AsyncStream<HeartRateSample> {
        AsyncStream { continuation in
            lock.withLock { heartRateContinuation = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock { self?.heartRateContinuation = nil }
            }
        }
    }

    func activeEnergies() -> AsyncStream<Double> {
        AsyncStream { continuation in
            lock.withLock { energyContinuation = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.lock.withLock { self?.energyContinuation = nil }
            }
        }
    }

    // MARK: Lifecycle

    func begin(at startDate: Date) async throws {
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .hiking
        // `.outdoor` is what tells the watch to power up GPS for the workout. Getting
        // this wrong does not fail — it just quietly records a hike with no route.
        configuration.locationType = .outdoor

        let session = try HKWorkoutSession(healthStore: store, configuration: configuration)
        let builder = session.associatedWorkoutBuilder()
        builder.dataSource = HKLiveWorkoutDataSource(healthStore: store,
                                                     workoutConfiguration: configuration)
        builder.delegate = self
        session.delegate = self

        lock.withLock {
            self.session = session
            self.builder = builder
            self.routeBuilder = HKWorkoutRouteBuilder(healthStore: store, device: nil)
        }

        session.startActivity(with: startDate)
        try await builder.beginCollection(at: startDate)
    }

    func end(with hike: HikingSession) async throws {
        let (session, builder, routeBuilder) = lock.withLock {
            (self.session, self.builder, self.routeBuilder)
        }
        guard let session, let builder else { throw HealthKitError.noActiveWorkout }

        let endDate = hike.endDate ?? Date()
        session.end()
        try await builder.endCollection(at: endDate)
        let workout = try await builder.finishWorkout()

        // The route is attached after the workout exists, because it has to be attached
        // *to* it. A hike with no fixes finishes without a route rather than failing —
        // `finishRoute` rejects an empty series.
        if let routeBuilder, let workout, !hike.locationPoints.isEmpty {
            let locations = hike.locationPoints.map { point in
                CLLocation(
                    coordinate: CLLocationCoordinate2D(latitude: point.latitude,
                                                       longitude: point.longitude),
                    altitude: point.altitude,
                    horizontalAccuracy: kCLLocationAccuracyBest,
                    verticalAccuracy: kCLLocationAccuracyBest,
                    timestamp: point.timestamp)
            }
            try await routeBuilder.insertRouteData(locations)
            try await routeBuilder.finishRoute(with: workout, metadata: nil)
        }

        lock.withLock {
            self.session = nil
            self.builder = nil
            self.routeBuilder = nil
            heartRateContinuation?.finish()
            energyContinuation?.finish()
            heartRateContinuation = nil
            energyContinuation = nil
        }
    }
}

// MARK: - HKLiveWorkoutBuilderDelegate

extension WatchWorkoutBox: HKLiveWorkoutBuilderDelegate {

    func workoutBuilder(
        _ workoutBuilder: HKLiveWorkoutBuilder,
        didCollectDataOf collectedTypes: Set<HKSampleType>
    ) {
        for type in collectedTypes {
            guard let quantityType = type as? HKQuantityType,
                  let statistics = workoutBuilder.statistics(for: quantityType)
            else { continue }

            switch quantityType {
            case HKQuantityType(.heartRate):
                // Most recent, not the average: this drives the live number on screen.
                guard let bpm = statistics.mostRecentQuantity()?
                    .doubleValue(for: .count().unitDivided(by: .minute())) else { continue }
                let timestamp = statistics.mostRecentQuantityDateInterval()?.end ?? Date()
                lock.withLock {
                    _ = heartRateContinuation?.yield(HeartRateSample(timestamp: timestamp, bpm: bpm))
                }

            case HKQuantityType(.activeEnergyBurned):
                // Cumulative, matching what the phone's client publishes.
                guard let kilocalories = statistics.sumQuantity()?
                    .doubleValue(for: .kilocalorie()) else { continue }
                lock.withLock { _ = energyContinuation?.yield(kilocalories) }

            default:
                continue
            }
        }
    }

    func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}
}

// MARK: - HKWorkoutSessionDelegate

extension WatchWorkoutBox: HKWorkoutSessionDelegate {
    func workoutSession(
        _ workoutSession: HKWorkoutSession,
        didChangeTo toState: HKWorkoutSessionState,
        from fromState: HKWorkoutSessionState,
        date: Date
    ) {}

    /// A failed session must not leave the streams open — the reducer would wait forever
    /// for samples that will never arrive.
    func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        lock.withLock {
            heartRateContinuation?.finish()
            energyContinuation?.finish()
            heartRateContinuation = nil
            energyContinuation = nil
        }
    }
}
#endif
