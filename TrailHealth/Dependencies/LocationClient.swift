import Foundation
import CoreLocation
import Dependencies
import DependenciesMacros

@DependencyClient
struct LocationClient: Sendable {
    var requestAlwaysAuthorization: @Sendable () -> Void
    var startUpdating: @Sendable () -> AsyncStream<LocationUpdate> = { .finished }
    var stopUpdating: @Sendable () -> Void
}

enum LocationUpdate: Sendable, Equatable {
    case location(LocationPoint)
    case authorizationChanged(CLAuthorizationStatus)
    case failed(String)
}

// MARK: - DependencyKey

extension LocationClient: DependencyKey {
    static let liveValue: LocationClient = {
        // CLLocationManager is main-actor bound, so creation is deferred into a
        // @MainActor context rather than happening in this synchronous initializer.
        let holder = ManagerHolder()
        return LocationClient(
            requestAlwaysAuthorization: {
                Task { @MainActor in holder.manager().requestAlwaysAuthorization() }
            },
            startUpdating: {
                AsyncStream { continuation in
                    Task { @MainActor in
                        holder.manager().startUpdates(continuation: continuation)
                    }
                    continuation.onTermination = { _ in
                        Task { @MainActor in holder.manager().stopUpdates() }
                    }
                }
            },
            stopUpdating: {
                Task { @MainActor in holder.manager().stopUpdates() }
            }
        )
    }()

    /// Replays a synthetic ascent so the Record tab is demonstrable in the Simulator.
    static let previewValue = LocationClient(
        requestAlwaysAuthorization: {},
        startUpdating: {
            AsyncStream { continuation in
                let task = Task {
                    continuation.yield(.authorizationChanged(.authorizedAlways))
                    let base = CLLocationCoordinate2D(latitude: 47.42, longitude: 10.987)
                    for step in 0..<600 {
                        try? await Task.sleep(for: .seconds(1))
                        guard !Task.isCancelled else { break }
                        let t = Double(step) / 600
                        continuation.yield(.location(LocationPoint(
                            timestamp: Date(),
                            latitude: base.latitude + t * 0.04,
                            longitude: base.longitude + t * 0.08,
                            altitude: 700 + t * 2_200,
                            horizontalAccuracy: 8,
                            speed: 1.2
                        )))
                    }
                    continuation.finish()
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        },
        stopUpdating: {}
    )

    static let testValue = LocationClient()
}

extension DependencyValues {
    var locationClient: LocationClient {
        get { self[LocationClient.self] }
        set { self[LocationClient.self] = newValue }
    }
}

// MARK: - Internals

/// Stores the manager without being main-actor isolated itself, so `liveValue` can
/// be built synchronously while the manager is only ever touched on the main actor.
private final class ManagerHolder: @unchecked Sendable {
    private var stored: LocationManagerProxy?

    @MainActor
    func manager() -> LocationManagerProxy {
        if let stored { return stored }
        let created = LocationManagerProxy()
        stored = created
        return created
    }
}

@MainActor
private final class LocationManagerProxy: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private var continuation: AsyncStream<LocationUpdate>.Continuation?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 5
        manager.activityType = .fitness
        #if !os(watchOS)
        // Unavailable on watchOS, and unnecessary there: what keeps location flowing on
        // the watch is the running `HKWorkoutSession`, not this flag. On iOS it matters —
        // CoreLocation will otherwise pause updates when it thinks the user has stopped,
        // which on a rest break silently ends the track.
        manager.pausesLocationUpdatesAutomatically = false
        #endif
    }

    func requestAlwaysAuthorization() {
        manager.requestAlwaysAuthorization()
    }

    func startUpdates(continuation: AsyncStream<LocationUpdate>.Continuation) {
        self.continuation = continuation
        continuation.yield(.authorizationChanged(manager.authorizationStatus))
        // Only legal once "Always" has been granted; setting it earlier traps.
        if manager.authorizationStatus == .authorizedAlways {
            manager.allowsBackgroundLocationUpdates = true
        }
        manager.startUpdatingLocation()
    }

    func stopUpdates() {
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        continuation?.finish()
        continuation = nil
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let points = locations
            .filter { $0.horizontalAccuracy >= 0 && $0.horizontalAccuracy < 50 }
            .map(LocationPoint.init(from:))
        guard !points.isEmpty else { return }
        Task { @MainActor in
            for point in points { self.continuation?.yield(.location(point)) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // `locationUnknown` means "no fix yet" — CoreLocation keeps trying on its own,
        // and it fires routinely indoors, in the Simulator, and at the start of a hike
        // before the GPS settles. Surfacing it would train the user to dismiss alerts
        // during the exact activity the app exists for. Genuine failures still surface.
        if let clError = error as? CLError, clError.code == .locationUnknown { return }

        let message = error.localizedDescription
        Task { @MainActor in self.continuation?.yield(.failed(message)) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            if status == .authorizedAlways {
                self.manager.allowsBackgroundLocationUpdates = true
            }
            self.continuation?.yield(.authorizationChanged(status))
        }
    }
}
