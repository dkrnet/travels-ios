// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.

// REQUIREMENTS: Before making non-trivial edits to this file, read requirements.md, README.md, and AGENTS.md.
import CoreLocation
import Foundation
import UIKit

#if canImport(TravelsCore)
import TravelsCore
#endif

enum ShortcutLocationCaptureResult: Equatable {
    case saved(eventID: Int64)
    case filtered
    case unavailable
    case timedOut
    case failed
}

@MainActor
final class LocationTrackingService: NSObject, @preconcurrency CLLocationManagerDelegate {
    private enum ManagerMode {
        case stopped
        case idleDetection
        case activeTracking
    }

    private enum HybridWatchdogCancellationReason {
        case trackingStopped
        case automaticTrackingDisabled
        case authorizationUnavailable
        case managerModeChangedOutOfActiveTracking
        case preciseLocationModeChanged
        case trackingPolicyNotHybridAutomatic
        case finalPreciseExitStarted
        case finalPreciseExitCompleted
        case postExitGuardActive
        case powerStateSettingsReconfiguration
        case serviceDeinit
        case replacedByNewerTask
        case unknown

        var message: String {
            switch self {
            case .trackingStopped:
                "tracking stopped"
            case .automaticTrackingDisabled:
                "automatic tracking disabled"
            case .authorizationUnavailable:
                "authorization lost or not sufficient"
            case .managerModeChangedOutOfActiveTracking:
                "manager mode changed out of active tracking"
            case .preciseLocationModeChanged:
                "precise location mode changed"
            case .trackingPolicyNotHybridAutomatic:
                "tracking policy is not hybrid automatic"
            case .finalPreciseExitStarted:
                "final precise-exit started"
            case .finalPreciseExitCompleted:
                "final precise-exit completed"
            case .postExitGuardActive:
                "post-exit guard active"
            case .powerStateSettingsReconfiguration:
                "power-state/settings reconfiguration"
            case .serviceDeinit:
                "service deinit"
            case .replacedByNewerTask:
                "replaced by newer watchdog task"
            case .unknown:
                "unknown / defensive cleanup"
            }
        }
    }

    private enum ActiveLocationRefreshReason: String, Hashable {
        case immediatePreciseEntry = "immediate precise-entry sample"
        case watchdog = "hybrid watchdog recheck"
        case finalPreciseExit = "final precise-exit sample"
        case activeSilenceRecovery = "active-silence recovery"
        case adaptiveTransition = "adaptive speed-transition sample"
        case shortcut = "Shortcuts capture"
        case manual = "manual capture"
        case pauseRecovery = "paused-update recovery"
    }

    private struct PostExitPreciseGuard {
        let exitTimestamp: Date
        let finalExitSample: LocationSample?
        let reason: String
    }

    private struct ActiveTrackingEntryGuard {
        let enteredAt: Date
        let reason: String
        let entryLocation: LocationSample?
        var firstWatchdogRecheckCompleted: Bool
    }

    private struct PendingStoppedIntentEvent {
        let eventID: Int64
        let anchorSample: LocationSample
    }

    private struct PendingLocationContext {
        let reason: String
        let source: String
        let isCachedLocation: Bool
        let isImmediatePreciseEntrySample: Bool
        let isShortcutAutomationSample: Bool
        let isForcedShortcutCapture: Bool
        let shortcutMovementStateOverride: MovementStateOverride?
        let shortcutNonDuplicateRadiusMeters: Double?
        let isActiveSilenceRecoverySample: Bool

        static let coreLocationUpdate = PendingLocationContext(
            reason: "Core Location update",
            source: "coreLocation",
            isCachedLocation: false,
            isImmediatePreciseEntrySample: false,
            isShortcutAutomationSample: false,
            isForcedShortcutCapture: false,
            shortcutMovementStateOverride: nil,
            shortcutNonDuplicateRadiusMeters: nil,
            isActiveSilenceRecoverySample: false
        )
    }

    private enum PersistenceFailure: LocalizedError {
        case storeUnavailable
        case invalidEventID(Int64)

        var errorDescription: String? {
            switch self {
            case .storeUnavailable:
                "Location database is unavailable."
            case .invalidEventID(let eventID):
                "Location database returned an invalid event ID: \(eventID)."
            }
        }
    }

    private let locationManager = CLLocationManager()
    // REGRESSION GUARD: automatic location callbacks may arrive long after initial
    // configuration. The tracking service must keep the store alive and must not
    // silently pretend an event was saved if persistence is unavailable.
    private var store: TravelsStore?
    private var settings = AppSettings()
    private var trackingStateMachine = LocationTrackingStateMachine()
    private var mostRecentTrackingStateTransition: LocationTrackingTransitionRecord?
    private var latestAcceptedEvent: LocationEvent?
    private var isConfigured = false
    private var hasConfiguredStore = false
    private var pendingAlwaysAuthorization = false
    private var didScheduleAlwaysAuthorizationUpgrade = false
    private var isPausing = false
    private var pendingManualCapture = false
    private var pendingForcedStoppedCapture = false
    private var pendingShortcutAutomationCapture = false
    private var pendingShortcutForcesCapture = false
    private var pendingShortcutMovementStateOverride: MovementStateOverride?
    private var pendingShortcutNonDuplicateRadiusMeters: Double?
    private var shortcutAutomationContinuation: CheckedContinuation<ShortcutLocationCaptureResult, Never>?
    private nonisolated(unsafe) var shortcutAutomationTimeoutTask: Task<Void, Never>?
    private var pendingLocation: CLLocation?
    private var pendingLocationContext: PendingLocationContext?
    private nonisolated(unsafe) var locationProcessingTask: Task<Void, Never>?
    private nonisolated(unsafe) var hybridTrackingWatchdogTask: Task<Void, Never>?
    private nonisolated(unsafe) var finalPreciseExitTask: Task<Void, Never>?
    private nonisolated(unsafe) var powerStateReevaluationTask: Task<Void, Never>?
    private nonisolated(unsafe) var activeTrackingHandoffTimeoutTask: Task<Void, Never>?
    private nonisolated(unsafe) var activeLocationRefreshTimeoutTask: Task<Void, Never>?
    private nonisolated(unsafe) var activeHybridWatchdogID: Int?
    // Access remains main-actor confined except for terminal invalidation in deinit.
    private nonisolated(unsafe) var backgroundActivitySession: CLBackgroundActivitySession?
    private nonisolated(unsafe) var activeTrackingHandoffBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var hybridTrackingWatchdog = HybridTrackingWatchdog()
    private var locationRefreshCoordinator = LocationRefreshCoordinator()
    private var activeLocationRefreshReasons: Set<ActiveLocationRefreshReason> = []
    private var nextHybridWatchdogID = 1
    private var powerState = LocationTrackingPowerState()
    private var adaptiveDistanceCalculator = AdaptiveLocationDistanceCalculator()
    private var managerMode: ManagerMode = .stopped
    private var isCompletingHybridPreciseExit = false
    private var preciseModeEnteredAt: Date?
    private var activeTrackingEntryGuard: ActiveTrackingEntryGuard?
    private var pendingImmediatePreciseEntrySample = false
    private var ignoreAutomaticLocationUpdatesUntil: Date?
    private var postExitPreciseGuard: PostExitPreciseGuard?
    private var pendingFinalPreciseExitSample: LocationSample?
    private var pendingAutomaticStopReferenceSample: LocationSample?
    private var pendingAutomaticStopAnchorTimestamp: Date?
    private var pendingStoppedIntentEvent: PendingStoppedIntentEvent?
    private var lastNotifiedTrackingModeIsActive: Bool?
    private var lastCoreLocationDeliveryAt: Date?
    private var activePreciseModeEntryAppState: UIApplication.State?
    private var consecutiveStaleWatchdogFreshLocationRequests = 0
    private var didRestartLocationManagerForActiveSilence = false
    private var activeSilenceRecoveryStartedAt: Date?
    private var isAwaitingActiveTrackingHandoffConfirmation = false
    private var activeTransitionIsAutomaticCoreLocationSample = false

    private let postExitPreciseGuardCooldown: TimeInterval = 180
    private let minimumInitialActiveTrackingInterval: TimeInterval = 90
    private let maximumCachedWatchdogLocationAge: TimeInterval = 30
    private let maximumActiveCoreLocationDistanceFilter: CLLocationDistance = 50
    private let backgroundActiveTrackingSilenceThreshold: TimeInterval = 120
    private let minimumActiveTrackingSilenceBeforeStopFallback: TimeInterval = 5 * 60
    private let minimumStaleWatchdogRequestsBeforeSilenceFallback = 3
    private let activeTrackingHandoffTimeout: TimeInterval = 25
    private let activeLocationRefreshTimeout: TimeInterval = 15

    var onStatusMessage: ((String) -> Void)?
    var onTraceMessage: ((String) -> Void)?
    var onCarPlayDiagnosticMessage: ((String) -> Void)?
    var onTrackedEvent: (() -> Void)?
    var onManualTrackedEvent: ((Int64, Date) -> Void)?
    var onAuthorizationStateChanged: ((String?) -> Void)?
    var onTrackingModeChanged: ((Bool, String) -> Void)?
    var onAdaptiveDistanceChanged: ((Double) -> Void)?

    var authorizationStatus: CLAuthorizationStatus {
        locationManager.authorizationStatus
    }

    var isLocationServicesEnabled: Bool {
        CLLocationManager.locationServicesEnabled()
    }

