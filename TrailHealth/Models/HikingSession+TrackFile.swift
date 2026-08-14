import Foundation
import GISTools
import GISToolsGPX
import GISToolsFIT

// Conversion between a recorded hike and the two file formats hikers actually
// exchange: GPX (universal) and FIT (what Garmin and Wahoo watches record).
//
// Both packages are Outdooractive's own, and both funnel through GISTools'
// `FeatureCollection`, so a single GeoJSON-shaped representation sits in the middle
// and neither format needs to know about the other.
//
// The conversion lives here rather than in `TrackFileClient` so it stays pure and
// directly testable — the client only does file I/O and format dispatch.

extension HikingSession {

    // MARK: - Export

    /// The hike as a GPX-ready `FeatureCollection`.
    ///
    /// GPX models a recorded track as `<trk>`, which the coder maps from a
    /// `MultiLineString` — a track may have several segments, even though a single
    /// continuous hike produces one.
    ///
    /// Known limitation: `GPXCoder` reads per-point `<time>` and heart-rate extensions
    /// but does not write them back, so an exported file carries geometry and elevation
    /// only. Round-tripping a hike through GPX therefore loses its timestamps. Summary
    /// figures are preserved as track metadata so nothing is silently dropped.
    var gpxFeatureCollection: FeatureCollection {
        let coordinates = locationPoints.map { point in
            Coordinate3D(
                latitude: point.latitude,
                longitude: point.longitude,
                altitude: point.altitude
            )
        }
        let multiLine = MultiLineString(unchecked: [LineString(unchecked: coordinates)])

        var feature = Feature(multiLine)
        feature.gpxType = .track
        feature.gpxName = "TrailHealth Hike"
        feature.gpxDescription = exportDescription

        return FeatureCollection([feature])
    }

    private var exportDescription: String {
        var parts = [
            String(format: "%.2f km", totalDistanceMeters / 1000),
            "\(Int(elevationGainMeters)) m ascent",
        ]
        if let averageHeartRate {
            parts.append("\(Int(averageHeartRate)) bpm avg")
        }
        if activeCalories > 0 {
            parts.append("\(Int(activeCalories)) kcal")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Import

    /// Builds a session from a GPX track.
    ///
    /// The GPX coder flattens each track into a `MultiLineString` plus arrays that are
    /// index-aligned with the coordinates: `gpx_times`, `gpx_elevations`, and
    /// `gpx_heart_rates` (the last from Garmin's `gpxtpx` TrackPointExtension, which is
    /// how consumer watches record heart rate in GPX).
    static func fromGPX(_ collection: FeatureCollection, id: UUID) -> HikingSession? {
        guard let track = collection.gpxTracks.first ?? collection.features.first,
              let multiLine = track.geometry as? MultiLineString
        else { return nil }

        let coordinates = multiLine.lineStrings.flatMap(\.coordinates)
        guard !coordinates.isEmpty else { return nil }

        let times = track.properties["gpx_times"] as? [Double?] ?? []
        let elevations = track.properties["gpx_elevations"] as? [Double?] ?? []
        let heartRates = track.properties["gpx_heart_rates"] as? [Int?] ?? []

        // A GPX file without timestamps still describes a real route; fall back to a
        // synthetic one-second cadence so distance and the chart's axis still work.
        let fallbackStart = Date()

        var points: [LocationPoint] = []
        var samples: [HeartRateSample] = []

        for (index, coordinate) in coordinates.enumerated() {
            let timestamp = times.indexed(index).flatMap { $0 }
                .map { Date(timeIntervalSinceReferenceDate: $0) }
                ?? fallbackStart.addingTimeInterval(Double(index))

            let altitude = elevations.indexed(index).flatMap { $0 }
                ?? coordinate.altitude
                ?? 0

            points.append(LocationPoint(
                timestamp: timestamp,
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                altitude: altitude,
                horizontalAccuracy: -1,
                speed: -1
            ))

            if let bpm = heartRates.indexed(index).flatMap({ $0 }) {
                samples.append(HeartRateSample(timestamp: timestamp, bpm: Double(bpm)))
            }
        }

        return assemble(id: id, points: points, heartRates: samples)
    }

    /// Builds a session from a FIT activity.
    ///
    /// FIT stores one `record` message per sample, so each becomes a Point feature
    /// carrying its own position, altitude, timestamp, and heart rate — a closer match
    /// to this app's own model than GPX is.
    static func fromFIT(_ collection: FeatureCollection, id: UUID) -> HikingSession? {
        let records = collection.fitRecords.isEmpty
            ? collection.features.filter { $0.geometry is Point }
            : collection.fitRecords
        guard !records.isEmpty else { return nil }

        let fallbackStart = Date()
        var points: [LocationPoint] = []
        var samples: [HeartRateSample] = []

        for (index, record) in records.enumerated() {
            guard let point = record.geometry as? Point else { continue }
            let timestamp = record.fitTimestamp ?? fallbackStart.addingTimeInterval(Double(index))

            points.append(LocationPoint(
                timestamp: timestamp,
                latitude: point.coordinate.latitude,
                longitude: point.coordinate.longitude,
                altitude: record.fitAltitude ?? point.coordinate.altitude ?? 0,
                horizontalAccuracy: -1,
                speed: record.fitSpeed ?? -1
            ))

            if let bpm = record.fitHeartRate {
                samples.append(HeartRateSample(timestamp: timestamp, bpm: Double(bpm)))
            }
        }

        return assemble(id: id, points: points, heartRates: samples)
    }

    // MARK: - Shared assembly

    private static func assemble(
        id: UUID,
        points: [LocationPoint],
        heartRates: [HeartRateSample]
    ) -> HikingSession? {
        guard let first = points.first, let last = points.last else { return nil }

        var session = HikingSession(id: id, startDate: first.timestamp)
        session.endDate = last.timestamp
        session.status = .completed
        session.locationPoints = points
        session.heartRateSamples = heartRates
        // Imported files rarely carry an energy figure, so derive one the same way a
        // hike recorded without a Watch does.
        session.activeCalories = session.estimatedActiveCalories
        return session
    }
}

// MARK: - Index-aligned array helper

private extension Array {
    /// The element at `index`, or `nil` when the parallel array is shorter than the
    /// coordinate list — which happens whenever a writer omitted a sensor mid-track.
    func indexed(_ index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
