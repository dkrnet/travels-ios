// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.
// REQUIREMENTS: Before making non-trivial edits to this file, read requirements.md, README.md, and AGENTS.md.

import Foundation
import LocalAuthentication
import Photos
import MapKit
import SwiftUI

#if canImport(TravelsCore)
import TravelsCore
#endif

enum MapCameraFollowMode {
    case manual
    case showAll
    case showLatest
}

enum ListScrollFollowMode {
    case manual
    case top
    case bottom
}

@MainActor
final class TravelsModel: ObservableObject {
    static let shared = TravelsModel()

    @Published var selectedDate = Calendar.current.startOfDay(for: Date())
    @Published var events: [EventDetail] = []
    @Published var selectedEvent: EventDetail?
    @Published var settings = AppSettings()
    @Published var isListView = true
    @Published var isUnlocked = true
    @Published var isHighPrecisionLocationActive = false
    @Published var adaptiveLocationDistanceMeters: Double = AdaptiveLocationDistanceCalculator().state.effectiveDistanceMeters
    @Published private(set) var detectedTrips: [DetectedTrip] = []
    @Published private(set) var selectedMapDisplay: MapDisplaySelection = .all
    @Published var statusMessage: String?
    @Published var searchResults: [EventDetail] = []
    @Published var lastSearchCriteria = SearchCriteria()
    @Published var addressResolutionLog: [String] = []
    @Published private(set) var carPlayDiagnosticLog: [String] = []
    @Published var addressResolutionStatus = "Idle"
    @Published var addressResolutionPendingCount = 0
    @Published var addressResolutionLastRunAt: Date?
    @Published var addressResolutionLastSuccessAt: Date?
    @Published var addressResolutionLastError: String?
    @Published var addressResolutionCurrentTarget: String?
    @Published var locationAuthorizationMessage: String?
    @Published private(set) var shouldShowFirstLaunchWelcome = false
    @Published private(set) var firstLaunchDemoDates: [Date] = []
    var mapVisibleEventIDs: [Int64] = []
    var listVisibleEventIDs: [Int64] = []
    var browsingSelectionEventID: Int64?
    @Published var listScrollTargetEventID: Int64?
    @Published var listScrollTargetAnchor: UnitPoint = .top
    @Published var listScrollTargetsContentTop = false
    @Published var listScrollCommandID = UUID()
    @Published var mapFocusEventIDs: [Int64]?
    @Published var mapCenterTargetEventID: Int64?
    @Published var mapCameraCommandID = UUID()
    @Published var mapCameraRegion: MKCoordinateRegion?
    @Published private(set) var mapCameraFollowMode: MapCameraFollowMode = .showAll
    @Published private(set) var listScrollFollowMode: ListScrollFollowMode = .top
    @Published private(set) var dateSelectionLowerBound = Calendar.current.startOfDay(for: Date())
    @Published private(set) var dateSelectionUpperBound = Calendar.current.startOfDay(for: Date())

    private var store: TravelsStore?
    private var storeURL: URL?
    private var settingsStore: SettingsStore?
    private let locationService = LocationTrackingService()
    private let tripDetectionService = TripDetectionService()
    private var appSupportURL: URL?
    private var addressResolutionTask: Task<Void, Never>?
    private var addressResolutionTimerTask: Task<Void, Never>?
    private var addressResolutionNeedsRerun = false
    private var bootstrapTask: Task<Void, Never>?
    private static let firstLaunchWelcomeSettingKey = "onboarding.backgroundTrackingWelcome"

