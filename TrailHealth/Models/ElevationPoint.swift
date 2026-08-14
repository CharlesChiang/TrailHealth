import Foundation

// A single point on the elevation/heart-rate chart, keyed by distance from start.
// Derived from a HikingSession's location + heart-rate time series by ElevationChartFeature.
struct ElevationPoint: Equatable, Sendable {
    let distanceMeters: Double   // x-axis
    let altitudeMeters: Double   // primary y-axis
    let heartRateBPM: Double?    // secondary y-axis overlay; nil if no HR sample at this distance
    let timestamp: Date
}

// MARK: - Derivation

extension [ElevationPoint] {
    // Derives the elevation series from a session's raw GPS points, then linearly
    // interpolates the heart-rate samples onto the same distance axis.
    static func derive(from session: HikingSession) -> [ElevationPoint] {
        let locations = session.locationPoints
        guard !locations.isEmpty else { return [] }

        var cumulativeDistance: Double = 0
        var distanceIndex: [(distance: Double, point: LocationPoint)] = []

        for (i, pt) in locations.enumerated() {
            if i > 0 {
                cumulativeDistance += locations[i - 1].distance(to: pt)
            }
            distanceIndex.append((cumulativeDistance, pt))
        }

        let heartRateSamples = session.heartRateSamples

        return distanceIndex.map { entry in
            let hr = interpolatedHR(at: entry.point.timestamp, samples: heartRateSamples)
            return ElevationPoint(
                distanceMeters: entry.distance,
                altitudeMeters: entry.point.altitude,
                heartRateBPM: hr,
                timestamp: entry.point.timestamp
            )
        }
    }

    // Linear interpolation of heart rate at a given timestamp between known samples.
    private static func interpolatedHR(at time: Date, samples: [HeartRateSample]) -> Double? {
        guard !samples.isEmpty else { return nil }
        guard samples.count > 1 else { return samples.first?.bpm }

        let before = samples.last(where: { $0.timestamp <= time })
        let after = samples.first(where: { $0.timestamp > time })

        switch (before, after) {
        case (let b?, let a?):
            let span = a.timestamp.timeIntervalSince(b.timestamp)
            guard span > 0 else { return b.bpm }
            let t = time.timeIntervalSince(b.timestamp) / span
            return b.bpm + t * (a.bpm - b.bpm)
        case (let b?, nil): return b.bpm
        case (nil, let a?): return a.bpm
        case (nil, nil):    return nil
        }
    }
}
