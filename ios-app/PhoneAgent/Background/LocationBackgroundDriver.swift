import Foundation
import CoreLocation
import Combine

/// All permission flows participate. Rejected requests are never queued/auto-chained.
@MainActor final class PermissionRequestGate {
    static let shared = PermissionRequestGate()
    private var owner: UUID?
    func acquire() -> UUID? { guard owner == nil else { return nil }; let id = UUID(); owner = id; return id }
    func release(_ id: UUID) { if owner == id { owner = nil } }
}

struct LocationEvidence: Sendable { let timestamp: Date; let accuracy: Double }
enum LocationEvent: Sendable { case authorization, evidence([LocationEvidence]), paused, unavailable, failed }
@MainActor protocol LocationManaging: AnyObject {
    var authorization: CLAuthorizationStatus { get }
    var servicesEnabled: Bool { get }
    var reducedAccuracy: Bool { get }
    var onEvent: ((LocationEvent) -> Void)? { get set }
    func refreshServicesEnabled(_ completion: @escaping @Sendable @MainActor (Bool) -> Void)
    func requestWhenInUse()
    func start()
    func setSteadyState(_ steady: Bool)
    func stop()
}
extension LocationManaging {
    func setSteadyState(_ steady: Bool) {}
    func refreshServicesEnabled(_ completion: @escaping @Sendable @MainActor (Bool) -> Void) {}
}

/// No CLLocation crosses this adapter. Coordinates never enter app state or diagnostics.
@MainActor final class NativeLocationManager: NSObject, LocationManaging, CLLocationManagerDelegate {
    private static var cachedServicesEnabled = true
    private static let servicesQueue = DispatchQueue(label: "actell.location.services", qos: .utility)
    private let manager = CLLocationManager()
    var onEvent: ((LocationEvent) -> Void)?
    var authorization: CLAuthorizationStatus { manager.authorizationStatus }
    var servicesEnabled: Bool {
        let status = manager.authorizationStatus
        if status == .authorizedWhenInUse || status == .authorizedAlways { return true }
        return Self.cachedServicesEnabled
    }
    var reducedAccuracy: Bool { manager.accuracyAuthorization == .reducedAccuracy }
    override init() { super.init(); manager.delegate = self }
    func refreshServicesEnabled(_ completion: @escaping @Sendable @MainActor (Bool) -> Void) {
        let status = manager.authorizationStatus
        if status == .authorizedWhenInUse || status == .authorizedAlways {
            Self.cachedServicesEnabled = true
            completion(true)
            return
        }
        Self.servicesQueue.async {
            let enabled = CLLocationManager.locationServicesEnabled()
            Task { @MainActor in
                Self.cachedServicesEnabled = enabled
                completion(enabled)
            }
        }
    }
    func requestWhenInUse() { manager.requestWhenInUseAuthorization() }
    func start() {
        manager.activityType = .other
        setSteadyState(false)
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        manager.allowsBackgroundLocationUpdates = true
        manager.startUpdatingLocation()
    }
    func setSteadyState(_ steady: Bool) {
        // Acquire the first fresh receipt without distance filtering so a stationary
        // device does not stall after CoreLocation delivers a stale cached fix.
        manager.desiredAccuracy = steady ? kCLLocationAccuracyHundredMeters : kCLLocationAccuracyNearestTenMeters
        manager.distanceFilter = steady ? 100 : kCLDistanceFilterNone
    }
    func stop() {
        manager.stopUpdatingLocation(); manager.allowsBackgroundLocationUpdates = false
        manager.delegate = nil; onEvent = nil
    }
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in self?.onEvent?(.authorization) }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let evidence = locations.map { LocationEvidence(timestamp: $0.timestamp, accuracy: $0.horizontalAccuracy) }
        Task { @MainActor [weak self] in self?.onEvent?(.evidence(evidence)) }
    }
    nonisolated func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in self?.onEvent?(.paused) }
    }
    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let temporary = (error as? CLError)?.code == .locationUnknown
        Task { @MainActor [weak self] in self?.onEvent?(temporary ? .unavailable : .failed) }
    }
}

