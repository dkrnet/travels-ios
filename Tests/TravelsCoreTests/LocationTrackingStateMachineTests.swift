// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
// REQUIREMENTS: Before making non-trivial edits to this file, read requirements.md, README.md, and AGENTS.md.

import Foundation
import XCTest
@testable import TravelsCore

final class LocationTrackingStateMachineTests: XCTestCase {
    private func sample(
        at seconds: TimeInterval,
        latitude: Double = 37.0,
        longitude: Double = -122.0,
        accuracy: Double = 10,
        speed: Double = 0
    ) -> LocationSample {
        LocationSample(
            latitude: latitude,
            longitude: longitude,
            horizontalAccuracy: accuracy,
            speed: speed,
            timestamp: Date(timeIntervalSinceReferenceDate: seconds)
        )
    }

    func testHybridPolicyDefaultsToIdleDetection() {
        let machine = LocationTrackingStateMachine()
        XCTAssertEqual(machine.state, .idleDetection)
        XCTAssertFalse(machine.isHighPrecisionTrackingActive)
    }

    func testTrackingStateKindsIgnoreMaybeStoppedAssociatedValues() {
        let anchor = sample(at: 1)

        XCTAssertEqual(LocationTrackingState.idleDetection.kind, .idleDetection)
        XCTAssertEqual(LocationTrackingState.activeTracking.kind, .activeTracking)
        XCTAssertEqual(
            LocationTrackingState.maybeStopped(anchor: anchor, samples: [anchor]).kind,
            .maybeStopped
        )
    }

    func testTransitionRecordPreservesDiagnosticContext() {
        let timestamp = Date(timeIntervalSinceReferenceDate: 123)
        let record = LocationTrackingTransitionRecord(
            previousState: .idleDetection,
            currentState: .activeTracking,
            timestamp: timestamp,
            reason: "automatic location sample"
        )

        XCTAssertEqual(record.previousState, .idleDetection)
        XCTAssertEqual(record.currentState, .activeTracking)
        XCTAssertEqual(record.timestamp, timestamp)
        XCTAssertEqual(record.reason, "automatic location sample")
    }

    func testAlwaysOnPolicyDefaultsToActiveTracking() {
        let machine = LocationTrackingStateMachine(policy: .alwaysOnHighPrecision)
        XCTAssertEqual(machine.state, .activeTracking)
        XCTAssertTrue(machine.isHighPrecisionTrackingActive)
    }

    func testAlwaysOffPolicyDefaultsToIdleDetection() {
        let machine = LocationTrackingStateMachine(policy: .alwaysOffHighPrecision)
        XCTAssertEqual(machine.state, .idleDetection)
        XCTAssertFalse(machine.isHighPrecisionTrackingActive)
    }

    func testSignificantLocationChangeTransitionsFromIdleToActiveTracking() {
        var machine = LocationTrackingStateMachine()

        let transition = machine.record(sample: sample(at: 1, speed: 3))

        XCTAssertEqual(transition, .enterActiveTracking)
        XCTAssertEqual(machine.state, .activeTracking)
        XCTAssertTrue(machine.isHighPrecisionTrackingActive)
    }

    func testAlwaysOffPolicyDoesNotEnterActiveTrackingForMovementSample() {
        var machine = LocationTrackingStateMachine(policy: .alwaysOffHighPrecision)

        let transition = machine.record(sample: sample(at: 1, speed: 5))

        XCTAssertEqual(transition, .none)
        XCTAssertEqual(machine.state, .idleDetection)
        XCTAssertFalse(machine.isHighPrecisionTrackingActive)
    }

