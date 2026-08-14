import SwiftUI
import Charts
import UniformTypeIdentifiers
import ComposableArchitecture

struct ElevationChartView: View {
    @Bindable var store: StoreOf<ElevationChartFeature>

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("History")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            store.send(.importButtonTapped)
                        } label: {
                            if store.isImporting {
                                ProgressView()
                            } else {
                                Label("Import", systemImage: "square.and.arrow.down")
                            }
                        }
                        .disabled(store.isImporting)
                    }
                }
                .fileImporter(
                    isPresented: Binding(
                        get: { store.isShowingFileImporter },
                        set: { if !$0 { store.send(.fileImporterDismissed) } }
                    ),
                    allowedContentTypes: [.gpx, .fit]
                ) { result in
                    switch result {
                    case let .success(url): store.send(.fileSelected(url))
                    case let .failure(error): store.send(.failed(error.localizedDescription))
                    }
                }
                .sheet(
                    isPresented: Binding(
                        get: { store.exportedFile != nil },
                        set: { if !$0 { store.send(.exportDismissed) } }
                    )
                ) {
                    if let url = store.exportedFile {
                        ShareSheet(url: url)
                            .presentationDetents([.medium])
                    }
                }
                .alert(
                    "Track File",
                    isPresented: Binding(
                        get: { store.errorMessage != nil },
                        set: { if !$0 { store.send(.dismissError) } }
                    )
                ) {
                    Button("OK") { store.send(.dismissError) }
                } message: {
                    Text(store.errorMessage ?? "")
                }
                .task { store.send(.task) }
        }
    }

    @ViewBuilder
    private var content: some View {
        if store.isLoading && store.sessions.isEmpty {
            ProgressView("Loading hikes…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.sessions.isEmpty {
            ContentUnavailableView {
                Label("No Hikes Yet", systemImage: "chart.line.uptrend.xyaxis")
            } description: {
                Text("Record a hike, or import a GPX or FIT file from your watch.")
            } actions: {
                Button("Import a Track") { store.send(.importButtonTapped) }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            List {
                if let session = store.selectedSession {
                    Section {
                        SessionStats(session: session)
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))

                        if store.elevationPoints.count > 1 {
                            VStack(alignment: .leading, spacing: 10) {
                                ElevationHeartRateChart(points: store.elevationPoints)
                                    .frame(height: 240)
                                ChartLegend(hasHeartRate: hasHeartRate)
                            }
                            .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 16, trailing: 16))
                        }
                    } header: {
                        Text(session.startDate.formatted(date: .abbreviated, time: .shortened))
                    }
                }

                Section("All Hikes") {
                    ForEach(store.sessions) { session in
                        Button {
                            store.send(.sessionSelected(session))
                        } label: {
                            SessionRow(
                                session: session,
                                isSelected: session.id == store.selectedSession?.id
                            )
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.send(.deleteRequested(session.id))
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            Button {
                                store.send(.exportRequested(session))
                            } label: {
                                Label("Export GPX", systemImage: "square.and.arrow.up")
                            }
                            .tint(.blue)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    private var hasHeartRate: Bool {
        store.elevationPoints.contains { $0.heartRateBPM != nil }
    }
}

// MARK: - Stats

private struct SessionStats: View {
    let session: HikingSession

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                StatChip(
                    icon: "figure.hiking",
                    text: String(format: "%.1f km", session.totalDistanceMeters / 1000),
                    tint: .green
                )
                StatChip(
                    icon: "arrow.up.right",
                    text: "+\(Int(session.elevationGainMeters)) m",
                    tint: .orange
                )
                StatChip(icon: "stopwatch", text: durationText, tint: .blue)
                if let average = session.averageHeartRate {
                    StatChip(icon: "heart.fill", text: "\(Int(average)) avg", tint: .red)
                }
                if let maximum = session.maxHeartRate {
                    StatChip(icon: "arrow.up.heart.fill", text: "\(Int(maximum)) max", tint: .pink)
                }
                if session.activeCalories > 0 {
                    StatChip(
                        icon: "flame.fill",
                        text: "\(Int(session.activeCalories)) kcal",
                        tint: .orange
                    )
                }
            }
        }
    }

    private var durationText: String {
        let total = Int(session.duration)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        return hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
    }
}

private struct StatChip: View {
    let icon: String
    let text: String
    let tint: Color

    var body: some View {
        Label(text, systemImage: icon)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(tint.opacity(0.13), in: Capsule())
    }
}

// MARK: - Chart

