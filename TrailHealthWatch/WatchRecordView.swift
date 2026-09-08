import SwiftUI
import ComposableArchitecture

struct WatchRecordView: View {
    @Bindable var store: StoreOf<WatchRecordFeature>

    var body: some View {
        NavigationStack {
            Group {
                switch store.session.status {
                case .idle, .completed: startScreen
                default:                metricsScreen
                }
            }
            // The title is dropped while recording. On a 46 mm screen it overlaps the
            // timer, and a hiker mid-walk needs the elapsed time far more than a reminder
            // of which app they are in.
            .navigationTitle(store.session.status == .idle || store.session.status == .completed
                             ? "TrailHealth" : "")
            .navigationBarTitleDisplayMode(.inline)
        }
        .task { await store.send(.session(.task)).finish() }
        .alert(
            "Heads up",
            isPresented: Binding(
                get: { store.session.errorMessage != nil },
                set: { if !$0 { store.send(.session(.dismissError)) } }),
            actions: { Button("OK") { store.send(.session(.dismissError)) } },
            message: { Text(store.session.errorMessage ?? "") })
    }

    // MARK: Idle

    private var startScreen: some View {
        VStack(spacing: 10) {
            Image(systemName: "figure.hiking")
                .font(.system(size: 34))
                .foregroundStyle(.green)

            if store.session.locationAuthStatus == .denied {
                // Named plainly. A watch app that just refuses to start with a greyed-out
                // button is the most common way this feature looks broken.
                Text("Location access is off. Turn it on in the Watch app on your iPhone.")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            } else {
                Button {
                    store.send(.session(.startTapped))
                } label: {
                    Text("Start Hike").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!store.session.canStart)

                if !store.session.canStart {
                    Text("Waiting for location…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            syncStatus
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private var syncStatus: some View {
        switch store.syncState {
        case .idle:
            EmptyView()
        case .sending:
            Label("Sending to iPhone…", systemImage: "arrow.up.circle")
                .font(.caption2).foregroundStyle(.secondary)
        case .sent:
            // "Queued", not "delivered" — see WatchRecordFeature.
            Label("Queued for your iPhone", systemImage: "checkmark.circle")
                .font(.caption2).foregroundStyle(.green)
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption2).foregroundStyle(.orange)
                .multilineTextAlignment(.center)
        }
    }

    // MARK: Recording

    private var metricsScreen: some View {
        VStack(spacing: 6) {
            Text(elapsed)
                .font(.system(.title, design: .rounded).monospacedDigit())
                .foregroundStyle(store.session.status == .paused ? .secondary : .primary)

            HStack(spacing: 12) {
                metric(String(format: "%.2f", store.session.distanceKm), "km")
                metric(String(format: "%.0f", store.session.ascentMeters), "m ↑")
            }

            HStack(spacing: 12) {
                metric(store.session.liveHeartRate.map { String(format: "%.0f", $0) } ?? "—", "bpm")
                metric(String(format: "%.0f", store.session.activeCalories), "kcal")
            }

            Spacer(minLength: 2)

            HStack(spacing: 8) {
                if store.session.status == .paused {
                    Button { store.send(.session(.resumeTapped)) } label: {
                        Image(systemName: "play.fill").frame(maxWidth: .infinity)
                    }.tint(.green)
                } else {
                    Button { store.send(.session(.pauseTapped)) } label: {
                        Image(systemName: "pause.fill").frame(maxWidth: .infinity)
                    }.tint(.orange)
                }
                Button { store.send(.session(.stopTapped)) } label: {
                    Image(systemName: "stop.fill").frame(maxWidth: .infinity)
                }.tint(.red)
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.session.status == .saving)
        }
        .padding(.horizontal, 4)
    }

    private func metric(_ value: String, _ unit: String) -> some View {
        VStack(spacing: 0) {
            Text(value).font(.system(.body, design: .rounded).monospacedDigit())
            Text(unit).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var elapsed: String {
        let total = store.session.elapsedSeconds
        return String(format: "%02d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
    }
}
