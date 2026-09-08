import SwiftUI
import ComposableArchitecture

struct SessionView: View {
    @Bindable var store: StoreOf<SessionFeature>

    var body: some View {
        NavigationStack {
            Group {
                switch store.status {
                case .idle:      IdleView(store: store)
                case .recording: ActiveView(store: store, isPaused: false)
                case .paused:    ActiveView(store: store, isPaused: true)
                case .saving:    SavingView()
                case .completed: CompletedView(store: store)
                }
            }
            .navigationTitle("Record Hike")
            .navigationBarTitleDisplayMode(.inline)
            .task { store.send(.task) }
            .alert(
                store.errorIsAdvisory ? "Hike Saved" : "Couldn't Save Your Hike",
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
}

// MARK: - Idle

private struct IdleView: View {
    let store: StoreOf<SessionFeature>

    var body: some View {
        VStack(spacing: 28) {
            Spacer()

            Image(systemName: "figure.hiking")
                .font(.system(size: 72))
                .foregroundStyle(.tint)

            VStack(spacing: 8) {
                Text("Ready to hike?")
                    .font(.title2.weight(.semibold))
                Text("TrailHealth records your route, elevation,\nand heart rate as you go.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if store.locationAuthStatus == .denied {
                LocationDeniedNotice()
            } else {
                Button {
                    store.send(.startTapped)
                } label: {
                    Label("Start Hike", systemImage: "play.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!store.canStart)

                if store.locationAuthStatus == .unknown {
                    Text("Waiting for location permission…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(24)
    }
}

private struct LocationDeniedNotice: View {
    var body: some View {
        VStack(spacing: 12) {
            Label("Location Access Needed", systemImage: "location.slash.fill")
                .font(.subheadline.weight(.semibold))
            Text("TrailHealth can't record a route without location access. Enable it in Settings.")
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if let url = URL(string: UIApplication.openSettingsURLString) {
                Link("Open Settings", destination: url)
                    .font(.subheadline.weight(.medium))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - Active

private struct ActiveView: View {
    let store: StoreOf<SessionFeature>
    let isPaused: Bool

    var body: some View {
        VStack(spacing: 16) {
            if isPaused {
                Label("Paused", systemImage: "pause.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
            }

            LazyVGrid(columns: Array(repeating: GridItem(spacing: 12), count: 2), spacing: 12) {
                MetricTile(
                    title: "Duration",
                    value: durationText,
                    icon: "stopwatch",
                    tint: .blue
                )
                MetricTile(
                    title: "Distance",
                    value: String(format: "%.2f km", store.distanceKm),
                    icon: "arrow.left.and.right",
                    tint: .green
                )
                MetricTile(
                    title: "Ascent",
                    value: "+\(Int(store.ascentMeters)) m",
                    icon: "arrow.up.right",
                    tint: .orange
                )
                MetricTile(
                    title: "Heart Rate",
                    value: store.liveHeartRate.map { "\(Int($0))" } ?? "—",
                    unit: "bpm",
                    icon: "heart.fill",
                    tint: .red
                )
            }
            .padding(.horizontal, 16)

            if store.activeCalories > 0 {
                Label(
                    "\(Int(store.activeCalories)) kcal burned",
                    systemImage: "flame.fill"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
            }

            if let samples = store.currentSession?.heartRateSamples, samples.count > 1 {
                HeartRateTrace(samples: samples)
                    .frame(height: 96)
                    .padding(.horizontal, 16)
            }

            Spacer()

            HStack(spacing: 40) {
                if isPaused {
                    CircleButton("Resume", icon: "play.fill", tint: .green) {
                        store.send(.resumeTapped)
                    }
                    CircleButton("Finish", icon: "checkmark", tint: .blue) {
                        store.send(.stopTapped)
                    }
                } else {
                    CircleButton("Pause", icon: "pause.fill", tint: .orange) {
                        store.send(.pauseTapped)
                    }
                    CircleButton("Finish", icon: "stop.fill", tint: .red) {
                        store.send(.stopTapped)
                    }
                }
            }
            .padding(.bottom, 28)
        }
        .padding(.top, 12)
    }

    private var durationText: String {
        let total = store.elapsedSeconds
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }
}

private struct MetricTile: View {
    let title: String
    let value: String
    var unit: String?
    let icon: String
    let tint: Color

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(tint)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                if let unit {
                    Text(unit)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct CircleButton: View {
    let label: String
    let icon: String
    let tint: Color
    let action: () -> Void

    init(_ label: String, icon: String, tint: Color, action: @escaping () -> Void) {
        self.label = label
        self.icon = icon
        self.tint = tint
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 68, height: 68)
                    .background(tint, in: Circle())
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct HeartRateTrace: View {
    let samples: [HeartRateSample]

    private var recent: [Double] { samples.suffix(90).map(\.bpm) }

    var body: some View {
        GeometryReader { geometry in
            let values = recent
            if values.count > 1, let low = values.min(), let high = values.max(), high > low {
                let width = geometry.size.width
                let height = geometry.size.height
                Path { path in
                    for (index, bpm) in values.enumerated() {
                        let x = width * Double(index) / Double(values.count - 1)
                        let y = height - height * (bpm - low) / (high - low)
                        if index == 0 {
                            path.move(to: CGPoint(x: x, y: y))
                        } else {
                            path.addLine(to: CGPoint(x: x, y: y))
                        }
                    }
                }
                .stroke(Color.red, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
        }
    }
}

// MARK: - Saving / Completed

private struct SavingView: View {
    var body: some View {
        VStack(spacing: 14) {
            ProgressView()
            Text("Saving your hike…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}

private struct CompletedView: View {
    @Bindable var store: StoreOf<SessionFeature>

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(.green)
            Text("Hike Saved")
                .font(.title2.weight(.semibold))
            Text("Your elevation profile and heart rate\nare ready in the History tab.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)

            // Without this the screen is a dead end — see `SessionFeature.State.canStart`.
            Button {
                store.send(.startTapped)
            } label: {
                Label("Record Another Hike", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!store.canStart)
            .padding(.top, 8)
        }
        .padding(24)
    }
}

// MARK: - Preview

#Preview {
    SessionView(
        store: Store(initialState: SessionFeature.State()) {
            SessionFeature()
        } withDependencies: {
            $0.locationClient = .previewValue
            $0.healthKitClient = .previewValue
            $0.storageClient = .previewValue
        }
    )
}