@MainActor final class LocationBackgroundDriver: ObservableObject {
    @Published private(set) var state: BackgroundDriverState = .idle
    @Published private(set) var authorization: CLAuthorizationStatus = .notDetermined
    @Published private(set) var servicesEnabled = true
    @Published private(set) var reducedAccuracy = false
    let configured: Bool
    private let factory: () -> any LocationManaging
    private let registry: BackgroundExecutionRegistry
    private let clock: () -> Date
    private let gate: PermissionRequestGate
    private var manager: (any LocationManaging)?
    private var permissionManager: (any LocationManaging)?
    private var token: BackgroundSourceToken?
    private let owner = UUID()
    private var startedAt: Date?
    private var wanted = false
    private var foreground = false
    private var blockedAttempt = false
    private var permissionToken: UUID?
    private var demandEpoch = UUID()
    private var loggedSampleRejection = false
    private var lastUnreadyTrace: String?
    private var servicesRefreshGeneration = 0
    private var inRefresh = false
    var permissionAllowed = true
    init(registry: BackgroundExecutionRegistry, configured: Bool? = nil,
         factory: @escaping () -> any LocationManaging = { NativeLocationManager() },
         gate: PermissionRequestGate = .shared, clock: @escaping () -> Date = Date.init) {
        self.registry = registry; self.factory = factory; self.gate = gate; self.clock = clock
        self.configured = configured ?? ((Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []).contains("location") &&
            !(Bundle.main.object(forInfoDictionaryKey: "NSLocationWhenInUseUsageDescription") as? String ?? "").isEmpty)
        refreshAuthorization()
    }
    var authorizationText: String {
        let value: String
        switch authorization {
        case .notDetermined: value = String(localized: "Not requested")
        case .denied: value = String(localized: "Denied")
        case .restricted: value = String(localized: "Restricted")
        case .authorizedWhenInUse: value = String(localized: "While using the app")
        case .authorizedAlways: value = String(localized: "Always")
        @unknown default: value = String(localized: "Unknown permission")
        }
        return String(localized: "Permission: \(value); location services: \(servicesEnabled ? String(localized: "On") : String(localized: "Off")); accuracy: \(reducedAccuracy ? String(localized: "Approximate") : String(localized: "Precise"))")
    }
    func refreshAuthorization() {
        let probe = manager ?? permissionManager ?? factory()
        authorization = probe.authorization; servicesEnabled = probe.servicesEnabled; reducedAccuracy = probe.reducedAccuracy
        servicesRefreshGeneration += 1
        let generation = servicesRefreshGeneration
        inRefresh = true
        defer { inRefresh = false }
        probe.refreshServicesEnabled { [weak self] enabled in
            guard let self, self.servicesRefreshGeneration == generation else { return }
            guard self.servicesEnabled != enabled else { return }
            self.servicesEnabled = enabled
            if !self.inRefresh, self.wanted { self.applyDemand(wasWanted: true) }
        }
    }
    func setDemand(_ wanted: Bool, foreground: Bool) {
        let wasWanted = self.wanted
        self.wanted = wanted; self.foreground = foreground
        refreshAuthorization()
        applyDemand(wasWanted: wasWanted)
    }
    private func applyDemand(wasWanted: Bool) {
        guard wanted else { stop(); blockedAttempt = false; return }
        if !wasWanted { blockedAttempt = false }
        guard configured else { state = .failed; recordUnready("notConfigured"); return }
        guard servicesEnabled, authorization != .denied, authorization != .restricted else {
            stop(); state = .pausedBySystem; recordUnready("deniedOrOff"); return
        }
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            if token != nil { stop() }
            state = foreground ? .requestingPermission : .waitingForForeground
            recordUnready("notAuthorized"); return
        }
        guard permissionAllowed else { state = .idle; return }
        guard token == nil, !blockedAttempt else { return }
        guard foreground else { state = .waitingForForeground; recordUnready("waitingForForeground"); return }
        start()
    }
    private func recordUnready(_ reason: String) {
        let entry = "location.unready reason=\(reason) auth=\(authorization.rawValue) services=\(servicesEnabled) foreground=\(foreground)"
        guard lastUnreadyTrace != entry else { return }
        lastUnreadyTrace = entry
        BackgroundExecutionTrace.record(entry)
    }
    /// Called after a foreground purpose explanation or an explicit settings toggle.
    func requestPermission(gateToken: UUID, forSelection: Bool = false) {
        guard (wanted || forSelection), foreground, configured, permissionAllowed, servicesEnabled, authorization == .notDetermined else { gate.release(gateToken); return }
        permissionToken = gateToken; state = .requestingPermission
        let context = demandEpoch
        let permissionManager = factory(); self.permissionManager = permissionManager
        permissionManager.onEvent = { [weak self, weak permissionManager] event in
            guard let self, let permissionManager, self.permissionManager === permissionManager else { return }
            guard case .authorization = event else { return }
            self.refreshAuthorization()
            guard self.authorization != .notDetermined else { return }
            if let permissionToken = self.permissionToken { self.gate.release(permissionToken) }
            self.permissionToken = nil
            permissionManager.onEvent = nil; self.permissionManager = nil
            if self.demandEpoch == context { self.setDemand(self.wanted, foreground: self.foreground) }
            else if self.wanted { self.state = .waitingForForeground }
        }
        permissionManager.requestWhenInUse()
    }
    func retryIfFailed() {
        if [.failed, .pausedBySystem, .interrupted].contains(state) { retry(); return }
        if state == .starting, let startedAt, clock().timeIntervalSince(startedAt) >= 5 { retry() }
    }
    func retry() { guard foreground, wanted else { return }; stop(); blockedAttempt = false; setDemand(true, foreground: true) }
    private func start() {
        let current = BackgroundSourceToken(mechanism: .location, owner: owner)
        let next = factory(); manager = next; token = current; startedAt = clock(); state = .starting
        loggedSampleRejection = false; lastUnreadyTrace = nil
        BackgroundExecutionTrace.record("location.started auth=\(authorization.rawValue) reducedAccuracy=\(reducedAccuracy)")
        next.onEvent = { [weak self, weak next] event in
            guard let self, let next, self.token == current, self.manager === next, self.wanted else { return }
            switch event {
            case .authorization: self.setDemand(self.wanted, foreground: self.foreground)
            case .evidence(let values):
                let received = self.clock()
                guard let start = self.startedAt, let accepted = values.first(where: {
                    $0.accuracy.isFinite && $0.accuracy >= 0 && $0.timestamp >= start && $0.timestamp <= received && received.timeIntervalSince($0.timestamp) <= 5
                }) else {
                    if self.state == .starting, !self.loggedSampleRejection, let start = self.startedAt,
                       let newest = values.max(by: { $0.timestamp < $1.timestamp }) {
                        self.loggedSampleRejection = true
                        let age = String(format: "%.2f", received.timeIntervalSince(newest.timestamp))
                        let acc = newest.accuracy.isFinite ? String(Int(newest.accuracy.rounded())) : "nonfinite"
                        BackgroundExecutionTrace.record("location.sampleRejected count=\(values.count) beforeStart=\(newest.timestamp < start) future=\(newest.timestamp > received) age=\(age) accuracy=\(acc)")
                    }
                    return
                }
                let wasActive = self.state == .active
                self.state = .active; self.loggedSampleRejection = false
                if !wasActive {
                    next.setSteadyState(true)
                    let age = String(format: "%.2f", received.timeIntervalSince(accepted.timestamp))
                    BackgroundExecutionTrace.record("location.active age=\(age) accuracy=\(Int(accepted.accuracy.rounded()))")
                }
                self.registry.publish(current)
            case .unavailable:
                self.registry.revoke(current)
                if self.state != .starting {
                    self.state = .starting
                    next.setSteadyState(false)
                    BackgroundExecutionTrace.record("location.unavailable")
                }
            case .paused:
                BackgroundExecutionTrace.record("location.paused")
                self.stop(); self.blockedAttempt = true; self.state = .pausedBySystem
            case .failed:
                BackgroundExecutionTrace.record("location.failed")
                self.stop(); self.blockedAttempt = true; self.state = .failed
            }
        }
        next.start()
    }
    func stop() {
        demandEpoch = UUID()
        let old = token; token = nil; startedAt = nil; loggedSampleRejection = false; lastUnreadyTrace = nil
        if let old { registry.revoke(old) }
        manager?.stop(); manager = nil
        // An already visible native prompt keeps the gate until its own receipt.
        // Its eventual authorization callback cannot start without a current demand.
        state = .stopped
    }
}

#if DEBUG
/// Offline UI fixtures never create CLLocationManager or trigger native permissions.
@MainActor final class FixtureLocationManager: LocationManaging {
    let authorization: CLAuthorizationStatus
    var servicesEnabled = true, reducedAccuracy = true
    var onEvent: ((LocationEvent) -> Void)?
    init(denied: Bool) { authorization = denied ? .denied : .notDetermined }
    func requestWhenInUse() {}
    func start() {}
    func stop() { onEvent = nil }
}
#endif
