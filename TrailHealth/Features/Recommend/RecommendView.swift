import SwiftUI
import ComposableArchitecture

struct RecommendView: View {
    @Bindable var store: StoreOf<RecommendFeature>

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    askBox
                    if let profile = store.profile { basedOn(profile) }
                    results
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle("For You")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Engine", selection: Binding(
                            get: { store.enginePreference },
                            set: { store.send(.enginePreferenceChanged($0)) }
                        )) {
                            ForEach(EnginePreference.allCases, id: \.self) { preference in
                                Text(preference.title).tag(preference)
                            }
                        }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
                }
            }
            .task { store.send(.task) }
            .alert("Couldn't Recommend", isPresented: Binding(
                get: { store.errorMessage != nil },
                set: { if !$0 { store.send(.dismissError) } }
            )) {
                Button("OK") { store.send(.dismissError) }
            } message: {
                Text(store.errorMessage ?? "")
            }
        }
    }

    // MARK: Ask

    private var askBox: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                TextField(
                    "What kind of hike today?",
                    text: Binding(
                        get: { store.query },
                        set: { store.send(.queryChanged($0)) }
                    )
                )
                .textFieldStyle(.plain)
                .submitLabel(.search)
                .onSubmit { store.send(.submitTapped) }

                Button {
                    store.send(.submitTapped)
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .disabled(store.query.trimmingCharacters(in: .whitespaces).isEmpty || store.isThinking)
            }
            .padding(12)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(RecommendFeature.presets, id: \.self) { preset in
                        Button(preset) { store.send(.presetTapped(preset)) }
                            .font(.caption)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Color(.tertiarySystemFill), in: Capsule())
                            .foregroundStyle(.primary)
                    }
                }
            }
            .disabled(store.isThinking)
        }
    }

    // MARK: What it reasons from

    private func basedOn(_ profile: FitnessProfile) -> some View {
        Label(profile.displaySummary, systemImage: "figure.hiking")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    // MARK: Results

    @ViewBuilder
    private var results: some View {
        if store.isThinking {
            HStack(spacing: 10) {
                ProgressView()
                Text("Choosing routes…").font(.subheadline).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 40)
        } else if let result = store.result {
            VStack(alignment: .leading, spacing: 14) {
                engineBadge(result)

                if store.rows.isEmpty {
                    Text("No route in the current search area fits that. Try a different ask.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(store.rows.enumerated()), id: \.element.id) { index, row in
                        Button {
                            store.send(.trailSelected(row.trail))
                        } label: {
                            RecommendationCard(rank: index + 1, trail: row.trail, reason: row.reason)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        } else {
            ContentUnavailableView {
                Label("Ask for a Route", systemImage: "sparkles")
            } description: {
                // Not "routes near you": the Data API applies no location filter, and the
                // service is asked about a fixed area rather than the device's own. See
                // AUDIT.md, round seven.
                Text("Describe the hike you're after. Suggestions are matched against the available routes and the hikes you've already recorded.")
            }
            .padding(.top, 30)
        }
    }

    /// Which engine produced these, stated plainly. The on-device model is not available
    /// on most devices this app runs on, and a recommendation that silently came from the
    /// local scorer should not look like it came from the model.
    @ViewBuilder
    private func engineBadge(_ result: RecommendationResult) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(result.engine.label, systemImage: result.engine.symbol)
                .font(.caption.weight(.medium))
                .foregroundStyle(result.engine == .localScoring ? .secondary : Color.accentColor)

            if let note = result.note {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Card

private struct RecommendationCard: View {
    let rank: Int
    let trail: Trail
    let reason: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(rank)")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.accentColor, in: Circle())

            VStack(alignment: .leading, spacing: 6) {
                Text(trail.title)
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.leading)

                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 10) {
                    Label(String(format: "%.1f km", trail.lengthKm), systemImage: "figure.hiking")
                    Label("+\(trail.ascentMeters)", systemImage: "arrow.up.right")
                    Text(trail.difficultyLabel)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)
        }
        .padding(14)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
    }
}

// MARK: - Preview

#Preview {
    RecommendView(
        store: Store(initialState: RecommendFeature.State(trails: Trail.mockPreviews)) {
            RecommendFeature()
        } withDependencies: {
            $0.recommendationClient = .previewValue
            $0.trailAPIClient = .previewValue
            $0.storageClient = .previewValue
        }
    )
}