    func testIdleDetectionDoesNotEnterActiveTrackingForStationaryAutomaticSamples() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100,
                maximumStationarySampleGap: 120
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 10, speed: 0))
        let stopTransition = machine.record(sample: sample(at: 75, speed: 0))
        XCTAssertEqual(stopTransition, .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
        XCTAssertFalse(machine.isHighPrecisionTrackingActive)

        let nearFinalExitSample = machine.record(sample: sample(at: 80, latitude: 37.0001, longitude: -122.0001, speed: 0.1))
        XCTAssertEqual(nearFinalExitSample, .none)
        XCTAssertEqual(machine.state, .idleDetection)
        XCTAssertFalse(machine.isHighPrecisionTrackingActive)

        let lateStationarySample = machine.record(sample: sample(at: 85, latitude: 37.0001, longitude: -122.0001, speed: 0.1))
        XCTAssertEqual(lateStationarySample, .none)
        XCTAssertEqual(machine.state, .idleDetection)
        XCTAssertFalse(machine.isHighPrecisionTrackingActive)

        let movementTransition = machine.record(sample: sample(at: 100, latitude: 37.002, longitude: -122.002, speed: -1))
        XCTAssertEqual(movementTransition, .enterActiveTracking)
        XCTAssertEqual(machine.state, .activeTracking)
        XCTAssertTrue(machine.isHighPrecisionTrackingActive)
    }

    func testIdleDetectionMovementQualificationUsesFallbackReferenceWhenSpeedUnavailable() {
        let machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100,
                maximumStationarySampleGap: 120
            )
        )
        let reference = sample(at: 1, accuracy: 15, speed: -1)
        let movement = sample(at: 120, latitude: 37.004, longitude: -122.004, accuracy: 40, speed: -1)

        XCTAssertTrue(machine.idleDetectionSampleIndicatesMovement(movement, fallbackReference: reference))
    }

    func testIdleDetectionRecordsActiveTransitionUsingFallbackReferenceWhenSpeedUnavailable() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100,
                maximumStationarySampleGap: 120
            )
        )
        let reference = sample(at: 1, accuracy: 15, speed: -1)
        let movement = sample(at: 120, latitude: 37.004, longitude: -122.004, accuracy: 40, speed: -1)

        let transition = machine.record(sample: movement, idleFallbackReference: reference)

        XCTAssertEqual(transition, .enterActiveTracking)
        XCTAssertEqual(machine.state, .activeTracking)
    }

    func testIdleDetectionMovementQualificationRejectsFallbackJitter() {
        let machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100,
                maximumStationarySampleGap: 120
            )
        )
        let reference = sample(at: 1, accuracy: 15, speed: -1)
        let jitter = sample(at: 120, latitude: 37.0002, longitude: -122.0002, accuracy: 40, speed: -1)

        XCTAssertFalse(machine.idleDetectionSampleIndicatesMovement(jitter, fallbackReference: reference))
    }

    func testActiveTrackingDoesNotStopAfterOneStationarySample() {
        var machine = LocationTrackingStateMachine()

        _ = machine.record(sample: sample(at: 1, speed: 3))
        let transition = machine.record(sample: sample(at: 61, speed: 0))

        XCTAssertEqual(transition, .none)
        if case .maybeStopped = machine.state {
            return
        }
        XCTFail("Expected a maybe-stopped state after one stationary sample.")
    }

    func testStoppedIntentBeginsPossibleStopFromIdleWithoutChangingMeasuredSpeed() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(stationaryDuration: 60)
        )
        let intentSample = sample(at: 10, speed: 12)

        XCTAssertTrue(machine.beginPossibleStop(at: intentSample))

        guard case .maybeStopped(let anchor, let samples) = machine.state else {
            return XCTFail("Expected a stopped intent to begin maybe-stopped tracking.")
        }
        XCTAssertEqual(intentSample.speed, 12)
        XCTAssertEqual(anchor.speed, -1)
        XCTAssertEqual(samples, [anchor])
        XCTAssertTrue(machine.isHighPrecisionTrackingActive)
    }

    func testStoppedIntentIsIgnoredWhenHighPrecisionIsAlwaysOff() {
        var machine = LocationTrackingStateMachine(policy: .alwaysOffHighPrecision)

        XCTAssertFalse(machine.beginPossibleStop(at: sample(at: 10, speed: 0)))
        XCTAssertEqual(machine.state, .idleDetection)
    }

    func testStoppedIntentWithPoorAccuracyDoesNotBeginPossibleStop() {
        var machine = LocationTrackingStateMachine()

        XCTAssertFalse(machine.beginPossibleStop(at: sample(at: 10, accuracy: 500, speed: 0)))
        XCTAssertEqual(machine.state, .idleDetection)
    }

    func testStoppedIntentConfirmationUsesItsOwnStationaryWindow() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100
            )
        )

        XCTAssertTrue(machine.beginPossibleStop(at: sample(at: 10, speed: 8)))
        let transition = machine.record(sample: sample(at: 75, speed: 0))

        XCTAssertEqual(transition, .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
    }

    func testMovementAfterStoppedIntentCancelsPossibleStop() {
        var machine = LocationTrackingStateMachine()

        XCTAssertTrue(machine.beginPossibleStop(at: sample(at: 10, speed: 0)))
        let transition = machine.record(
            sample: sample(at: 20, latitude: 37.002, longitude: -122.002, speed: 5)
        )

        XCTAssertEqual(transition, .none)
        XCTAssertEqual(machine.state, .activeTracking)
    }

    func testAlwaysOnStoppedIntentTracksPossibleStopWithoutDowngrading() {
        var machine = LocationTrackingStateMachine(
            policy: .alwaysOnHighPrecision,
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100
            )
        )

        XCTAssertTrue(machine.beginPossibleStop(at: sample(at: 10, speed: 0)))
        _ = machine.record(sample: sample(at: 75, speed: 0))

        XCTAssertNotEqual(machine.state, .idleDetection)
        XCTAssertTrue(machine.isHighPrecisionTrackingActive)
    }

    func testActiveTrackingStopsAfterConfiguredStationaryWindowWhenHybridPolicyIsOff() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 10, speed: 0))
        let transition = machine.record(sample: sample(at: 75, speed: 0))

        XCTAssertEqual(transition, .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
    }

    func testPoorAccuracySamplesDoNotTriggerStoppedDetection() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        let transition = machine.record(sample: sample(at: 75, accuracy: 500, speed: 0))

        XCTAssertEqual(transition, .none)
        XCTAssertEqual(machine.state, .activeTracking)
    }

    func testMovementAfterPossibleStopKeepsActiveTrackingRunning() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 10, speed: 0))
        let transition = machine.record(sample: sample(at: 20, latitude: 37.002, longitude: -122.002, speed: 4))

        XCTAssertEqual(transition, .none)
        XCTAssertEqual(machine.state, .activeTracking)
    }

    func testAlwaysOnPolicyDoesNotDowngradeToIdleWhenStationary() {
        var machine = LocationTrackingStateMachine(
            policy: .alwaysOnHighPrecision,
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 10, speed: 0))
        _ = machine.record(sample: sample(at: 75, speed: 0))

        XCTAssertNotEqual(machine.state, .idleDetection)
        XCTAssertTrue(machine.isHighPrecisionTrackingActive)
    }

    func testTurningAlwaysOnOffReturnsToIdleWhenAlreadyStationary() {
        var machine = LocationTrackingStateMachine(
            policy: .alwaysOnHighPrecision,
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 10, speed: 0))
        _ = machine.record(sample: sample(at: 75, speed: 0))

        let transition = machine.update(policy: .hybridAutomatic)

        XCTAssertEqual(transition, .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
        XCTAssertFalse(machine.isHighPrecisionTrackingActive)
    }

    func testTurningAlwaysOnToAlwaysOffReturnsToIdleDetection() {
        var machine = LocationTrackingStateMachine(policy: .alwaysOnHighPrecision)

        let transition = machine.update(policy: .alwaysOffHighPrecision)

        XCTAssertEqual(transition, .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
        XCTAssertFalse(machine.isHighPrecisionTrackingActive)
    }

    func testTurningHybridActiveTrackingToAlwaysOffReturnsToIdleDetection() {
        var machine = LocationTrackingStateMachine()
        _ = machine.record(sample: sample(at: 1, speed: 3))

        let transition = machine.update(policy: .alwaysOffHighPrecision)

        XCTAssertEqual(transition, .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
        XCTAssertFalse(machine.isHighPrecisionTrackingActive)
    }

    func testHighPrecisionStatusReflectsMaybeStoppedState() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 10, speed: 0))

        XCTAssertTrue(machine.isHighPrecisionTrackingActive)
        if case .maybeStopped = machine.state {
            return
        }
        XCTFail("Expected maybe-stopped tracking state.")
    }

    func testInvalidSpeedCanStillContributeToStationaryDetection() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 10, speed: -1))
        let transition = machine.record(sample: sample(at: 75, speed: -1))

        XCTAssertEqual(transition, .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
    }

    func testRepeatedStationarySamplesWithUnavailableSpeedCanStillExitPreciseMode() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 180,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 91, speed: -1))
        _ = machine.record(sample: sample(at: 181, speed: -1))
        let transition = machine.record(sample: sample(at: 271, speed: -1))

        XCTAssertEqual(transition, .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
    }

    func testLargeTimestampGapsDoNotImmediatelyEndPreciseMode() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 60,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100,
                maximumStationarySampleGap: 120
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 10, speed: 0))

        let transition = machine.record(sample: sample(at: 260, speed: 0))

        XCTAssertEqual(transition, .none)
        if case .maybeStopped(_, let samples) = machine.state {
            XCTAssertEqual(samples.count, 1)
            XCTAssertEqual(samples.first?.timestamp, Date(timeIntervalSinceReferenceDate: 260))
        } else {
            XCTFail("Expected the stationary window to reset after a large timestamp gap.")
        }
        XCTAssertTrue(machine.isHighPrecisionTrackingActive)
    }

    func testBoundedSparseStationaryConfirmationEndsPreciseMode() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 300,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100,
                maximumStationarySampleGap: 120
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 10, speed: -1))
        let transition = machine.record(sample: sample(at: 370, speed: -1))

        XCTAssertEqual(transition, .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
    }

    func testMovementAfterSparseStationaryObservationKeepsPreciseModeActive() {
        var machine = LocationTrackingStateMachine(
            thresholds: LocationTrackingThresholds(
                stationaryDuration: 300,
                stationaryRadiusMeters: 50,
                stationarySpeedThreshold: 0.7,
                minimumUsableHorizontalAccuracyMeters: 100,
                maximumStationarySampleGap: 120
            )
        )

        _ = machine.record(sample: sample(at: 1, speed: 3))
        _ = machine.record(sample: sample(at: 10, speed: -1))
        let transition = machine.record(sample: sample(at: 370, latitude: 34.01, speed: 4))

        XCTAssertEqual(transition, .none)
        XCTAssertEqual(machine.state, .activeTracking)
        XCTAssertTrue(machine.isHighPrecisionTrackingActive)
    }

    func testConfirmedSustainedStationaryPeriodForcesHybridStateIdle() {
        var machine = LocationTrackingStateMachine()
        _ = machine.record(sample: sample(at: 1, speed: 3))

        let reference = sample(at: 370, speed: -1)
        let transition = machine.confirmSustainedStationaryPeriod(referenceSample: reference)

        XCTAssertEqual(transition, .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
    }

    func testConfirmedSustainedStationaryPeriodCannotDowngradeAlwaysOnPolicy() {
        var machine = LocationTrackingStateMachine(policy: .alwaysOnHighPrecision)

        let transition = machine.confirmSustainedStationaryPeriod(
            referenceSample: sample(at: 370, speed: -1)
        )

        XCTAssertEqual(transition, .none)
        XCTAssertEqual(machine.state, .activeTracking)
    }

    func testExplicitHybridStartStopAndRestartPreservePolicy() {
        var machine = LocationTrackingStateMachine()
        XCTAssertEqual(machine.resumeActiveTracking(), .enterActiveTracking)
        XCTAssertEqual(machine.resumeActiveTracking(), .none)
        XCTAssertEqual(machine.confirmSustainedStationaryPeriod(referenceSample: nil), .enterIdleDetection)
        XCTAssertEqual(machine.state, .idleDetection)
        XCTAssertEqual(machine.resumeActiveTracking(), .enterActiveTracking)
        XCTAssertEqual(machine.policy, .hybridAutomatic)
    }

    func testResumingMovementAfterFinalExitRestoresActiveState() {
        var machine = LocationTrackingStateMachine()
        _ = machine.confirmSustainedStationaryPeriod(referenceSample: sample(at: 370, speed: 0))

        let transition = machine.resumeActiveTracking()

        XCTAssertEqual(transition, .enterActiveTracking)
        XCTAssertEqual(machine.state, .activeTracking)
        XCTAssertTrue(machine.isHighPrecisionTrackingActive)
    }
}