private struct ElevationHeartRateChart: View {
    let points: [ElevationPoint]

    /// Flattened for the chart builder — keeping this out of the `Chart` body is what
    /// lets the type checker handle the expression.
    private struct Datum: Identifiable {
        let id: Int
        let kilometres: Double
        let altitude: Double
        let heartRateOnAltitudeScale: Double?
    }

    private var altitudeRange: ClosedRange<Double> {
        let values = points.map(\.altitudeMeters)
        let low = values.min() ?? 0
        let high = values.max() ?? 1
        return low <= high ? low...high : low...(low + 1)
    }

    private var heartRateRange: ClosedRange<Double> {
        let values = points.compactMap(\.heartRateBPM)
        let low = values.min() ?? 60
        let high = values.max() ?? 180
        return low < high ? low...high : low...(low + 1)
    }

    /// Heart rate rides the elevation axis, rescaled so both curves share one plot.
    /// Swift Charts has no second Y axis, so the legend labels this as relative.
    private func projectHeartRate(_ bpm: Double) -> Double {
        let ratio = (bpm - heartRateRange.lowerBound)
            / (heartRateRange.upperBound - heartRateRange.lowerBound)
        return altitudeRange.lowerBound
            + ratio * (altitudeRange.upperBound - altitudeRange.lowerBound)
    }

    private var data: [Datum] {
        points.enumerated().map { index, point in
            Datum(
                id: index,
                kilometres: point.distanceMeters / 1000,
                altitude: point.altitudeMeters,
                heartRateOnAltitudeScale: point.heartRateBPM.map(projectHeartRate)
            )
        }
    }

    private var areaGradient: LinearGradient {
        LinearGradient(
            colors: [Color.accentColor.opacity(0.35), Color.accentColor.opacity(0.03)],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    var body: some View {
        let series = data
        let base = altitudeRange.lowerBound

        Chart(series) { datum in
            AreaMark(
                x: .value("Distance", datum.kilometres),
                yStart: .value("Base", base),
                yEnd: .value("Elevation", datum.altitude)
            )
            .foregroundStyle(areaGradient)
            .interpolationMethod(.catmullRom)

            LineMark(
                x: .value("Distance", datum.kilometres),
                y: .value("Elevation", datum.altitude),
                series: .value("Series", "elevation")
            )
            .foregroundStyle(Color.accentColor)
            .interpolationMethod(.catmullRom)
            .lineStyle(StrokeStyle(lineWidth: 2))

            if let heartRate = datum.heartRateOnAltitudeScale {
                LineMark(
                    x: .value("Distance", datum.kilometres),
                    y: .value("Heart Rate", heartRate),
                    series: .value("Series", "heartRate")
                )
                .foregroundStyle(Color.red)
                .interpolationMethod(.catmullRom)
                .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            }
        }
        .chartXAxisLabel("Distance (km)")
        .chartYAxisLabel("Elevation (m)")
    }
}

private struct ChartLegend: View {
    let hasHeartRate: Bool

    var body: some View {
        HStack(spacing: 18) {
            LegendSwatch(color: .accentColor, dashed: false, label: "Elevation")
            if hasHeartRate {
                LegendSwatch(color: .red, dashed: true, label: "Heart rate (relative)")
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
}

private struct LegendSwatch: View {
    let color: Color
    let dashed: Bool
    let label: String

    var body: some View {
        HStack(spacing: 6) {
            Rectangle()
                .stroke(color, style: StrokeStyle(lineWidth: 2, dash: dashed ? [4, 3] : []))
                .frame(width: 22, height: 2)
            Text(label)
        }
    }
}

// MARK: - Row

private struct SessionRow: View {
    let session: HikingSession
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .font(.caption)

            VStack(alignment: .leading, spacing: 3) {
                Text(session.startDate.formatted(date: .abbreviated, time: .shortened))
                    .font(.subheadline.weight(.medium))
                HStack(spacing: 10) {
                    Text(String(format: "%.1f km", session.totalDistanceMeters / 1000))
                    Text("+\(Int(session.elevationGainMeters)) m")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            if let average = session.averageHeartRate {
                Label("\(Int(average))", systemImage: "heart.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Share sheet

/// `ShareLink` cannot present a file that is produced asynchronously, so the export
/// hands its temporary URL to `UIActivityViewController` directly.
private struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - Preview

#Preview {
    ElevationChartView(
        store: Store(initialState: ElevationChartFeature.State()) {
            ElevationChartFeature()
        } withDependencies: {
            $0.storageClient = .previewValue
        }
    )
}
