import Foundation
import CoreLocation

/// A hiking/biking route. Difficulty uses Outdooractive's `rating.difficulty`
/// scale where 1 is easiest.
struct Trail: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let title: String
    let summary: String
    let lengthMeters: Double
    let ascentMeters: Int
    let descentMeters: Int
    let difficulty: Int
    /// `[[lon, lat, alt], …]` — GeoJSON axis order.
    let coordinates: [[Double]]
    let imageURL: URL?
    let categoryName: String

    var lengthKm: Double { lengthMeters / 1000 }

    var difficultyLabel: String {
        switch difficulty {
        case 1: return "Easy"
        case 2: return "Moderate"
        case 3: return "Intermediate"
        case 4: return "Difficult"
        case 5: return "Very Difficult"
        default: return "Expert"
        }
    }

    var boundingBox: (sw: CLLocationCoordinate2D, ne: CLLocationCoordinate2D)? {
        guard !coordinates.isEmpty else { return nil }
        let lons = coordinates.compactMap(\.first)
        let lats = coordinates.compactMap { $0.count > 1 ? $0[1] : nil }
        guard let minLon = lons.min(), let maxLon = lons.max(),
              let minLat = lats.min(), let maxLat = lats.max() else { return nil }
        return (
            sw: CLLocationCoordinate2D(latitude: minLat, longitude: minLon),
            ne: CLLocationCoordinate2D(latitude: maxLat, longitude: maxLon)
        )
    }

    var centerCoordinate: CLLocationCoordinate2D? {
        guard let box = boundingBox else { return nil }
        return CLLocationCoordinate2D(
            latitude: (box.sw.latitude + box.ne.latitude) / 2,
            longitude: (box.sw.longitude + box.ne.longitude) / 2
        )
    }
}

struct TrailCategory: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let children: [TrailCategory]
}

// MARK: - Outdooractive API response shapes
//
// Verified against live responses from the api-dev-oa test project.
// Notable quirks this models faithfully:
//   • /oois/ returns objects keyed by type ("tour"), not a generic envelope.
//   • `geometry` is a space-separated "lon,lat,alt" string — NOT GeoJSON.
//   • ascent/descent live under `elevation`, difficulty under `rating`.
//   • Text fields contain HTML and must be stripped before display.

struct OAFilterResponse: Decodable, Sendable {
    let data: [IDBox]
    struct IDBox: Decodable, Sendable { let id: String }
}

struct OAOoisResponse: Decodable, Sendable {
    let tour: [OATour]?
}

struct OATour: Decodable, Sendable {
    let id: String
    let title: String?
    let shortText: String?
    let length: Double?
    let geometry: String?
    let elevation: OAElevation?
    let rating: OARating?
    let primaryImage: OAImageRef?
    let category: OACategoryRef?

    func toTrail() -> Trail {
        Trail(
            id: id,
            title: title?.strippingHTML ?? "Untitled Route",
            summary: shortText?.strippingHTML ?? "",
            lengthMeters: length ?? 0,
            ascentMeters: elevation?.ascent ?? 0,
            descentMeters: elevation?.descent ?? 0,
            difficulty: rating?.difficulty ?? 1,
            coordinates: Self.parseGeometry(geometry),
            imageURL: primaryImage?.url,
            categoryName: category?.name ?? ""
        )
    }

    /// Outdooractive encodes route geometry as `"lon,lat,alt lon,lat,alt …"`.
    /// Altitude is optional per vertex.
    static func parseGeometry(_ raw: String?) -> [[Double]] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw.split(separator: " ").compactMap { vertex in
            let parts = vertex.split(separator: ",").compactMap { Double($0) }
            guard parts.count >= 2 else { return nil }
            return parts.count >= 3 ? [parts[0], parts[1], parts[2]] : [parts[0], parts[1]]
        }
    }
}

struct OAElevation: Decodable, Sendable {
    let ascent: Int?
    let descent: Int?
    let minAltitude: Int?
    let maxAltitude: Int?
}

struct OARating: Decodable, Sendable {
    let difficulty: Int?
    let technique: Int?
    let condition: Int?
}

struct OAImageRef: Decodable, Sendable {
    let id: String?
    let title: String?

    /// Outdooractive serves images from a CDN keyed by image ID.
    var url: URL? {
        guard let id else { return nil }
        return URL(string: "https://img.oastatic.com/img2/\(id)/700x400r/image.jpg")
    }
}

struct OACategoryRef: Decodable, Sendable {
    let id: String?
    let name: String?
}

struct OACategoryTreeResponse: Decodable, Sendable {
    let category: [OACategoryNode]?
}

struct OACategoryNode: Decodable, Sendable {
    let id: String?
    let name: String?
    let category: [OACategoryNode]?

    func toCategory() -> TrailCategory {
        TrailCategory(
            id: id ?? UUID().uuidString,
            name: name?.strippingHTML ?? "",
            children: category?.map { $0.toCategory() } ?? []
        )
    }
}

// MARK: - HTML stripping

extension String {
    /// API text fields are HTML fragments (`<p>…</p>`). Strip tags and decode the
    /// handful of entities that show up in this data set.
    var strippingHTML: String {
        let withoutTags = replacingOccurrences(
            of: "<[^>]+>",
            with: "",
            options: .regularExpression
        )
        return withoutTags
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Preview fixtures

extension Trail {
    static let mockZugspitz = Trail(
        id: "mock-001",
        title: "Zugspitze via Höllental",
        summary: "The classic technical approach to Germany's highest peak through the Höllental gorge.",
        lengthMeters: 22_000,
        ascentMeters: 2_240,
        descentMeters: 120,
        difficulty: 5,
        coordinates: (0..<100).map { index in
            let t = Double(index) / 100
            return [10.987 + t * 0.08, 47.42 + t * 0.04, 700 + t * 2_200]
        },
        imageURL: nil,
        categoryName: "Alpine Tour"
    )

    static let mockBavarianRidge = Trail(
        id: "mock-002",
        title: "Herzogstand–Heimgarten Traverse",
        summary: "A scenic ridge walk above the Walchensee with panoramic alpine views.",
        lengthMeters: 14_500,
        ascentMeters: 950,
        descentMeters: 950,
        difficulty: 3,
        coordinates: (0..<80).map { index in
            let t = Double(index) / 80
            return [11.34 + t * 0.06, 47.59 + t * 0.02, 800 + t * 950]
        },
        imageURL: nil,
        categoryName: "Hiking Route"
    )

    static let mockPreviews: [Trail] = [mockZugspitz, mockBavarianRidge]
}
