import Foundation
import UniformTypeIdentifiers
import Dependencies
import DependenciesMacros
import GISTools
import GISToolsGPX
import GISToolsFIT

/// Reads and writes the two track formats hikers actually exchange.
///
/// GPX is the universal interchange format — every mapping app and watch imports it.
/// FIT is what Garmin and Wahoo devices record natively, and it carries per-sample heart
/// rate, which matters here because the elevation chart plots heart rate against
/// distance. Both are handled by Outdooractive's own `gis-tools-gpx` and
/// `gis-tools-fit`, and both decode into a GISTools `FeatureCollection`, so the app
/// only ever deals with one intermediate shape.
@DependencyClient
struct TrackFileClient: Sendable {
    /// Writes the hike to a temporary `.gpx` file and returns it, ready to share.
    var exportGPX: @Sendable (_ session: HikingSession) async throws -> URL
    /// Reads a `.gpx` or `.fit` file into a session. The format is chosen by extension.
    var importTrack: @Sendable (_ url: URL, _ id: UUID) async throws -> HikingSession
}

// MARK: - DependencyKey

extension TrackFileClient: DependencyKey {
    static let liveValue = TrackFileClient(
        exportGPX: { session in
            guard !session.locationPoints.isEmpty else {
                throw TrackFileError.emptyTrack
            }
            let data = try session.gpxFeatureCollection.gpxData(creator: "TrailHealth")

            let name = "TrailHealth-\(Self.fileStamp(session.startDate)).gpx"
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            return url
        },

        importTrack: { url, id in
            // A file delivered by the document picker lives outside the sandbox until
            // access is explicitly opened, and it must be closed again afterwards.
            let needsScope = url.startAccessingSecurityScopedResource()
            defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

            let data: Data
            do {
                data = try Data(contentsOf: url)
            } catch {
                throw TrackFileError.unreadable(error.localizedDescription)
            }

            switch url.pathExtension.lowercased() {
            case "gpx":
                guard let collection = FeatureCollection(gpxData: data) else {
                    throw TrackFileError.malformed("GPX")
                }
                guard let session = HikingSession.fromGPX(collection, id: id) else {
                    throw TrackFileError.noTrackPoints("GPX")
                }
                return session

            case "fit":
                guard let collection = FeatureCollection(fitData: data) else {
                    throw TrackFileError.malformed("FIT")
                }
                guard let session = HikingSession.fromFIT(collection, id: id) else {
                    throw TrackFileError.noTrackPoints("FIT")
                }
                return session

            default:
                throw TrackFileError.unsupportedFormat(url.pathExtension)
            }
        }
    )

    static let previewValue = TrackFileClient(
        exportGPX: { _ in
            FileManager.default.temporaryDirectory.appendingPathComponent("preview.gpx")
        },
        importTrack: { _, _ in .mockCompleted }
    )

    static let testValue = TrackFileClient()

    private static func fileStamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return formatter.string(from: date)
    }
}

extension DependencyValues {
    var trackFileClient: TrackFileClient {
        get { self[TrackFileClient.self] }
        set { self[TrackFileClient.self] = newValue }
    }
}

// MARK: - Errors

enum TrackFileError: LocalizedError, Equatable {
    case emptyTrack
    case unreadable(String)
    case malformed(String)
    case noTrackPoints(String)
    case unsupportedFormat(String)

    var errorDescription: String? {
        switch self {
        case .emptyTrack:
            return "This hike has no recorded points to export."
        case .unreadable(let detail):
            return "The file couldn't be opened: \(detail)"
        case .malformed(let format):
            return "That doesn't look like a valid \(format) file."
        case .noTrackPoints(let format):
            return "The \(format) file contains no track points."
        case .unsupportedFormat(let ext):
            return ext.isEmpty
                ? "Only GPX and FIT files can be imported."
                : "\(ext.uppercased()) files aren't supported — import GPX or FIT."
        }
    }
}

// MARK: - Document types

extension UTType {
    /// GPX has no system-declared type, so it is identified by filename extension.
    static let gpx = UTType(filenameExtension: "gpx") ?? .xml
    /// Likewise FIT, which is a binary format with no registered identifier.
    static let fit = UTType(filenameExtension: "fit") ?? .data
}
