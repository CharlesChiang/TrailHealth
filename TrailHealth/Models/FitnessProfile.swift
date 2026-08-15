import Foundation

/// What the app has worked out about the hiker from their own recorded hikes.
///
/// This is the one input Outdooractive's own app cannot have: it comes from hikes
/// recorded on this device, held in the local SQLite store.
///
/// Medians rather than means throughout. One 30 km outing should not redefine what
/// counts as a normal day out, and hikers record sporadically enough that a single
/// outlier would otherwise dominate a short history.
struct FitnessProfile: Equatable, Sendable {
    var hikeCount: Int
    var typicalDistanceKm: Double
    var typicalAscentMeters: Double
    var longestDistanceKm: Double
    var largestAscentMeters: Double
    /// Minutes per kilometre. Nil when no hike had both distance and elapsed time.
    var typicalPaceMinPerKm: Double?
    var averageHeartRate: Double?

    /// Below this a hike carries no signal — aborted recordings, taps on Start followed
    /// by Finish, and the Simulator's stationary location feed all land here.
    static let minimumUsefulDistanceMeters: Double = 500

    /// Paces outside this range are not someone walking. GPS drift, a recording left
    /// running in a car, and `simctl location set` all produce times that imply
    /// impossible speeds, and a bad pace does real damage downstream: it is what turns
    /// "a gentle 2 hours" into a target distance, so 0.5 min/km would ask for 240 km.
    static let plausiblePaceMinPerKm: ClosedRange<Double> = 5...45

    /// Nil when there is no usable history at all, which the UI reports rather than
    /// papering over with invented averages.
    static func derive(from sessions: [HikingSession]) -> FitnessProfile? {
        let usable = sessions.filter {
            $0.endDate != nil && $0.totalDistanceMeters >= minimumUsefulDistanceMeters
        }
        guard !usable.isEmpty else { return nil }

        let distancesKm = usable.map { $0.totalDistanceMeters / 1000 }
        let ascents = usable.map(\.elevationGainMeters)
        let paces = usable.compactMap { session -> Double? in
            let km = session.totalDistanceMeters / 1000
            guard km > 0, session.duration > 0 else { return nil }
            let pace = (session.duration / 60) / km
            return plausiblePaceMinPerKm.contains(pace) ? pace : nil
        }
        let heartRates = usable.compactMap(\.averageHeartRate)

        return FitnessProfile(
            hikeCount: usable.count,
            typicalDistanceKm: median(distancesKm),
            typicalAscentMeters: median(ascents),
            longestDistanceKm: distancesKm.max() ?? 0,
            largestAscentMeters: ascents.max() ?? 0,
            typicalPaceMinPerKm: paces.isEmpty ? nil : median(paces),
            averageHeartRate: heartRates.isEmpty ? nil : median(heartRates)
        )
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2
            : sorted[middle]
    }
}

// MARK: - Description for the model

extension FitnessProfile {
    /// A compact English description fed to the language model. Kept to plain numbers
    /// with units: the on-device model is small, and prose here costs context that the
    /// candidate list needs.
    var promptSummary: String {
        var parts = [
            "\(hikeCount) recorded hike\(hikeCount == 1 ? "" : "s")",
            String(format: "typically %.1f km with %.0f m of ascent", typicalDistanceKm, typicalAscentMeters),
            String(format: "longest %.1f km, biggest climb %.0f m", longestDistanceKm, largestAscentMeters),
        ]
        if let pace = typicalPaceMinPerKm {
            parts.append(String(format: "usual pace %.0f min/km", pace))
        }
        if let heartRate = averageHeartRate {
            parts.append(String(format: "average heart rate %.0f bpm", heartRate))
        }
        return parts.joined(separator: ", ") + "."
    }

    /// Shown in the UI so the hiker can see what the recommendation is reasoning from.
    var displaySummary: String {
        String(format: "%d hike%@ · usually %.1f km · %.0f m ascent",
               hikeCount, hikeCount == 1 ? "" : "s", typicalDistanceKm, typicalAscentMeters)
    }
}

// MARK: - The privacy boundary

extension FitnessProfile {
    /// What leaves the device.
    ///
    /// The service needs enough to say "close to your usual 7.5 km"; it does not need a
    /// hike history to do that. Heart rate, per-hike records, GPS traces, and timestamps
    /// stay here. Two derived scalars plus a ceiling go out, with no identifier attached.
    ///
    /// This is a real reduction, not anonymity — describe it that way.
    var serviceConstraints: ServiceConstraints {
        ServiceConstraints(
            targetDistanceKm: nil,
            // Beyond 1.5× the biggest climb they have actually done is a real risk, not
            // just a poor match.
            maxAscentMeters: largestAscentMeters > 0 ? largestAscentMeters * 1.5 : nil,
            maxDifficulty: nil,
            referenceDistanceKm: typicalDistanceKm,
            referenceAscentMeters: typicalAscentMeters,
            paceMinPerKm: typicalPaceMinPerKm)
    }
}
