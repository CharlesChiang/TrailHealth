import Foundation
import OSLog
import Dependencies
import DependenciesMacros
#if canImport(WatchConnectivity)
import WatchConnectivity
#endif

/// Moves a finished hike from the watch to the phone.
///
/// **Why this exists alongside the HealthKit export.** The watch already saves an
/// `HKWorkout` with a route, and the phone could read it back — but HealthKit stores a
/// workout, a route series, and heart-rate samples as three separate things joined by
/// time, and reassembling a `HikingSession` from them loses the exact per-point pairing
/// the app records. Transferring the session itself means a hike recorded on the wrist
/// lands in History byte-identical to one recorded on the phone. The HealthKit write
/// stays, because that is where a workout belongs system-wide.
///
/// `transferFile` rather than `sendMessage`: it survives the phone being out of range,
/// asleep, or not running. The watch hands the file to the system and the system delivers
/// it whenever the pair is next together — which is the normal case at the end of a hike.
@DependencyClient
struct WatchSyncClient: Sendable {
    /// Brings up the `WCSession`. Call it at launch.
    ///
    /// Activation is asynchronous and takes a moment. `liveValue` is a `static let`, so
    /// leaving this implicit meant the session was first touched at the instant a hike
    /// ended and `send` ran — `activationState` was still `.notActivated`, and every
    /// transfer failed with "the watch connection isn't ready yet" on a pair that was
    /// perfectly connected.
    var activate: @Sendable () -> Void = {}
    /// Queues a finished hike for delivery to the phone. Returns without waiting for it.
    var send: @Sendable (_ session: HikingSession) async throws -> Void
    /// Phone side: begins listening. Delivered sessions are handed to the closure.
    var receive: @Sendable (@escaping @Sendable (HikingSession) -> Void) -> Void = { _ in }
}

extension WatchSyncClient: DependencyKey {

    #if canImport(WatchConnectivity)
    static let liveValue: WatchSyncClient = {
        let coordinator = WatchSyncCoordinator()
        return WatchSyncClient(
            activate: { coordinator.activate() },
            send: { session in try await coordinator.send(session) },
            receive: { handler in coordinator.onReceive(handler) }
        )
    }()
    #else
    static let liveValue = WatchSyncClient(activate: {}, send: { _ in }, receive: { _ in })
    #endif

    static let previewValue = WatchSyncClient(activate: {}, send: { _ in }, receive: { _ in })
    static let testValue = WatchSyncClient()
}

extension DependencyValues {
    var watchSyncClient: WatchSyncClient {
        get { self[WatchSyncClient.self] }
        set { self[WatchSyncClient.self] = newValue }
    }
}

let watchSyncLog = Logger(subsystem: "com.charleschiang.TrailHealth", category: "watchSync")

enum WatchSyncError: LocalizedError {
    case unsupported
    case notActivated

    var errorDescription: String? {
        switch self {
        case .unsupported: return "This device can't sync with a paired watch."
        case .notActivated: return "The watch connection isn't ready yet."
        }
    }
}

// MARK: - Coordinator

#if canImport(WatchConnectivity)
/// One `WCSessionDelegate` for both platforms. The watch only ever sends and the phone
/// only ever receives, but the delegate protocol is shared and splitting it into two
/// nearly identical classes would be worse than the handful of `#if`s below.
///
/// `@unchecked Sendable`: `handler` is the only mutable state and it is lock-guarded.
final class WatchSyncCoordinator: NSObject, @unchecked Sendable {

    private let lock = NSLock()
    private var handler: (@Sendable (HikingSession) -> Void)?

    override init() {
        super.init()
        activate()
    }

    /// Safe to call repeatedly — `activate()` on an already-active session is a no-op.
    func activate() {
        guard WCSession.isSupported() else {
            watchSyncLog.error("WCSession is not supported here")
            return
        }
        WCSession.default.delegate = self
        WCSession.default.activate()
        watchSyncLog.info("activate() called, state now \(WCSession.default.activationState.rawValue)")
    }

    func onReceive(_ handler: @escaping @Sendable (HikingSession) -> Void) {
        lock.withLock { self.handler = handler }
        watchSyncLog.info("receive handler registered")
    }

    func send(_ session: HikingSession) async throws {
        guard WCSession.isSupported() else { throw WatchSyncError.unsupported }
        let wc = WCSession.default
        guard wc.activationState == .activated else { throw WatchSyncError.notActivated }

        // Written to a file rather than sent as a dictionary: a four-hour hike is tens of
        // thousands of fixes, well past what `transferUserInfo` will carry.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(session)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hike-\(session.id.uuidString).json")
        try data.write(to: url, options: .atomic)

        // The system owns the file from here and deletes it once delivered.
        wc.transferFile(url, metadata: ["kind": "hikingSession"])
        watchSyncLog.info("queued hike \(session.id.uuidString, privacy: .public), \(data.count) bytes")
    }
}

extension WatchSyncCoordinator: WCSessionDelegate {

    func session(_ session: WCSession,
                 activationDidCompleteWith state: WCSessionActivationState,
                 error: Error?) {
        watchSyncLog.info("activation completed: state \(state.rawValue), error \(error?.localizedDescription ?? "none", privacy: .public)")
    }

    #if os(iOS)
    // Required on iOS. Reactivating is what keeps delivery working after the user
    // switches to a different watch.
    func sessionDidBecomeInactive(_ session: WCSession) {}
    func sessionDidDeactivate(_ session: WCSession) { WCSession.default.activate() }
    #endif

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        // The file is deleted as soon as this returns, so it is read here and not later.
        guard let data = try? Data(contentsOf: file.fileURL) else {
            watchSyncLog.error("received a file that could not be read: \(file.fileURL.lastPathComponent, privacy: .public)")
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            let hike = try decoder.decode(HikingSession.self, from: data)
            let handler = lock.withLock { self.handler }
            watchSyncLog.info("received hike \(hike.id.uuidString, privacy: .public), \(hike.locationPoints.count) points, handler: \(handler == nil ? "MISSING" : "set", privacy: .public)")
            handler?(hike)
        } catch {
            watchSyncLog.error("received a file that would not decode: \(error, privacy: .public)")
        }
    }
}
#endif

/// Surfaced when a hike arrived from the watch but could not be stored.
enum WatchImportError: LocalizedError {
    case failed(String)

    var errorDescription: String? {
        switch self {
        case let .failed(message):
            return "A hike from your Apple Watch couldn't be saved: \(message)"
        }
    }
}
