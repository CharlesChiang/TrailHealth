import SwiftUI
import ComposableArchitecture

struct TrailListView: View {
    @Bindable var store: StoreOf<TrailListFeature>

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Explore Trails")
                .sheet(
                    isPresented: Binding(
                        get: { store.selectedTrail != nil },
                        set: { if !$0 { store.send(.detailDismissed) } }
                    )
                ) {
                    if let trail = store.selectedTrail {
                        TrailDetailSheet(trail: trail) { store.send(.detailDismissed) }
                    }
                }
                .task { store.send(.task) }
        }
    }

    @ViewBuilder
    private var content: some View {
        if store.isLoading && store.trails.isEmpty {
            ProgressView("Loading trails…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = store.errorMessage, store.trails.isEmpty {
            ContentUnavailableView {
                Label("Couldn't Load Trails", systemImage: "antenna.radiowaves.left.and.right.slash")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { store.send(.refreshRequested) }
                    .buttonStyle(.borderedProminent)
            }
        } else if store.trails.isEmpty {
            ContentUnavailableView {
                Label("No Trails Nearby", systemImage: "mountain.2")
            } description: {
                Text("No routes were found within \(Int(store.searchRadiusKm)) km of the search area.")
            }
        } else {
            List(store.trails) { trail in
                Button {
                    store.send(.trailSelected(trail))
                } label: {
                    TrailRow(trail: trail)
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            }
            .listStyle(.plain)
            .refreshable { store.send(.refreshRequested) }
        }
    }
}

// MARK: - Row

private struct TrailRow: View {
    let trail: Trail

    var body: some View {
        HStack(spacing: 12) {
            TrailThumbnail(url: trail.imageURL)

            VStack(alignment: .leading, spacing: 5) {
                Text(trail.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if !trail.summary.isEmpty {
                    Text(trail.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                HStack(spacing: 10) {
                    Label(String(format: "%.1f km", trail.lengthKm), systemImage: "figure.hiking")
                    Label("+\(trail.ascentMeters)", systemImage: "arrow.up.right")
                    DifficultyBadge(difficulty: trail.difficulty, label: trail.difficultyLabel)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }
}

private struct TrailThumbnail: View {
    let url: URL?

    var body: some View {
        AsyncImage(url: url) { phase in
            switch phase {
            case .success(let image):
                image.resizable().aspectRatio(contentMode: .fill)
            default:
                ZStack {
                    Color(.tertiarySystemFill)
                    Image(systemName: "mountain.2.fill")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

private struct DifficultyBadge: View {
    let difficulty: Int
    let label: String

    private var tint: Color {
        switch difficulty {
        case 1, 2: return .green
        case 3, 4: return .orange
        default:   return .red
        }
    }

    var body: some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
            .foregroundStyle(tint)
    }
}

// MARK: - Detail

struct TrailDetailSheet: View {
    let trail: Trail
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let url = trail.imageURL {
                        AsyncImage(url: url) { image in
                            image.resizable().aspectRatio(contentMode: .fill)
                        } placeholder: {
                            Color(.tertiarySystemFill)
                        }
                        .frame(height: 200)
                        .frame(maxWidth: .infinity)
                        .clipped()
                    }

                    LazyVGrid(columns: Array(repeating: GridItem(), count: 3), spacing: 12) {
                        StatCell(title: "Distance", value: String(format: "%.1f km", trail.lengthKm))
                        StatCell(title: "Ascent", value: "+\(trail.ascentMeters) m")
                        StatCell(title: "Descent", value: "−\(trail.descentMeters) m")
                    }
                    .padding(.horizontal, 16)

                    if !trail.summary.isEmpty {
                        Text(trail.summary)
                            .font(.body)
                            .padding(.horizontal, 16)
                    }

                    if !trail.coordinates.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Elevation Profile")
                                .font(.headline)
                            AltitudeSparkline(coordinates: trail.coordinates)
                                .frame(height: 90)
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.vertical, 12)
            }
            .navigationTitle(trail.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done", action: onDismiss)
                }
            }
        }
    }
}

private struct StatCell: View {
    let title: String
    let value: String

    var body: some View {
        VStack(spacing: 3) {
            Text(value).font(.headline)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct AltitudeSparkline: View {
    let coordinates: [[Double]]

    private var altitudes: [Double] {
        coordinates.compactMap { $0.count > 2 ? $0[2] : nil }
    }

    var body: some View {
        GeometryReader { geometry in
            let values = altitudes
            if values.count > 1, let low = values.min(), let high = values.max(), high > low {
                let width = geometry.size.width
                let height = geometry.size.height
                let path = Path { path in
                    for (index, altitude) in values.enumerated() {
                        let x = width * Double(index) / Double(values.count - 1)
                        let y = height - height * (altitude - low) / (high - low)
                        if index == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                }
                path.stroke(Color.accentColor, lineWidth: 2)
            } else {
                Text("No elevation data")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Preview

#Preview {
    TrailListView(
        store: Store(initialState: TrailListFeature.State(trails: Trail.mockPreviews)) {
            TrailListFeature()
        } withDependencies: {
            $0.trailAPIClient = .previewValue
        }
    )
}
