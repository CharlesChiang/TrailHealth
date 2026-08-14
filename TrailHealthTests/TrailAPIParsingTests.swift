import Foundation
import Testing
@testable import TrailHealth

/// The Outdooractive API's shape is unusual enough that decoding deserves direct
/// coverage: geometry is a delimited string rather than GeoJSON, and the fields the
/// UI needs are spread across nested objects.
struct TrailAPIParsingTests {

    @Test("Geometry parses from the space-separated lon,lat,alt string")
    func geometryParsing() {
        let raw = "10.273186,47.513549,740 10.273229,47.5133,741 10.273512,47.513298,742"

        let coordinates = OATour.parseGeometry(raw)

        #expect(coordinates.count == 3)
        #expect(coordinates[0] == [10.273186, 47.513549, 740])
        #expect(coordinates[2][2] == 742)
    }

    @Test("Vertices without altitude are kept as lon/lat pairs")
    func geometryWithoutAltitude() {
        let coordinates = OATour.parseGeometry("10.1,47.1 10.2,47.2")

        #expect(coordinates.count == 2)
        #expect(coordinates[0] == [10.1, 47.1])
    }

    @Test("Malformed vertices are dropped rather than crashing the decode")
    func geometryRejectsGarbage() {
        let coordinates = OATour.parseGeometry("10.1,47.1,700 broken 10.3 10.4,47.4,702")

        // "broken" and the lone "10.3" lack a lat, so only the two valid vertices remain.
        #expect(coordinates.count == 2)
        #expect(coordinates[1] == [10.4, 47.4, 702])
    }

    @Test("Empty and nil geometry produce no coordinates")
    func geometryEmpty() {
        #expect(OATour.parseGeometry(nil).isEmpty)
        #expect(OATour.parseGeometry("").isEmpty)
    }

    @Test("A full tour response decodes into a Trail")
    func tourDecoding() throws {
        let json = """
        {
          "tour": [{
            "id": "10014227",
            "title": "Bike route Sonthofen",
            "shortText": "<p>A pleasant route along the cool Iller</p>",
            "length": 22780.293399,
            "geometry": "10.273186,47.513549,740 10.283186,47.523549,760",
            "elevation": { "ascent": 33, "descent": 44, "minAltitude": 737, "maxAltitude": 783 },
            "rating": { "difficulty": 2, "technique": 2, "condition": 2 },
            "primaryImage": { "id": "22601614", "title": "Iller source" },
            "category": { "id": "8982348", "name": "Cycling" }
          }]
        }
        """

        let response = try JSONDecoder().decode(OAOoisResponse.self, from: Data(json.utf8))
        let trail = try #require(response.tour?.first).toTrail()

        #expect(trail.id == "10014227")
        #expect(trail.title == "Bike route Sonthofen")
        // HTML is stripped for display.
        #expect(trail.summary == "A pleasant route along the cool Iller")
        // Ascent/descent come from the nested elevation object…
        #expect(trail.ascentMeters == 33)
        #expect(trail.descentMeters == 44)
        // …and difficulty from the nested rating object.
        #expect(trail.difficulty == 2)
        #expect(trail.coordinates.count == 2)
        #expect(trail.categoryName == "Cycling")
        #expect(trail.imageURL?.absoluteString.contains("22601614") == true)
    }

    @Test("Missing optional fields fall back instead of failing the decode")
    func tourDecodingWithMissingFields() throws {
        let json = #"{ "tour": [{ "id": "1" }] }"#

        let response = try JSONDecoder().decode(OAOoisResponse.self, from: Data(json.utf8))
        let trail = try #require(response.tour?.first).toTrail()

        #expect(trail.title == "Untitled Route")
        #expect(trail.lengthMeters == 0)
        #expect(trail.difficulty == 1)
        #expect(trail.coordinates.isEmpty)
    }

    @Test("The filter endpoint's bare id list decodes")
    func filterDecoding() throws {
        let json = #"{ "data": [{ "id": "10014227" }, { "id": "10078473" }] }"#

        let response = try JSONDecoder().decode(OAFilterResponse.self, from: Data(json.utf8))

        #expect(response.data.map(\.id) == ["10014227", "10078473"])
    }

    @Test("HTML stripping handles tags and the entities present in this data")
    func htmlStripping() {
        #expect("<p>Hello <b>world</b></p>".strippingHTML == "Hello world")
        #expect("Caf&amp;eacute; &quot;quoted&quot;".strippingHTML == "Caf&eacute; \"quoted\"")
        #expect("  <p>trimmed</p>  ".strippingHTML == "trimmed")
    }

    @Test("Bounding box and centre are derived from the parsed geometry")
    func trailGeometryHelpers() throws {
        let trail = Trail.mockZugspitz
        let box = try #require(trail.boundingBox)
        let centre = try #require(trail.centerCoordinate)

        #expect(box.sw.latitude < box.ne.latitude)
        #expect(box.sw.longitude < box.ne.longitude)
        #expect(centre.latitude > box.sw.latitude && centre.latitude < box.ne.latitude)
    }
}