    var hasCurrentLocationPermission: Bool {
        switch authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            return true
        default:
            return false
        }
    }

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        locationProcessingTask?.cancel()
        // Deinit is nonisolated under Swift 6, so this one cancellation cannot use the
        // MainActor trace callback. Keep an explicit system diagnostic before cancelling.
        if let activeHybridWatchdogID {
            NSLog("Hybrid watchdog #\(activeHybridWatchdogID) cancellation requested; reason=service deinit.")
        } else {
            NSLog("Hybrid watchdog cancellation requested with no running watchdog; reason=service deinit.")
        }
        NSLog("Initial active tracking guard cleared; reason=service deinit.")
        NSLog("Hybrid watchdog deinit clearing task reference; oldActiveWatchdogID=\(activeHybridWatchdogID.map(String.init) ?? "none") hadTask=\(hybridTrackingWatchdogTask != nil).")
        hybridTrackingWatchdogTask?.cancel()
        hybridTrackingWatchdogTask = nil
        NSLog("Hybrid watchdog deinit clearing active watchdog ID; oldActiveWatchdogID=\(activeHybridWatchdogID.map(String.init) ?? "none").")
        activeHybridWatchdogID = nil
        finalPreciseExitTask?.cancel()
        powerStateReevaluationTask?.cancel()
        activeTrackingHandoffTimeoutTask?.cancel()
        activeLocationRefreshTimeoutTask?.cancel()
        shortcutAutomationTimeoutTask?.cancel()
        backgroundActivitySession?.invalidate()
        let handoffBackgroundTaskID = activeTrackingHandoffBackgroundTaskID
        if handoffBackgroundTaskID != .invalid {
            Task { @MainActor in
                UIApplication.shared.endBackgroundTask(handoffBackgroundTaskID)
            }
        }
    }

    func configure(store: TravelsStore, settings: AppSettings, latestEvent: LocationEvent?) {
        self.store = store
        self.hasConfiguredStore = true
        self.settings = settings
        self.latestAcceptedEvent = latestEvent
        let policy = settings.preciseLocationMode.locationTrackingPolicy
        self.trackingStateMachine = LocationTrackingStateMachine(policy: policy)
        self.mostRecentTrackingStateTransition = nil
        self.pendingStoppedIntentEvent = nil
        self.hybridTrackingWatchdog.update(policy: policy)
        self.adaptiveDistanceCalculator = AdaptiveLocationDistanceCalculator(mode: settings.locationDetailMode)
        self.powerState = currentPowerState()
        self.lastNotifiedTrackingModeIsActive = nil
        applyBackgroundLocationConfiguration(for: managerMode, reason: "service configured")
        locationManager.activityType = .automotiveNavigation
        UIDevice.current.isBatteryMonitoringEnabled = true
        if !isConfigured {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(batteryStateDidChange(_:)),
                name: UIDevice.batteryStateDidChangeNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(powerStateDidChange(_:)),
                name: Notification.Name.NSProcessInfoPowerStateDidChange,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(applicationDidBecomeActive(_:)),
                name: UIApplication.didBecomeActiveNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(applicationWillEnterForeground(_:)),
                name: UIApplication.willEnterForegroundNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(applicationDidEnterBackground(_:)),
                name: UIApplication.didEnterBackgroundNotification,
                object: nil
            )
            isConfigured = true
        }
        refreshAuthorization()
    }

    func update(settings: AppSettings) {
        let previousLocationDetailMode = self.settings.locationDetailMode
        let previousPreciseLocationMode = self.settings.preciseLocationMode
        let previousBackgroundLocationEnabled = self.settings.backgroundLocationEnabled
        self.settings = settings
        let policy = settings.preciseLocationMode.locationTrackingPolicy
        let previousTrackingState = trackingStateMachine.state
        _ = trackingStateMachine.update(policy: policy)
        rememberAutomaticStopAnchorIfNeeded(from: previousTrackingState)
        recordTrackingStateTransition(
            from: previousTrackingState,
            reason: "Precise Location Mode policy changed"
        )
        hybridTrackingWatchdog.update(policy: policy)
        if previousPreciseLocationMode != settings.preciseLocationMode {
            clearPendingStoppedIntentEvent(reason: "Precise Location Mode changed")
            cancelActiveTrackingHandoff(reason: "Precise Location Mode changed", stopSignificantChangeMonitoring: managerMode == .activeTracking)
            clearActiveTrackingEntryGuard(reason: "Precise Location Mode changed")
            clearPostExitPreciseGuard(reason: "Precise Location Mode changed")
            cancelHybridTrackingWatchdog(reason: .preciseLocationModeChanged)
        } else if policy != .hybridAutomatic {
            cancelActiveTrackingHandoff(reason: "tracking policy is not hybrid automatic", stopSignificantChangeMonitoring: managerMode == .activeTracking)
            clearActiveTrackingEntryGuard(reason: "tracking policy is not hybrid automatic")
            clearPostExitPreciseGuard(reason: "tracking policy is not hybrid automatic")
            cancelHybridTrackingWatchdog(reason: .trackingPolicyNotHybridAutomatic)
        }
        if previousBackgroundLocationEnabled && !settings.backgroundLocationEnabled {
            cancelActiveTrackingHandoff(
                reason: "Background Location disabled",
                stopSignificantChangeMonitoring: managerMode == .activeTracking
            )
        }
        if previousLocationDetailMode != settings.locationDetailMode {
            adaptiveDistanceCalculator.update(mode: settings.locationDetailMode)
            if managerMode == .activeTracking {
                updateDistanceFilter()
            }
            onAdaptiveDistanceChanged?(currentAdaptiveDistanceMeters)
            traceLocationEvent("Location Detail changed to \(settings.locationDetailMode.displayName); adaptive distance is \(formatDistance(currentAdaptiveDistanceMeters)).")
        }
        powerState = currentPowerState()
        applyBackgroundLocationConfiguration(for: managerMode, reason: "settings updated")
        refreshAuthorization()
    }

    func resumeNormalProcessingAfterExternalWake() {
        traceLocationEvent("Wake Travels requested routine processing; no location capture was requested by the intent.")
        applyBackgroundLocationConfiguration(for: managerMode, reason: "Wake Travels intent")
        reevaluatePowerState()
        // REQUIREMENTS: Wake Travels may let an already-overdue automatic watchdog
        // perform its normal work, but the intent itself must not request a location.
        evaluateOverdueHybridWatchdogIfNeeded(reason: "Wake Travels intent")
    }

    func stop() {
        pendingManualCapture = false
        pendingForcedStoppedCapture = false
        isPausing = false
        clearActiveTrackingEntryGuard(reason: "tracking stopped")
        clearPostExitPreciseGuard(reason: "tracking stopped")
        cancelFinalPreciseExit()
        locationProcessingTask?.cancel()
        locationProcessingTask = nil
        cancelHybridTrackingWatchdog(reason: .trackingStopped)
        powerStateReevaluationTask?.cancel()
        powerStateReevaluationTask = nil
        adaptiveDistanceCalculator = AdaptiveLocationDistanceCalculator(mode: settings.locationDetailMode)
        onAdaptiveDistanceChanged?(currentAdaptiveDistanceMeters)
        stopTrackingManager()
    }

    func recordCarPlayConnectionEvent(_ eventType: String, at timestamp: Date = Date()) {
        let transitionDescription: String
        if let transition = mostRecentTrackingStateTransition {
            transitionDescription = "\(transition.previousState.rawValue)->\(transition.currentState.rawValue) at \(Self.iso8601Formatter.string(from: transition.timestamp)) reason=\"\(transition.reason)\""
        } else {
            transitionDescription = "none recorded since tracking service startup"
        }

        // REGRESSION GUARD: This diagnostic intent must remain observational. CarPlay
        // events must not request a location or alter tracking/trip lifecycle state.
        onCarPlayDiagnosticMessage?(
            "[CarPlay] event=\(eventType) timestamp=\(Self.iso8601Formatter.string(from: timestamp)) currentTripState=\(trackingStateMachine.state.kind.rawValue) mostRecentTripStateTransition=\(transitionDescription)"
        )
    }

    func requestCurrentLocation(forceStopped: Bool = false) {
        pendingManualCapture = true
        pendingForcedStoppedCapture = forceStopped
        if let location = locationManager.location {
            enqueue(
                location: location,
                context: PendingLocationContext(
                    reason: forceStopped ? "Manual stopped capture using cached location" : "Manual capture using cached location",
                    source: "manualCapture",
                    isCachedLocation: true,
                    isImmediatePreciseEntrySample: false,
                    isShortcutAutomationSample: false,
                    isForcedShortcutCapture: false,
                    shortcutMovementStateOverride: nil,
                    shortcutNonDuplicateRadiusMeters: nil,
                    isActiveSilenceRecoverySample: false
                )
            )
            return
        }
        requestFreshLocation(
            refreshReason: .manual,
            diagnosticReason: forceStopped ? "Manual stopped capture requested a fresh location." : "Manual capture requested a fresh location."
        )
    }

    func requestShortcutAutomationLocation(
        force: Bool = false,
        movementStateOverride: MovementStateOverride? = nil,
        nonDuplicateRadiusMeters: Double? = nil
    ) async -> ShortcutLocationCaptureResult {
        guard hasConfiguredStore, hasCurrentLocationPermission else {
            traceLocationEvent("Shortcuts automatic location capture is unavailable because the database or location permission is unavailable.")
            return .unavailable
        }
        guard shortcutAutomationContinuation == nil else {
            traceLocationEvent("Shortcuts automatic location capture joined an existing in-progress request.")
            return .unavailable
        }

        return await withCheckedContinuation { continuation in
            shortcutAutomationContinuation = continuation
            pendingShortcutAutomationCapture = true
            pendingShortcutForcesCapture = force
            pendingShortcutMovementStateOverride = movementStateOverride
            pendingShortcutNonDuplicateRadiusMeters = nonDuplicateRadiusMeters

            // REGRESSION GUARD: The normal shortcut remains an automatic filtered sample,
            // the stopped shortcut only marks an accepted event, and the explicit forced
            // shortcut bypasses filtering like manual Add.
            locationManager.desiredAccuracy = kCLLocationAccuracyBest
            traceLocationEvent("Shortcuts requested one current-location sample; forcedManual=\(force) movementOverride=\(movementStateOverride.map { String($0.rawValue) } ?? "automatic") nonDuplicateRadius=\(nonDuplicateRadiusMeters.map(formatDistance) ?? "none").")
            requestFreshLocation(
                refreshReason: .shortcut,
                diagnosticReason: "Shortcuts requested a fresh location."
            )

            shortcutAutomationTimeoutTask?.cancel()
            shortcutAutomationTimeoutTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(15))
                } catch {
                    return
                }
                guard let self else { return }
                self.traceLocationEvent("Shortcuts automatic location capture timed out after 15 seconds.")
                self.completeShortcutAutomationCapture(with: .timedOut)
            }
        }
    }

    private func completeShortcutAutomationCapture(with result: ShortcutLocationCaptureResult) {
        pendingShortcutAutomationCapture = false
        pendingShortcutForcesCapture = false
        pendingShortcutMovementStateOverride = nil
        pendingShortcutNonDuplicateRadiusMeters = nil
        shortcutAutomationTimeoutTask?.cancel()
        shortcutAutomationTimeoutTask = nil
        let continuation = shortcutAutomationContinuation
        shortcutAutomationContinuation = nil
        updateLocationManagerConfiguration(for: managerMode)
        continuation?.resume(returning: result)
    }

    private func refreshAuthorization() {
        guard settings.autoAddLocations else {
            pendingAlwaysAuthorization = false
            didScheduleAlwaysAuthorizationUpgrade = false
            clearActiveTrackingEntryGuard(reason: "automatic tracking disabled")
            clearPostExitPreciseGuard(reason: "automatic tracking disabled")
            cancelFinalPreciseExit()
            cancelHybridTrackingWatchdog(reason: .automaticTrackingDisabled)
            powerStateReevaluationTask?.cancel()
            powerStateReevaluationTask = nil
            stopTrackingManager()
            onAuthorizationStateChanged?(nil)
            return
        }

        switch locationManager.authorizationStatus {
        case .authorizedAlways:
            pendingAlwaysAuthorization = false
            didScheduleAlwaysAuthorizationUpgrade = false
            onAuthorizationStateChanged?(nil)
            syncTrackingMode()
        case .authorizedWhenInUse:
            onAuthorizationStateChanged?(settings.backgroundLocationEnabled
                                         ? "Waiting for Always Location permission..."
                                         : nil)
            if settings.backgroundLocationEnabled {
                pendingAlwaysAuthorization = true
                scheduleAlwaysAuthorizationUpgrade()
            } else {
                pendingAlwaysAuthorization = false
                didScheduleAlwaysAuthorizationUpgrade = false
            }
            syncTrackingMode()
        case .notDetermined:
            pendingAlwaysAuthorization = settings.backgroundLocationEnabled
            didScheduleAlwaysAuthorizationUpgrade = false
            onAuthorizationStateChanged?(settings.backgroundLocationEnabled
                                         ? "Waiting for Always Location permission..."
                                         : "Waiting for Location permission...")
            if settings.backgroundLocationEnabled {
                locationManager.requestAlwaysAuthorization()
            } else {
                locationManager.requestWhenInUseAuthorization()
            }
        case .denied, .restricted:
            pendingAlwaysAuthorization = false
            didScheduleAlwaysAuthorizationUpgrade = false
            clearActiveTrackingEntryGuard(reason: "authorization lost or not sufficient")
            clearPostExitPreciseGuard(reason: "authorization lost or not sufficient")
            cancelFinalPreciseExit()
            cancelHybridTrackingWatchdog(reason: .authorizationUnavailable)
            powerStateReevaluationTask?.cancel()
            powerStateReevaluationTask = nil
            stopTrackingManager()
            onAuthorizationStateChanged?("Location access is needed for Travels.")
        @unknown default:
            break
        }
    }

    private func scheduleAlwaysAuthorizationUpgrade() {
        guard !didScheduleAlwaysAuthorizationUpgrade else { return }
        didScheduleAlwaysAuthorizationUpgrade = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(750))
            defer {
                self.pendingAlwaysAuthorization = false
                self.didScheduleAlwaysAuthorizationUpgrade = false
            }
            guard self.pendingAlwaysAuthorization else {
                return
            }
            guard self.locationManager.authorizationStatus == .authorizedWhenInUse else {
                return
            }
            self.locationManager.requestAlwaysAuthorization()
        }
    }

    private func updateDistanceFilter() {
        // REGRESSION GUARD: Core Location delivery cadence is intentionally
        // separate from event persistence density. During active tracking we ask
        // iOS for relatively frequent updates, then the adaptive filter below
        // decides which samples are worth saving as events.
        if managerMode == .activeTracking,
           locationRefreshCoordinator.isAwaitingContinuousCallback {
            locationManager.distanceFilter = kCLDistanceFilterNone
        } else {
            locationManager.distanceFilter = managerMode == .activeTracking
                ? activeCoreLocationDistanceFilter()
                : currentDistanceFilter()
        }
    }

    private func requestFreshLocation(
        refreshReason: ActiveLocationRefreshReason,
        diagnosticReason: String
    ) {
        let action = locationRefreshCoordinator.request(
            managerIsActivelyUpdating: managerMode == .activeTracking
        )
        switch action {
        case .requestOneShot:
            traceLocationEvent("\(diagnosticReason) Using requestLocation() because standard updates are not active; \(hybridWatchdogContext()).")
            locationManager.requestLocation()
        case .beginUnfilteredContinuousRefresh:
            activeLocationRefreshReasons = [refreshReason]
            // BUGFIX: requestLocation() cannot run concurrently with startUpdatingLocation().
            // The watchdog previously made unsupported one-shot requests while active, leaving
            // a 50-meter delivery filter in place and producing silent background route gaps.
            locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            locationManager.distanceFilter = kCLDistanceFilterNone
            traceLocationEvent("\(diagnosticReason) Awaiting the next unfiltered continuous callback instead of calling requestLocation() while standard updates are active; \(hybridWatchdogContext()).")
            scheduleActiveLocationRefreshTimeout()
        case .coalesceWithPendingContinuousRefresh:
            activeLocationRefreshReasons.insert(refreshReason)
            locationManager.distanceFilter = kCLDistanceFilterNone
            traceLocationEvent("\(diagnosticReason) Coalesced with the pending unfiltered continuous refresh; reasons=\(activeLocationRefreshReasonDescription()); \(hybridWatchdogContext()).")
            scheduleActiveLocationRefreshTimeout()
        }
    }

    private func scheduleActiveLocationRefreshTimeout() {
        activeLocationRefreshTimeoutTask?.cancel()
        activeLocationRefreshTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(self?.activeLocationRefreshTimeout ?? 15))
            } catch {
                return
            }
            await MainActor.run {
                self?.cancelActiveLocationRefresh(reason: "bounded refresh timeout elapsed")
            }
        }
    }

    private func completeActiveLocationRefresh(reason: String) {
        guard locationRefreshCoordinator.consumeContinuousCallback() else { return }
        let reasons = activeLocationRefreshReasonDescription()
        activeLocationRefreshTimeoutTask?.cancel()
        activeLocationRefreshTimeoutTask = nil
        activeLocationRefreshReasons.removeAll()
        if managerMode == .activeTracking {
            updateDistanceFilter()
        }
        traceLocationEvent("Active unfiltered location refresh completed; reason=\(reason) requests=\(reasons); normal distance filter restored to \(formatDistance(locationManager.distanceFilter)); \(hybridWatchdogContext()).")
    }

    private func cancelActiveLocationRefresh(reason: String) {
        guard locationRefreshCoordinator.cancel() else { return }
        let reasons = activeLocationRefreshReasonDescription()
        let wasImmediatePreciseEntryRequest = activeLocationRefreshReasons.contains(.immediatePreciseEntry)
        activeLocationRefreshTimeoutTask?.cancel()
        activeLocationRefreshTimeoutTask = nil
        activeLocationRefreshReasons.removeAll()
        if wasImmediatePreciseEntryRequest {
            pendingImmediatePreciseEntrySample = false
        }
        if managerMode == .activeTracking {
            updateDistanceFilter()
        }
        traceLocationEvent("Active unfiltered location refresh cancelled; reason=\(reason) requests=\(reasons); normal distance filter restored to \(formatDistance(locationManager.distanceFilter)); \(hybridWatchdogContext()).")
    }

    private func activeLocationRefreshReasonDescription() -> String {
        let reasons = activeLocationRefreshReasons.map(\.rawValue).sorted()
        return reasons.isEmpty ? "none" : reasons.joined(separator: ", ")
    }

    private func updatePauseBehavior() {
        locationManager.pausesLocationUpdatesAutomatically = false
    }

    private func applyBackgroundLocationConfiguration(for mode: ManagerMode, reason: String) {
        let previousAllowsBackground = locationManager.allowsBackgroundLocationUpdates
        let previousShowsIndicator = locationManager.showsBackgroundLocationIndicator
        locationManager.allowsBackgroundLocationUpdates = settings.backgroundLocationEnabled
        locationManager.showsBackgroundLocationIndicator = settings.backgroundLocationEnabled

        guard previousAllowsBackground != locationManager.allowsBackgroundLocationUpdates
                || previousShowsIndicator != locationManager.showsBackgroundLocationIndicator
                || mode == .activeTracking
        else {
            return
        }

        if mode == .activeTracking, settings.backgroundLocationEnabled, !previousAllowsBackground {
            traceLocationEvent("Active tracking background delivery repaired/enabled; reason=\(reason) previousAllowsBackground=false \(locationManagerConfigurationDescription()); \(hybridWatchdogContext()).")
        } else if mode == .activeTracking, UIApplication.shared.applicationState == .background, !settings.backgroundLocationEnabled {
            traceLocationEvent("Active tracking is running in the background without background delivery because Background Location is disabled; reason=\(reason) \(locationManagerConfigurationDescription()); \(hybridWatchdogContext()).")
        } else if previousAllowsBackground != locationManager.allowsBackgroundLocationUpdates
                    || previousShowsIndicator != locationManager.showsBackgroundLocationIndicator {
            traceLocationEvent("Background location configuration changed; reason=\(reason) allowsBackground=\(locationManager.allowsBackgroundLocationUpdates) showsIndicator=\(locationManager.showsBackgroundLocationIndicator); \(hybridWatchdogContext()).")
        }
    }

    private func updateBackgroundActivitySession(for mode: ManagerMode, reason: String) {
        let shouldRetainSession = HybridPreciseLocationSamplingRules.shouldRetainBackgroundActivitySession(
            managerIsActive: mode == .activeTracking,
            automaticLocationTrackingEnabled: settings.autoAddLocations,
            backgroundLocationEnabled: settings.backgroundLocationEnabled,
            hasLocationAuthorization: hasCurrentLocationPermission
        )
        guard shouldRetainSession else {
            endBackgroundActivitySession(reason: reason)
            return
        }
        guard backgroundActivitySession == nil else { return }

        // BUGFIX: a significant-change wake can start precise tracking while Travels is in the
        // background, then iOS may suspend the process before route callbacks continue. Retain
        // background activity only for the active precise interval, never for low-power idle mode.
        backgroundActivitySession = CLBackgroundActivitySession()
        traceLocationEvent("Background activity session retained for active precise tracking; reason=\(reason); \(hybridWatchdogContext()).")
    }

    private func endBackgroundActivitySession(reason: String) {
        guard let backgroundActivitySession else { return }
        backgroundActivitySession.invalidate()
        self.backgroundActivitySession = nil
        traceLocationEvent("Background activity session ended; reason=\(reason); \(hybridWatchdogContext()).")
    }

    private func beginActiveTrackingHandoff() {
        guard !isAwaitingActiveTrackingHandoffConfirmation else {
            traceLocationEvent("Background active-tracking handoff already pending; duplicate start ignored; \(hybridWatchdogContext()).")
            return
        }

        // BUGFIX: a significant-change callback can wake Travels after a long idle period, but
        // stopping that service before standard updates are established lets iOS suspend the app
        // after the first point. Keep the wake source and a bounded UIKit assertion until a later
        // non-entry callback proves that the high-accuracy stream is delivering.
        isAwaitingActiveTrackingHandoffConfirmation = true
        locationManager.startMonitoringSignificantLocationChanges()
        activeTrackingHandoffBackgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "Travels precise tracking handoff"
        ) { [weak self] in
            Task { @MainActor in
                self?.expireActiveTrackingHandoff(reason: "UIKit background task expired")
            }
        }
        traceLocationEvent("Background active-tracking handoff started; retaining significant-change monitoring until precise delivery is confirmed; timeout=\(formatDuration(activeTrackingHandoffTimeout)); \(hybridWatchdogContext()).")

        activeTrackingHandoffTimeoutTask?.cancel()
        activeTrackingHandoffTimeoutTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .seconds(self.activeTrackingHandoffTimeout))
            } catch {
                return
            }
            self.expireActiveTrackingHandoff(reason: "bounded handoff timeout elapsed")
        }
    }

    private func confirmActiveTrackingHandoff() {
        guard isAwaitingActiveTrackingHandoffConfirmation else { return }
        isAwaitingActiveTrackingHandoffConfirmation = false
        activeTrackingHandoffTimeoutTask?.cancel()
        activeTrackingHandoffTimeoutTask = nil
        endActiveTrackingHandoffBackgroundTask(reason: "subsequent precise callback confirmed delivery")
        if managerMode == .activeTracking {
            locationManager.stopMonitoringSignificantLocationChanges()
        }
        traceLocationEvent("Background active-tracking handoff confirmed; precise stream delivered a subsequent automatic callback and significant-change fallback ended; \(hybridWatchdogContext()).")
    }

    private func expireActiveTrackingHandoff(reason: String) {
        guard isAwaitingActiveTrackingHandoffConfirmation else { return }
        activeTrackingHandoffTimeoutTask?.cancel()
        activeTrackingHandoffTimeoutTask = nil
        endActiveTrackingHandoffBackgroundTask(reason: reason)
        traceLocationEvent("Background active-tracking handoff assertion ended without confirmation; significant-change monitoring remains enabled as a fallback; reason=\(reason); \(hybridWatchdogContext()).")
    }

    private func cancelActiveTrackingHandoff(reason: String, stopSignificantChangeMonitoring: Bool) {
        let wasPending = isAwaitingActiveTrackingHandoffConfirmation
        isAwaitingActiveTrackingHandoffConfirmation = false
        activeTrackingHandoffTimeoutTask?.cancel()
        activeTrackingHandoffTimeoutTask = nil
        endActiveTrackingHandoffBackgroundTask(reason: reason)
        if stopSignificantChangeMonitoring {
            locationManager.stopMonitoringSignificantLocationChanges()
        }
        if wasPending {
            traceLocationEvent("Background active-tracking handoff cancelled; reason=\(reason); \(hybridWatchdogContext()).")
        }
    }

    private func endActiveTrackingHandoffBackgroundTask(reason: String) {
        guard activeTrackingHandoffBackgroundTaskID != .invalid else { return }
        let backgroundTaskID = activeTrackingHandoffBackgroundTaskID
        activeTrackingHandoffBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        traceLocationEvent("Background active-tracking handoff UIKit assertion ended; reason=\(reason); \(hybridWatchdogContext()).")
    }

    func setActiveTrackingFromShortcut(_ active: Bool) {
        guard settings.autoAddLocations, trackingStateMachine.policy == .hybridAutomatic,
              authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse else { return }
        if active {
            guard UIApplication.shared.applicationState == .active || settings.backgroundLocationEnabled else { return }
            guard managerMode != .activeTracking || isCompletingHybridPreciseExit else { return }
            let previousState = trackingStateMachine.state
            trackingStateMachine.resumeActiveTracking()
            ignoreAutomaticLocationUpdatesUntil = nil
            clearPostExitPreciseGuard(reason: "Start Tracking shortcut")
            recordTrackingStateTransition(from: previousState, reason: "Start Tracking shortcut")
            syncTrackingMode()
        } else {
            guard managerMode == .activeTracking else { return }
            // An explicit stop must not wait for the entry guard or request a final sample.
            finishPreciseExit(callSite: #function, reason: "Stop Tracking shortcut")
        }
    }

    private func syncTrackingMode() {
        guard settings.autoAddLocations else {
            clearActiveTrackingEntryGuard(reason: "automatic tracking disabled")
            clearPostExitPreciseGuard(reason: "automatic tracking disabled")
            cancelFinalPreciseExit()
            cancelHybridTrackingWatchdog(reason: .automaticTrackingDisabled)
            stopTrackingManager()
            return
        }

        guard authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse else {
            clearActiveTrackingEntryGuard(reason: "authorization lost or not sufficient")
            clearPostExitPreciseGuard(reason: "authorization lost or not sufficient")
            cancelFinalPreciseExit()
            cancelHybridTrackingWatchdog(reason: .authorizationUnavailable)
            stopTrackingManager()
            return
        }

        let desiredMode: ManagerMode
        switch trackingStateMachine.policy {
        case .alwaysOnHighPrecision:
            desiredMode = .activeTracking
        case .alwaysOffHighPrecision:
            desiredMode = .idleDetection
        case .hybridAutomatic:
            switch trackingStateMachine.state {
            case .idleDetection:
                desiredMode = .idleDetection
            case .activeTracking, .maybeStopped:
                desiredMode = .activeTracking
            }
        }

        if desiredMode == .activeTracking, isCompletingHybridPreciseExit {
            cancelFinalPreciseExit(keepActiveTracking: true)
        } else if desiredMode == .idleDetection {
            // REGRESSION GUARD: An idle-to-idle resync is not a precise-mode exit.
            // Late automatic samples can legitimately arrive while already idle; logging
            // those as exits made diagnostics look like precise mode had just been
            // downgraded before the watchdog could run.
            if managerMode == .idleDetection {
                updateLocationManagerConfiguration(for: .idleDetection)
                traceLocationEvent("syncTrackingMode kept idle detection; already idle, no precise-mode exit requested; reason=syncTrackingMode desired idle detection; \(hybridWatchdogContext()).")
                return
            }
            if HybridPreciseLocationSamplingRules.shouldStartBoundedFinalPreciseExit(
                currentManagerIsActive: managerMode == .activeTracking,
                desiredIdleDetection: true,
                isHybridPolicy: trackingStateMachine.policy == .hybridAutomatic,
                automaticLocationTrackingEnabled: settings.autoAddLocations,
                hasLocationAuthorization: authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse,
                isCompletingFinalPreciseExit: isCompletingHybridPreciseExit
            ) {
                beginFinalPreciseExit()
                return
            }
            requestIdleDowngrade(reason: "syncTrackingMode desired idle detection")
            return
        }

        applyTrackingMode(desiredMode)
    }

    private func syncTrackingMode(for context: PendingLocationContext, wasManualCapture: Bool) {
        activeTransitionIsAutomaticCoreLocationSample = !wasManualCapture
            && !context.isShortcutAutomationSample
            && context.source == "coreLocation"
        defer {
            activeTransitionIsAutomaticCoreLocationSample = false
        }
        syncTrackingMode()
    }

    private func applyTrackingMode(_ mode: ManagerMode) {
        if managerMode == mode {
            updateLocationManagerConfiguration(for: mode)
            if mode == .activeTracking {
                ensureActiveTrackingEntryGuardArmedIfNeeded(reason: "tracking mode reapplied while active")
            }
            updateHybridTrackingWatchdog(for: mode, reason: "tracking mode reapplied")
            notifyTrackingModeChanged(callSite: "applyTrackingMode same-mode reapply", reason: "tracking mode reapplied")
            return
        }

        switch mode {
        case .stopped:
            tracePreciseModeExitIfNeeded(callSite: "applyTrackingMode(.stopped)", reason: "tracking stopped")
            cancelHybridTrackingWatchdog(reason: .trackingStopped)
            stopTrackingManager()
        case .idleDetection:
            _ = requestIdleDowngrade(
                callSite: "applyTrackingMode(.idleDetection)",
                reason: "applyTrackingMode idle detection"
            )
        case .activeTracking:
            let shouldBeginBackgroundHandoff = HybridPreciseLocationSamplingRules.shouldBeginBackgroundActiveTrackingHandoff(
                isEnteringActiveTracking: true,
                isHybridPolicy: trackingStateMachine.policy == .hybridAutomatic,
                automaticLocationTrackingEnabled: settings.autoAddLocations,
                backgroundLocationEnabled: settings.backgroundLocationEnabled,
                hasLocationAuthorization: authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse,
                applicationIsBackgrounded: UIApplication.shared.applicationState == .background,
                isAutomaticCoreLocationSample: activeTransitionIsAutomaticCoreLocationSample
            )
            if shouldBeginBackgroundHandoff {
                beginActiveTrackingHandoff()
            } else {
                cancelActiveTrackingHandoff(reason: "active entry does not require a background handoff", stopSignificantChangeMonitoring: true)
            }
            managerMode = .activeTracking
            updateLocationManagerConfiguration(for: mode)
            // REGRESSION GUARD: Apply the active Core Location configuration before
            // starting updates so iOS does not begin a background session with the
            // previous idle accuracy or distance filter.
            let enteredAt = Date()
            preciseModeEnteredAt = enteredAt
            activePreciseModeEntryAppState = UIApplication.shared.applicationState
            resetActiveTrackingSilenceFallback(reason: "entered precise location mode")
            ensureActiveTrackingEntryGuardArmedIfNeeded(
                enteredAt: enteredAt,
                reason: "tracking mode changed to active tracking"
            )
            let shouldRequestImmediateSample = HybridPreciseLocationSamplingRules.shouldRequestImmediateAutomaticSample(
                isEnteringActiveTracking: true,
                automaticLocationTrackingEnabled: settings.autoAddLocations,
                hasLocationAuthorization: authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse,
                isCompletingFinalPreciseExit: isCompletingHybridPreciseExit
            ) && trackingStateMachine.policy == .hybridAutomatic
            traceLocationEvent("Entered precise location mode; reason=tracking mode changed to active tracking immediateSampleRequested=\(shouldRequestImmediateSample) watchdogStartWillBeRequested=true enteredAt=\(Self.traceDateFormatter.string(from: enteredAt)); \(hybridWatchdogContext()).")
            if shouldRequestImmediateSample {
                pendingImmediatePreciseEntrySample = true
                requestAutomaticLocationSample(
                    reason: "Entered precise location mode; requesting an immediate automatic sample.",
                    refreshReason: .immediatePreciseEntry,
                    useCachedLocationFirst: false
                )
            } else if trackingStateMachine.policy == .alwaysOffHighPrecision {
                traceLocationEvent("Precise location mode entry skipped because Precise Location Mode is Always Off.")
            }
            locationManager.startUpdatingLocation()
            traceLocationEvent("Active Core Location session started; \(locationManagerConfigurationDescription()); activeEntryAppState=\(applicationStateLabel(activePreciseModeEntryAppState)); \(hybridWatchdogContext()).")
            updateHybridTrackingWatchdog(for: mode, reason: "entered precise location mode")
            notifyTrackingModeChanged(callSite: "applyTrackingMode active tracking", reason: "entered precise location mode")
        }
    }

    private func stopTrackingManager() {
        traceLocationEvent("Direct idle apply bypassing guard; reason=explicit stop/disable: tracking manager stopped; \(hybridWatchdogContext()).")
        clearPendingStoppedIntentEvent(reason: "tracking manager stopped")
        clearActiveTrackingEntryGuard(reason: "tracking manager stopped")
        clearPostExitPreciseGuard(reason: "tracking manager stopped")
        cancelFinalPreciseExit()
        cancelHybridTrackingWatchdog(reason: .trackingStopped)
        cancelActiveTrackingHandoff(reason: "tracking manager stopped", stopSignificantChangeMonitoring: true)
        cancelActiveLocationRefresh(reason: "tracking manager stopped")
        locationManager.stopMonitoringSignificantLocationChanges()
        locationManager.stopUpdatingLocation()
        endBackgroundActivitySession(reason: "tracking manager stopped")
        managerMode = .stopped
        preciseModeEnteredAt = nil
        activeTrackingEntryGuard = nil
        pendingImmediatePreciseEntrySample = false
        activePreciseModeEntryAppState = nil
        resetActiveTrackingSilenceFallback(reason: "tracking manager stopped")
        locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.pausesLocationUpdatesAutomatically = false
        notifyTrackingModeChanged(callSite: "stopTrackingManager", reason: "tracking manager stopped")
    }

    private func updateLocationManagerConfiguration(for mode: ManagerMode) {
        applyBackgroundLocationConfiguration(for: mode, reason: "manager configuration update for \(managerModeLabel(mode))")
        updateBackgroundActivitySession(for: mode, reason: "manager configuration update for \(managerModeLabel(mode))")
        locationManager.activityType = .automotiveNavigation
        switch mode {
        case .stopped:
            locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
            locationManager.distanceFilter = kCLDistanceFilterNone
            locationManager.pausesLocationUpdatesAutomatically = false
        case .idleDetection:
            locationManager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
            locationManager.distanceFilter = kCLDistanceFilterNone
            locationManager.pausesLocationUpdatesAutomatically = false
        case .activeTracking:
            locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
            updateDistanceFilter()
            updatePauseBehavior()
        }
        traceLocationEvent("Core Location manager configuration applied for \(managerModeLabel(mode)); \(locationManagerConfigurationDescription()).")
    }

    private func currentDistanceFilter() -> CLLocationDistance {
        CLLocationDistance(currentAdaptiveDistanceMeters)
    }

    private func activeCoreLocationDistanceFilter() -> CLLocationDistance {
        min(currentDistanceFilter(), maximumActiveCoreLocationDistanceFilter)
    }

    private var currentAdaptiveDistanceMeters: Double {
        adaptiveDistanceCalculator.state.effectiveDistanceMeters
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        refreshAuthorization()
    }

    func locationManagerDidPauseLocationUpdates(_ manager: CLLocationManager) {
        isPausing = true
        traceLocationEvent("Core Location paused location updates; requesting one recovery sample if automatic tracking is active; \(locationManagerConfigurationDescription()); \(hybridWatchdogContext()).")
        if settings.autoAddLocations && !isCompletingHybridPreciseExit {
            if managerMode == .activeTracking {
                locationManager.startUpdatingLocation()
            }
            requestFreshLocation(
                refreshReason: .pauseRecovery,
                diagnosticReason: "Paused-update recovery requested a fresh location."
            )
        }
    }

    func locationManagerDidResumeLocationUpdates(_ manager: CLLocationManager) {
        isPausing = false
        traceLocationEvent("Core Location resumed location updates; \(locationManagerConfigurationDescription()); \(hybridWatchdogContext()).")
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clError = error as? CLError, clError.code == .locationUnknown {
            traceLocationEvent("Core Location reported locationUnknown after a request; waiting for the next sample; \(locationManagerConfigurationDescription()); \(hybridWatchdogContext()).")
            return
        }
        if let clError = error as? CLError, clError.code == .denied {
            // Regression guard: denied authorization should surface the friendly access message
            // instead of leaking the raw kCLErrorDomain error back to the user.
            if shortcutAutomationContinuation != nil {
                completeShortcutAutomationCapture(with: .unavailable)
            }
            onAuthorizationStateChanged?("Location access is needed for Travels.")
            return
        }
        traceLocationEvent("Core Location failed with error: \(error.localizedDescription); \(locationManagerConfigurationDescription()); \(hybridWatchdogContext()).")
        if shortcutAutomationContinuation != nil {
            completeShortcutAutomationCapture(with: .failed)
        }
        onStatusMessage?(error.localizedDescription)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else {
            return
        }
#if DEBUG
        if onTraceMessage != nil {
            // Log the original callback, not the filtered or cached persistence sample.
            for (index, sample) in locations.enumerated() {
                let timestamp = sample.timestamp.formatted(.iso8601.time(includingFractionalSeconds: true))
                traceLocationEvent(
                    "Raw Core Location callback sample; timestamp=\(timestamp) latitude=\(sample.coordinate.latitude) longitude=\(sample.coordinate.longitude) horizontalAccuracy=\(sample.horizontalAccuracy)m verticalAccuracy=\(sample.verticalAccuracy)m altitude=\(sample.altitude)m speed=\(sample.speed)m/s course=\(sample.course) batchIndex=\(index + 1)/\(locations.count) selectedForProcessing=\(index == locations.count - 1)"
                )
            }
        }
#endif
        completeActiveLocationRefresh(reason: "Core Location delivered a continuous callback")
        let isActiveSilenceRecoverySample = didRestartLocationManagerForActiveSilence
            && managerMode == .activeTracking
            && trackingStateMachine.policy == .hybridAutomatic
            && !isCompletingHybridPreciseExit
        lastCoreLocationDeliveryAt = Date()
        if isActiveSilenceRecoverySample {
            // REGRESSION GUARD: the one-time stream restart callback must be classified before
            // clearing its latch. Clearing here caused each stationary callback to begin a new
            // five-minute window and allowed precise mode to remain active indefinitely.
            traceLocationEvent("Core Location delivered an active-silence recovery sample; deferring fallback reset until movement classification.")
        } else {
            resetActiveTrackingSilenceFallback(reason: "Core Location delivered a fresh update")
        }
        let isShortcutAutomationSample = pendingShortcutAutomationCapture
        let isForcedShortcutCapture = isShortcutAutomationSample && pendingShortcutForcesCapture
        let shortcutMovementStateOverride = isShortcutAutomationSample ? pendingShortcutMovementStateOverride : nil
        let shortcutNonDuplicateRadiusMeters = isShortcutAutomationSample ? pendingShortcutNonDuplicateRadiusMeters : nil
        if isShortcutAutomationSample {
            pendingShortcutAutomationCapture = false
            pendingShortcutForcesCapture = false
            pendingShortcutMovementStateOverride = nil
            pendingShortcutNonDuplicateRadiusMeters = nil
        }
        let isImmediatePreciseEntrySample = pendingImmediatePreciseEntrySample && !pendingManualCapture && !isShortcutAutomationSample
        if isImmediatePreciseEntrySample {
            pendingImmediatePreciseEntrySample = false
        }
        if isAwaitingActiveTrackingHandoffConfirmation,
           !isImmediatePreciseEntrySample,
           !pendingManualCapture,
           !isShortcutAutomationSample {
            confirmActiveTrackingHandoff()
        }
        traceLocationEvent("Core Location delivered \(locations.count) update(s); using the newest sample; manual=\(pendingManualCapture || isForcedShortcutCapture) immediatePreciseEntrySample=\(isImmediatePreciseEntrySample) elapsedSincePreciseEntry=\(preciseModeElapsedDescription()).")
        evaluateOverdueHybridWatchdogIfNeeded(reason: "Core Location delivery")
        if let ignoreUntil = ignoreAutomaticLocationUpdatesUntil, !pendingManualCapture, !isShortcutAutomationSample {
            if Date() <= ignoreUntil {
                traceLocationEvent("Ignoring automatic location sample during post-precise-exit cooldown.")
                return
            }
            ignoreAutomaticLocationUpdatesUntil = nil
        }
        guard settings.autoAddLocations || pendingManualCapture || isShortcutAutomationSample else {
            return
        }
        enqueue(
            location: location,
            context: PendingLocationContext(
                reason: isImmediatePreciseEntrySample ? "Immediate automatic sample after entering precise mode" : "Core Location update",
                source: "coreLocation",
                isCachedLocation: false,
                isImmediatePreciseEntrySample: isImmediatePreciseEntrySample,
                isShortcutAutomationSample: isShortcutAutomationSample,
                isForcedShortcutCapture: isForcedShortcutCapture,
                shortcutMovementStateOverride: shortcutMovementStateOverride,
                shortcutNonDuplicateRadiusMeters: shortcutNonDuplicateRadiusMeters,
                isActiveSilenceRecoverySample: isActiveSilenceRecoverySample
            )
        )
    }

    @objc private func batteryStateDidChange(_ notification: Notification) {
        schedulePowerStateReevaluation()
    }

    @objc private func powerStateDidChange(_ notification: Notification) {
        schedulePowerStateReevaluation()
    }

    @objc private func applicationWillEnterForeground(_ notification: Notification) {
        traceLocationEvent("Application will enter foreground; \(activeBackgroundSilenceDescription(now: Date())); \(locationManagerConfigurationDescription()); \(hybridWatchdogContext()).")
        evaluateOverdueHybridWatchdogIfNeeded(reason: "application will enter foreground")
    }

    @objc private func applicationDidBecomeActive(_ notification: Notification) {
        traceLocationEvent("Application became active; \(activeBackgroundSilenceDescription(now: Date())); \(locationManagerConfigurationDescription()); \(hybridWatchdogContext()).")
        if isAwaitingActiveTrackingHandoffConfirmation {
            expireActiveTrackingHandoff(reason: "application became active; background assertion no longer needed")
        }
        evaluateOverdueHybridWatchdogIfNeeded(reason: "application became active")
    }

    @objc private func applicationDidEnterBackground(_ notification: Notification) {
        applyBackgroundLocationConfiguration(for: managerMode, reason: "application entered background")
        traceLocationEvent("Application entered background; \(locationManagerConfigurationDescription()); \(hybridWatchdogContext()).")
    }

    private func notifyTrackingModeChanged(callSite: String = #function, reason: String = "tracking mode changed") {
        let isActive = managerMode == .activeTracking
        let context = "callSite=\(callSite) reason=\(reason) isActive=\(isActive) \(hybridWatchdogContext())"
        guard lastNotifiedTrackingModeIsActive != isActive else {
            traceLocationEvent("Tracking mode notification suppressed because active state did not change; \(context).")
            return
        }
        lastNotifiedTrackingModeIsActive = isActive
        traceLocationEvent("Tracking mode notification emitted; \(context).")
        onTrackingModeChanged?(isActive, context)
    }

    private func currentPowerState() -> LocationTrackingPowerState {
        let batteryState: DeviceBatteryState
        switch UIDevice.current.batteryState {
        case .charging:
            batteryState = .charging
        case .full:
            batteryState = .full
        case .unplugged:
            batteryState = .unplugged
        case .unknown:
            batteryState = .unknown
        @unknown default:
            batteryState = .unknown
        }
        return LocationTrackingPowerState(
            batteryState: batteryState,
            lowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled
        )
    }

    private func schedulePowerStateReevaluation() {
        powerStateReevaluationTask?.cancel()
        powerStateReevaluationTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            await MainActor.run {
                self?.reevaluatePowerState()
            }
        }
    }

    private func reevaluatePowerState() {
        let newPowerState = currentPowerState()
        guard newPowerState.requiresConfigurationRefresh(comparedTo: powerState) || managerMode == .activeTracking else {
            return
        }
        powerState = newPowerState
        syncTrackingMode()
    }

    private func updateHybridTrackingWatchdog(for mode: ManagerMode, reason: String) {
        traceLocationEvent("Hybrid watchdog update requested; reason=\(reason) mode=\(managerModeLabel(mode)) taskExists=\(hybridTrackingWatchdogTask != nil); \(hybridWatchdogContext()).")
        switch mode {
        case .activeTracking:
            guard !isCompletingHybridPreciseExit else {
                traceLocationEvent("Hybrid watchdog schedule skipped because final precise-exit is in progress; reason=\(reason); \(hybridWatchdogContext()).")
                return
            }
            startHybridTrackingWatchdogIfNeeded(reason: reason)
        default:
            cancelHybridTrackingWatchdog(reason: .managerModeChangedOutOfActiveTracking)
        }
    }

    private func startHybridTrackingWatchdogIfNeeded(reason: String) {
        traceLocationEvent("Hybrid watchdog start requested; reason=\(reason) taskExists=\(hybridTrackingWatchdogTask != nil); \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
        guard settings.autoAddLocations else {
            traceLocationEvent("Hybrid watchdog start guard skipped because Automatic Tracking is off; reason=\(reason); \(hybridWatchdogContext()).")
            cancelHybridTrackingWatchdog(reason: .automaticTrackingDisabled)
            return
        }
        guard trackingStateMachine.policy == .hybridAutomatic else {
            traceLocationEvent("Hybrid watchdog start guard skipped because tracking policy is \(trackingStateMachine.policy.rawValue); reason=\(reason); \(hybridWatchdogContext()).")
            cancelHybridTrackingWatchdog(reason: .trackingPolicyNotHybridAutomatic)
            return
        }
        guard !isCompletingHybridPreciseExit else {
            traceLocationEvent("Hybrid watchdog start guard skipped because final precise-exit is in progress; reason=\(reason); \(hybridWatchdogContext()).")
            return
        }
        guard managerMode == .activeTracking else {
            traceLocationEvent("Hybrid watchdog start guard skipped because manager mode is \(managerModeLabel()); reason=\(reason); \(hybridWatchdogContext()).")
            return
        }
        if activeTrackingEntryGuard == nil {
            traceLocationEvent("Hybrid watchdog start requested while initial active tracking guard is inactive; this is suspicious during hybrid active entry; reason=\(reason); \(hybridWatchdogContext()).")
        }
        guard hybridTrackingWatchdogTask == nil else {
            if let activeHybridWatchdogID {
                traceLocationEvent("Hybrid watchdog #\(activeHybridWatchdogID) start request ignored because a watchdog task is already running; reason=\(reason); existing task was not replaced; \(hybridWatchdogContext()).")
            } else {
                traceLocationEvent("Hybrid watchdog start request ignored because a watchdog task is already running but no active watchdog ID is recorded; reason=\(reason); existing task was not replaced; \(hybridWatchdogContext()).")
            }
            return
        }
        let scheduledAt = Date()
        hybridTrackingWatchdog.start(now: scheduledAt)
        guard hybridTrackingWatchdog.isRunning else {
            traceLocationEvent("Hybrid watchdog start request did not start a running watchdog; reason=\(reason); \(hybridWatchdogContext()).")
            return
        }
        let watchdogID = nextHybridWatchdogID
        nextHybridWatchdogID += 1
        traceLocationEvent("Hybrid watchdog #\(watchdogID) assigned; reason=\(reason) nextWatchdogID=\(nextHybridWatchdogID); \(hybridWatchdogContext()).")
        activeHybridWatchdogID = watchdogID
        traceLocationEvent("Hybrid watchdog #\(watchdogID) stored as active ID before task creation; reason=\(reason); \(hybridWatchdogContext()).")
        let nextFireDescription = hybridWatchdogNextFireDescription()
        traceLocationEvent("Hybrid watchdog #\(watchdogID) scheduled; interval=\(formatDuration(hybridTrackingWatchdog.interval)) nextFire=\(nextFireDescription); \(hybridWatchdogContext()).")
        traceLocationEvent("Hybrid watchdog #\(watchdogID) creating task; scheduledAt=\(Self.traceDateFormatter.string(from: scheduledAt)) nextFire=\(nextFireDescription); \(hybridWatchdogContext()).")
        hybridTrackingWatchdogTask = Task { [weak self] in
            await self?.runHybridTrackingWatchdog(id: watchdogID)
        }
        traceLocationEvent("Hybrid watchdog #\(watchdogID) task stored; taskExists=\(hybridTrackingWatchdogTask != nil) scheduledAt=\(Self.traceDateFormatter.string(from: scheduledAt)) nextFire=\(nextFireDescription); \(hybridWatchdogContext()).")
    }

    private func restartHybridTrackingWatchdog(reason: String) {
        let oldID = activeHybridWatchdogID
        let newID = nextHybridWatchdogID
        if let oldID {
            traceLocationEvent("Hybrid watchdog #\(oldID) replacement requested; reason=\(reason) scheduling watchdog #\(newID); \(hybridWatchdogContext()).")
        } else {
            traceLocationEvent("Hybrid watchdog replacement requested with no active watchdog ID; reason=\(reason) scheduling watchdog #\(newID); \(hybridWatchdogContext()).")
        }
        cancelHybridTrackingWatchdog(reason: .replacedByNewerTask)
        startHybridTrackingWatchdogIfNeeded(reason: reason)
    }

    private func cancelHybridTrackingWatchdog(reason: HybridWatchdogCancellationReason) {
        let hadTask = hybridTrackingWatchdogTask != nil
        let wasRunning = hybridTrackingWatchdog.isRunning
        if let activeHybridWatchdogID {
            traceLocationEvent("Hybrid watchdog #\(activeHybridWatchdogID) cancellation requested; reason=\(reason.message); hadTask=\(hadTask) wasRunning=\(wasRunning); \(hybridWatchdogContext()).")
        } else {
            traceLocationEvent("Hybrid watchdog cancellation requested with no running watchdog; reason=\(reason.message); hadTask=\(hadTask) wasRunning=\(wasRunning); \(hybridWatchdogContext()).")
        }
        hybridTrackingWatchdogTask?.cancel()
        traceLocationEvent("Hybrid watchdog task reference clearing; reason=\(reason.message) oldActiveWatchdogID=\(activeHybridWatchdogID.map(String.init) ?? "none") hadTask=\(hadTask) wasRunning=\(wasRunning); \(hybridWatchdogContext()).")
        hybridTrackingWatchdogTask = nil
        traceLocationEvent("Hybrid watchdog active ID clearing; reason=\(reason.message) oldActiveWatchdogID=\(activeHybridWatchdogID.map(String.init) ?? "none") hadTask=\(hadTask) wasRunning=\(wasRunning); \(hybridWatchdogContext()).")
        activeHybridWatchdogID = nil
        hybridTrackingWatchdog.cancel()
        traceLocationEvent("Hybrid watchdog cancelled and cleared; reason=\(reason.message); \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
    }

    private func runHybridTrackingWatchdog(id watchdogID: Int) async {
        var exitReason = "normal end"
        traceLocationEvent("Hybrid watchdog #\(watchdogID) task closure started; first line inside task; \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
        defer {
            if activeHybridWatchdogID == watchdogID {
                traceLocationEvent("Hybrid watchdog #\(watchdogID) task exited; reason=\(exitReason); clearing own task and active watchdog references; \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
                hybridTrackingWatchdogTask = nil
                traceLocationEvent("Hybrid watchdog #\(watchdogID) task reference cleared by owning task; reason=\(exitReason); \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
                activeHybridWatchdogID = nil
                traceLocationEvent("Hybrid watchdog #\(watchdogID) active watchdog ID cleared by owning task; reason=\(exitReason); \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
            } else if let activeHybridWatchdogID {
                traceLocationEvent("Hybrid watchdog #\(watchdogID) stale task exited; reason=\(exitReason); active watchdog is #\(activeHybridWatchdogID), so stale task did not clear task or active ID references; \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
            } else {
                traceLocationEvent("Hybrid watchdog #\(watchdogID) task exited; reason=\(exitReason); no active watchdog reference remains, so task did not clear a newer watchdog; \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
            }
        }

        while !Task.isCancelled {
            guard case .scheduled(let nextRecheckAt) = hybridTrackingWatchdog.state else {
                exitReason = "watchdog state is no longer scheduled"
                return
            }

            let delay = max(0, nextRecheckAt.timeIntervalSinceNow)
            traceLocationEvent("Hybrid watchdog #\(watchdogID) task sleeping for \(formatDuration(delay)); scheduledFire=\(Self.traceDateFormatter.string(from: nextRecheckAt)); \(hybridWatchdogContext()).")
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                exitReason = "cancelled while sleeping before scheduled fire"
                traceLocationEvent("Hybrid watchdog #\(watchdogID) sleep returned due to cancellation before scheduled fire; scheduledFire=\(Self.traceDateFormatter.string(from: nextRecheckAt)); \(hybridWatchdogContext()).")
                return
            }
            traceLocationEvent("Hybrid watchdog #\(watchdogID) sleep returned normally; scheduledFire=\(Self.traceDateFormatter.string(from: nextRecheckAt)); \(hybridWatchdogContext()).")

            guard !Task.isCancelled else {
                exitReason = "cancelled after sleep returned"
                traceLocationEvent("Hybrid watchdog #\(watchdogID) task observed cancellation after sleep returned; ending without firing; \(hybridWatchdogContext()).")
                return
            }
            guard settings.autoAddLocations else {
                exitReason = "guard skip: automatic tracking disabled"
                traceLocationEvent("Hybrid watchdog #\(watchdogID) skipped; automatic tracking disabled; \(hybridWatchdogContext()).")
                cancelHybridTrackingWatchdog(reason: .automaticTrackingDisabled)
                return
            }
            guard managerMode == .activeTracking else {
                exitReason = "guard skip: manager mode is \(managerModeLabel())"
                traceLocationEvent("Hybrid watchdog #\(watchdogID) skipped; manager mode is \(managerModeLabel()), not active tracking; \(hybridWatchdogContext()).")
                cancelHybridTrackingWatchdog(reason: .managerModeChangedOutOfActiveTracking)
                return
            }
            guard trackingStateMachine.policy == .hybridAutomatic else {
                exitReason = "guard skip: tracking policy is \(trackingStateMachine.policy.rawValue)"
                traceLocationEvent("Hybrid watchdog #\(watchdogID) skipped; tracking policy is \(trackingStateMachine.policy.rawValue), not hybridAutomatic; \(hybridWatchdogContext()).")
                cancelHybridTrackingWatchdog(reason: .trackingPolicyNotHybridAutomatic)
                return
            }
            guard !isCompletingHybridPreciseExit else {
                exitReason = "guard skip: final precise-exit in progress"
                traceLocationEvent("Hybrid watchdog #\(watchdogID) skipped; final precise-exit is in progress; \(hybridWatchdogContext()).")
                cancelHybridTrackingWatchdog(reason: .finalPreciseExitStarted)
                return
            }
            if let ignoreUntil = ignoreAutomaticLocationUpdatesUntil, Date() <= ignoreUntil {
                exitReason = "guard skip: post-exit cooldown active"
                traceLocationEvent("Hybrid watchdog #\(watchdogID) skipped; post-exit automatic sample cooldown is active until \(Self.traceDateFormatter.string(from: ignoreUntil)); \(hybridWatchdogContext()).")
                cancelHybridTrackingWatchdog(reason: .postExitGuardActive)
                return
            }
            let firedAt = Date()
            guard hybridTrackingWatchdog.shouldRequestRecheck(now: firedAt) else {
                traceLocationEvent("Hybrid watchdog #\(watchdogID) woke but no recheck was due; \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
                continue
            }
            if performHybridWatchdogRecheck(watchdogID: watchdogID, firedAt: firedAt, scheduledRecheckAt: nextRecheckAt, reason: "scheduled watchdog task") {
                continue
            }
        }
        exitReason = "cancelled"
    }

    private func evaluateOverdueHybridWatchdogIfNeeded(reason: String) {
        guard case .scheduled(let nextRecheckAt) = hybridTrackingWatchdog.state else { return }
        let now = Date()
        guard now >= nextRecheckAt else { return }
        guard let watchdogID = activeHybridWatchdogID else {
            traceLocationEvent("Hybrid watchdog overdue but no active watchdog ID is recorded; reason=\(reason); \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
            return
        }
        traceLocationEvent("Hybrid watchdog #\(watchdogID) is overdue; evaluating missed recheck now; reason=\(reason) scheduledFire=\(Self.traceDateFormatter.string(from: nextRecheckAt)); \(hybridWatchdogContext()).")
        guard settings.autoAddLocations else {
            traceLocationEvent("Hybrid watchdog #\(watchdogID) overdue recheck skipped; automatic tracking disabled; reason=\(reason); \(hybridWatchdogContext()).")
            cancelHybridTrackingWatchdog(reason: .automaticTrackingDisabled)
            return
        }
        guard managerMode == .activeTracking else {
            traceLocationEvent("Hybrid watchdog #\(watchdogID) overdue recheck skipped; manager mode is \(managerModeLabel()), not active tracking; reason=\(reason); \(hybridWatchdogContext()).")
            cancelHybridTrackingWatchdog(reason: .managerModeChangedOutOfActiveTracking)
            return
        }
        guard trackingStateMachine.policy == .hybridAutomatic else {
            traceLocationEvent("Hybrid watchdog #\(watchdogID) overdue recheck skipped; tracking policy is \(trackingStateMachine.policy.rawValue); reason=\(reason); \(hybridWatchdogContext()).")
            cancelHybridTrackingWatchdog(reason: .trackingPolicyNotHybridAutomatic)
            return
        }
        guard !isCompletingHybridPreciseExit else {
            traceLocationEvent("Hybrid watchdog #\(watchdogID) overdue recheck skipped; final precise-exit is in progress; reason=\(reason); \(hybridWatchdogContext()).")
            cancelHybridTrackingWatchdog(reason: .finalPreciseExitStarted)
            return
        }
        if let ignoreUntil = ignoreAutomaticLocationUpdatesUntil, now <= ignoreUntil {
            traceLocationEvent("Hybrid watchdog #\(watchdogID) overdue recheck skipped; post-exit automatic sample cooldown is active until \(Self.traceDateFormatter.string(from: ignoreUntil)); reason=\(reason); \(hybridWatchdogContext()).")
            cancelHybridTrackingWatchdog(reason: .postExitGuardActive)
            return
        }
        guard hybridTrackingWatchdog.shouldRequestRecheck(now: now) else {
            traceLocationEvent("Hybrid watchdog #\(watchdogID) overdue evaluation found no recheck due after state refresh; reason=\(reason); \(hybridWatchdogStateDescription()); \(hybridWatchdogContext()).")
            return
        }
        _ = performHybridWatchdogRecheck(watchdogID: watchdogID, firedAt: now, scheduledRecheckAt: nextRecheckAt, reason: "overdue watchdog recovery after \(reason)")
    }

    @discardableResult
    private func performHybridWatchdogRecheck(watchdogID: Int, firedAt: Date, scheduledRecheckAt: Date, reason: String) -> Bool {
        markInitialActiveTrackingWatchdogRecheckCompleted(watchdogID: watchdogID)

        let elapsed = max(0, firedAt.timeIntervalSince(scheduledRecheckAt.addingTimeInterval(-hybridTrackingWatchdog.interval)))
        if let location = locationManager.location {
            let cachedAge = max(0, firedAt.timeIntervalSince(location.timestamp))
            if cachedAge <= maximumCachedWatchdogLocationAge {
                traceLocationEvent(
                    "Hybrid watchdog #\(watchdogID) fired after \(formatDuration(elapsed)); using fresh-enough cached location sample; reason=\(reason) cachedAge=\(formatDuration(cachedAge)) timestamp=\(Self.traceDateFormatter.string(from: location.timestamp)) speed=\(formatSpeed(location.speed)) accuracy=\(formatDistance(location.horizontalAccuracy)); \(hybridWatchdogContext())."
                )
                enqueue(
                    location: location,
                    context: PendingLocationContext(
                        reason: "Hybrid watchdog #\(watchdogID) fired and used fresh-enough cached location",
                        source: "hybridWatchdog",
                        isCachedLocation: true,
                        isImmediatePreciseEntrySample: false,
                        isShortcutAutomationSample: false,
                        isForcedShortcutCapture: false,
                        shortcutMovementStateOverride: nil,
                        shortcutNonDuplicateRadiusMeters: nil,
                        isActiveSilenceRecoverySample: false
                    )
                )
                return true
            }
            traceLocationEvent(
                "Hybrid watchdog #\(watchdogID) fired after \(formatDuration(elapsed)); cached location is stale, so requesting fresh location instead; reason=\(reason) cachedAge=\(formatDuration(cachedAge)) maxAllowedAge=\(formatDuration(maximumCachedWatchdogLocationAge)) timestamp=\(Self.traceDateFormatter.string(from: location.timestamp)) speed=\(formatSpeed(location.speed)) accuracy=\(formatDistance(location.horizontalAccuracy)); \(hybridWatchdogContext())."
            )
        }
        consecutiveStaleWatchdogFreshLocationRequests += 1
        if handleActiveTrackingSilenceFallbackIfNeeded(watchdogID: watchdogID, firedAt: firedAt) {
            return true
        }
        traceLocationEvent("Hybrid watchdog #\(watchdogID) fired after \(formatDuration(elapsed)); requesting a mode-appropriate fresh location; reason=\(reason); \(hybridWatchdogContext()).")
        requestAutomaticLocationSample(
            reason: "Hybrid watchdog #\(watchdogID) fired; requesting a fresh location sample.",
            refreshReason: .watchdog,
            useCachedLocationFirst: false
        )
        return true
    }

    private func requestAutomaticLocationSample(
        reason: String,
        refreshReason: ActiveLocationRefreshReason,
        useCachedLocationFirst: Bool
    ) {
        guard settings.autoAddLocations else { return }
        guard authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse else { return }
        guard trackingStateMachine.policy != .alwaysOffHighPrecision else {
            traceLocationEvent("Automatic location sample skipped because Precise Location Mode is Always Off.")
            return
        }
        traceLocationEvent(reason)
        if useCachedLocationFirst, let location = locationManager.location {
            let cachedAge = max(0, Date().timeIntervalSince(location.timestamp))
            if cachedAge <= maximumCachedWatchdogLocationAge {
                traceLocationEvent(
                    "Hybrid tracking is using a fresh-enough cached location sample first; cachedAge=\(formatDuration(cachedAge)) timestamp=\(Self.traceDateFormatter.string(from: location.timestamp)) speed=\(formatSpeed(location.speed)) accuracy=\(formatDistance(location.horizontalAccuracy)); the sample remains automatic."
                )
                enqueue(
                    location: location,
                    context: PendingLocationContext(
                        reason: "\(reason) Used fresh-enough cached location first.",
                        source: "automaticRequest",
                        isCachedLocation: true,
                        isImmediatePreciseEntrySample: false,
                        isShortcutAutomationSample: false,
                        isForcedShortcutCapture: false,
                        shortcutMovementStateOverride: nil,
                        shortcutNonDuplicateRadiusMeters: nil,
                        isActiveSilenceRecoverySample: false
                    )
                )
                return
            }
            traceLocationEvent(
                "Hybrid tracking skipped cached location because it is stale; requesting fresh location instead; cachedAge=\(formatDuration(cachedAge)) maxAllowedAge=\(formatDuration(maximumCachedWatchdogLocationAge)) timestamp=\(Self.traceDateFormatter.string(from: location.timestamp)) speed=\(formatSpeed(location.speed)) accuracy=\(formatDistance(location.horizontalAccuracy))."
            )
        }
        requestFreshLocation(refreshReason: refreshReason, diagnosticReason: reason)
    }

    private func resetActiveTrackingSilenceFallback(reason: String) {
        guard consecutiveStaleWatchdogFreshLocationRequests > 0 || didRestartLocationManagerForActiveSilence else {
            return
        }
        traceLocationEvent(
            "Active tracking silence fallback reset; reason=\(reason) staleWatchdogRequests=\(consecutiveStaleWatchdogFreshLocationRequests) didRestartLocationManager=\(didRestartLocationManagerForActiveSilence); \(activeBackgroundSilenceDescription(now: Date())); \(hybridWatchdogContext())."
        )
        consecutiveStaleWatchdogFreshLocationRequests = 0
        didRestartLocationManagerForActiveSilence = false
        activeSilenceRecoveryStartedAt = nil
    }

    private func handleActiveTrackingSilenceFallbackIfNeeded(watchdogID: Int, firedAt: Date) -> Bool {
        guard settings.autoAddLocations,
              managerMode == .activeTracking,
              trackingStateMachine.policy == .hybridAutomatic,
              !isCompletingHybridPreciseExit
        else {
            return false
        }

        guard consecutiveStaleWatchdogFreshLocationRequests >= minimumStaleWatchdogRequestsBeforeSilenceFallback else {
            traceLocationEvent(
                "Active tracking silence fallback not ready; watchdog #\(watchdogID) staleWatchdogRequests=\(consecutiveStaleWatchdogFreshLocationRequests)/\(minimumStaleWatchdogRequestsBeforeSilenceFallback); \(activeBackgroundSilenceDescription(now: firedAt)); \(hybridWatchdogContext())."
            )
            return false
        }

        let latestDeliveryAt = activeSilenceRecoveryStartedAt ?? lastCoreLocationDeliveryAt ?? preciseModeEnteredAt
        guard let latestDeliveryAt else {
            traceLocationEvent(
                "Active tracking silence fallback skipped; no Core Location delivery or precise-entry timestamp is available; watchdog #\(watchdogID); \(hybridWatchdogContext())."
            )
            return false
        }

        let silence = firedAt.timeIntervalSince(latestDeliveryAt)
        guard silence >= minimumActiveTrackingSilenceBeforeStopFallback else {
            traceLocationEvent(
                "Active tracking silence fallback not ready; watchdog #\(watchdogID) silence=\(formatDuration(silence))/\(formatDuration(minimumActiveTrackingSilenceBeforeStopFallback)) staleWatchdogRequests=\(consecutiveStaleWatchdogFreshLocationRequests); \(hybridWatchdogContext())."
            )
            return false
        }

        if !didRestartLocationManagerForActiveSilence {
            didRestartLocationManagerForActiveSilence = true
            activeSilenceRecoveryStartedAt = latestDeliveryAt
            traceLocationEvent(
                "Active tracking silence fallback restarting Core Location once before stop exit; watchdog #\(watchdogID) silence=\(formatDuration(silence)) staleWatchdogRequests=\(consecutiveStaleWatchdogFreshLocationRequests); \(locationManagerConfigurationDescription()); \(hybridWatchdogContext())."
            )
            // REGRESSION GUARD: after a trip ends, iOS can stop delivering active updates without
            // sending a final stationary sample. Restart once before falling back to timeout-based
            // final precise exit so real movement still has a chance to produce fresh evidence.
            locationManager.stopUpdatingLocation()
            updateLocationManagerConfiguration(for: .activeTracking)
            requestAutomaticLocationSample(
                reason: "Active tracking silence fallback restarted Core Location; requesting one fresh sample before final exit.",
                refreshReason: .activeSilenceRecovery,
                useCachedLocationFirst: false
            )
            locationManager.startUpdatingLocation()
            return true
        }

        traceLocationEvent(
            "Active tracking silence fallback starting final precise exit; watchdog #\(watchdogID) silence=\(formatDuration(silence)) staleWatchdogRequests=\(consecutiveStaleWatchdogFreshLocationRequests) lastCoreLocationDelivery=\(lastCoreLocationDeliveryDescription()); cached location will not be used as stop or movement evidence; \(hybridWatchdogContext())."
        )
        pendingAutomaticStopAnchorTimestamp = activeSilenceRecoveryStartedAt ?? latestDeliveryAt
        pendingAutomaticStopReferenceSample = latestAcceptedEvent.map(locationSample)
        beginFinalPreciseExit(
            reason: "active tracking silence fallback after stale watchdog requests",
            evaluateCachedLocationFirst: false
        )
        return true
    }

    private func beginFinalPreciseExit(
        reason: String = "stationary window satisfied",
        evaluateCachedLocationFirst: Bool = true
    ) {
        guard settings.autoAddLocations else { return }
        guard authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse else { return }
        guard trackingStateMachine.policy == .hybridAutomatic else { return }
        guard managerMode == .activeTracking else { return }
        guard !isCompletingHybridPreciseExit else { return }
        guard shouldAllowIdleDowngrade(callSite: "beginFinalPreciseExit", reason: "begin final precise exit") else {
            traceLocationEvent("Final precise-exit deferred; initial active tracking guard is active; \(hybridWatchdogContext()).")
            notifyTrackingModeChanged(callSite: "beginFinalPreciseExit", reason: "final precise-exit deferred by initial guard")
            return
        }

        isCompletingHybridPreciseExit = true
        ignoreAutomaticLocationUpdatesUntil = nil
        pendingFinalPreciseExitSample = nil
        cancelHybridTrackingWatchdog(reason: .finalPreciseExitStarted)
        traceLocationEvent("Hybrid final precise exit started; reason=\(reason) evaluateCachedLocationFirst=\(evaluateCachedLocationFirst); waiting up to 8s for one bounded automatic sample.")

        if evaluateCachedLocationFirst, let location = locationManager.location {
            traceLocationEvent("Hybrid final precise exit is evaluating the cached location sample first; the sample remains automatic.")
            enqueue(
                location: location,
                context: PendingLocationContext(
                    reason: "Final precise exit evaluating cached location",
                    source: "finalPreciseExit",
                    isCachedLocation: true,
                    isImmediatePreciseEntrySample: false,
                    isShortcutAutomationSample: false,
                    isForcedShortcutCapture: false,
                    shortcutMovementStateOverride: nil,
                    shortcutNonDuplicateRadiusMeters: nil,
                    isActiveSilenceRecoverySample: false
                )
            )
        } else {
            requestAutomaticLocationSample(
                reason: "Hybrid final precise exit requested a fresh automatic sample; reason=\(reason).",
                refreshReason: .finalPreciseExit,
                useCachedLocationFirst: false
            )
        }

        finalPreciseExitTask?.cancel()
        finalPreciseExitTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(8))
            } catch {
                return
            }
            await MainActor.run {
                self?.completeFinalPreciseExit(afterTimeout: true)
            }
        }
    }

    private func cancelFinalPreciseExit(keepActiveTracking: Bool = false) {
        guard isCompletingHybridPreciseExit
                || finalPreciseExitTask != nil
                || pendingAutomaticStopReferenceSample != nil
                || pendingAutomaticStopAnchorTimestamp != nil
        else { return }
        isCompletingHybridPreciseExit = false
        pendingFinalPreciseExitSample = nil
        pendingAutomaticStopReferenceSample = nil
        pendingAutomaticStopAnchorTimestamp = nil
        finalPreciseExitTask?.cancel()
        finalPreciseExitTask = nil
        if !keepActiveTracking {
            ignoreAutomaticLocationUpdatesUntil = nil
        } else {
            traceLocationEvent("Final precise-exit cancelled because movement resumed; post-exit precise guard was not armed.")
        }
    }

    private func completeFinalPreciseExit(afterTimeout: Bool = false) {
        guard isCompletingHybridPreciseExit else { return }
        let exitReason = afterTimeout ? "final precise exit timed out" : "final precise exit completed"
        guard shouldAllowIdleDowngrade(callSite: "completeFinalPreciseExit", reason: exitReason) else {
            traceLocationEvent("Final precise-exit deferred; initial active tracking guard is active; reason=\(exitReason); \(hybridWatchdogContext()).")
            cancelFinalPreciseExit(keepActiveTracking: true)
            updateHybridTrackingWatchdog(
                for: .activeTracking,
                reason: "final precise-exit completion deferred by initial active tracking guard"
            )
            notifyTrackingModeChanged(callSite: "completeFinalPreciseExit", reason: "final precise-exit completion deferred by initial guard")
            return
        }
        cancelHybridTrackingWatchdog(reason: .finalPreciseExitCompleted)
        traceLocationEvent(afterTimeout
                           ? "Hybrid final precise exit timed out; returning to idle detection mode."
                           : "Hybrid final precise exit completed; returning to idle detection mode.")
        finishPreciseExit(callSite: "completeFinalPreciseExit", reason: exitReason)
    }

    private func finishPreciseExit(callSite: String, reason: String) {
        isCompletingHybridPreciseExit = false
        finalPreciseExitTask?.cancel()
        finalPreciseExitTask = nil
        ignoreAutomaticLocationUpdatesUntil = Date().addingTimeInterval(10)
        let finalExitReference = pendingFinalPreciseExitSample ?? latestAcceptedEvent.map(locationSample)
        armPostExitPreciseGuard(
            finalExitSample: finalExitReference,
            reason: reason
        )
        pendingFinalPreciseExitSample = nil
        pendingAutomaticStopReferenceSample = nil
        pendingAutomaticStopAnchorTimestamp = nil
        clearPendingStoppedIntentEvent(reason: reason)
        // REGRESSION GUARD: timeout-based final exit must update the logical state as well as the
        // CLLocationManager mode, or a later synchronization can incorrectly restore precise mode.
        let previousTrackingState = trackingStateMachine.state
        _ = trackingStateMachine.confirmSustainedStationaryPeriod(
            referenceSample: finalExitReference
        )
        recordTrackingStateTransition(
            from: previousTrackingState,
            reason: reason
        )
        applyIdleDetectionModeBypassingGuard(
            callSite: callSite,
            reason: reason
        )
    }

    private func ensureActiveTrackingEntryGuardArmedIfNeeded(
        callSite: String = #function,
        enteredAt: Date? = nil,
        reason: String
    ) {
        traceLocationEvent("Initial active tracking guard arm requested; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
        guard trackingStateMachine.policy == .hybridAutomatic else {
            traceLocationEvent("Initial active tracking guard not armed; callSite=\(callSite); reason=tracking policy is \(trackingStateMachine.policy.rawValue); \(hybridWatchdogContext()).")
            clearActiveTrackingEntryGuard(callSite: callSite, reason: "tracking policy is \(trackingStateMachine.policy.rawValue)")
            return
        }
        guard settings.autoAddLocations else {
            traceLocationEvent("Initial active tracking guard not armed; callSite=\(callSite); reason=Automatic Tracking is off; \(hybridWatchdogContext()).")
            clearActiveTrackingEntryGuard(callSite: callSite, reason: "automatic tracking disabled")
            return
        }
        guard managerMode == .activeTracking else {
            traceLocationEvent("Initial active tracking guard not armed; callSite=\(callSite); reason=manager mode is \(managerModeLabel()), not active; \(hybridWatchdogContext()).")
            return
        }
        if activeTrackingEntryGuard != nil {
            traceLocationEvent("Initial active tracking guard already active; not rearming; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
            return
        }
        armActiveTrackingEntryGuard(
            callSite: callSite,
            enteredAt: enteredAt ?? preciseModeEnteredAt ?? Date(),
            reason: reason,
            entryLocation: latestAcceptedEvent.map(locationSample)
        )
    }

    private func armActiveTrackingEntryGuard(
        callSite: String,
        enteredAt: Date,
        reason: String,
        entryLocation: LocationSample?
    ) {
        activeTrackingEntryGuard = ActiveTrackingEntryGuard(
            enteredAt: enteredAt,
            reason: reason,
            entryLocation: entryLocation,
            firstWatchdogRecheckCompleted: false
        )
        let locationDescription: String
        if let entryLocation {
            locationDescription = String(
                format: " entryLocation=(%.6f, %.6f) entryLocationAt=%@",
                entryLocation.latitude,
                entryLocation.longitude,
                Self.traceDateFormatter.string(from: entryLocation.timestamp)
            )
        } else {
            locationDescription = " entryLocation=unavailable"
        }
        traceLocationEvent("Initial active tracking guard armed; callSite=\(callSite); enteredAt=\(Self.traceDateFormatter.string(from: enteredAt)) reason=\(reason) minimumActiveInterval=\(formatDuration(minimumInitialActiveTrackingInterval))\(locationDescription).")
    }

    private func clearActiveTrackingEntryGuard(callSite: String = #function, reason: String) {
        traceLocationEvent("Initial active tracking guard clear requested; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
        guard activeTrackingEntryGuard != nil else {
            traceLocationEvent("Initial active tracking guard clear ignored; guard already inactive; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
            return
        }
        activeTrackingEntryGuard = nil
        traceLocationEvent("Initial active tracking guard cleared; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
    }

    private func markInitialActiveTrackingWatchdogRecheckCompleted(watchdogID: Int) {
        guard var guardState = activeTrackingEntryGuard,
              !guardState.firstWatchdogRecheckCompleted
        else {
            return
        }
        guardState.firstWatchdogRecheckCompleted = true
        activeTrackingEntryGuard = guardState
        let elapsed = Date().timeIntervalSince(guardState.enteredAt)
        traceLocationEvent("Initial active tracking guard satisfied; first watchdog recheck completed by watchdog #\(watchdogID) after \(formatDuration(elapsed)).")
    }

    @discardableResult
    private func requestIdleDowngrade(callSite: String = #function, reason: String, explicitStopOrDisable: Bool = false) -> Bool {
        traceLocationEvent("Precise mode exit requested; callSite=\(callSite); reason=\(reason) explicitStopOrDisable=\(explicitStopOrDisable); \(hybridWatchdogContext()).")
        guard shouldAllowIdleDowngrade(callSite: callSite, reason: reason, explicitStopOrDisable: explicitStopOrDisable) else {
            traceLocationEvent("Precise mode exit suppressed; initial active tracking guard is active; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
            notifyTrackingModeChanged(callSite: callSite, reason: "precise mode exit suppressed")
            return false
        }
        traceLocationEvent("Precise mode exit allowed; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
        applyIdleDetectionModeBypassingGuard(callSite: callSite, reason: reason)
        return true
    }

    private func applyIdleDetectionModeBypassingGuard(callSite: String, reason: String) {
        traceLocationEvent("Direct idle apply bypassing guard; callSite=\(callSite); reason=central idle downgrade helper allowed: \(reason); \(hybridWatchdogContext()).")
        tracePreciseModeExitIfNeeded(callSite: callSite, reason: reason)
        cancelHybridTrackingWatchdog(reason: .managerModeChangedOutOfActiveTracking)
        cancelActiveTrackingHandoff(reason: "precise mode exited to idle detection", stopSignificantChangeMonitoring: false)
        cancelActiveLocationRefresh(reason: "precise mode exited to idle detection")
        locationManager.stopUpdatingLocation()
        endBackgroundActivitySession(reason: "precise mode exited to idle detection")
        locationManager.startMonitoringSignificantLocationChanges()
        managerMode = .idleDetection
        preciseModeEnteredAt = nil
        activePreciseModeEntryAppState = nil
        resetActiveTrackingSilenceFallback(reason: "precise mode exited to idle detection")
        clearActiveTrackingEntryGuard(callSite: callSite, reason: "precise mode exited to idle detection")
        pendingImmediatePreciseEntrySample = false
        updateLocationManagerConfiguration(for: .idleDetection)
        notifyTrackingModeChanged(callSite: callSite, reason: reason)
    }

    private func shouldAllowIdleDowngrade(callSite: String = #function, reason: String, explicitStopOrDisable: Bool = false) -> Bool {
        traceLocationEvent("Idle downgrade requested; callSite=\(callSite); reason=\(reason) explicitStopOrDisable=\(explicitStopOrDisable); \(hybridWatchdogContext()).")
        if explicitStopOrDisable {
            traceLocationEvent("Idle downgrade bypassed guard; callSite=\(callSite); reason=explicit stop/disable: \(reason); \(hybridWatchdogContext()).")
            traceLocationEvent("Idle downgrade allowed; reason=explicit stop/disable; requestReason=\(reason); \(hybridWatchdogContext()).")
            clearActiveTrackingEntryGuard(callSite: callSite, reason: reason)
            return true
        }
        guard let guardState = activeTrackingEntryGuard else {
            traceLocationEvent("Initial active tracking guard not active during idle downgrade request; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
            traceLocationEvent("Idle downgrade evaluated guard; callSite=\(callSite); allowed=true; reason=initial guard inactive; requestReason=\(reason); \(hybridWatchdogContext()).")
            traceLocationEvent("Idle downgrade allowed; reason=initial guard inactive; requestReason=\(reason); \(hybridWatchdogContext()).")
            return true
        }
        guard trackingStateMachine.policy == .hybridAutomatic,
              managerMode == .activeTracking
        else {
            traceLocationEvent("Idle downgrade evaluated guard; callSite=\(callSite); allowed=true; reason=guard no longer applies; requestReason=\(reason); \(hybridWatchdogContext()).")
            traceLocationEvent("Idle downgrade allowed; reason=guard no longer applies; requestReason=\(reason); \(hybridWatchdogContext()).")
            clearActiveTrackingEntryGuard(callSite: callSite, reason: "policy or manager mode no longer uses hybrid active tracking")
            return true
        }
        let status = HybridPreciseLocationSamplingRules.initialActiveTrackingGuardStatus(
            enteredAt: guardState.enteredAt,
            firstWatchdogRecheckCompleted: guardState.firstWatchdogRecheckCompleted,
            minimumActiveInterval: minimumInitialActiveTrackingInterval
        )
        if status.isActive {
            let elapsed = Date().timeIntervalSince(guardState.enteredAt)
            traceLocationEvent("Idle downgrade evaluated guard; callSite=\(callSite); allowed=false; reason=\(status.reason); requestReason=\(reason); \(hybridWatchdogContext()).")
            traceLocationEvent("Idle downgrade suppressed; initial active tracking guard is active; requestReason=\(reason) elapsed=\(formatDuration(elapsed)) entryReason=\(guardState.reason) guardReason=\(status.reason); \(hybridWatchdogContext()).")
            traceLocationEvent("Final precise-exit deferred until initial active tracking guard is satisfied.")
            if hybridTrackingWatchdogTask == nil {
                traceLocationEvent("Watchdog was missing while initial active tracking guard was active; scheduling watchdog; requestReason=\(reason); \(hybridWatchdogContext()).")
                updateHybridTrackingWatchdog(
                    for: .activeTracking,
                    reason: "idle downgrade suppressed while initial active tracking guard is active"
                )
            }
            return false
        }
        let elapsed = Date().timeIntervalSince(guardState.enteredAt)
        if guardState.firstWatchdogRecheckCompleted {
            traceLocationEvent("Idle downgrade evaluated guard; callSite=\(callSite); allowed=true; reason=first watchdog recheck completed; requestReason=\(reason); \(hybridWatchdogContext()).")
            traceLocationEvent("Idle downgrade allowed; reason=guard satisfied; guardReason=first watchdog recheck completed requestReason=\(reason) elapsed=\(formatDuration(elapsed)) entryReason=\(guardState.reason); \(hybridWatchdogContext()).")
        } else {
            traceLocationEvent("Idle downgrade evaluated guard; callSite=\(callSite); allowed=true; reason=minimum active interval elapsed; requestReason=\(reason); \(hybridWatchdogContext()).")
            traceLocationEvent("Initial active tracking guard satisfied; reason=minimum active interval elapsed; elapsed=\(formatDuration(elapsed)) entryReason=\(guardState.reason); \(hybridWatchdogContext()).")
            traceLocationEvent("Idle downgrade allowed; reason=guard satisfied; guardReason=\(status.reason) requestReason=\(reason); \(hybridWatchdogContext()).")
        }
        clearActiveTrackingEntryGuard(callSite: callSite, reason: status.reason)
        return true
    }

    private func armPostExitPreciseGuard(finalExitSample: LocationSample?, reason: String) {
        guard trackingStateMachine.policy == .hybridAutomatic else { return }
        let exitTimestamp = Date()
        postExitPreciseGuard = PostExitPreciseGuard(
            exitTimestamp: exitTimestamp,
            finalExitSample: finalExitSample,
            reason: reason
        )
        let locationDescription: String
        if let finalExitSample {
            locationDescription = String(
                format: " finalExitLocation=(%.6f, %.6f) finalExitSampleAt=%@",
                finalExitSample.latitude,
                finalExitSample.longitude,
                Self.traceDateFormatter.string(from: finalExitSample.timestamp)
            )
        } else {
            locationDescription = " finalExitLocation=unavailable"
        }
        traceLocationEvent(
            "Post-exit precise guard armed after final precise exit; exitAt=\(Self.traceDateFormatter.string(from: exitTimestamp)) reason=\(reason)\(locationDescription)."
        )
    }

    private func clearPostExitPreciseGuard(reason: String) {
        guard postExitPreciseGuard != nil else { return }
        postExitPreciseGuard = nil
        traceLocationEvent("Post-exit precise guard cleared; reason=\(reason).")
    }

    private func expirePostExitPreciseGuardIfNeeded(now: Date = Date()) {
        guard let guardState = postExitPreciseGuard else { return }
        let elapsed = now.timeIntervalSince(guardState.exitTimestamp)
        guard elapsed >= postExitPreciseGuardCooldown else { return }
        postExitPreciseGuard = nil
        traceLocationEvent("Post-exit precise guard expired after \(formatDuration(elapsed)); normal active tracking re-entry rules apply.")
    }

    private func postExitPreciseGuardAllowsActiveReentry(for sample: LocationSample) -> Bool {
        guard let guardState = postExitPreciseGuard else {
            return true
        }
        let now = Date()
        let assessment = HybridPreciseLocationSamplingRules.postExitPreciseReentryAssessment(
            sample: sample,
            exitTimestamp: guardState.exitTimestamp,
            finalExitSample: guardState.finalExitSample,
            cooldown: postExitPreciseGuardCooldown,
            activeTrackingMinimumDistanceMeters: currentAdaptiveDistanceMeters,
            stationarySpeedThreshold: trackingStateMachine.thresholds.stationarySpeedThreshold,
            minimumUsableHorizontalAccuracyMeters: trackingStateMachine.thresholds.minimumUsableHorizontalAccuracyMeters,
            now: now
        )
        let elapsed = now.timeIntervalSince(guardState.exitTimestamp)
        let distanceDescription = postExitPreciseGuardDistanceDescription(from: guardState.finalExitSample, to: sample)
        switch assessment {
        case .allowed(let reason):
            traceLocationEvent(
                "Active tracking re-entry allowed during post-exit guard; elapsed=\(formatDuration(elapsed)) \(distanceDescription) speed=\(formatSpeed(sample.speed)) accuracy=\(formatDistance(sample.horizontalAccuracy)); reason=\(reason)."
            )
            clearPostExitPreciseGuard(reason: reason)
            return true
        case .suppressed(let reason):
            traceLocationEvent(
                "Active tracking re-entry suppressed by post-exit guard; elapsed=\(formatDuration(elapsed)) \(distanceDescription) speed=\(formatSpeed(sample.speed)) accuracy=\(formatDistance(sample.horizontalAccuracy)); reason=\(reason); exitReason=\(guardState.reason)."
            )
            return false
        }
    }

    private func postExitPreciseGuardDistanceDescription(from finalExitSample: LocationSample?, to sample: LocationSample) -> String {
        guard let finalExitSample else {
            return "distanceFromFinalExit=unavailable"
        }
        return "distanceFromFinalExit=\(formatDistance(distanceMeters(from: finalExitSample, to: sample)))"
    }

    private func locationSample(from event: LocationEvent) -> LocationSample {
        LocationSample(
            latitude: event.latitude,
            longitude: event.longitude,
            horizontalAccuracy: event.horizontalAccuracy,
            course: event.course,
            speed: event.speed,
            timestamp: event.timestamp
        )
    }

    private func enqueue(location: CLLocation, context: PendingLocationContext = .coreLocationUpdate) {
        pendingLocation = location
        pendingLocationContext = context
        guard locationProcessingTask == nil else { return }
        locationProcessingTask = Task { [weak self] in
            await self?.processPendingLocations()
        }
    }

    private func processPendingLocations() async {
        defer {
            locationProcessingTask = nil
        }

        while let location = pendingLocation {
            let context = pendingLocationContext
            pendingLocation = nil
            pendingLocationContext = nil
            await handle(location: location, context: context ?? .coreLocationUpdate)
        }
    }

    private func handle(location: CLLocation, context: PendingLocationContext) async {
        let wasManualCapture = pendingManualCapture || context.isForcedShortcutCapture
        let wasShortcutAutomationCapture = context.isShortcutAutomationSample
        let forceStoppedCapture = pendingForcedStoppedCapture
        let wasCompletingFinalPreciseExit = isCompletingHybridPreciseExit
        pendingManualCapture = false
        pendingForcedStoppedCapture = false
        let sample = LocationSample(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            horizontalAccuracy: location.horizontalAccuracy,
            course: location.course,
            speed: forceStoppedCapture ? 0 : location.speed,
            timestamp: location.timestamp
        )

        if !wasManualCapture {
            updateAdaptiveDistanceIfNeeded(
                sample: sample,
                wasCompletingFinalPreciseExit: wasCompletingFinalPreciseExit
            )
        }

        var finalPreciseExitResumedMovement = false
        if wasCompletingFinalPreciseExit {
            traceLocationEvent("Final precise exit sample received; sampleContext=\(locationContextDescription(context)).")
            let assessment = HybridPreciseLocationSamplingRules.finalPreciseExitSampleAssessment(
                sample: sample,
                stationaryReference: pendingAutomaticStopReferenceSample ?? latestAcceptedEvent.map(locationSample),
                stationarySpeedThreshold: trackingStateMachine.thresholds.stationarySpeedThreshold,
                stationaryRadiusMeters: trackingStateMachine.thresholds.stationaryRadiusMeters,
                minimumUsableHorizontalAccuracyMeters: trackingStateMachine.thresholds.minimumUsableHorizontalAccuracyMeters
            )
            switch assessment {
            case .movementResumed(let reason):
                finalPreciseExitResumedMovement = true
                traceLocationEvent("Final precise exit sample proves movement resumed (\(reason)); staying in active tracking.")
                pendingFinalPreciseExitSample = nil
                let stateBeforeResuming = trackingStateMachine.state
                _ = trackingStateMachine.resumeActiveTracking()
                recordTrackingStateTransition(
                    from: stateBeforeResuming,
                    reason: "final precise-exit sample proved movement resumed"
                )
                clearPendingStoppedIntentEvent(reason: "final precise-exit sample proved movement resumed")
                cancelFinalPreciseExit(keepActiveTracking: true)
            case .confirmsStop(let reason):
                pendingFinalPreciseExitSample = sample
                traceLocationEvent("Final precise exit sample accepted as stop confirmation (\(reason)).")
            case .rejects(let reason):
                pendingFinalPreciseExitSample = nil
                traceLocationEvent("Final precise exit sample rejected as stale/low-accuracy/jitter (\(reason)); completing final precise exit.")
                completeFinalPreciseExit()
                if isPausing {
                    isPausing = false
                }
                return
            }
        }

        traceLocationEvent("Received location sample speed=\(formatSpeed(sample.speed)) accuracy=\(formatDistance(sample.horizontalAccuracy)) manual=\(wasManualCapture) forcedStopped=\(forceStoppedCapture) trackedMode=\(trackingModeLabel()) sampleContext=\(locationContextDescription(context))")

        let previousTrackingState = trackingStateMachine.state
        var shouldRecordAutomaticTrackingSample = settings.autoAddLocations && !wasManualCapture && (!wasCompletingFinalPreciseExit || finalPreciseExitResumedMovement)
        if shouldRecordAutomaticTrackingSample {
            expirePostExitPreciseGuardIfNeeded()
        }
        if shouldRecordAutomaticTrackingSample {
            if case .idleDetection = previousTrackingState {
                if trackingStateMachine.policy == .alwaysOffHighPrecision {
                    traceLocationEvent("Idle detection sample ignored for active tracking because Precise Location Mode is Always Off.")
                } else {
                    let fallbackReference = latestAcceptedEvent.map(locationSample)
                    let qualifiesForActiveTracking = trackingStateMachine.idleDetectionSampleIndicatesMovement(sample, fallbackReference: fallbackReference)
                    if qualifiesForActiveTracking, !postExitPreciseGuardAllowsActiveReentry(for: sample) {
                        shouldRecordAutomaticTrackingSample = false
                    } else if qualifiesForActiveTracking {
                        traceLocationEvent("Idle detection sample qualifies for active tracking; fallbackReference=\(fallbackReference == nil ? "unavailable" : "latest accepted event").")
                    } else {
                        traceLocationEvent("Idle detection sample does not qualify for active tracking; fallbackReference=\(fallbackReference == nil ? "unavailable" : "latest accepted event").")
                    }
                }
            }
        }

        traceLocationEvent("Location sample usage decision; usedForTrackingState=\(shouldRecordAutomaticTrackingSample) usedForSavingDecision=true sampleContext=\(locationContextDescription(context)) previousTrackingState=\(trackingStateLabel(previousTrackingState)).")
        if shouldRecordAutomaticTrackingSample {
            let idleFallbackReference: LocationSample?
            if case .idleDetection = previousTrackingState {
                idleFallbackReference = latestAcceptedEvent.map(locationSample)
            } else {
                idleFallbackReference = nil
            }
            _ = trackingStateMachine.record(sample: sample, idleFallbackReference: idleFallbackReference)
            rememberAutomaticStopAnchorIfNeeded(from: previousTrackingState)
            recordTrackingStateTransition(
                from: previousTrackingState,
                reason: "automatic location sample"
            )
            clearPendingStoppedIntentEventIfMovementResumed(
                from: previousTrackingState,
                reason: "automatic location sample proved movement resumed"
            )
            if let trackingStateMessage = trackingStateMessage(
                previous: previousTrackingState,
                current: trackingStateMachine.state
            ) {
                traceLocationEvent(trackingStateMessage)
            }
        }

        if context.isActiveSilenceRecoverySample, !wasManualCapture {
            let assessment = HybridPreciseLocationSamplingRules.finalPreciseExitSampleAssessment(
                sample: sample,
                stationaryReference: pendingAutomaticStopReferenceSample ?? latestAcceptedEvent.map(locationSample),
                stationarySpeedThreshold: trackingStateMachine.thresholds.stationarySpeedThreshold,
                stationaryRadiusMeters: trackingStateMachine.thresholds.stationaryRadiusMeters,
                minimumUsableHorizontalAccuracyMeters: trackingStateMachine.thresholds.minimumUsableHorizontalAccuracyMeters
            )
            switch assessment {
            case .movementResumed(let reason):
                traceLocationEvent("Active-silence recovery sample proves movement resumed (\(reason)); retaining precise mode and resetting the stationary episode.")
                resetActiveTrackingSilenceFallback(reason: "active-silence recovery sample proved movement resumed")
            case .confirmsStop(let reason):
                traceLocationEvent("Active-silence recovery sample confirms the sustained stop (\(reason)); starting bounded final precise exit.")
                let stateBeforeConfirmation = trackingStateMachine.state
                pendingAutomaticStopAnchorTimestamp = activeSilenceRecoveryStartedAt
                    ?? sample.timestamp.addingTimeInterval(-trackingStateMachine.thresholds.stationaryDuration)
                var inferredStationaryReference = sample
                inferredStationaryReference.timestamp = pendingAutomaticStopAnchorTimestamp ?? sample.timestamp
                pendingAutomaticStopReferenceSample = inferredStationaryReference
                _ = trackingStateMachine.confirmSustainedStationaryPeriod(referenceSample: sample)
                recordTrackingStateTransition(
                    from: stateBeforeConfirmation,
                    reason: "active-silence recovery confirmed stationary movement"
                )
            case .rejects(let reason):
                traceLocationEvent("Active-silence recovery sample was inconclusive (\(reason)); preserving the one-time restart latch for bounded final exit.")
            }
        }

        // REGRESSION GUARD: the final sample for a confirmed automatic stop must use the same
        // stopped/non-duplicate persistence rules as the Shortcuts action without becoming a
        // manual or Shortcut capture. This preserves the bounded precise-exit behavior.
        let isAutomaticStoppedNonDuplicateCapture = wasCompletingFinalPreciseExit
            && !finalPreciseExitResumedMovement
        if isAutomaticStoppedNonDuplicateCapture,
           let pendingStoppedIntentEvent {
            let distanceFromIntent = distanceMeters(
                from: pendingStoppedIntentEvent.anchorSample,
                to: sample
            )
            if HybridPreciseLocationSamplingRules.shouldReuseStoppedIntentEvent(
                intentSample: pendingStoppedIntentEvent.anchorSample,
                confirmedStopSample: sample,
                stationaryRadiusMeters: trackingStateMachine.thresholds.stationaryRadiusMeters
            ) {
                // REGRESSION GUARD: a stopped Shortcuts event that initiated this exact stationary
                // episode is already the user's chosen endpoint. Do not insert a second automatic
                // stopped event after the confirmation delay.
                traceLocationEvent("Confirmed stop reused stopped intent event #\(pendingStoppedIntentEvent.eventID); final sample remained \(formatDistance(distanceFromIntent)) from the intent event and will not insert a duplicate stopped event.")
                completeFinalPreciseExit()
                if isPausing {
                    isPausing = false
                }
                return
            }
            clearPendingStoppedIntentEvent(
                reason: "final stop location moved \(formatDistance(distanceFromIntent)) from the stopped intent event"
            )
        }
        let requestedMovementStateOverride: MovementStateOverride? = isAutomaticStoppedNonDuplicateCapture
            ? .stopped
            : context.shortcutMovementStateOverride
        let nonDuplicateRadiusMeters: Double? = isAutomaticStoppedNonDuplicateCapture
            ? LocationFiltering.stoppedNonDuplicateRadiusMeters
            : context.shortcutNonDuplicateRadiusMeters
        let shouldForceNonDuplicateCapture = nonDuplicateRadiusMeters.map { radius in
            LocationFiltering.shouldForceNonDuplicateCapture(
                candidate: sample,
                previous: latestAcceptedEvent,
                duplicateRadiusMeters: radius
            )
        }
        let forceCapture = wasManualCapture || shouldForceNonDuplicateCapture == true
        let decision: LocationFilterDecision
        if nonDuplicateRadiusMeters != nil, shouldForceNonDuplicateCapture == false {
            // REGRESSION GUARD: non-duplicate captures must not fall through to normal
            // accuracy-improvement replacement while the prior event is within 20 meters.
            decision = .reject
            let captureKind = isAutomaticStoppedNonDuplicateCapture ? "Automatic stopped capture" : "Non-duplicate shortcut"
            traceLocationEvent("\(captureKind) rejected the sample because the previous event is within \(formatDistance(nonDuplicateRadiusMeters ?? 0)).")
        } else {
            decision = LocationFiltering.decision(
                candidate: sample,
                previous: latestAcceptedEvent,
                force: forceCapture,
                isPausing: isPausing,
                minimumDistanceMeters: currentAdaptiveDistanceMeters,
                pausedMinimumDistanceMeters: 50,
                stationarySpeedThreshold: trackingStateMachine.thresholds.stationarySpeedThreshold
            )
        }

        traceLocationEvent(locationDecisionMessage(for: decision, sample: sample, previous: latestAcceptedEvent, force: forceCapture, isPausing: isPausing))

        guard decision != .reject else {
            var completedShortcutByUpdatingRecentDuplicate = false
            if requestedMovementStateOverride == .stopped,
               let duplicateRadiusMeters = nonDuplicateRadiusMeters,
               let previous = latestAcceptedEvent,
               let previousEventID = previous.id {
                let shouldReusePreviousEvent: Bool
                if isAutomaticStoppedNonDuplicateCapture,
                   let stationaryAnchorTimestamp = pendingAutomaticStopAnchorTimestamp {
                    shouldReusePreviousEvent = LocationFiltering.shouldMarkPreviousEventStoppedForConfirmedAutomaticStop(
                        candidate: sample,
                        previous: previous,
                        duplicateRadiusMeters: duplicateRadiusMeters,
                        stationaryAnchorTimestamp: stationaryAnchorTimestamp
                    )
                } else {
                    shouldReusePreviousEvent = LocationFiltering.shouldMarkPreviousEventStoppedForRecentDuplicate(
                        candidate: sample,
                        previous: previous,
                        duplicateRadiusMeters: duplicateRadiusMeters
                    )
                }
                if shouldReusePreviousEvent {
                    do {
                        try await updateExistingEventMovementOverride(
                            eventID: previousEventID,
                            movementStateOverride: .stopped
                        )
                        if wasShortcutAutomationCapture {
                            beginStoppedIntentEpisode(
                                eventID: previousEventID,
                                sample: sample
                            )
                        }
                        completedShortcutByUpdatingRecentDuplicate = wasShortcutAutomationCapture
                        let age = sample.timestamp.timeIntervalSince(previous.timestamp)
                        let captureKind = isAutomaticStoppedNonDuplicateCapture ? "Confirmed automatic stop" : "Stopped non-duplicate shortcut"
                        traceLocationEvent("\(captureKind) reused event #\(previousEventID); candidate was within \(formatDistance(duplicateRadiusMeters)) and event age was \(formatDuration(age)); movement override set to stopped without inserting a new event.")
                        if wasShortcutAutomationCapture {
                            completeShortcutAutomationCapture(with: .saved(eventID: previousEventID))
                        }
                    } catch {
                        completedShortcutByUpdatingRecentDuplicate = wasShortcutAutomationCapture
                        let captureKind = isAutomaticStoppedNonDuplicateCapture ? "Confirmed automatic stop" : "Stopped non-duplicate shortcut"
                        traceLocationEvent("\(captureKind) could not update event #\(previousEventID): \(error.localizedDescription)")
                        onStatusMessage?(error.localizedDescription)
                        if wasShortcutAutomationCapture {
                            completeShortcutAutomationCapture(with: .failed)
                        }
                    }
                }
            }
            if wasShortcutAutomationCapture && !completedShortcutByUpdatingRecentDuplicate {
                completeShortcutAutomationCapture(with: .filtered)
            }
            if wasCompletingFinalPreciseExit && !finalPreciseExitResumedMovement {
                completeFinalPreciseExit()
                if isPausing {
                    isPausing = false
                }
                return
            }
            if !wasManualCapture {
                let modeBeforeSync = managerMode
                traceLocationEvent("Rejected automatic location sample will call syncTrackingMode; sampleContext=\(locationContextDescription(context)) modeBeforeSync=\(managerModeLabel(modeBeforeSync)); \(hybridWatchdogContext()).")
                syncTrackingMode(for: context, wasManualCapture: wasManualCapture)
                tracePreciseModeExitAfterSyncIfNeeded(
                    reason: "rejected automatic sample",
                    previousMode: modeBeforeSync,
                    context: context
                )
            }
            return
        }

        var event = LocationFiltering.event(from: sample, source: .locationServices)
        // REGRESSION GUARD: stopped captures preserve measured speed; the stopped value is
        // a movement override applied only to an accepted or intentionally reused event.
        event.movementStateOverride = requestedMovementStateOverride
        if decision == .acceptAndReplacePrevious {
            event.geolocationID = latestAcceptedEvent?.geolocationID
            // REGRESSION GUARD: an automatic accuracy replacement must not erase a
            // movement override previously supplied by the user or a stopped Shortcut.
            event.movementStateOverride = LocationFiltering.replacementMovementStateOverride(
                requested: event.movementStateOverride,
                previous: latestAcceptedEvent
            )
        }
        let savedKind = decision == .acceptAndReplacePrevious ? "replacement" : "new"
        do {
            let eventID = try await save(
                event: event,
                replacingEventID: decision == .acceptAndReplacePrevious ? latestAcceptedEvent?.id : nil
            )
            traceLocationEvent(savedLocationRecoveryDetails(eventID: eventID, event: event, savedKind: savedKind, context: context, manual: wasManualCapture, replacingEventID: decision == .acceptAndReplacePrevious ? latestAcceptedEvent?.id : nil))
            traceLocationEvent("Saved location event #\(eventID) as \(savedKind) record.")
            if wasShortcutAutomationCapture,
               requestedMovementStateOverride == .stopped {
                beginStoppedIntentEpisode(eventID: eventID, sample: sample)
            }
            if wasShortcutAutomationCapture {
                completeShortcutAutomationCapture(with: .saved(eventID: eventID))
            }
            if wasManualCapture, eventID > 0 {
                onManualTrackedEvent?(eventID, event.timestamp)
            }
        } catch {
            traceLocationEvent("Location event save failed; kind=\(savedKind) timestamp=\(Self.traceDateFormatter.string(from: event.timestamp)) latitude=\(String(format: "%.6f", event.latitude)) longitude=\(String(format: "%.6f", event.longitude)) manual=\(wasManualCapture) source=\(context.source) replacingEventID=\((decision == .acceptAndReplacePrevious ? latestAcceptedEvent?.id : nil).map(String.init) ?? "none") error=\(error.localizedDescription); sampleContext=\(locationContextDescription(context)); \(hybridWatchdogContext()).")
            if let failure = error as? PersistenceFailure,
               case .storeUnavailable = failure,
               !hasConfiguredStore,
               !wasManualCapture {
                traceLocationEvent("Pre-configuration automatic location sample discarded during startup; database store has not been attached yet.")
            } else {
                onStatusMessage?(error.localizedDescription)
            }
            // REGRESSION GUARD: a persistence failure is not an accepted event.
            // Do not update accepted-event side effects or resync tracking as if
            // durable storage succeeded.
            if wasCompletingFinalPreciseExit && !finalPreciseExitResumedMovement {
                completeFinalPreciseExit()
            }
            if wasShortcutAutomationCapture {
                completeShortcutAutomationCapture(with: .failed)
            }
            if isPausing {
                isPausing = false
            }
            return
        }

        if wasCompletingFinalPreciseExit && !finalPreciseExitResumedMovement {
            completeFinalPreciseExit()
            if isPausing {
                isPausing = false
            }
            return
        }

        if !wasManualCapture && settings.autoAddLocations {
            if managerMode == .activeTracking {
                restartHybridTrackingWatchdog(reason: "automatic sample processed; \(context.reason)")
            } else {
                traceLocationEvent("Hybrid watchdog restart skipped after automatic sample because manager mode is \(managerModeLabel()); sampleContext=\(locationContextDescription(context)); \(hybridWatchdogContext()).")
            }
            let modeBeforeSync = managerMode
            traceLocationEvent("Accepted automatic location sample will call syncTrackingMode; sampleContext=\(locationContextDescription(context)) modeBeforeSync=\(managerModeLabel(modeBeforeSync)); \(hybridWatchdogContext()).")
            syncTrackingMode(for: context, wasManualCapture: wasManualCapture)
            tracePreciseModeExitAfterSyncIfNeeded(
                reason: "accepted automatic sample",
                previousMode: modeBeforeSync,
                context: context
            )
        }

        if isPausing {
            isPausing = false
        }
    }

    private func locationDecisionMessage(
        for decision: LocationFilterDecision,
        sample: LocationSample,
        previous: LocationEvent?,
        force: Bool,
        isPausing: Bool
    ) -> String {
        let timestamp = Self.traceDateFormatter.string(from: sample.timestamp)
        switch decision {
        case .accept:
            return "Location accepted @ \(timestamp): \(locationDecisionReason(candidate: sample, previous: previous, force: force, isPausing: isPausing, decision: decision))"
        case .acceptAndReplacePrevious:
            return "Location accepted and replaced previous event @ \(timestamp): \(locationDecisionReason(candidate: sample, previous: previous, force: force, isPausing: isPausing, decision: decision))"
        case .reject:
            return "Location rejected @ \(timestamp): \(locationDecisionReason(candidate: sample, previous: previous, force: force, isPausing: isPausing, decision: decision))"
        }
    }

    private func locationDecisionReason(
        candidate: LocationSample,
        previous: LocationEvent?,
        force: Bool,
        isPausing: Bool,
        decision: LocationFilterDecision
    ) -> String {
        guard !force else { return "manual capture requested" }
        guard let previous else { return "no previous event available" }

        let elapsed = candidate.timestamp.timeIntervalSince(previous.timestamp)
        if elapsed < 0 {
            return "candidate timestamp is older than the previous accepted event"
        }

        let distance = CLLocation(latitude: previous.latitude, longitude: previous.longitude)
            .distance(from: CLLocation(latitude: candidate.latitude, longitude: candidate.longitude))

        if distance <= previous.horizontalAccuracy {
            if elapsed < 300 {
                let moreAccurate = candidate.horizontalAccuracy < previous.horizontalAccuracy
                let candidateSpeedUnavailable = !candidate.speed.isFinite || candidate.speed < 0
                let previousSpeedUnavailable = !previous.speed.isFinite || previous.speed < 0
                let atLeastAsAccurateAndSlower = candidate.horizontalAccuracy <= previous.horizontalAccuracy
                    && (
                        (candidate.speed >= 0 && previous.speed >= 0 && candidate.speed < previous.speed)
                        || (candidateSpeedUnavailable && previous.speed <= 0)
                        || (previousSpeedUnavailable && candidate.speed <= 0)
                    )
                let stationarySpeedThreshold = trackingStateMachine.thresholds.stationarySpeedThreshold
                let stoppedCandidateReplacesMovingEvent = candidate.speed.isFinite
                    && candidate.speed >= 0
                    && candidate.speed <= stationarySpeedThreshold
                    && previous.speed.isFinite
                    && previous.speed > stationarySpeedThreshold
                    && candidate.horizontalAccuracy.isFinite
                    && candidate.horizontalAccuracy >= 0
                    && candidate.horizontalAccuracy <= trackingStateMachine.thresholds.minimumUsableHorizontalAccuracyMeters
                if moreAccurate {
                    return "inside the previous event radius, more accurate, and within the improvement window"
                }
                if atLeastAsAccurateAndSlower {
                    return "inside the previous event radius, at least as accurate, slower or unavailable speed, and within the improvement window"
                }
                if stoppedCandidateReplacesMovingEvent {
                    return "inside the previous event radius, stopped or nearly stopped after a moving event, accurate enough to use, and within the improvement window"
                }
            }
            return "inside the previous event radius without a qualifying improvement window"
        }

        if distance <= candidate.horizontalAccuracy {
            return "within the candidate accuracy radius"
        }

        if decision == .accept {
            let threshold = isPausing ? 50.0 : currentAdaptiveDistanceMeters
            return "moved \(String(format: "%.1fm", distance)) which meets the \(String(format: "%.1fm", threshold)) distance threshold"
        }

        return "did not meet the current filter rules"
    }

    private func tracePreciseModeExitIfNeeded(callSite: String, reason: String) {
        guard managerMode == .activeTracking else { return }
        if activeTrackingEntryGuard == nil,
           trackingStateMachine.policy == .hybridAutomatic {
            traceLocationEvent("Precise mode exit occurred while initial guard inactive; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
        } else if activeTrackingEntryGuard != nil {
            traceLocationEvent("Precise mode exit occurred while initial guard active; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
        }
        traceLocationEvent("Precise mode exit occurred; callSite=\(callSite); reason=\(reason); \(hybridWatchdogContext()).")
        traceLocationEvent("Exiting precise location mode; callSite=\(callSite); reason=\(reason) trackingState=\(trackingStateLabel()) elapsedSincePreciseEntry=\(preciseModeElapsedDescription()) watchdogTaskExists=\(hybridTrackingWatchdogTask != nil) activeWatchdogID=\(activeHybridWatchdogID.map(String.init) ?? "none") finalPreciseExitInProgress=\(isCompletingHybridPreciseExit) pendingFinalPreciseExitSample=\(pendingFinalPreciseExitSample != nil); \(hybridWatchdogContext()).")
    }

    private func tracePreciseModeExitAfterSyncIfNeeded(
        reason: String,
        previousMode: ManagerMode,
        context: PendingLocationContext
    ) {
        guard previousMode == .activeTracking, managerMode != .activeTracking else { return }
        traceLocationEvent("Precise location mode exited after syncTrackingMode; reason=\(reason) newMode=\(managerModeLabel()) sampleContext=\(locationContextDescription(context)) elapsedSincePreciseEntry=\(preciseModeElapsedDescription()) watchdogTaskExists=\(hybridTrackingWatchdogTask != nil) activeWatchdogID=\(activeHybridWatchdogID.map(String.init) ?? "none").")
    }

    private func locationContextDescription(_ context: PendingLocationContext) -> String {
        "source=\(context.source) cached=\(context.isCachedLocation) immediatePreciseEntry=\(context.isImmediatePreciseEntrySample) activeSilenceRecovery=\(context.isActiveSilenceRecoverySample) shortcutAutomation=\(context.isShortcutAutomationSample) forcedShortcut=\(context.isForcedShortcutCapture) movementOverride=\(context.shortcutMovementStateOverride.map { String($0.rawValue) } ?? "automatic") nonDuplicateRadius=\(context.shortcutNonDuplicateRadiusMeters.map(formatDistance) ?? "none") reason=\"\(context.reason)\" elapsedSincePreciseEntry=\(preciseModeElapsedDescription()) watchdogTaskExists=\(hybridTrackingWatchdogTask != nil) activeWatchdogID=\(activeHybridWatchdogID.map(String.init) ?? "none")"
    }

    private func preciseModeElapsedDescription() -> String {
        guard let preciseModeEnteredAt else {
            return "not-active-or-unknown"
        }
        return formatDuration(Date().timeIntervalSince(preciseModeEnteredAt))
    }

    private func trackingStateLabel(_ state: LocationTrackingState? = nil) -> String {
        (state ?? trackingStateMachine.state).kind.rawValue
    }

    private func recordTrackingStateTransition(
        from previousState: LocationTrackingState,
        reason: String,
        at timestamp: Date = Date()
    ) {
        let previousKind = previousState.kind
        let currentKind = trackingStateMachine.state.kind
        guard previousKind != currentKind else { return }
        mostRecentTrackingStateTransition = LocationTrackingTransitionRecord(
            previousState: previousKind,
            currentState: currentKind,
            timestamp: timestamp,
            reason: reason
        )
    }

    private func beginStoppedIntentEpisode(eventID: Int64, sample: LocationSample) {
        guard settings.autoAddLocations else {
            traceLocationEvent("Stopped intent event #\(eventID) did not begin maybe-stopped mode because Automatic Location Tracking is off.")
            return
        }
        guard trackingStateMachine.policy != .alwaysOffHighPrecision else {
            traceLocationEvent("Stopped intent event #\(eventID) did not begin maybe-stopped mode because Precise Location Mode is Always Off.")
            return
        }
        guard authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse else {
            traceLocationEvent("Stopped intent event #\(eventID) did not begin maybe-stopped mode because location authorization is unavailable.")
            return
        }
        guard UIApplication.shared.applicationState == .active || settings.backgroundLocationEnabled else {
            traceLocationEvent("Stopped intent event #\(eventID) did not begin maybe-stopped mode because Travels is backgrounded and Background Location is off.")
            return
        }

        let previousState = trackingStateMachine.state
        guard trackingStateMachine.beginPossibleStop(at: sample) else {
            traceLocationEvent("Stopped intent event #\(eventID) did not begin maybe-stopped mode because its timestamp or horizontal accuracy was not usable for stop detection.")
            return
        }

        // REGRESSION GUARD: retain only the event accepted for this stationary episode. If
        // movement resumes, the association is cleared so it cannot suppress a later stop event.
        pendingStoppedIntentEvent = PendingStoppedIntentEvent(
            eventID: eventID,
            anchorSample: sample
        )
        recordTrackingStateTransition(
            from: previousState,
            reason: "accepted stopped Shortcuts event"
        )
        traceLocationEvent("Stopped intent event #\(eventID) entered maybe-stopped mode; measuredSpeed=\(formatSpeed(sample.speed)) remains unchanged; stationary confirmation window restarted.")

        let managerWasAlreadyActive = managerMode == .activeTracking
        syncTrackingMode()
        if managerWasAlreadyActive,
           managerMode == .activeTracking,
           trackingStateMachine.policy == .hybridAutomatic {
            restartHybridTrackingWatchdog(reason: "stopped intent began a new stationary confirmation window")
        }
    }

    private func clearPendingStoppedIntentEvent(reason: String) {
        guard let pendingStoppedIntentEvent else { return }
        self.pendingStoppedIntentEvent = nil
        traceLocationEvent("Stopped intent event #\(pendingStoppedIntentEvent.eventID) no longer represents the active stop episode; reason=\(reason).")
    }

    private func clearPendingStoppedIntentEventIfMovementResumed(
        from previousState: LocationTrackingState,
        reason: String
    ) {
        guard previousState.kind == .maybeStopped,
              trackingStateMachine.state.kind == .activeTracking
        else {
            return
        }
        clearPendingStoppedIntentEvent(reason: reason)
    }

    private func rememberAutomaticStopAnchorIfNeeded(from previousState: LocationTrackingState) {
        guard trackingStateMachine.policy == .hybridAutomatic,
              case .idleDetection = trackingStateMachine.state,
              case .maybeStopped(let anchor, _) = previousState
        else {
            return
        }
        pendingAutomaticStopAnchorTimestamp = anchor.timestamp
        // REGRESSION GUARD: compare the final precise-exit sample with the detector's actual
        // stationary anchor, not the last persisted moving event. A destination is expected to
        // be materially distant from that moving event and must not be mistaken for resumed travel.
        pendingAutomaticStopReferenceSample = anchor
        traceLocationEvent(
            "Confirmed automatic stop retained stationary anchor at \(Self.traceDateFormatter.string(from: anchor.timestamp)) for final stopped non-duplicate capture."
        )
    }

    private func trackingModeLabel() -> String {
        managerModeLabel()
    }

    private func managerModeLabel(_ mode: ManagerMode? = nil) -> String {
        let mode = mode ?? managerMode
        switch mode {
        case .activeTracking:
            return "active"
        case .idleDetection:
            return "idle"
        case .stopped:
            return "stopped"
        }
    }

    private func hybridWatchdogContext() -> String {
        var parts = [
            "activeWatchdogID=\(activeHybridWatchdogID.map(String.init) ?? "none")",
            "watchdogTaskExists=\(hybridTrackingWatchdogTask != nil)",
            "backgroundActivitySession=\(backgroundActivitySession == nil ? "inactive" : "retained")",
            "activeTrackingHandoff=\(isAwaitingActiveTrackingHandoffConfirmation ? "awaitingConfirmation" : "inactive")",
            "handoffBackgroundTask=\(activeTrackingHandoffBackgroundTaskID == .invalid ? "inactive" : "retained")",
            "managerMode=\(managerModeLabel())",
            "trackingState=\(trackingStateLabel())",
            "trackingPolicy=\(trackingStateMachine.policy.rawValue)",
            "preciseLocationMode=\(settings.preciseLocationMode.displayName)",
            "automaticTrackingEnabled=\(settings.autoAddLocations)",
            "appState=\(applicationStateLabel())",
            "finalPreciseExitInProgress=\(isCompletingHybridPreciseExit)",
            "initialActiveTrackingGuard=\(activeTrackingEntryGuardDescription())",
            "postExitGuardActive=\(postExitPreciseGuard != nil)"
        ]
        if let ignoreUntil = ignoreAutomaticLocationUpdatesUntil {
            parts.append("postExitCooldownUntil=\(Self.traceDateFormatter.string(from: ignoreUntil))")
        }
        return parts.joined(separator: " ")
    }

    private func activeTrackingEntryGuardDescription() -> String {
        guard let guardState = activeTrackingEntryGuard else {
            return "inactive"
        }
        let elapsed = Date().timeIntervalSince(guardState.enteredAt)
        let status = HybridPreciseLocationSamplingRules.initialActiveTrackingGuardStatus(
            enteredAt: guardState.enteredAt,
            firstWatchdogRecheckCompleted: guardState.firstWatchdogRecheckCompleted,
            minimumActiveInterval: minimumInitialActiveTrackingInterval
        )
        return "active(elapsed=\(formatDuration(elapsed)),firstRecheckCompleted=\(guardState.firstWatchdogRecheckCompleted),status=\(status.reason))"
    }

    private func hybridWatchdogStateDescription() -> String {
        switch hybridTrackingWatchdog.state {
        case .idle:
            return "state=idle"
        case .scheduled(let nextRecheckAt):
            return "state=scheduled nextFire=\(Self.traceDateFormatter.string(from: nextRecheckAt)) interval=\(formatDuration(hybridTrackingWatchdog.interval))"
        }
    }

    private func hybridWatchdogNextFireDescription() -> String {
        switch hybridTrackingWatchdog.state {
        case .idle:
            return "none"
        case .scheduled(let nextRecheckAt):
            return Self.traceDateFormatter.string(from: nextRecheckAt)
        }
    }

    private func applicationStateLabel() -> String {
        applicationStateLabel(UIApplication.shared.applicationState)
    }

    private func applicationStateLabel(_ state: UIApplication.State?) -> String {
        guard let state else { return "unknown" }
        switch state {
        case .active:
            return "active"
        case .inactive:
            return "inactive"
        case .background:
            return "background"
        @unknown default:
            return "unknown"
        }
    }

    private func locationManagerConfigurationDescription() -> String {
        [
            "desiredAccuracy=\(formatLocationAccuracy(locationManager.desiredAccuracy))",
            "distanceFilter=\(formatDistance(locationManager.distanceFilter))",
            "adaptiveSaveDistance=\(formatDistance(currentAdaptiveDistanceMeters))",
            "activityType=\(activityTypeLabel(locationManager.activityType))",
            "allowsBackground=\(locationManager.allowsBackgroundLocationUpdates)",
            "showsBackgroundIndicator=\(locationManager.showsBackgroundLocationIndicator)",
            "pausesAutomatically=\(locationManager.pausesLocationUpdatesAutomatically)",
            "authorization=\(authorizationStatusLabel(locationManager.authorizationStatus))",
            "lastCoreLocationDelivery=\(lastCoreLocationDeliveryDescription())"
        ].joined(separator: " ")
    }

    private func activeBackgroundSilenceDescription(now: Date) -> String {
        guard managerMode == .activeTracking, let preciseModeEnteredAt else {
            return "activeBackgroundSilence=not-active"
        }
        let reference = max(preciseModeEnteredAt, lastCoreLocationDeliveryAt ?? preciseModeEnteredAt)
        let silence = max(0, now.timeIntervalSince(reference))
        let entryState = applicationStateLabel(activePreciseModeEntryAppState)
        guard silence >= backgroundActiveTrackingSilenceThreshold else {
            return "activeBackgroundSilence=below-threshold elapsed=\(formatDuration(silence)) activeEntryAppState=\(entryState)"
        }
        return "activeBackgroundSilence=detected elapsed=\(formatDuration(silence)) activeEntryAt=\(Self.traceDateFormatter.string(from: preciseModeEnteredAt)) activeEntryAppState=\(entryState) lastCoreLocationDelivery=\(lastCoreLocationDeliveryDescription())"
    }

    private func lastCoreLocationDeliveryDescription() -> String {
        guard let lastCoreLocationDeliveryAt else {
            return "none"
        }
        return Self.traceDateFormatter.string(from: lastCoreLocationDeliveryAt)
    }

    private func authorizationStatusLabel(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .notDetermined:
            return "notDetermined"
        case .restricted:
            return "restricted"
        case .denied:
            return "denied"
        case .authorizedAlways:
            return "authorizedAlways"
        case .authorizedWhenInUse:
            return "authorizedWhenInUse"
        @unknown default:
            return "unknown"
        }
    }

    private func activityTypeLabel(_ activityType: CLActivityType) -> String {
        switch activityType {
        case .automotiveNavigation:
            return "automotiveNavigation"
        case .fitness:
            return "fitness"
        case .other:
            return "other"
        case .otherNavigation:
            return "otherNavigation"
        case .airborne:
            return "airborne"
        @unknown default:
            return "unknown"
        }
    }

    private func formatLocationAccuracy(_ value: CLLocationAccuracy) -> String {
        switch value {
        case kCLLocationAccuracyBestForNavigation:
            return "bestForNavigation"
        case kCLLocationAccuracyBest:
            return "best"
        case kCLLocationAccuracyNearestTenMeters:
            return "nearestTenMeters"
        case kCLLocationAccuracyHundredMeters:
            return "hundredMeters"
        case kCLLocationAccuracyKilometer:
            return "kilometer"
        case kCLLocationAccuracyThreeKilometers:
            return "threeKilometers"
        case kCLLocationAccuracyReduced:
            return "reduced"
        default:
            return formatDistance(value)
        }
    }

    private func trackingStateMessage(
        previous: LocationTrackingState,
        current: LocationTrackingState
    ) -> String? {
        switch (previous, current) {
        case (.activeTracking, .maybeStopped(_, let samples)):
            return maybeStoppedEntryMessage(samples: samples)
        case (.maybeStopped, .maybeStopped(_, let samples)):
            return maybeStoppedProgressMessage(samples: samples)
        case (.maybeStopped, .activeTracking):
            return "Movement resumed; leaving the stationary window."
        case (.maybeStopped, .idleDetection):
            return "Stationary window satisfied; exiting precise location mode."
        default:
            return nil
        }
    }

    private func maybeStoppedEntryMessage(samples: [LocationSample]) -> String? {
        guard let message = maybeStoppedProgressMessage(samples: samples) else {
            return nil
        }
        return "Entered maybe-stopped mode; \(message)"
    }

    private func maybeStoppedProgressMessage(samples: [LocationSample]) -> String? {
        guard let first = samples.first, let last = samples.last else {
            return nil
        }
        let elapsed = max(0, last.timestamp.timeIntervalSince(first.timestamp))
        let duration = max(0, trackingStateMachine.thresholds.stationaryDuration)
        let remaining = max(0, duration - elapsed)
        return String(
            format: "Possible stop detected; stationary window elapsed=%.0fs remaining=%.0fs samples=%d.",
            elapsed,
            remaining,
            samples.count
        )
    }

    private func traceLocationEvent(_ message: String) {
        onTraceMessage?(message)
    }

    private func updateAdaptiveDistanceIfNeeded(
        sample: LocationSample,
        wasCompletingFinalPreciseExit: Bool
    ) {
        guard settings.autoAddLocations else { return }
        guard managerMode == .activeTracking else { return }
        guard trackingStateMachine.policy != .alwaysOffHighPrecision else { return }

        let previousDistance = currentAdaptiveDistanceMeters
        let result = adaptiveDistanceCalculator.record(sample: sample)
        if result.reason == AdaptiveLocationDistanceCalculator.transitionCooldownReason {
            traceLocationEvent("Adaptive speed-drop transition sample suppressed due to cooldown.")
        }
        if result.shouldUpdateDistanceFilter {
            updateDistanceFilter()
            onAdaptiveDistanceChanged?(result.effectiveDistanceMeters)
            traceLocationEvent(
                "Adaptive distance changed \(formatDistance(previousDistance)) -> \(formatDistance(result.effectiveDistanceMeters)); smoothedSpeed=\(formatSpeed(adaptiveDistanceCalculator.state.smoothedSpeedMetersPerSecond ?? -1)); detail=\(settings.locationDetailMode.displayName); reason=\(result.reason)."
            )
        }

        guard result.shouldRequestTransitionSample else { return }
        guard !wasCompletingFinalPreciseExit,
              !isCompletingHybridPreciseExit
        else {
            traceLocationEvent("Adaptive speed-drop transition sample suppressed during final precise exit.")
            return
        }
        if case .maybeStopped = trackingStateMachine.state {
            traceLocationEvent("Adaptive speed-drop transition sample suppressed during stop detection.")
            return
        }
        requestAutomaticLocationSample(
            reason: "Adaptive distance detected sustained highway-to-town speed drop; requesting one automatic transition sample.",
            refreshReason: .adaptiveTransition,
            useCachedLocationFirst: false
        )
    }

    private func formatDistance(_ value: Double) -> String {
        guard value.isFinite else { return "unknown" }
        return String(format: "%.1fm", value)
    }

    private func formatSpeed(_ value: Double) -> String {
        guard value.isFinite else { return "unknown" }
        return String(format: "%.2fm/s", value)
    }

    private func formatDuration(_ value: TimeInterval) -> String {
        guard value.isFinite else { return "unknown" }
        return String(format: "%.1fs", max(0, value))
    }

    private func savedLocationRecoveryDetails(
        eventID: Int64,
        event: LocationEvent,
        savedKind: String,
        context: PendingLocationContext,
        manual: Bool,
        replacingEventID: Int64?
    ) -> String {
        [
            "Saved location event recovery details;",
            "eventID=\(eventID)",
            "kind=\(savedKind)",
            "timestamp=\(Self.traceDateFormatter.string(from: event.timestamp))",
            "latitude=\(String(format: "%.6f", event.latitude))",
            "longitude=\(String(format: "%.6f", event.longitude))",
            "horizontalAccuracy=\(formatDistance(event.horizontalAccuracy))",
            "speed=\(formatSpeed(event.speed))",
            "course=\(event.course.isFinite ? String(format: "%.1f", event.course) : "unknown")",
            "manual=\(manual)",
            "source=\(context.source)",
            "cached=\(context.isCachedLocation)",
            "immediatePreciseEntry=\(context.isImmediatePreciseEntrySample)",
            "replacingEventID=\(replacingEventID.map(String.init) ?? "none")"
        ].joined(separator: " ")
    }

    private func distanceMeters(from lhs: LocationSample, to rhs: LocationSample) -> Double {
        let radius = 6_371_000.0
        let phi1 = lhs.latitude * .pi / 180
        let phi2 = rhs.latitude * .pi / 180
        let deltaPhi = (rhs.latitude - lhs.latitude) * .pi / 180
        let deltaLambda = (rhs.longitude - lhs.longitude) * .pi / 180
        let a = sin(deltaPhi / 2) * sin(deltaPhi / 2)
            + cos(phi1) * cos(phi2) * sin(deltaLambda / 2) * sin(deltaLambda / 2)
        let c = 2 * atan2(sqrt(a), sqrt(1 - a))
        return radius * c
    }

    private static let traceDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter
    }()

    private static let iso8601Formatter = ISO8601DateFormatter()

    private func save(event: LocationEvent, replacingEventID: Int64? = nil) async throws -> Int64 {
        guard let store else {
            traceLocationEvent("Location event save failed before database write; reason=location store unavailable timestamp=\(Self.traceDateFormatter.string(from: event.timestamp)) latitude=\(String(format: "%.6f", event.latitude)) longitude=\(String(format: "%.6f", event.longitude)).")
            throw PersistenceFailure.storeUnavailable
        }
        let saveResult = try await Task.detached(priority: .utility) { [store, event] in
            var storedEvent = event
            var reusedGeolocationID: Int64?

            // REGRESSION GUARD: Attach trustworthy cached place data before reload so
            // accepted events never enter the network lookup queue unnecessarily.
            if storedEvent.geolocationID == nil,
               let cached = try? store.suitableGeolocation(
                   latitude: storedEvent.latitude,
                   longitude: storedEvent.longitude
               ),
               let cachedID = cached.id {
                storedEvent.geolocationID = cachedID
                reusedGeolocationID = cachedID
            }

            if let replacingEventID {
                try store.replaceEvent(eventID: replacingEventID, with: storedEvent)
                return (eventID: replacingEventID, event: storedEvent, reusedGeolocationID: reusedGeolocationID)
            }
            let eventID = try store.saveEvent(storedEvent)
            return (eventID: eventID, event: storedEvent, reusedGeolocationID: reusedGeolocationID)
        }.value
        let eventID = saveResult.eventID
        guard eventID > 0 else {
            traceLocationEvent("Location event save failed after database write; reason=invalid event ID eventID=\(eventID) timestamp=\(Self.traceDateFormatter.string(from: event.timestamp)) latitude=\(String(format: "%.6f", event.latitude)) longitude=\(String(format: "%.6f", event.longitude)).")
            throw PersistenceFailure.invalidEventID(eventID)
        }
        var storedEvent = saveResult.event
        storedEvent.id = eventID
        latestAcceptedEvent = storedEvent
        if let reusedGeolocationID = saveResult.reusedGeolocationID {
            traceLocationEvent("Attached saved geolocation #\(reusedGeolocationID) to accepted event #\(eventID) before address queueing.")
        }
        onTrackedEvent?()
        return eventID
    }

    private func updateExistingEventMovementOverride(
        eventID: Int64,
        movementStateOverride: MovementStateOverride
    ) async throws {
        guard let store else {
            throw PersistenceFailure.storeUnavailable
        }
        try await Task.detached(priority: .utility) { [store] in
            try store.updateMovementStateOverride(
                eventID: eventID,
                movementStateOverride: movementStateOverride
            )
        }.value
        if latestAcceptedEvent?.id == eventID {
            latestAcceptedEvent?.movementStateOverride = movementStateOverride
        }
        onTrackedEvent?()
    }
}
