import Foundation
import GISTools

// Converts a recorded track into GeoJSON using GISTools — Outdooractive's own
// package — so a track this app records is expressed in exactly the same format
// the Data API serves routes in. That symmetry is the point: a recorded hike can
// be fed straight back into anything that consumes an Outdooractive route.
extension HikingSession {

    /// The track as a GISTools `LineString`, or `nil` for a track too short to form a line.
    var trackLineString: LineString? {
        let coordinates = locationPoints.map { point in
            Coordinate3D(
                latitude: point.latitude,
                longitude: point.longitude,
                altitude: point.altitude
            )
        }
        return LineString(coordinates)
    }

    /// The track as a GeoJSON `Feature` carrying the hike's summary statistics as properties.
    var trackFeature: Feature? {
        guard let line = trackLineString else { return nil }
        var properties: [String: Sendable] = [
            "sessionId": id.uuidString,
            "startDate": ISO8601DateFormatter().string(from: startDate),
            "durationSeconds": duration,
            "distanceMeters": totalDistanceMeters,
            "ascentMeters": elevationGainMeters,
            "activeCalories": activeCalories,
        ]
        if let endDate {
            properties["endDate"] = ISO8601DateFormatter().string(from: endDate)
        }
        if let averageHeartRate {
            properties["averageHeartRate"] = averageHeartRate
        }
        if let maxHeartRate {
            properties["maxHeartRate"] = maxHeartRate
        }
        if let trailID {
            properties["trailId"] = trailID
        }
        return Feature(line, properties: properties)
    }

    /// Serialised GeoJSON, suitable for export or for handing to `MLNShape`.
    var trackGeoJSONData: Data? {
        trackFeature?.asJsonData()
    }
}