    func bootstrap() async {
        if let bootstrapTask {
            await bootstrapTask.value
            return
        }

        let task: Task<Void, Never> = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performBootstrap()
        }
        bootstrapTask = task
        await task.value
    }

    private func performBootstrap() async {
        do {
            // REGRESSION GUARD: a crash or force-quit can bypass the share sheet's
            // dismissal cleanup. Remove only stale user-facing database exports
            // before opening the store so sensitive snapshots do not accumulate.
            try? TravelsStore.removeStaleDatabaseExports()
            let urls = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            let appSupportRoot = urls[0]
            let appSupport = appSupportRoot.appendingPathComponent("Travels", isDirectory: true)
            try repairAppSupportDirectory(root: appSupportRoot, appSupport: appSupport)
            appSupportURL = appSupport
            let storeURL = appSupport.appendingPathComponent("Travels.sqlite")
            let storeExistedBeforeLaunch = FileManager.default.fileExists(atPath: storeURL.path)
            let launch = try openOrRepairStore(storeURL: storeURL)
            self.store = launch.store
            self.storeURL = storeURL
            self.settingsStore = SettingsStore(store: launch.store)
            self.settings = try settingsStore?.load() ?? AppSettings()
            try configureFirstLaunchWelcome(
                store: launch.store,
                storeExistedBeforeLaunch: storeExistedBeforeLaunch
            )
            self.isListView = settings.shouldPresentListView
            locationService.onStatusMessage = { [weak self] message in
                self?.statusMessage = message
            }
            locationService.onTraceMessage = { [weak self] message in
                guard let self else { return }
                self.appendAddressResolutionLog("[Location] \(message)")
            }
            locationService.onCarPlayDiagnosticMessage = { [weak self] message in
                self?.appendDiagnosticsLog(message)
            }
            locationService.onAuthorizationStateChanged = { [weak self] message in
                guard let self else { return }
                self.locationAuthorizationMessage = message
            }
            locationService.onTrackingModeChanged = { [weak self] isActive, context in
                guard let self else { return }
                self.isHighPrecisionLocationActive = isActive
                self.appendDiagnosticsLog(
                    isActive
                    ? "[Location] Entered precise location mode; \(context)"
                    : "[Location] Exited precise location mode; \(context)"
                )
            }
            locationService.onAdaptiveDistanceChanged = { [weak self] distance in
                self?.adaptiveLocationDistanceMeters = distance
            }
            locationService.onTrackedEvent = { [weak self] in
                guard let self else { return }
                Task(priority: .utility) { [weak self] in
                    guard let self else { return }
                    await Task.yield()
                    await MainActor.run {
                        do {
                            try self.reloadEvents()
                        } catch {
                            self.statusMessage = error.localizedDescription
                        }
                    }
                }
            }
            locationService.onManualTrackedEvent = { [weak self] eventID, timestamp in
                guard let self else { return }
                focusAfterCapture(eventID: eventID, timestamp: timestamp)
            }
            // REGRESSION GUARD: Core Location can deliver callbacks during startup
            // before the heavier event-loading task below finishes. Configure the
            // tracking service as soon as the store and settings are available so
            // early automatic samples do not look like database-unavailable errors.
            locationService.configure(
                store: launch.store,
                settings: settings,
                latestEvent: try? launch.store.latestEvent(includeDemo: settings.includeDemoData)
            )
            if let repairMessage = launch.repairMessage {
                self.statusMessage = repairMessage
            }
            let didRepairDatabase = launch.repairMessage != nil
            if settings.includeDemoData && !didRepairDatabase {
                try self.ensureDemoReferenceDate(referenceDate: Date())
                self.firstLaunchDemoDates = DemoData.displayedDates(anchoredTo: try self.demoReferenceDate())
                try self.seedDemoDataIfNeeded()
            }
            Task(priority: .userInitiated) { [weak self, launch, settings] in
                do {
                    guard let self else { return }
                    let latestAcceptedEvent = try launch.store.latestEvent(includeDemo: settings.includeDemoData)
                    let startup = try loadStartupState(store: launch.store, settings: settings)
                    await MainActor.run {
                        self.selectedDate = startup.selectedDate
                        self.events = startup.events
                        self.refreshDetectedTrips()
                        self.refreshDateSelectionBounds()
                        self.locationService.configure(
                            store: launch.store,
                            settings: settings,
                            latestEvent: latestAcceptedEvent
                        )
                        self.startAddressResolutionTimer()
                        if settings.requireAuthentication {
                            self.isUnlocked = false
                            self.authenticate()
                        }
                    }
                } catch {
                    await MainActor.run {
                        self?.statusMessage = error.localizedDescription
                    }
                }
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func captureLocationFromShortcut(
        mode: LocationCaptureMode,
        movement: LocationCaptureMovement
    ) async -> ShortcutLocationCaptureResult {
        await bootstrap()
        let options = ShortcutLocationCaptureOptions(
            mode: mode,
            movement: movement,
            nonDuplicateRadiusMeters: LocationFiltering.stoppedNonDuplicateRadiusMeters
        )
        return await locationService.requestShortcutAutomationLocation(
            force: options.force,
            movementStateOverride: options.movementStateOverride,
            nonDuplicateRadiusMeters: options.nonDuplicateRadiusMeters
        )
    }

    func setAutomaticLocationTrackingFromShortcut(_ enabled: Bool) async {
        await bootstrap()
        settings.autoAddLocations = enabled
        saveSettings()
    }

    func recordCarPlayConnectionEventFromShortcut(_ eventType: String) async {
        await bootstrap()
        locationService.recordCarPlayConnectionEvent(eventType)
    }

    func setActiveTrackingFromShortcut(_ active: Bool) async {
        await bootstrap()
        locationService.setActiveTrackingFromShortcut(active)
    }

    func wakeFromShortcut() async {
        await bootstrap()
        locationService.resumeNormalProcessingAfterExternalWake()
        requestAddressResolution()
    }

    func reloadEvents(recenterSelectedTrips: Bool = false) throws {
        guard let store else { return }
        let previousBottomEventID = displayedEvents.last?.id
        let selectedTripIDs: Set<DetectedTrip.ID>?
        if case .trips(let tripIDs) = selectedMapDisplay {
            selectedTripIDs = tripIDs
        } else {
            selectedTripIDs = nil
        }
        events = try store.events(
            on: selectedDate,
            includePreviousDayContext: shouldIncludePreviousDayContext(store: store, settings: settings, date: selectedDate),
            includeDemo: settings.includeDemoData
        )
        refreshDetectedTrips()
        if recenterSelectedTrips, let selectedTripIDs, !selectedTripIDs.isEmpty {
            // REGRESSION GUARD: trip endpoint overrides can change trip grouping without changing the selected trip IDs, so re-focus the selected trips after reload to force the map/list to pick up the new trip composition.
            focusSelectedTrips(selectedTripIDs)
        }
        if listScrollFollowMode == .bottom,
           let bottomEventID = displayedEvents.last?.id,
           bottomEventID != previousBottomEventID {
            // REGRESSION GUARD: Bottom is a follow-latest instruction, not a
            // one-time scroll. Keep newly appended events visible until the
            // user manually scrolls or chooses another navigation action.
            requestListScrollTarget(bottomEventID, anchor: .bottom, followMode: .bottom)
        }
        refreshDateSelectionBounds()
        refreshSelectedEventIfNeeded()
    }

    func selectDate(_ date: Date) {
        selectedDate = Calendar.current.startOfDay(for: date)
        mapCameraFollowMode = .showAll
        listScrollFollowMode = .top
        do {
            try reloadEvents()
            mapVisibleEventIDs = []
            listVisibleEventIDs = []
            listScrollTargetEventID = nil
            listScrollTargetAnchor = .top
            listScrollTargetsContentTop = false
            mapFocusEventIDs = nil
            mapCenterTargetEventID = nil
            mapCameraRegion = nil
            browsingSelectionEventID = nil
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func saveSettings() {
        do {
            settings.repairMapVisibilityIfNeeded()
            if settings.mapViewEnabled {
                settings.preferListView = isListView
            } else {
                disableMapViewForPrivacy()
            }
            try settingsStore?.save(settings)
            locationService.update(settings: settings)
            if settings.includeDemoData {
                try ensureDemoReferenceDate(referenceDate: Date())
                try seedDemoDataIfNeeded()
                try reloadEvents()
                try focusOnDemoDataIfNeeded()
            } else {
                try reloadEvents()
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func disableMapViewForPrivacy() {
        // REGRESSION GUARD: disabling Map View must remove the map branch before any further MapKit rendering or tile requests can occur.
        isListView = true
        mapFocusEventIDs = nil
        mapCenterTargetEventID = nil
        mapCameraRegion = nil
        mapCameraFollowMode = .manual
    }

    func dismissFirstLaunchWelcome() {
        shouldShowFirstLaunchWelcome = false
        do {
            try store?.setSetting(
                Self.firstLaunchWelcomeSettingKey,
                value: FirstLaunchWelcomeDisposition.completed.rawValue
            )
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func search(_ criteria: SearchCriteria) async {
        guard let store else {
            searchResults = []
            return
        }
        let includeDemo = settings.includeDemoData
        lastSearchCriteria = criteria
        do {
            let results = try await Task.detached(priority: .userInitiated) {
                try store.search(criteria, includeDemo: includeDemo)
            }.value
            guard !Task.isCancelled else { return }
            searchResults = results
        } catch {
            guard !Task.isCancelled else { return }
            statusMessage = error.localizedDescription
        }
    }

    func searchPlaceMetadata(matching criteria: SearchCriteria) async -> [TravelsStore.SearchPlaceMetadata] {
        guard let store else { return [] }
        let includeDemo = settings.includeDemoData
        do {
            return try await Task.detached(priority: .userInitiated) {
                try store.searchPlaceMetadata(matching: criteria, includeDemo: includeDemo)
            }.value
        } catch {
            guard !Task.isCancelled else { return [] }
            statusMessage = error.localizedDescription
            return []
        }
    }

    func aboutStatistics() -> AboutStatistics {
        do {
            let statistics = try store?.locationStatistics(includeDemo: settings.includeDemoData)
            return AboutStatistics(
                totalLocations: statistics?.totalLocations ?? 0,
                uniqueLocations: statistics?.uniqueLocations ?? 0,
                unaddressedLocations: statistics?.unaddressedLocations ?? 0
            )
        } catch {
            statusMessage = error.localizedDescription
            return .empty
        }
    }

    func updateMapVisibleEventIDs(_ eventIDs: [Int64]) {
        guard mapVisibleEventIDs != eventIDs else { return }
        mapVisibleEventIDs = eventIDs
    }

    func updateMapCameraRegion(_ region: MKCoordinateRegion?) {
        guard !regionsApproximatelyEqual(mapCameraRegion, region) else { return }
        mapCameraRegion = region
    }

    func updateListVisibleEventIDs(_ eventIDs: [Int64]) {
        guard listVisibleEventIDs != eventIDs else { return }
        listVisibleEventIDs = eventIDs
    }

    func selectEventForDetails(_ detail: EventDetail) {
        browsingSelectionEventID = detail.id
        selectedEvent = detail
    }

    func clearBrowsingSelectionForUserListNavigation() {
        browsingSelectionEventID = nil
        listScrollFollowMode = .manual
    }

    func registerManualMapNavigation() {
        mapCameraFollowMode = .manual
    }

    func prepareMapFocusFromList() {
        if let selectedID = validBrowsingSelectionEventID() {
            // REGRESSION GUARD: selecting a list event must center that same event on the map without zooming back out to the full day.
            mapFocusEventIDs = nil
            mapCenterTargetEventID = selectedID
            mapCameraFollowMode = .manual
            mapCameraCommandID = UUID()
        } else if mapCameraRegion == nil {
            mapFocusEventIDs = listVisibleEventIDs
            mapCameraFollowMode = .manual
            mapCameraCommandID = UUID()
        }
    }

    func prepareListScrollTargetFromMap() {
        if let selectedID = validBrowsingSelectionEventID() {
            // REGRESSION GUARD: selecting a map event must return to that event in the list instead of resetting the list to its first row.
            requestListScrollTarget(selectedID, anchor: .center)
            return
        }

        if let previousTopEventID = listVisibleEventIDs.first,
           displayedEvents.contains(where: { $0.id == previousTopEventID }) {
            requestListScrollTarget(previousTopEventID, anchor: .top)
        } else {
            requestListScrollToContentTop()
        }
    }

    func resetMapZoomToFullDay() {
        mapCameraFollowMode = .showAll
        mapFocusEventIDs = nil
        mapCameraRegion = nil
        mapCameraCommandID = UUID()
    }

    func panMapToFirstEvent() {
        guard let firstEventID = displayedEvents.first?.id else { return }
        // REQUIREMENTS: Show First respects the active displayed subset and is a
        // one-time focus action rather than a new automatic camera-follow mode.
        mapCameraFollowMode = .manual
        mapFocusEventIDs = [firstEventID]
        mapCameraCommandID = UUID()
    }

    func panMapToMostRecentEvent() {
        // REGRESSION GUARD: explicit framing actions must not escape the active
        // trip/filter selection by falling back to an undisplayed event.
        guard let lastEventID = displayedEvents.last?.id else { return }
        mapCameraFollowMode = .showLatest
        mapFocusEventIDs = [lastEventID]
        mapCameraCommandID = UUID()
    }

    func scrollListToTop() {
        clearBrowsingSelectionForUserListNavigation()
        listScrollFollowMode = .top
        requestListScrollToContentTop()
    }

    private func requestListScrollToContentTop() {
        listScrollFollowMode = .top
        listScrollTargetEventID = nil
        listScrollTargetAnchor = .top
        listScrollTargetsContentTop = true
        listScrollCommandID = UUID()
    }

    func scrollListToBottom() {
        // BUGFIX: scroll relative to the currently displayed subset so the bottom button reaches the last visible row.
        clearBrowsingSelectionForUserListNavigation()
        requestListScrollTarget(displayedEvents.last?.id, anchor: .bottom, followMode: .bottom)
    }

    func addCurrentLocation(forceStopped: Bool = false) {
        locationService.requestCurrentLocation(forceStopped: forceStopped)
    }

    func selectAllMapDisplay() {
        selectedMapDisplay = .all
        mapCameraFollowMode = .showAll
        mapFocusEventIDs = nil
        mapCameraRegion = nil
        listScrollTargetEventID = nil
        listScrollTargetAnchor = .top
        listScrollTargetsContentTop = false
        if !isListView {
            mapCameraCommandID = UUID()
        }
        refreshSelectedEventIfNeeded()
    }

    func selectStoppedOnlyMapDisplay() {
        selectedMapDisplay = .stoppedOnly
        mapCameraFollowMode = .showAll
        mapFocusEventIDs = nil
        mapCameraRegion = nil
        listScrollTargetEventID = nil
        listScrollTargetAnchor = .top
        listScrollTargetsContentTop = false
        if !isListView {
            mapCameraCommandID = UUID()
        }
        refreshSelectedEventIfNeeded()
    }

    func isAllMapDisplaySelected() -> Bool {
        if case .all = selectedMapDisplay { return true }
        return false
    }

    func isStoppedOnlyMapDisplaySelected() -> Bool {
        if case .stoppedOnly = selectedMapDisplay { return true }
        return false
    }

    func isTripMapDisplaySelected(_ tripID: DetectedTrip.ID) -> Bool {
        guard case .trips(let tripIDs) = selectedMapDisplay else { return false }
        return tripIDs.contains(tripID)
    }

    func toggleTripDisplay(_ tripID: DetectedTrip.ID) {
        switch selectedMapDisplay {
        case .all, .stoppedOnly:
            selectedMapDisplay = .trips([tripID])
        case .trips(var tripIDs):
            if tripIDs.contains(tripID) {
                tripIDs.remove(tripID)
                selectedMapDisplay = tripIDs.isEmpty ? .all : .trips(tripIDs)
            } else {
                tripIDs.insert(tripID)
                selectedMapDisplay = .trips(tripIDs)
            }
        }

        if case .trips(let tripIDs) = selectedMapDisplay, !tripIDs.isEmpty {
            focusSelectedTrips(tripIDs)
        } else {
            clearTripFocus()
        }
        refreshSelectedEventIfNeeded()
    }

    func setTripDisplay(_ tripID: DetectedTrip.ID, isSelected: Bool) {
        let currentlySelected = isTripMapDisplaySelected(tripID)
        guard currentlySelected != isSelected else { return }
        toggleTripDisplay(tripID)
    }

    func rebuildSolarPeriodCalculations(timeZoneIdentifier: String) {
        guard let store else {
            statusMessage = TravelsError.databaseOpenFailed("Database is unavailable.").localizedDescription
            return
        }
        Task(priority: .utility) { [weak self] in
            do {
                let processedCount = try store.rebuildSolarPeriodCalculations(timeZoneIdentifier: timeZoneIdentifier)
                await MainActor.run {
                    guard let self else { return }
                    self.statusMessage = "Recalculated solar periods for \(processedCount) events."
                    do {
                        try self.reloadEvents()
                    } catch {
                        self.statusMessage = error.localizedDescription
                    }
                }
            } catch {
                await MainActor.run {
                    self?.statusMessage = error.localizedDescription
                }
            }
        }
    }

    func rebuildTwilightCalculations(timeZoneIdentifier: String) {
        rebuildSolarPeriodCalculations(timeZoneIdentifier: timeZoneIdentifier)
    }

    var canAddCurrentLocation: Bool {
        CurrentLocationCaptureAvailability.canAddCurrentLocation(
            selectedDate: selectedDate,
            now: Date(),
            calendar: Calendar.current,
            locationServicesEnabled: locationService.isLocationServicesEnabled,
            hasLocationPermission: locationService.hasCurrentLocationPermission,
            isUnlocked: isUnlocked
        )
    }

    var hasStoppedLocations: Bool {
        events.contains(where: { isStoppedLocationEvent($0.event) })
    }

    func requestListScrollTarget(
        _ eventID: Int64?,
        anchor: UnitPoint = .center,
        followMode: ListScrollFollowMode = .manual
    ) {
        listScrollFollowMode = followMode
        listScrollTargetEventID = eventID
        listScrollTargetAnchor = anchor
        listScrollTargetsContentTop = false
        listScrollCommandID = UUID()
    }

    func dateSelectionRange() -> ClosedRange<Date> {
        dateSelectionLowerBound...dateSelectionUpperBound
    }

    func refreshDateSelectionForForeground() {
        // BUGFIX: A quiet night may produce no event reload to advance the upper bound.
        let today = Calendar.current.startOfDay(for: Date())
        if dateSelectionUpperBound < today {
            dateSelectionUpperBound = today
        }
    }

    func clampedDateSelection(_ date: Date) -> Date {
        let range = dateSelectionRange()
        return min(max(Calendar.current.startOfDay(for: date), range.lowerBound), range.upperBound)
    }

    var displayedEvents: [EventDetail] {
        displayedEventSet.events
    }

    var displayedContextEventIDs: Set<Int64> {
        displayedEventSet.contextEventIDs
    }

    private var displayedEventSet: EventDisplaySet {
        eventDisplaySet(
            from: events,
            selection: selectedMapDisplay,
            detectedTrips: detectedTrips,
            includeContextEvents: settings.includePreviousDayContext,
            previousDayContextEventIDs: previousDayContextEventIDs
        )
    }

    private var previousDayContextEventIDs: Set<Int64> {
        let displayedDay = TravelsDateTools.localizedDayString(for: selectedDate, timeZoneIdentifier: nil)
        return Set(events.compactMap { detail in
            guard detail.event.localizedDate != displayedDay else { return nil }
            return detail.id
        })
    }

    func updateNote(for detail: EventDetail, note: String) {
        guard let id = detail.event.id else { return }
        do {
            try store?.updateNote(eventID: id, note: note)
            try reloadEvents()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func updateTripEndpointOverride(for detail: EventDetail, tripEndpointOverride: TripEndpointOverride?) {
        guard let id = detail.event.id else { return }
        do {
            try store?.updateTripEndpointOverride(eventID: id, tripEndpointOverride: tripEndpointOverride)
            try reloadEvents(recenterSelectedTrips: true)
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func updateMovementStateOverride(for detail: EventDetail, movementStateOverride: MovementStateOverride?) {
        guard let id = detail.event.id else { return }
        do {
            // REQUIREMENTS: This override changes only how the saved event is interpreted; its recorded speed remains untouched.
            try store?.updateMovementStateOverride(eventID: id, movementStateOverride: movementStateOverride)
            try reloadEvents(recenterSelectedTrips: true)
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func resolveAddress(for detail: EventDetail) async {
        guard let store, let eventID = detail.event.id else { return }
        do {
            let location = CLLocation(
                latitude: detail.event.latitude,
                longitude: detail.event.longitude
            )
            let result = await ReverseGeocodingService.shared.lookup(for: location, store: store)
            logAddressResolution(detail: detail, result: result)
            guard let geolocation = result.geolocation,
                  let geolocationID = geolocation.id else {
                statusMessage = "Could not resolve this location."
                return
            }
            try store.attachGeolocation(geolocationID, toEvent: eventID)
            addressResolutionLastSuccessAt = Date()
            addressResolutionLastError = nil
            try reloadEvents()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func delete(_ detail: EventDetail) {
        guard let id = detail.event.id else { return }
        do {
            try store?.deleteEvent(eventID: id)
            removePhotoAttachment(for: detail)
            try reloadEvents()
            selectedEvent = nil
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func importGPX(url: URL) {
        do {
            guard let store else { return }
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let result = try GPXImporter.parse(url: url)
            var importedEventIDs: [Int64] = []
            importedEventIDs.reserveCapacity(result.events.count)
            let importedCount = try store.transaction {
                var count = 0
                for (trackPoint, event) in zip(result.trackPoints, result.events) {
                    let geolocationID = try trackPoint.geolocation.map { try store.saveGeolocation($0) }
                    var event = event
                    event.geolocationID = geolocationID
                    if try store.findDuplicate(event) == nil {
                        let eventID = try store.saveEvent(event)
                        importedEventIDs.append(eventID)
                        count += 1
                    }
                }
                return count
            }
            if let firstImported = result.events.first, importedEventIDs.first != nil {
                focusAfterImport(eventIDs: importedEventIDs, timestamp: firstImported.timestamp)
            } else {
                try reloadEvents()
            }
            if importedCount == 0 && !result.events.isEmpty {
                statusMessage = "Imported 0 events; all were duplicates."
            } else {
                statusMessage = "Imported \(importedCount) event\(importedCount == 1 ? "" : "s")"
            }
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func importPhoto(assetIdentifier: String?, data: Data? = nil, note: String = "", mode: PhotoImportMode = .photoAndLocation) throws -> ImportedPhotoImportResult {
        do {
            guard let store else {
                throw TravelsError.photoImportFailed("Unable to prepare photo storage.")
            }
            guard let assetIdentifier, !assetIdentifier.isEmpty else {
                throw TravelsError.photoImportFailed("Unable to retrieve photo metadata.")
            }
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: [assetIdentifier], options: nil)
            guard let asset = assets.firstObject else {
                throw TravelsError.photoImportFailed("Unable to retrieve photo metadata.")
            }
            guard let assetDate = asset.creationDate else {
                throw TravelsError.photoImportFailed("Unable to retrieve timestamp from image.")
            }
            guard let assetLocation = asset.location else {
                throw TravelsError.photoImportFailed("Unable to retrieve location information from image.")
            }

            let metadata = PhotoImportMetadata(
                latitude: assetLocation.coordinate.latitude,
                longitude: assetLocation.coordinate.longitude,
                horizontalAccuracy: assetLocation.horizontalAccuracy,
                verticalAccuracy: assetLocation.verticalAccuracy,
                altitude: assetLocation.altitude,
                course: assetLocation.course,
                speed: assetLocation.speed,
                timestamp: assetDate
            )

            let copiedPhotoFilename: String
            if mode == .photoAndLocation {
                guard let photoURL = makePhotoURL() else {
                    throw TravelsError.photoImportFailed("Unable to prepare photo storage.")
                }
                guard let data else {
                    throw TravelsError.photoImportFailed("Unable to read image data.")
                }
                try data.write(to: photoURL, options: [.atomic])
                copiedPhotoFilename = photoURL.lastPathComponent
            } else {
                copiedPhotoFilename = ""
            }

            let event = LocationEvent.photoImport(
                metadata: metadata,
                assetIdentifier: asset.localIdentifier,
                note: note,
                mode: mode,
                copiedPhotoFilename: copiedPhotoFilename
            )
            let eventID = try store.saveEvent(event)
            try reloadEvents()
            statusMessage = "Imported photo"
            return ImportedPhotoImportResult(eventID: eventID, timestamp: assetDate)
        } catch {
            throw error
        }
    }

    func focusAfterImport(eventID: Int64, timestamp: Date) {
        focusAfterEventIDs([eventID], timestamp: timestamp)
    }

    func focusAfterImport(eventIDs: [Int64], timestamp: Date) {
        focusAfterEventIDs(eventIDs, timestamp: timestamp)
    }

    func focusAfterCapture(eventID: Int64, timestamp: Date) {
        focusAfterEventIDs([eventID], timestamp: timestamp)
    }

    private func focusAfterEventIDs(_ eventIDs: [Int64], timestamp: Date) {
        selectDate(timestamp)
        // REGRESSION GUARD: search/import/capture focus must not stay trapped inside a trip or stopped-only filter, or the exact event can never be centered.
        selectedMapDisplay = .all
        let distinctEventIDs = eventIDs.reduce(into: [Int64]()) { partialResult, eventID in
            guard !partialResult.contains(eventID) else { return }
            partialResult.append(eventID)
        }
        requestListScrollTarget(distinctEventIDs.first)
        mapCameraFollowMode = .manual
        mapFocusEventIDs = distinctEventIDs.isEmpty ? nil : distinctEventIDs
        mapCameraCommandID = UUID()
    }

    func photoURL(for detail: EventDetail) -> URL? {
        guard let filename = nonEmpty(detail.event.photoFilename), let appSupportURL else { return nil }
        return appSupportURL.appendingPathComponent("Photos", isDirectory: true).appendingPathComponent(filename)
    }

    func exportDisplayedGPX() -> URL? {
        exportGPX(
            events: displayedEvents,
            baseDate: selectedDate,
            scopeComponent: currentDisplayExportScopeComponent()
        )
    }

    func exportFullDayGPX() -> URL? {
        do {
            guard let store else { return nil }
            let items = try store.events(
                on: selectedDate,
                includePreviousDayContext: false,
                includeDemo: settings.includeDemoData
            )
            return try writeGPX(events: items, baseDate: selectedDate, scopeComponent: nil)
        } catch {
            statusMessage = error.localizedDescription
            return nil
        }
    }

    func exportSearchResultsGPX() -> URL? {
        exportGPX(
            events: searchResults,
            baseDate: searchResults.first?.event.timestamp ?? selectedDate,
            scopeComponent: "search-results"
        )
    }

    private func exportGPX(events: [EventDetail], baseDate: Date, scopeComponent: String?) -> URL? {
        do {
            return try writeGPX(events: events, baseDate: baseDate, scopeComponent: scopeComponent)
        } catch {
            statusMessage = error.localizedDescription
            return nil
        }
    }

    private func writeGPX(events: [EventDetail], baseDate: Date, scopeComponent: String?) throws -> URL {
        guard !events.isEmpty else {
            throw TravelsError.emptyExport
        }

        let xml = try GPXExporter.export(events: events)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"

        // BUGFIX: export must stay aligned with the active export scope so trip, stopped-only, and search views do not silently widen back to the full day.
        var name = "Travels-\(formatter.string(from: baseDate))"
        if let scopeComponent = scopeComponent, !scopeComponent.isEmpty {
            name += "-\(sanitizedExportScopeComponent(scopeComponent))"
        }
        name += ".gpx"

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try xml.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func currentDisplayExportScopeComponent() -> String? {
        switch selectedMapDisplay {
        case .all:
            return nil
        case .stoppedOnly:
            return "stopped-only"
        case .trips(let tripIDs):
            let selectedTrips = detectedTrips.filter { tripIDs.contains($0.id) }
            if selectedTrips.count == 1, let trip = selectedTrips.first {
                return trip.displayName
            }
            return "trips"
        }
    }

    private func sanitizedExportScopeComponent(_ value: String) -> String {
        let lowercased = value.lowercased()
        let hyphenated = lowercased.replacingOccurrences(of: "\\s+", with: "-", options: .regularExpression)
        let stripped = hyphenated.replacingOccurrences(of: "[^a-z0-9_-]+", with: "-", options: .regularExpression)
        return stripped.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
    }

    func createDatabaseBackup() throws -> URL {
        try createDatabaseSnapshot(filenamePrefix: "Travels-backup")
    }

    func createDatabaseExport() throws -> URL {
        try TravelsStore.removeStaleDatabaseExports()
        return try createDatabaseSnapshot(filenamePrefix: TravelsStore.temporaryDatabaseExportFilenamePrefix)
    }

    private func createDatabaseSnapshot(filenamePrefix: String) throws -> URL {
        guard let store else {
            throw TravelsError.databaseOpenFailed("Database is unavailable.")
        }
        try store.checkpoint()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "\(filenamePrefix)-\(formatter.string(from: Date())).sqlite"
        let snapshotURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: snapshotURL.path) {
            try FileManager.default.removeItem(at: snapshotURL)
        }
        do {
            try store.exportDatabase(to: snapshotURL)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: snapshotURL.path
            )
            return snapshotURL
        } catch {
            try? FileManager.default.removeItem(at: snapshotURL)
            throw error
        }
    }

#if DEBUG
    func createMaintenanceLogExport() throws -> URL {
        guard let maintenanceLogURL else {
            throw TravelsError.databaseOpenFailed("Maintenance log is unavailable.")
        }
        guard FileManager.default.fileExists(atPath: maintenanceLogURL.path) else {
            throw TravelsError.databaseOpenFailed("Maintenance log has not been created yet.")
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "Travels-Maintenance-\(formatter.string(from: Date())).log"
        let exportURL = FileManager.default.temporaryDirectory.appendingPathComponent(filename, isDirectory: false)
        if FileManager.default.fileExists(atPath: exportURL.path) {
            try FileManager.default.removeItem(at: exportURL)
        }
        // REGRESSION GUARD: share a stable snapshot of the diagnostics log rather
        // than the live file, which tracking may append to while the share sheet
        // is open.
        try FileManager.default.copyItem(at: maintenanceLogURL, to: exportURL)
        return exportURL
    }
#endif

    func restoreDatabase(from sourceURL: URL) throws {
        guard let storeURL else {
            throw TravelsError.databaseOpenFailed("Database is unavailable.")
        }
        let didStartAccessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }
        try store?.checkpoint()
        locationService.stop()
        store = nil
        settingsStore = nil
        if FileManager.default.fileExists(atPath: storeURL.path) {
            try FileManager.default.removeItem(at: storeURL)
        }
        try FileManager.default.copyItem(at: sourceURL, to: storeURL)
        let restoredStore = try TravelsStore(url: storeURL)
        store = restoredStore
        settingsStore = SettingsStore(store: restoredStore)
        settings = try settingsStore?.load() ?? AppSettings()
        isListView = settings.shouldPresentListView
        if let latest = try restoredStore.latestEventDate(includeDemo: settings.includeDemoData) {
            selectedDate = Calendar.current.startOfDay(for: latest)
        } else {
            selectedDate = Calendar.current.startOfDay(for: Date())
        }
        try reloadEvents()
        locationService.configure(store: restoredStore, settings: settings, latestEvent: try restoredStore.latestEvent(includeDemo: settings.includeDemoData))
        refreshDateSelectionBounds()
    }

#if DEBUG
    func developerResolutionStatistics() async -> AboutStatistics {
        guard let store else { return .empty }
        let includeDemo = settings.includeDemoData
        do {
            // BUGFIX: Developer Diagnostics previously loaded every joined event
            // several times per render. Large histories then blocked the main actor,
            // especially while live log updates repeatedly invalidated the view.
            let statistics = try await Task.detached(priority: .userInitiated) {
                try store.locationStatistics(includeDemo: includeDemo)
            }.value
            return AboutStatistics(
                totalLocations: statistics.totalLocations,
                uniqueLocations: statistics.uniqueLocations,
                unaddressedLocations: statistics.unaddressedLocations
            )
        } catch {
            statusMessage = error.localizedDescription
            return .empty
        }
    }

    func rerunAddressResolutionQueue() {
        requestAddressResolution(maxBatchSize: nil)
    }

    func clearAddressResolutionLog() {
        addressResolutionLog.removeAll()
        clearMaintenanceLogFile()
    }
#endif

    func authenticate() {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            isUnlocked = true
            return
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Please authenticate to use Travels.") { success, _ in
            Task { @MainActor in
                self.isUnlocked = success
            }
        }
    }

    private func importLegacyDatabaseIfNeeded(appSupport: URL, store: TravelsStore) async throws {
        if try store.setting("migration.legacyTravelsSQLite.complete") == "true" {
            return
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let legacyURL = documents.appendingPathComponent("travels.sqlite")
        guard FileManager.default.fileExists(atPath: legacyURL.path) else {
            return
        }
        let backupURL = appSupport.appendingPathComponent("travels.sqlite.pre-modernization-backup")
        if !FileManager.default.fileExists(atPath: backupURL.path) {
            try FileManager.default.copyItem(at: legacyURL, to: backupURL)
        }
        let importer = LegacyTravelsImporter(destination: store)
        let summary = try importer.importDatabase(at: legacyURL)
        statusMessage = "Migrated \(summary.importedEvents) legacy events"
    }

    private func ensureDemoReferenceDate(referenceDate: Date) throws {
        guard let store else { return }
        if try store.setting("demo.firstLaunchDate") == nil {
            try store.setSetting("demo.firstLaunchDate", value: String(referenceDate.timeIntervalSinceReferenceDate))
        }
    }

    private func demoReferenceDate() throws -> Date {
        guard let store else { return Date() }
        if let value = try store.setting("demo.firstLaunchDate"), let interval = Double(value) {
            return Date(timeIntervalSinceReferenceDate: interval)
        }
        let now = Date()
        try store.setSetting("demo.firstLaunchDate", value: String(now.timeIntervalSinceReferenceDate))
        return now
    }

    private func seedDemoDataIfNeeded() throws {
        guard let store else { return }
        guard settings.includeDemoData else { return }
        let referenceDate = try demoReferenceDate()
        let storedSeedVersion = try store.setting("demo.seed.version")
        if storedSeedVersion != DemoData.seedVersion {
            try syncDemoMetadata(referenceDate: referenceDate)
        }
        guard try store.eventCount(includeDemo: false) == 0 else { return }
        guard try store.eventCount(includeDemo: true) == 0 else { return }
        if storedSeedVersion != DemoData.seedVersion {
            try store.deleteDemoEvents()
        }
        try DemoData.seed(into: store, anchoredTo: referenceDate)
        try store.setSetting("demo.seed.version", value: DemoData.seedVersion)
    }

    private func syncDemoMetadata(referenceDate: Date) throws {
        guard let store else { return }
        let demoPoints = try DemoData.trackPoints(anchoredTo: referenceDate)
        for point in demoPoints {
            guard let existing = try store.findDuplicate(point.event) else { continue }
            guard existing.geolocationID == nil, let geolocation = point.geolocation else { continue }
            let geolocationID = try store.saveGeolocation(geolocation)
            guard let eventID = existing.id else { continue }
            try store.attachGeolocation(geolocationID, toEvent: eventID)
        }
    }

    private func focusOnDemoDataIfNeeded() throws {
        guard let store else { return }
        guard settings.includeDemoData else { return }
        guard try store.eventCount(includeDemo: false) == 0 else { return }
        guard let latestVisibleDate = try store.latestEventDate(includeDemo: true) else { return }
        selectedDate = Calendar.current.startOfDay(for: latestVisibleDate)
        try reloadEvents()
    }

    private func refreshDateSelectionBounds() {
        guard let store else { return }
        let includeDemo = settings.includeDemoData
        Task(priority: .utility) { [weak self, store] in
            do {
                let range = try store.eventDateRange(includeDemo: includeDemo)
                let today = Calendar.current.startOfDay(for: Date())
                let lowerBound = Calendar.current.startOfDay(for: range.oldest ?? today)
                let latestBound = max(Calendar.current.startOfDay(for: range.latest ?? today), lowerBound)
                let upperBound = max(latestBound, today)
                await MainActor.run {
                    self?.dateSelectionLowerBound = lowerBound
                    self?.dateSelectionUpperBound = max(upperBound, Calendar.current.startOfDay(for: Date()))
                }
            } catch {
                await MainActor.run {
                    self?.dateSelectionLowerBound = Calendar.current.startOfDay(for: Date())
                    self?.dateSelectionUpperBound = Calendar.current.startOfDay(for: Date())
                    self?.statusMessage = error.localizedDescription
                }
            }
        }
    }

    private func startAddressResolutionTimer() {
        addressResolutionTimerTask?.cancel()
        addressResolutionTimerTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60 * 1_000_000_000)
                guard !Task.isCancelled else { break }
                await MainActor.run { [weak self] in
                    self?.requestAddressResolution()
                }
            }
        }
    }

    private func requestAddressResolution(maxBatchSize: Int? = 1) {
        guard settings.resolveAddresses || settings.resolveMissingAddresses else { return }
        addressResolutionNeedsRerun = true
        addressResolutionStatus = "Queued"
        guard addressResolutionTask == nil else { return }
        let store = self.store
        let includeDemoData = settings.includeDemoData
        let resolveAddresses = settings.resolveAddresses
        let resolveMissingAddresses = settings.resolveMissingAddresses
        addressResolutionTask = Task(priority: .utility) { [weak self, store, includeDemoData, resolveAddresses, resolveMissingAddresses, maxBatchSize] in
            defer {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.addressResolutionTask = nil
                    self.addressResolutionStatus = "Idle"
                    self.addressResolutionCurrentTarget = nil
                    self.addressResolutionPendingCount = 0
                }
            }

            repeat {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.addressResolutionNeedsRerun = false
                    self.addressResolutionStatus = "Running"
                    self.addressResolutionLastRunAt = Date()
                }

                guard let store, resolveAddresses || resolveMissingAddresses else { return }

                do {
                    var resolvedCount = 0
                    var processedEventIDs = Set<Int64>()
                    var processedThisRun = 0
                    let batchLimit = maxBatchSize ?? .max
                    while true {
                        guard processedThisRun < batchLimit else {
                            break
                        }
                        let unresolved = try store.eventsNeedingGeolocation(includeDemo: includeDemoData)
                            .sorted { $0.event.timestamp > $1.event.timestamp }
                            .filter { detail in
                                guard let id = detail.event.id else { return true }
                                return !processedEventIDs.contains(id)
                            }

                        await MainActor.run { [weak self] in
                            self?.addressResolutionPendingCount = unresolved.count
                        }

                        guard let detail = unresolved.first, let eventID = detail.event.id else {
                            break
                        }

                        // REGRESSION GUARD: Reuse a narrowly matching local place before
                        // queueing network work; otherwise repeated visits create needless lookups.
                        if let cached = try store.suitableGeolocation(
                            latitude: detail.event.latitude,
                            longitude: detail.event.longitude
                        ), let geolocationID = cached.id {
                            try store.attachGeolocation(geolocationID, toEvent: eventID)
                            processedEventIDs.insert(eventID)
                            resolvedCount += 1
                            processedThisRun += 1
                            await MainActor.run { [weak self] in
                                guard let self else { return }
                                self.addressResolutionLastSuccessAt = Date()
                                self.addressResolutionLastError = nil
                                self.appendAddressResolutionLog(
                                    "Attached saved geolocation #\(geolocationID) to Event \(eventID) without queueing an Apple lookup"
                                )
                            }
                            continue
                        }

                        let currentTarget = {
                            let dateFormatter = DateFormatter()
                            dateFormatter.dateStyle = .short
                            dateFormatter.timeStyle = .short
                            return "Event \(detail.event.id ?? 0) @ \(dateFormatter.string(from: detail.event.timestamp))"
                        }()

                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.addressResolutionCurrentTarget = currentTarget
                            self.appendAddressResolutionLog("Queued address resolution for \(currentTarget)")
                            self.appendAddressResolutionLog("Resolving \(currentTarget)")
                        }

                        let location = CLLocation(
                            latitude: detail.event.latitude,
                            longitude: detail.event.longitude
                        )
                        let result = await ReverseGeocodingService.shared.lookup(for: location, store: store)
                        let waited = result.waitedSeconds > 0 ? String(format: "%.1fs", result.waitedSeconds) : "no wait"
                        let outcome = result.geolocation == nil ? "unresolved" : "resolved"
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            self.appendAddressResolutionLog("\(currentTarget): \(outcome) via \(result.source.rawValue), \(waited) - \(result.summary)")
                            if let errorDescription = result.errorDescription {
                                self.addressResolutionLastError = errorDescription
                            }
                        }

                        guard let geolocation = result.geolocation else {
                            processedEventIDs.insert(eventID)
                            continue
                        }

                        processedEventIDs.insert(eventID)
                        if let geolocationID = geolocation.id {
                            try store.attachGeolocation(geolocationID, toEvent: eventID)
                            resolvedCount += 1
                            processedThisRun += 1
                            await MainActor.run { [weak self] in
                                self?.addressResolutionLastSuccessAt = Date()
                                self?.addressResolutionLastError = nil
                            }
                        } else {
                            processedThisRun += 1
                        }
                    }

                    if resolvedCount > 0 {
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            do {
                                try self.reloadEvents()
                            } catch {
                                self.statusMessage = error.localizedDescription
                            }
                        }
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        self?.addressResolutionLastError = error.localizedDescription
                        self?.statusMessage = error.localizedDescription
                    }
                    await MainActor.run { [weak self] in
                        self?.appendAddressResolutionLog("Queue failed: \(error.localizedDescription)")
                    }
                }

                let shouldRepeat = await MainActor.run { [weak self] in
                    self?.addressResolutionNeedsRerun ?? false
                }
                if !shouldRepeat {
                    break
                }
            } while true
        }
    }

    private func makePhotoURL() -> URL? {
        guard let appSupportURL else { return nil }
        let photos = appSupportURL.appendingPathComponent("Photos", isDirectory: true)
        let name = "photo-\(UUID().uuidString).img"
        return photos.appendingPathComponent(name)
    }

    private func removePhotoAttachment(for detail: EventDetail) {
        guard let photoURL = photoURL(for: detail), FileManager.default.fileExists(atPath: photoURL.path) else {
            return
        }
        do {
            try FileManager.default.removeItem(at: photoURL)
        } catch {
            statusMessage = "Deleted the event, but could not remove the saved photo."
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }

    private func refreshSelectedEventIfNeeded() {
        guard let selectedEvent, let id = selectedEvent.id else { return }
        self.selectedEvent = displayedEvents.first(where: { $0.id == id }) ?? nil
    }

    private func validBrowsingSelectionEventID() -> Int64? {
        guard let browsingSelectionEventID,
              displayedEvents.contains(where: { $0.id == browsingSelectionEventID }) else {
            return nil
        }
        return browsingSelectionEventID
    }

    private func focusSelectedTrips(_ tripIDs: Set<DetectedTrip.ID>) {
        let selectedTrips = detectedTrips.filter { tripIDs.contains($0.id) }
        guard !selectedTrips.isEmpty else {
            clearTripFocus()
            return
        }

        // REGRESSION GUARD: trip focus must use the same presentation set as the
        // map and list so adjacent context markers participate in framing and scrolling.
        let tripEventIDs = Set(eventDisplaySet(
            from: events,
            selection: .trips(tripIDs),
            detectedTrips: detectedTrips,
            includeContextEvents: settings.includePreviousDayContext,
            previousDayContextEventIDs: previousDayContextEventIDs
        ).events.compactMap(\.id))
        guard !tripEventIDs.isEmpty else {
            clearTripFocus()
            return
        }

        let tripEvents = events.filter { detail in
            guard let id = detail.id else { return false }
            return tripEventIDs.contains(id)
        }.sorted { $0.event.timestamp < $1.event.timestamp }

        guard let firstEvent = tripEvents.first, let firstEventID = firstEvent.id else {
            clearTripFocus()
            return
        }

        if isListView {
            requestListScrollTarget(firstEventID)
        } else {
            mapCameraFollowMode = .manual
            mapFocusEventIDs = tripEvents.compactMap(\.id)
            mapCameraCommandID = UUID()
        }
    }

    private func clearTripFocus() {
        mapFocusEventIDs = nil
        if !isListView {
            mapCameraFollowMode = .showAll
            mapCameraRegion = nil
            mapCameraCommandID = UUID()
        }
    }

    private func refreshDetectedTrips() {
        let displayedDay = TravelsDateTools.localizedDayString(for: selectedDate, timeZoneIdentifier: nil)
        let tripDetails = events.filter { $0.event.localizedDate == displayedDay }
        let trips = tripDetectionService.detectTrips(
            from: tripDetectionEvents(from: tripDetails, displayedDate: selectedDate),
            timeZone: tripDisplayTimeZone(for: tripDetails)
        )
        // REGRESSION GUARD: keep trip choices in chronological order so the top-to-bottom list matches the day's natural flow.
        detectedTrips = trips.sorted { $0.movingStartDate < $1.movingStartDate }
        switch selectedMapDisplay {
        case .all, .stoppedOnly:
            // REGRESSION GUARD: passive event/address reloads must not issue a camera command and interrupt the user's map position.
            mapFocusEventIDs = nil
            break
        case .trips(let tripIDs):
            let validIDs = Set(trips.map(\.id)).intersection(tripIDs)
            if validIDs.isEmpty {
                selectedMapDisplay = .all
                clearTripFocus()
            } else if validIDs != tripIDs {
                selectedMapDisplay = .trips(validIDs)
                focusSelectedTrips(validIDs)
            }
        }
    }

    private func tripDisplayTimeZone(for events: [EventDetail]) -> TimeZone {
        for detail in events {
            if let identifier = detail.geolocation?.timeZoneIdentifier,
               let timeZone = TimeZone(identifier: identifier) {
                return timeZone
            }
        }
        return .current
    }

    private func mapVisibleEventIDs(in region: MKCoordinateRegion?) -> [Int64] {
        guard let region else { return mapVisibleEventIDs }
        return displayedEvents.compactMap { detail -> Int64? in
            guard let id = detail.id else { return nil }
            guard isCoordinate(detail.coordinate, inside: region) else { return nil }
            return id
        }
    }

    private func isCoordinate(_ coordinate: CLLocationCoordinate2D, inside region: MKCoordinateRegion) -> Bool {
        let latitudeHalfSpan = region.span.latitudeDelta / 2
        let longitudeHalfSpan = region.span.longitudeDelta / 2
        let latitudeMin = region.center.latitude - latitudeHalfSpan
        let latitudeMax = region.center.latitude + latitudeHalfSpan
        let longitudeMin = region.center.longitude - longitudeHalfSpan
        let longitudeMax = region.center.longitude + longitudeHalfSpan
        return coordinate.latitude >= latitudeMin
            && coordinate.latitude <= latitudeMax
            && coordinate.longitude >= longitudeMin
            && coordinate.longitude <= longitudeMax
    }

    private func regionsApproximatelyEqual(_ lhs: MKCoordinateRegion?, _ rhs: MKCoordinateRegion?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            let centerDelta = abs(lhs.center.latitude - rhs.center.latitude)
                + abs(lhs.center.longitude - rhs.center.longitude)
            let spanDelta = abs(lhs.span.latitudeDelta - rhs.span.latitudeDelta)
                + abs(lhs.span.longitudeDelta - rhs.span.longitudeDelta)
            return centerDelta < 0.000001 && spanDelta < 0.000001
        default:
            return false
        }
    }

    private func addressResolutionLabel(for detail: EventDetail) -> String {
        let dateFormatter = DateFormatter()
        dateFormatter.dateStyle = .short
        dateFormatter.timeStyle = .short
        let timestamp = dateFormatter.string(from: detail.event.timestamp)
        return "Event \(detail.event.id ?? 0) @ \(timestamp)"
    }

    private func logAddressResolution(detail: EventDetail, result: ReverseGeocodingLookupResult) {
        let label = addressResolutionLabel(for: detail)
        let waited = result.waitedSeconds > 0 ? String(format: "%.1fs", result.waitedSeconds) : "no wait"
        let outcome = result.geolocation == nil ? "unresolved" : "resolved"
        appendAddressResolutionLog("\(label): \(outcome) via \(result.source.rawValue), \(waited) - \(result.summary)")
        if let errorDescription = result.errorDescription {
            addressResolutionLastError = errorDescription
        }
    }

    private func appendAddressResolutionLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let timestamp = formatter.string(from: Date())
        let displayEntry = "\(timestamp): \(diagnosticsDisplaySummary(for: message))"
        addressResolutionLog.append(displayEntry)
        if addressResolutionLog.count > 100 {
            addressResolutionLog.removeFirst(addressResolutionLog.count - 100)
        }
        if message.hasPrefix("[CarPlay] ") {
            carPlayDiagnosticLog.append(displayEntry)
            if carPlayDiagnosticLog.count > 100 {
                carPlayDiagnosticLog.removeFirst(carPlayDiagnosticLog.count - 100)
            }
        }
#if DEBUG
        // REGRESSION GUARD: Release builds must never recreate the obsolete log.
        appendMaintenanceLogEntry("[\(timestamp)] \(message)")
#endif
    }

    func appendDiagnosticsLog(_ message: String) {
        appendAddressResolutionLog(message)
    }

    private func diagnosticsDisplaySummary(for message: String) -> String {
        if message.hasPrefix("[CarPlay] ") {
            return message.removingPrefix("[CarPlay] ")
        }
        let rawMessage = message.removingPrefix("[Location] ")
        let lowercasedMessage = rawMessage.lowercased()

        if lowercasedMessage.hasPrefix("core location delivered") {
            return "Location update received from Core Location."
        }
        if lowercasedMessage.contains("received location sample") {
            return "Location event received from \(locationSampleSourceSummary(from: rawMessage))."
        }
        if lowercasedMessage.hasPrefix("location accepted and replaced previous event") {
            return "Location event saved by replacing the previous event - \(locationDecisionReasonSummary(from: rawMessage))."
        }
        if lowercasedMessage.hasPrefix("location accepted") {
            return "Location event saved - \(locationDecisionReasonSummary(from: rawMessage))."
        }
        if lowercasedMessage.hasPrefix("saved location event recovery details") {
            return "Location event recovery details recorded."
        }
        if lowercasedMessage.hasPrefix("saved location event") {
            return "Location event saved."
        }
        if lowercasedMessage.hasPrefix("location rejected") {
            return "Location event rejected - \(locationDecisionReasonSummary(from: rawMessage))."
        }
        if lowercasedMessage.hasPrefix("entered precise location mode") {
            return "Precise location mode entered."
        }
        if lowercasedMessage.hasPrefix("exited precise location mode") {
            return "Precise location mode exited."
        }
        if lowercasedMessage.contains("hybrid watchdog"), lowercasedMessage.contains("scheduled") {
            return "Hybrid watchdog scheduled."
        }
        if lowercasedMessage.contains("hybrid watchdog"), lowercasedMessage.contains("fired") {
            return "Hybrid watchdog fired."
        }
        if lowercasedMessage.contains("hybrid watchdog"), lowercasedMessage.contains("cancel") {
            return "Hybrid watchdog cancelled."
        }
        if lowercasedMessage.contains("hybrid watchdog"), lowercasedMessage.contains("requesting fresh location") {
            return "Hybrid watchdog requested a fresh location."
        }
        if lowercasedMessage.contains("hybrid watchdog"), lowercasedMessage.contains("using cached location") {
            return "Hybrid watchdog used a cached location."
        }
        if lowercasedMessage.hasPrefix("idle detection sample qualifies") {
            return "Idle sample qualified for active tracking."
        }
        if lowercasedMessage.hasPrefix("idle detection sample does not qualify") {
            return "Idle sample did not qualify for active tracking."
        }
        if lowercasedMessage.hasPrefix("possible stop detected") {
            return "Possible stop detected."
        }
        if lowercasedMessage.hasPrefix("stationary window satisfied") {
            return "Stationary window satisfied; leaving precise mode."
        }
        if lowercasedMessage.contains("final precise exit started") || lowercasedMessage.contains("final precise-exit started") {
            return "Final precise-exit started."
        }
        if lowercasedMessage.contains("final precise exit completed") || lowercasedMessage.contains("final precise-exit completed") {
            return "Final precise-exit completed."
        }
        if lowercasedMessage.contains("final precise"), lowercasedMessage.contains("movement resumed") {
            return "Final precise-exit sample indicated movement resumed."
        }
        if lowercasedMessage.contains("final precise"), lowercasedMessage.contains("accepted") {
            return "Final precise-exit sample accepted."
        }
        if lowercasedMessage.contains("final precise"), lowercasedMessage.contains("rejected") {
            return "Final precise-exit sample rejected."
        }
        if lowercasedMessage.contains("post-precise-exit cooldown") {
            return "Location update ignored during post-exit cooldown."
        }
        if lowercasedMessage.hasPrefix("application entered background") {
            return "Application entered background."
        }
        if lowercasedMessage.hasPrefix("application became active") {
            return "Application became active."
        }
        if lowercasedMessage.hasPrefix("application will enter foreground") {
            return "Application will enter foreground."
        }
        if lowercasedMessage.contains("manager configuration applied for active") {
            return "Location manager configured for active tracking."
        }
        if lowercasedMessage.contains("manager configuration applied for idle") {
            return "Location manager configured for idle tracking."
        }
        if lowercasedMessage.hasPrefix("active tracking silence fallback") {
            return "Active tracking silence fallback evaluated."
        }
        if lowercasedMessage.hasPrefix("queued address resolution") {
            return "Address resolution queued."
        }
        if lowercasedMessage.hasPrefix("resolving event") {
            return "Resolving address for event."
        }
        if lowercasedMessage.hasPrefix("event "), lowercasedMessage.contains(": resolved via") {
            return "Address resolved."
        }
        if lowercasedMessage.hasPrefix("event "), lowercasedMessage.contains(": unresolved via") {
            return "Address unresolved."
        }
        if lowercasedMessage.hasPrefix("queue failed:") {
            return "Address resolution queue failed - \(rawMessage.removingPrefix("Queue failed:").diagnosticSentence())."
        }

        return rawMessage.diagnosticSentence()
    }

    private func locationSampleSourceSummary(from message: String) -> String {
        if let token = message.diagnosticToken(after: "sampleContext=source=") {
            return locationSourceDisplayName(for: token)
        }
        if let token = message.diagnosticToken(after: "source=") {
            return locationSourceDisplayName(for: token)
        }
        return "automatic tracking"
    }

    private func locationSourceDisplayName(for source: String) -> String {
        switch source {
        case "coreLocation":
            return "Core Location"
        case "hybridWatchdog":
            return "the hybrid watchdog"
        case "finalPreciseExit":
            return "final precise-exit"
        case "automaticLocationRequest":
            return "an automatic request"
        case "manualCapture":
            return "manual capture"
        default:
            return source.replacingCamelCaseBoundaries().lowercased()
        }
    }

    private func locationDecisionReasonSummary(from message: String) -> String {
        guard let reason = message.diagnosticTextAfterLastColon() else {
            return "no reason provided"
        }

        let firstClause = reason.firstDiagnosticClause()
        let lowercasedReason = firstClause.lowercased()
        if lowercasedReason.contains("inside the previous event radius")
            && lowercasedReason.contains("without a qualifying improvement") {
            return "too similar to previous event"
        }
        if lowercasedReason.contains("inside the previous event radius") {
            return "too similar to previous event"
        }
        if lowercasedReason.contains("did not meet the current filter rules") {
            return "did not meet filter rules"
        }
        if lowercasedReason.contains("no previous event") {
            return "no previous event was available"
        }
        if lowercasedReason.contains("meets") && lowercasedReason.contains("distance") {
            return "moved enough from previous event"
        }
        if lowercasedReason.contains("more accurate") {
            return "more accurate than previous event"
        }
        if lowercasedReason.contains("manual") {
            return "manual capture"
        }
        return firstClause.diagnosticSentence(maxLength: 82, lowercasingFirstLetter: true)
    }

    private func configureFirstLaunchWelcome(
        store: TravelsStore,
        storeExistedBeforeLaunch: Bool
    ) throws {
        let storedValue = try store.setting(Self.firstLaunchWelcomeSettingKey)
        let disposition = FirstLaunchWelcomePolicy.disposition(
            storedValue: storedValue,
            storeExistedBeforeLaunch: storeExistedBeforeLaunch
        )
        // REGRESSION GUARD: Persist pending before presenting so an interrupted
        // first launch shows the welcome again, while upgrades with an existing
        // database do not unexpectedly present new-install onboarding.
        if storedValue == nil, disposition == .pending {
            try store.setSetting(
                Self.firstLaunchWelcomeSettingKey,
                value: FirstLaunchWelcomeDisposition.pending.rawValue
            )
        }
        shouldShowFirstLaunchWelcome = disposition.shouldPresent
    }

#if DEBUG
    private var maintenanceLogURL: URL? {
        appSupportURL?.appendingPathComponent("Maintenance.log", isDirectory: false)
    }

    private func appendMaintenanceLogEntry(_ entry: String) {
        guard let url = maintenanceLogURL else { return }
        do {
            let data = Data((entry + "\n").utf8)
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                defer {
                    try? handle.close()
                }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url, options: [.atomic])
            }
        } catch {
            // Diagnostics logging must never interrupt app startup, tracking, or maintenance work.
        }
    }

    private func clearMaintenanceLogFile() {
        guard let url = maintenanceLogURL else { return }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            // Clearing the visible diagnostics log should not fail because the backing file could not be removed.
        }
    }
#endif
}

struct AboutStatistics: Equatable {
    var totalLocations: Int
    var uniqueLocations: Int
    var unaddressedLocations: Int

    static let empty = AboutStatistics(totalLocations: 0, uniqueLocations: 0, unaddressedLocations: 0)
}

private struct StartupState {
    let selectedDate: Date
    let events: [EventDetail]
}

private struct StoreLaunchResult: Sendable {
    let store: TravelsStore
    let repairMessage: String?
}

struct ImportedPhotoImportResult {
    let eventID: Int64
    let timestamp: Date
}

private func loadStartupState(store: TravelsStore, settings: AppSettings) throws -> StartupState {
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: Date())
    let selectedDate: Date
    if settings.includeDemoData,
       try store.eventCount(includeDemo: false) == 0,
       let latestVisibleDate = try store.latestEventDate(includeDemo: true) {
        selectedDate = calendar.startOfDay(for: latestVisibleDate)
    } else {
        selectedDate = today
    }
    let includePreviousDayContext = shouldIncludePreviousDayContext(store: store, settings: settings, date: selectedDate)
    let events = try store.events(
        on: selectedDate,
        includePreviousDayContext: includePreviousDayContext,
        includeDemo: settings.includeDemoData
    )
    return StartupState(selectedDate: selectedDate, events: events)
}

private func shouldIncludePreviousDayContext(store: TravelsStore, settings: AppSettings, date: Date) -> Bool {
    settings.includePreviousDayContext
    }

    private func repairAppSupportDirectory(root: URL, appSupport: URL) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: appSupport.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            NSLog("Travels app support path was a file; removing it so the data directory can be restored.")
            try fileManager.removeItem(at: appSupport)
        }

        try fileManager.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let legacyStoreURL = root.appendingPathComponent("Travels.sqlite", isDirectory: false)
        let storeURL = appSupport.appendingPathComponent("Travels.sqlite", isDirectory: false)
        if !fileManager.fileExists(atPath: storeURL.path), fileManager.fileExists(atPath: legacyStoreURL.path) {
            try fileManager.moveItem(at: legacyStoreURL, to: storeURL)
            NSLog("Moved legacy parent-level Travels.sqlite into the Travels app support directory.")
        }

#if DEBUG
        let legacyMaintenanceLogURL = root.appendingPathComponent("Maintenance.log", isDirectory: false)
        let maintenanceLogURL = appSupport.appendingPathComponent("Maintenance.log", isDirectory: false)
        if !fileManager.fileExists(atPath: maintenanceLogURL.path), fileManager.fileExists(atPath: legacyMaintenanceLogURL.path) {
            try fileManager.moveItem(at: legacyMaintenanceLogURL, to: maintenanceLogURL)
            NSLog("Moved legacy parent-level Maintenance.log into the Travels app support directory.")
        }
#else
        TravelsStore.removeObsoleteMaintenanceLogs(from: [appSupport, root])
#endif

        let legacyPhotosURL = root.appendingPathComponent("Photos", isDirectory: true)
        let photosURL = appSupport.appendingPathComponent("Photos", isDirectory: true)
        if !fileManager.fileExists(atPath: photosURL.path), fileManager.fileExists(atPath: legacyPhotosURL.path) {
            try fileManager.moveItem(at: legacyPhotosURL, to: photosURL)
            NSLog("Moved legacy parent-level Photos directory into the Travels app support directory.")
        }

        try fileManager.createDirectory(at: photosURL, withIntermediateDirectories: true)
    }

    private func openOrRepairStore(storeURL: URL) throws -> StoreLaunchResult {
        do {
        let store = try TravelsStore(url: storeURL)
        if let outcome = try store.validateAndRepairIfNeeded() {
            return StoreLaunchResult(store: store, repairMessage: outcome.userFacingMessage)
        }
        return StoreLaunchResult(store: store, repairMessage: nil)
    } catch {
        let quarantineDirectory = try TravelsStore.quarantineDatabaseFiles(at: storeURL)
        let store = try TravelsStore(url: storeURL)
        return StoreLaunchResult(
            store: store,
            repairMessage: "Travels found a database problem and rebuilt a fresh database. A backup was saved in \(quarantineDirectory.lastPathComponent)."
        )
    }
}

struct SearchPlaceOptions: Equatable {
    var countries: [String]
    var administrativeAreas: [String]
    var subAdministrativeAreas: [String]
    var localities: [String]
    var bodyOfWaters: [String]

    static let empty = SearchPlaceOptions(
        countries: [],
        administrativeAreas: [],
        subAdministrativeAreas: [],
        localities: [],
        bodyOfWaters: []
    )
}

private extension String {
    func removingPrefix(_ prefix: String) -> String {
        guard hasPrefix(prefix) else {
            return trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return String(dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func diagnosticToken(after marker: String) -> String? {
        guard let markerRange = range(of: marker) else { return nil }
        let remainder = self[markerRange.upperBound...]
        let token = remainder.prefix { character in
            character.isLetter || character.isNumber || character == "_" || character == "-"
        }
        guard !token.isEmpty else { return nil }
        return String(token)
    }

    func diagnosticTextAfterLastColon() -> String? {
        guard let colonIndex = lastIndex(of: ":") else { return nil }
        let text = self[index(after: colonIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    func firstDiagnosticClause() -> String {
        let clause = split { character in
            character == ";" || character.isNewline
        }.first.map(String.init) ?? self
        return clause.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func diagnosticSentence(maxLength: Int = 96, lowercasingFirstLetter: Bool = false) -> String {
        var text = firstDiagnosticClause()
        if lowercasingFirstLetter, let firstCharacter = text.first {
            text = firstCharacter.lowercased() + text.dropFirst()
        }
        if text.count > maxLength {
            let prefixLength = max(0, maxLength - 1)
            text = String(text.prefix(prefixLength)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        guard let lastCharacter = text.last else {
            return "Diagnostic event recorded."
        }
        if ".!?…".contains(lastCharacter) {
            return text
        }
        return text + "."
    }

    func replacingCamelCaseBoundaries() -> String {
        var result = ""
        var previousWasLowercaseOrNumber = false
        for character in self {
            if character.isUppercase, previousWasLowercaseOrNumber {
                result.append(" ")
            }
            result.append(character)
            previousWasLowercaseOrNumber = character.isLowercase || character.isNumber
        }
        return result
    }
}
