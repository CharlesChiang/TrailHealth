import SwiftUI
import ComposableArchitecture

struct MapContainerView: View {
    @Bindable var store: StoreOf<MapFeature>

    /// How much of the map the detail sheet covers. Half by default; the small detent
    /// is a peek that keeps the selected route's name on screen while leaving the map
    /// and its controls usable.
    private enum SheetHeight {
        static let peek = PresentationDetent.fraction(0.1)
        static let half = PresentationDetent.fraction(0.5)
        static let all: Set<PresentationDetent> = [peek, half]

        /// The fraction each detent occupies, for insetting the map beneath it.
        static func fraction(of detent: PresentationDetent) -> CGFloat {
            detent == peek ? 0.1 : 0.5
        }
    }

    @State private var detent: PresentationDetent = SheetHeight.half

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                MapLibreRepresentable(
                    store: store,
                    // Framing a route has to account for the sheet, or the route is
                    // centred in the full view and lands behind it.
                    focusBottomInset: geometry.size.height * SheetHeight.fraction(of: detent)
                )
                .ignoresSafeArea()

                VStack(spacing: 10) {
                    if let report = store.validation {
                        ValidationBanner(report: report, isRefreshing: store.isValidating)
                    }
                    MapControls(store: store)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }
        }
        .task { store.send(.task) }
        .animation(.snappy(duration: 0.28), value: store.cacheStatus)
        .animation(.snappy(duration: 0.28), value: store.validation)
        .sheet(
            isPresented: Binding(
                get: { store.selectedTrail != nil },
                set: { if !$0 { store.send(.trailDetailDismissed) } }
            )
        ) {
            if let trail = store.selectedTrail {
                TrailDetailSheet(trail: trail) {
                    store.send(.trailDetailDismissed)
                }
                .presentationDetents(SheetHeight.all, selection: $detent)
                .presentationDragIndicator(.visible)
                // Without this the sheet swallows every touch and the map underneath
                // cannot be panned or zoomed while a route is selected.
                .presentationBackgroundInteraction(.enabled(upThrough: SheetHeight.half))
            }
        }
        // Picking a different route should present at half height again, even if the
        // sheet was left collapsed to the peek.
        .onChange(of: store.selectedTrail?.id) { _, newID in
            if newID != nil { detent = SheetHeight.half }
        }
        .alert(
            "Offline Download Failed",
            isPresented: Binding(
                get: { store.errorMessage != nil },
                set: { if !$0 { store.send(.dismissError) } }
            )
        ) {
            Button("OK") { store.send(.dismissError) }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }
}

// MARK: - UIKit bridge

struct MapLibreRepresentable: UIViewControllerRepresentable {
    let store: StoreOf<MapFeature>
    /// Height of the detail sheet covering the map, so route framing avoids it.
    var focusBottomInset: CGFloat = 0

    func makeUIViewController(context: Context) -> MapLibreViewController {
        let controller = MapLibreViewController()
        controller.onRegionChanged = { center, zoom in
            store.send(.mapRegionChanged(center: center, zoom: zoom))
        }
        controller.onTrailTapped = { trailID in
            guard let trail = store.trails.first(where: { $0.id == trailID }) else { return }
            store.send(.trailTapped(trail))
        }
        return controller
    }

    func updateUIViewController(_ controller: MapLibreViewController, context: Context) {
        controller.apply(trails: store.trails, selected: store.selectedTrail)
        // Only recentre when the selection actually changes, so the map doesn't
        // fight the user's panning on every state update.
        if let trail = store.selectedTrail, context.coordinator.lastFocusedID != trail.id {
            context.coordinator.lastFocusedID = trail.id
            controller.focus(on: trail, bottomInset: focusBottomInset)
        } else if store.selectedTrail == nil {
            // Clearing it means the next selection of the same route re-frames.
            context.coordinator.lastFocusedID = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var lastFocusedID: String?
    }
}

/// Reports what MVTTools actually found inside the downloaded tiles. "Download
/// finished" and "the data is usable" are different claims; this shows the second one.
private struct ValidationBanner: View {
    let report: TileValidationReport
    let isRefreshing: Bool

    private var tint: Color { report.isHealthy ? .green : .orange }

    private var icon: String {
        report.isHealthy ? "checkmark.seal.fill" : "exclamationmark.triangle.fill"
    }

    var body: some View {
        HStack(spacing: 9) {
            if isRefreshing {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(tint)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(report.isHealthy ? "Offline data verified" : "Offline data incomplete")
                    .font(.caption.weight(.semibold))
                Text(report.summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if !report.layerNames.isEmpty {
                    Text(report.layerNames.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                if let firstProblem = report.problems.first {
                    Text(firstProblem)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - Controls

private struct MapControls: View {
    let store: StoreOf<MapFeature>

    var body: some View {
        HStack(spacing: 12) {
            CacheStatusPill(status: store.cacheStatus, bytes: store.cacheBytes)
            Spacer(minLength: 0)
            DownloadButton(store: store)
        }
    }
}

private struct DownloadButton: View {
    let store: StoreOf<MapFeature>

    var body: some View {
        if store.isDownloading {
            HStack(spacing: 8) {
                ProgressView(value: store.downloadProgress)
                    .progressViewStyle(.circular)
                    .controlSize(.small)
                Text("\(Int(store.downloadProgress * 100))%")
                    .font(.caption.weight(.medium).monospacedDigit())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
        } else {
            Button {
                store.send(.downloadRegionTapped)
            } label: {
                Label(
                    store.cacheStatus == .offlineReady ? "Update Area" : "Download Area",
                    systemImage: "arrow.down.to.line"
                )
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
        }
    }
}

private struct CacheStatusPill: View {
    let status: MapFeature.State.CacheStatus
    let bytes: Int

    private var title: String {
        switch status {
        case .offlineReady: return "Offline Ready"
        case .online:       return "Online Only"
        case .downloading:  return "Downloading"
        case .unknown:      return "Checking…"
        }
    }

    private var icon: String {
        switch status {
        case .offlineReady: return "checkmark.icloud.fill"
        case .online:       return "wifi"
        case .downloading:  return "arrow.down.circle"
        case .unknown:      return "questionmark.circle"
        }
    }

    private var tint: Color {
        switch status {
        case .offlineReady: return .green
        case .online:       return .blue
        case .downloading:  return .orange
        case .unknown:      return .secondary
        }
    }

    private var subtitle: String? {
        guard bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
    }
}

