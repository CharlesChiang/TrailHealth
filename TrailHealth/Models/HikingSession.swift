import Foundation
import CoreLocation

// Represents both an in-progress and a completed hike.
// Designed to survive app crashes: each field is written incrementally to StorageClient
// rather than saved atomically at session end.
struct HikingSession: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    var startDate: Date
    var endDate: Date?
    var status: Status
    var locationPoints: [LocationPoint]
    var heartRateSamples: [HeartRateSample]
    var activeCalories: Double
    var trailID: String?          // nil if a free-form hike (not following a saved trail)

    enum Status: String, Codable, Equatable, Sendable {
        case recording, paused, completed
    }

    var duration: TimeInterval {
        let end = endDate ?? Date()
        return end.timeIntervalSince(startDate)
    }

    var totalDistanceMeters: Double {
        guard locationPoints.count > 1 else { return 0 }
        return zip(locationPoints, locationPoints.dropFirst()).reduce(0) { total, pair in
            total + pair.0.distance(to: pair.1)
        }
    }

    var elevationGainMeters: Double {
        guard locationPoints.count > 1 else { return 0 }
        return zip(locationPoints, locationPoints.dropFirst()).reduce(0) { acc, pair in
            let delta = pair.1.altitude - pair.0.altitude
            return acc + max(0, delta)
        }
    }

    var averageHeartRate: Double? {
        guard !heartRateSamples.isEmpty else { return nil }
        return heartRateSamples.map(\.bpm).reduce(0, +) / Double(heartRateSamples.count)
    }

    var maxHeartRate: Double? { heartRateSamples.map(\.bpm).max() }

    /// Fallback used when HealthKit reports no active energy — which is the normal
    /// case on an iPhone with no paired Apple Watch.
    ///
    /// MET-based: kcal = MET × bodyMass(kg) × hours. Hiking sits at MET 6 on the flat
    /// and rises with gradient; the Compendium of Physical Activities puts steep
    /// uphill hiking near MET 9. Body mass defaults to 70 kg because this demo does
    /// not read `HKQuantityTypeIdentifier.bodyMass`.
    var estimatedActiveCalories: Double {
        let hours = duration / 3600
        guard hours > 0 else { return 0 }
        let distance = totalDistanceMeters
        let gradient = distance > 0 ? elevationGainMeters / distance : 0
        let met = min(9.0, 6.0 + gradient * 30)
        let bodyMassKg = 70.0
        return met * bodyMassKg * hours
    }

    init(id: UUID = .init(), startDate: Date = .now, trailID: String? = nil) {
        self.id = id
        self.startDate = startDate
        self.endDate = nil
        self.status = .recording
        self.locationPoints = []
        self.heartRateSamples = []
        self.activeCalories = 0
        self.trailID = trailID
    }
}

struct LocationPoint: Equatable, Codable, Sendable {
    let timestamp: Date
    let latitude: Double
    let longitude: Double
    let altitude: Double           // meters above sea level
    let horizontalAccuracy: Double // meters
    let speed: Double              // m/s, –1 if unavailable

    /// Great-circle distance to another fix, in metres.
    ///
    /// Deliberately not `CLLocation.distance(from:)`. That allocates two objects per
    /// segment — thousands per hike — and, more awkwardly, it does not return
    /// bit-identical results for identical inputs, so any value derived from it drifts
    /// between calls and cannot be asserted on exactly.
    ///
    /// Haversine is a pure function of its inputs. It models the Earth as a sphere
    /// rather than an ellipsoid, which costs roughly 0.3% over continental distances —
    /// but a track is summed segment by segment, and over the metres between two GPS
    /// fixes that error is far below the accuracy of the fixes themselves.
    func distance(to other: LocationPoint) -> Double {
        // IUGG mean Earth radius.
        let earthRadius = 6_371_008.8

        let lat1 = latitude * .pi / 180
        let lat2 = other.latitude * .pi / 180
        let deltaLat = (other.latitude - latitude) * .pi / 180
        let deltaLon = (other.longitude - longitude) * .pi / 180

        let a = sin(deltaLat / 2) * sin(deltaLat / 2)
            + cos(lat1) * cos(lat2) * sin(deltaLon / 2) * sin(deltaLon / 2)
        return 2 * earthRadius * atan2(sqrt(a), sqrt(1 - a))
    }

    var clLocation: CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: altitude,
            horizontalAccuracy: horizontalAccuracy,
            verticalAccuracy: -1,
            timestamp: timestamp
        )
    }

    init(from location: CLLocation) {
        self.timestamp = location.timestamp
        self.latitude = location.coordinate.latitude
        self.longitude = location.coordinate.longitude
        self.altitude = location.altitude
        self.horizontalAccuracy = location.horizontalAccuracy
        self.speed = location.speed
    }

    init(
        timestamp: Date,
        latitude: Double,
        longitude: Double,
        altitude: Double,
        horizontalAccuracy: Double,
        speed: Double
    ) {
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
        self.horizontalAccuracy = horizontalAccuracy
        self.speed = speed
    }
}

struct HeartRateSample: Equatable, Codable, Sendable {
    let timestamp: Date
    let bpm: Double
}
