import UIKit
import MapLibre
import GISTools

/// Owns the `MLNMapView`. MapLibre's map view is UIKit, so it lives in a view
/// controller and is bridged into SwiftUI by `MapLibreRepresentable`; state flows
/// in through `apply(trails:selected:)` and user intent flows out through the
/// callbacks, which the bridge turns into TCA actions.
final class MapLibreViewController: UIViewController {

    // MARK: Callbacks into TCA

    var onRegionChanged: ((_ center: CLLocationCoordinate2D, _ zoom: Double) -> Void)?
    var onTrailTapped: ((_ trailID: String) -> Void)?

    // MARK: State

    private var mapView: MLNMapView!
    private var trails: [Trail] = []
    private var selectedTrailID: String?
    private var styleIsLoaded = false

    private enum Layer {
        static let sourcePrefix = "trail-source-"
        static let linePrefix = "trail-line-"
        static let casingPrefix = "trail-casing-"
        /// Trail id is carried on the feature so a tap can identify what was hit.
        static let trailIDProperty = "trailID"
    }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()

        mapView = MLNMapView(frame: view.bounds, styleURL: MapStyle.url)
        mapView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        mapView.delegate = self
        mapView.showsUserLocation = true
        mapView.logoView.isHidden = false
        mapView.setCenter(
            CLLocationCoordinate2D(latitude: 47.42, longitude: 10.99),
            zoomLevel: 9,
            animated: false
        )
        view.addSubview(mapView)

        // Without this the tap handler is dead code — the defect this replaces.
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        // Let MapLibre's own double-tap-to-zoom win when both could fire.
        for recognizer in mapView.gestureRecognizers ?? [] {
            if let doubleTap = recognizer as? UITapGestureRecognizer,
               doubleTap.numberOfTapsRequired == 2 {
                tap.require(toFail: doubleTap)
            }
        }
        mapView.addGestureRecognizer(tap)
    }

    // MARK: Input from SwiftUI

    func apply(trails: [Trail], selected: Trail?) {
        let trailsChanged = trails.map(\.id) != self.trails.map(\.id)
        let selectionChanged = selected?.id != selectedTrailID

        self.trails = trails
        self.selectedTrailID = selected?.id

        guard styleIsLoaded else { return }
        if trailsChanged {
            rebuildTrailLayers()
        } else if selectionChanged {
            restyleForSelection()
        }
    }

    /// Frames the trail inside the part of the map the user can actually see.
    ///
    /// `bottomInset` is how much of the map a bottom sheet is covering. Without it the
    /// route is centred in the full view and ends up hidden behind the sheet.
    func focus(on trail: Trail, bottomInset: CGFloat = 0, animated: Bool = true) {
        guard let box = trail.boundingBox else { return }
        mapView.setVisibleCoordinateBounds(
            MLNCoordinateBounds(sw: box.sw, ne: box.ne),
            edgePadding: UIEdgeInsets(
                top: 60,
                left: 40,
                bottom: max(40, bottomInset + 24),
                right: 40
            ),
            animated: animated,
            completionHandler: nil
        )
    }

    // MARK: Route overlays

    private func rebuildTrailLayers() {
        guard let style = mapView.style else { return }

        for layer in style.layers where layer.identifier.hasPrefix(Layer.linePrefix)
            || layer.identifier.hasPrefix(Layer.casingPrefix) {
            style.removeLayer(layer)
        }
        for source in style.sources where source.identifier.hasPrefix(Layer.sourcePrefix) {
            style.removeSource(source)
        }

        for trail in trails {
            guard let shape = shape(for: trail) else { continue }

            let source = MLNShapeSource(
                identifier: Layer.sourcePrefix + trail.id,
                shape: shape,
                options: [.lineDistanceMetrics: true]
            )
            style.addSource(source)

            // A darker casing under the line keeps routes legible over any basemap.
            let casing = MLNLineStyleLayer(identifier: Layer.casingPrefix + trail.id, source: source)
            casing.lineColor = NSExpression(forConstantValue: UIColor.black.withAlphaComponent(0.35))
            casing.lineWidth = NSExpression(forConstantValue: 7)
            casing.lineCap = NSExpression(forConstantValue: "round")
            casing.lineJoin = NSExpression(forConstantValue: "round")
            style.addLayer(casing)

            let line = MLNLineStyleLayer(identifier: Layer.linePrefix + trail.id, source: source)
            line.lineColor = NSExpression(forConstantValue: color(for: trail))
            line.lineCap = NSExpression(forConstantValue: "round")
            line.lineJoin = NSExpression(forConstantValue: "round")
            style.addLayer(line)
        }

        restyleForSelection()
    }

    private func restyleForSelection() {
        guard let style = mapView.style else { return }
        for trail in trails {
            let isSelected = trail.id == selectedTrailID
            if let line = style.layer(withIdentifier: Layer.linePrefix + trail.id) as? MLNLineStyleLayer {
                line.lineWidth = NSExpression(forConstantValue: isSelected ? 5 : 3)
                line.lineOpacity = NSExpression(forConstantValue: isSelected ? 1.0 : 0.75)
            }
            if let casing = style.layer(withIdentifier: Layer.casingPrefix + trail.id) as? MLNLineStyleLayer {
                casing.lineOpacity = NSExpression(forConstantValue: isSelected ? 0.5 : 0.25)
            }
        }
    }

    /// Builds the overlay geometry with GISTools — the same package that parses the
    /// API's route data — so overlays and API payloads share one GeoJSON representation.
    private func shape(for trail: Trail) -> MLNShape? {
        let coordinates = trail.coordinates.compactMap { vertex -> Coordinate3D? in
            guard vertex.count >= 2 else { return nil }
            return Coordinate3D(
                latitude: vertex[1],
                longitude: vertex[0],
                altitude: vertex.count > 2 ? vertex[2] : nil
            )
        }
        guard let line = LineString(coordinates) else { return nil }

        let feature = Feature(line, properties: [Layer.trailIDProperty: trail.id])
        guard let data = feature.asJsonData() else { return nil }
        return try? MLNShape(data: data, encoding: String.Encoding.utf8.rawValue)
    }

    private func color(for trail: Trail) -> UIColor {
        switch trail.difficulty {
        case 1, 2: return .systemGreen
        case 3, 4: return .systemOrange
        default:   return .systemRed
        }
    }

    // MARK: Tap handling

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        let point = recognizer.location(in: mapView)

        // Query a small box rather than an exact point — a 3pt-wide line is hard to hit.
        let slop: CGFloat = 22
        let rect = CGRect(
            x: point.x - slop / 2,
            y: point.y - slop / 2,
            width: slop,
            height: slop
        )
        let layerIDs = Set(trails.map { Layer.linePrefix + $0.id })
        guard !layerIDs.isEmpty else { return }

        let features = mapView.visibleFeatures(in: rect, styleLayerIdentifiers: layerIDs)
        // The trail id travels as a feature attribute, so the hit maps back unambiguously.
        for feature in features {
            if let trailID = feature.attributes[Layer.trailIDProperty] as? String {
                onTrailTapped?(trailID)
                return
            }
        }
    }
}

// MARK: - MLNMapViewDelegate

extension MapLibreViewController: MLNMapViewDelegate {
    func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
        styleIsLoaded = true
        rebuildTrailLayers()
        if let selectedTrailID, let trail = trails.first(where: { $0.id == selectedTrailID }) {
            focus(on: trail, animated: false)
        }
    }

    func mapView(_ mapView: MLNMapView, regionDidChangeAnimated animated: Bool) {
        onRegionChanged?(mapView.centerCoordinate, mapView.zoomLevel)
    }
}
