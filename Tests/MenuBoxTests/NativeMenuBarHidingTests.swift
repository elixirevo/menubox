// SPDX-License-Identifier: GPL-3.0-only
// MenuBox project-owned code. See LICENSE and TRADEMARKS.md for GPL section 7 terms.

import AppKit
import XCTest
@testable import MenuBox

@MainActor
final class NativeMenuBarHidingTests: XCTestCase {
    private final class MenuBar {
        var applicationsHidden = false
        var markerHidden = false
        var displayCount = 1
        var displayRemovalPending = false
        var unavailableCaptures = 0
        var writes = 0
        var restores = 0
        var checks = 0
        var errors: [String] = []
        var denied = false
        var missingRecords = 0
        var includeSecond = false
        var secondX: CGFloat = 35
        var extensionDenied = false
        var reapplyFailures = 0
        var stageCount = 0
        var markerReveals = 0
        var appliedApplications = Set<String>()
        var temporaryApp: String?
        var onApply: (() -> Void)?
        var restorationStalled = false
        var finishedRestores = 0

        func snapshot() throws -> NativeMenuBarSnapshot {
            checks += 1
            if denied { throw NativeMenuBarSnapshot.Failure.permission }
            if unavailableCaptures > 0 {
                unavailableCaptures -= 1
                throw NativeMenuBarSnapshot.Failure.incomplete
            }
            let own = NativeMenuBarPreferences.ownBundle
            var layout: [(String, String, CGFloat)] = [
                ("left", "left", 10), ("MenuBox.marker", own, 60),
                ("MenuBox.main", own, 100), ("right", "right", 140),
                ("focus", "com.apple.MenuBarAgent", 180)
            ]
            if includeSecond { layout.append(("second", "second", secondX)) }
            let items = layout.filter { id, _, _ in
                !(applicationsHidden && appliedApplications.contains(id) && id != temporaryApp) &&
                    !(markerHidden && id == "MenuBox.marker")
            }.map { id, bundle, x in
                NativeMenuBarSnapshot.Item(id: id, bundle: bundle,
                    frame: CGRect(x: x, y: 0, width: 20, height: 24), identifier: id)
            }
            let bars = (0..<displayCount).map { index -> NativeMenuBarSnapshot.Bar in
                let offset = CGFloat(index * 250)
                return .init(frame: CGRect(x: offset, y: 0, width: 250, height: 24), items: items.map {
                    .init(id: $0.id, bundle: $0.bundle, frame: $0.frame.offsetBy(dx: offset, dy: 0),
                          identifier: $0.identifier)
                })
            }
            return .init(bars: bars, executables: [:])
        }

        func controller(initial: UInt64 = NativeMenuBarHiding.Timing().initial,
                        verification: UInt64 = 1_000_000,
                        retries: [UInt64] = [1_000_000, 2_000_000, 3_000_000]) -> NativeMenuBarHiding {
            let backend = NativeMenuBarHiding.Backend(capture: { _ in try self.snapshot() }, apply: { _, plan in
                if self.missingRecords > 0 {
                    self.missingRecords -= 1
                    throw NativeMenuBarPreferences.Failure.missing("left")
                }
                XCTAssertEqual(plan.applicationKeys, self.includeSecond ? ["left", "second"] : ["left"])
                self.writes += 1
                self.appliedApplications = plan.applicationKeys
                self.applicationsHidden = true
                self.onApply?()
            }, restore: { self.restores += 1; self.applicationsHidden = self.restorationStalled; self.temporaryApp = nil }, reapply: { _, plan in
                if self.reapplyFailures > 0 {
                    self.reapplyFailures -= 1
                    throw NativeMenuBarPreferences.Failure.concurrentChange
                }
                self.writes += 1
                self.appliedApplications = plan.applicationKeys
                self.applicationsHidden = true
                self.temporaryApp = nil
            }, stageExtension: { _, old, new in
                if self.extensionDenied { throw NativeMenuBarPreferences.Failure.shared("second") }
                XCTAssertTrue(old.applicationKeys.isSubset(of: new.applicationKeys))
                self.stageCount += 1
            }, temporarilyReveal: { bundle, _ in self.temporaryApp = bundle }, finishRestore: { self.finishedRestores += 1 }, prepare: {}, log: { message in
                if message == "display removal pending confirmation" { self.displayRemovalPending = true }
            })
            let hiding = NativeMenuBarHiding(backend: backend,
                timing: .init(initial: initial, environment: 2_000_000, verification: verification, retries: retries,
                              displayRemoval: 60_000_000))
            hiding.setMarkerHidden = {
                if !$0 { self.markerReveals += 1 }
                self.markerHidden = $0
            }
            hiding.onChange = { _, error in if let error { self.errors.append(error) } }
            return hiding
        }
    }

    private func eventually(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("State did not settle", file: file, line: line)
    }

    func testTemporaryMonitorLossDoesNotRestoreOrReapply() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        bar.displayCount = 2
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let restores = bar.restores, reveals = bar.markerReveals
        bar.displayCount = 1
        hiding.environmentChanged()
        try await eventually { bar.displayRemovalPending }
        bar.displayCount = 2
        hiding.environmentChanged()
        try await eventually { !hiding.isTransitioning }
        XCTAssertEqual(bar.writes, 1)
        XCTAssertEqual(bar.restores, restores)
        XCTAssertEqual(bar.markerReveals, reveals)
        XCTAssertEqual(hiding.hiddenApplications, ["left"])
        XCTAssertTrue(bar.errors.isEmpty)
    }

    func testPersistentMonitorLossReplansOnce() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        bar.displayCount = 2
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        bar.displayCount = 1
        hiding.environmentChanged()
        try await eventually { bar.displayRemovalPending }
        try await eventually { bar.writes == 2 && hiding.isHidden && !hiding.isTransitioning }
        XCTAssertEqual(bar.finishedRestores, 1)
        XCTAssertTrue(bar.errors.isEmpty)
    }

    func testManualRevealCancelsDisplayConfirmation() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        bar.displayCount = 2
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        bar.displayCount = 1
        hiding.environmentChanged()
        try await eventually { bar.displayRemovalPending }
        XCTAssertTrue(hiding.show())
        try await eventually { !hiding.isRestoring }
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(hiding.wantsHidden)
        XCTAssertFalse(bar.markerHidden)
        XCTAssertEqual(bar.writes, 1)
    }

    func testMissingIconsKeepRecoveryAndMembershipUntilHostAcknowledgesRestore() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        bar.restorationStalled = true
        XCTAssertTrue(hiding.show())
        try await eventually { !hiding.isTransitioning }
        XCTAssertTrue(hiding.isRestoring)
        XCTAssertEqual(hiding.hiddenApplications, ["left"])
        XCTAssertEqual(bar.finishedRestores, 0, "Do not discard the recovery journal on a successful preference write")
        hiding.hide()
        try await eventually { !hiding.isTransitioning }
        XCTAssertEqual(bar.writes, 1, "An empty host must not replace the original section")
        XCTAssertTrue(hiding.isRestoring)
        bar.restorationStalled = false
        bar.applicationsHidden = false
        hiding.environmentChanged()
        try await eventually { hiding.isHidden && !hiding.isTransitioning && !hiding.isRestoring }
        XCTAssertEqual(bar.finishedRestores, 1)
        XCTAssertEqual(bar.writes, 2)
        XCTAssertEqual(hiding.hiddenApplications, ["left"])
    }

    func testSleepDuringRestoreKeepsMembershipAndResumesVerification() async throws {
        let bar = MenuBar(), hiding = bar.controller(verification: 20_000_000)
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        bar.restorationStalled = true
        XCTAssertTrue(hiding.show())
        hiding.suspend()
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(bar.finishedRestores, 0)
        XCTAssertEqual(hiding.hiddenApplications, ["left"])
        bar.restorationStalled = false
        bar.applicationsHidden = false
        hiding.resume()
        try await eventually { !hiding.isRestoring }
        XCTAssertEqual(bar.finishedRestores, 1)
        XCTAssertTrue(hiding.hiddenApplications.isEmpty)
        XCTAssertFalse(hiding.wantsHidden)
    }

    func testReadyLayoutHidesWithoutQuarterSecondDebounce() async {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        let applied = expectation(description: "Apply a ready layout immediately")
        bar.onApply = { applied.fulfill() }
        hiding.hide()
        await fulfillment(of: [applied], timeout: 0.2)
        XCTAssertTrue(bar.markerHidden)
    }

    func testDelayedPreferenceRegistrationRetriesBeforeHiding() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        bar.missingRecords = 2
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        XCTAssertEqual(bar.missingRecords, 0)
        XCTAssertEqual(bar.writes, 1)
        XCTAssertTrue(bar.errors.isEmpty)
    }

    func testRecoveryWaitsForSleepAndAppliedLayoutVerification() async throws {
        let bar = MenuBar(), hiding = bar.controller(verification: 30_000_000)
        defer { hiding.stop() }
        XCTAssertTrue(hiding.canRepairStatusItems)
        hiding.suspend()
        XCTAssertFalse(hiding.canRepairStatusItems)
        hiding.resume()
        hiding.hide()
        try await eventually { hiding.isHidden }
        XCTAssertFalse(hiding.canRepairStatusItems)
        try await eventually { !hiding.isTransitioning }
        XCTAssertTrue(hiding.canRepairStatusItems)
    }

    func testMissingReplicasCanRepairDuringContinuouslyQueuedHiddenChecks() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let restores = bar.restores, reveals = bar.markerReveals, writes = bar.writes
        let checks = bar.checks
        bar.unavailableCaptures = 10_000
        hiding.environmentChanged(reason: "display replica disappeared")
        try await eventually { bar.checks > checks }
        // Periodic inventory/focus events continuously queue another check.
        // There need not be an idle transition between reconciliation loops.
        for _ in 0..<12 {
            hiding.environmentChanged(reason: "status item inventory")
            XCTAssertTrue(hiding.canRepairStatusItems)
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(hiding.isTransitioning)
        XCTAssertTrue(hiding.isHidden)
        XCTAssertTrue(hiding.wantsHidden)
        // Model re-registering only the local hosts, then let verification finish.
        bar.unavailableCaptures = 0
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        XCTAssertEqual(bar.restores, restores)
        XCTAssertEqual(bar.markerReveals, reveals)
        XCTAssertEqual(bar.writes, writes)
        XCTAssertEqual(hiding.hiddenApplications, ["left"])
        XCTAssertTrue(bar.errors.isEmpty)
    }

    func testPendingReplicaRepairStillWaitsForMenuLeaseAndSleep() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let checks = bar.checks
        bar.unavailableCaptures = 10_000
        hiding.environmentChanged()
        try await eventually { bar.checks > checks }
        XCTAssertTrue(hiding.canRepairStatusItems)
        let lease = try hiding.beginTemporaryReveal("left")
        XCTAssertFalse(hiding.canRepairStatusItems)
        hiding.endTemporaryReveal(lease)
        hiding.suspend()
        XCTAssertFalse(hiding.canRepairStatusItems)
        bar.unavailableCaptures = 0
        hiding.resume()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        XCTAssertTrue(hiding.canRepairStatusItems)
    }

    func testMarkerLayoutIsSubmittedAfterWriteWithoutWaitingForHostVerification() async throws {
        let bar = MenuBar(), hiding = bar.controller(verification: 80_000_000)
        defer { hiding.stop() }
        bar.onApply = {
            // Model the host's asynchronous update: writing preferences has
            // succeeded but the old visible tree is still being published.
            bar.applicationsHidden = false
        }
        hiding.hide()
        try await eventually { bar.writes == 1 }
        XCTAssertTrue(bar.markerHidden, "Queue the geometry in the same turn as the visibility request")
        XCTAssertEqual(bar.checks, 1, "AX verification must not gate the marker layout request")
        XCTAssertTrue(hiding.isTransitioning)
        bar.applicationsHidden = true
        try await eventually { !hiding.isTransitioning }
        XCTAssertEqual(bar.writes, 1)
        XCTAssertTrue(bar.errors.isEmpty)
    }

    func testRapidToggleCancelsPendingHideBeforeAnyWrite() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        for _ in 0..<10 {
            hiding.hide()
            XCTAssertTrue(hiding.show())
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(bar.writes, 0)
        XCTAssertFalse(bar.markerHidden)
        XCTAssertFalse(hiding.wantsHidden)
        XCTAssertFalse(hiding.isTransitioning)
    }

    func testImmediateRehideWaitsForRestoredAppsBeforePlanningSection() async throws {
        let bar = MenuBar(), hiding = bar.controller(verification: 80_000_000)
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { bar.writes == 1 }
        XCTAssertTrue(hiding.show())
        hiding.hide()
        // Model the host retaining the hidden AX tree after restore returns.
        bar.applicationsHidden = true
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(bar.writes, 1)
        bar.applicationsHidden = false
        try await eventually { bar.writes == 2 && !hiding.isTransitioning }
        XCTAssertEqual(hiding.hiddenApplications, ["left"])
        XCTAssertTrue(bar.errors.isEmpty)
    }

    func testWakeRestoresHiddenIntentAfterTransientMissingMenuBar() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        hiding.suspend()
        XCTAssertTrue(hiding.wantsHidden)
        XCTAssertTrue(hiding.isHidden)
        XCTAssertTrue(bar.applicationsHidden)
        let restores = bar.restores
        bar.unavailableCaptures = 2
        hiding.resume()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        XCTAssertTrue(bar.markerHidden)
        XCTAssertTrue(bar.applicationsHidden)
        XCTAssertTrue(bar.errors.isEmpty)
        XCTAssertEqual(bar.restores, restores)
        XCTAssertEqual(bar.writes, 1)
    }

    func testSleepDuringInitialTransitionPreservesRequest() async throws {
        let bar = MenuBar(), hiding = bar.controller(initial: 50_000_000)
        defer { hiding.stop() }
        hiding.hide()
        hiding.suspend()
        XCTAssertTrue(hiding.wantsHidden)
        hiding.resume()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        XCTAssertEqual(bar.writes, 1)
    }

    func testExplicitRevealCancelsWakeAndPendingRetries() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        hiding.suspend()
        bar.unavailableCaptures = 20
        hiding.resume()
        XCTAssertTrue(hiding.show())
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertFalse(hiding.wantsHidden)
        XCTAssertFalse(hiding.isHidden)
        XCTAssertFalse(bar.markerHidden)
        XCTAssertEqual(bar.writes, 1)
        bar.unavailableCaptures = 0
        hiding.resume()
        try await eventually { !hiding.isRestoring }
        XCTAssertFalse(hiding.isTransitioning)
    }

    func testExhaustedLayoutRetriesCanRecoverOnNextWake() async throws {
        let bar = MenuBar(), hiding = bar.controller(retries: [1_000_000])
        defer { hiding.stop() }
        bar.unavailableCaptures = 10
        hiding.hide()
        try await eventually { !bar.errors.isEmpty }
        XCTAssertTrue(hiding.wantsHidden)
        XCTAssertFalse(hiding.isTransitioning)
        XCTAssertEqual(bar.writes, 0)
        bar.unavailableCaptures = 0
        hiding.resume()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
    }

    func testFocusVerificationFailureReappliesInsteadOfForgettingIntent() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        bar.applicationsHidden = false
        hiding.verifyAfterFocusChange()
        try await eventually { hiding.isHidden && bar.writes == 2 }
        XCTAssertTrue(hiding.wantsHidden)
        XCTAssertTrue(bar.markerHidden)
    }

    func testEnvironmentChangesWhileReapplyingDoNotDropIntent() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        hiding.environmentChanged()
        hiding.environmentChanged()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        XCTAssertEqual(bar.writes, 1)
    }

    func testDelayedIconRegistrationUpdatesHiddenMembershipWithoutUserReveal() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let restores = bar.restores, markerReveals = bar.markerReveals
        // The launch notification arrives before the app creates its status item.
        hiding.environmentChanged(reason: "application launched")
        try await eventually { !hiding.isTransitioning }
        XCTAssertEqual(hiding.hiddenApplications, ["left"])
        bar.includeSecond = true
        hiding.environmentChanged(reason: "delayed item registration")
        try await eventually { !hiding.isTransitioning && hiding.hiddenApplications.contains("second") }
        XCTAssertTrue(hiding.isHidden)
        XCTAssertTrue(hiding.wantsHidden)
        XCTAssertTrue(bar.markerHidden)
        XCTAssertEqual(bar.writes, 2)
        XCTAssertEqual(bar.stageCount, 1)
        XCTAssertEqual(bar.restores, restores)
        XCTAssertEqual(bar.markerReveals, markerReveals)
        XCTAssertTrue(bar.errors.isEmpty)
    }

    func testNewRightSideAppRemainsVisibleWithoutRestoringOrRewritingHiddenApps() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let restores = bar.restores, reveals = bar.markerReveals
        bar.secondX = 215
        bar.includeSecond = true
        hiding.environmentChanged()
        try await eventually { !hiding.isTransitioning }
        XCTAssertEqual(hiding.hiddenApplications, ["left"])
        XCTAssertEqual(bar.writes, 1)
        XCTAssertEqual(bar.stageCount, 0)
        XCTAssertEqual(bar.restores, restores)
        XCTAssertEqual(bar.markerReveals, reveals)
    }

    func testUnsafeOrAmbiguousNewItemNeverRevealsExistingSection() async throws {
        for x: CGFloat in [35, 105] {
            let bar = MenuBar(), hiding = bar.controller()
            defer { hiding.stop() }
            hiding.hide()
            try await eventually { hiding.isHidden && !hiding.isTransitioning }
            let restores = bar.restores, reveals = bar.markerReveals
            bar.secondX = x
            bar.includeSecond = true
            bar.extensionDenied = true
            hiding.environmentChanged()
            try await eventually { !hiding.isTransitioning }
            XCTAssertEqual(hiding.hiddenApplications, ["left"])
            XCTAssertTrue(hiding.isHidden)
            XCTAssertTrue(hiding.wantsHidden)
            XCTAssertEqual(bar.writes, 1)
            XCTAssertEqual(bar.restores, restores)
            XCTAssertEqual(bar.markerReveals, reveals)
        }
    }

    func testJournaledAdditionRetriesApplyWithoutLosingTheNewTarget() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let restores = bar.restores
        bar.includeSecond = true
        bar.reapplyFailures = 1
        hiding.environmentChanged()
        try await eventually { !hiding.isTransitioning && hiding.hiddenApplications.contains("second") }
        XCTAssertEqual(bar.stageCount, 1)
        XCTAssertEqual(bar.appliedApplications, ["left", "second"])
        XCTAssertEqual(bar.restores, restores)
        XCTAssertTrue(bar.markerHidden)
    }

    func testWakeResetAndNewItemAreReconciledWithoutRestoringAllIcons() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let restores = bar.restores
        bar.includeSecond = true
        bar.applicationsHidden = false
        hiding.environmentChanged()
        try await eventually { !hiding.isTransitioning && hiding.hiddenApplications.contains("second") }
        XCTAssertEqual(bar.restores, restores)
        XCTAssertEqual(bar.stageCount, 1)
        XCTAssertEqual(bar.writes, 3)
    }

    func testPermissionFailureDoesNotCauseRepeatedHidingAttempts() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        bar.denied = true
        hiding.hide()
        try await eventually { !bar.errors.isEmpty }
        XCTAssertFalse(hiding.wantsHidden)
        XCTAssertFalse(hiding.isTransitioning)
        XCTAssertEqual(bar.writes, 0)
        XCTAssertEqual(bar.errors.count, 1)
    }
    func testRepeatedWakeAndEnvironmentEventsNeverRevealEstablishedTransaction() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let restores = bar.restores
        hiding.suspend()
        hiding.suspend()
        bar.unavailableCaptures = 2
        for _ in 0..<5 {
            hiding.resume()
            hiding.environmentChanged()
        }
        try await eventually { !hiding.isTransitioning }
        XCTAssertEqual(bar.restores, restores)
        XCTAssertEqual(bar.writes, 1)
        XCTAssertTrue(bar.applicationsHidden)
        XCTAssertTrue(bar.markerHidden)
    }

    func testSleepAfterWriteBeforeVerificationKeepsAppliedTransaction() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { bar.writes == 1 }
        let restores = bar.restores
        hiding.suspend()
        XCTAssertTrue(bar.applicationsHidden)
        XCTAssertTrue(bar.markerHidden)
        hiding.resume()
        try await eventually { !hiding.isTransitioning }
        XCTAssertEqual(bar.writes, 1)
        XCTAssertEqual(bar.restores, restores)
    }

    func testExhaustedWakeObservationsKeepHiddenSettingsUntilNextEvent() async throws {
        let bar = MenuBar(), hiding = bar.controller(retries: [1_000_000])
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let restores = bar.restores
        hiding.suspend()
        bar.unavailableCaptures = 20
        hiding.resume()
        try await eventually { !hiding.isTransitioning }
        XCTAssertTrue(bar.applicationsHidden)
        XCTAssertTrue(bar.markerHidden)
        XCTAssertEqual(bar.restores, restores)
        bar.unavailableCaptures = 0
        hiding.environmentChanged()
        try await eventually { !hiding.isTransitioning }
        XCTAssertEqual(bar.writes, 1)
    }

    func testWakeReappliesResetFlagsWithoutReveal() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let restores = bar.restores
        hiding.suspend()
        bar.applicationsHidden = false
        hiding.resume()
        try await eventually { !hiding.isTransitioning }
        XCTAssertEqual(bar.writes, 2)
        XCTAssertEqual(bar.restores, restores)
        XCTAssertTrue(bar.applicationsHidden)
    }

    func testTemporaryMenuRevealKeepsOtherAppsMarkerAndHiddenIntent() async throws {
        let bar = MenuBar(); bar.includeSecond = true
        let hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let restores = bar.restores
        let lease = try hiding.beginTemporaryReveal("left")
        XCTAssertTrue(try hiding.temporaryRevealIsReady(lease))
        for _ in 0..<5 { hiding.environmentChanged(); hiding.verifyAfterFocusChange() }
        try await Task.sleep(nanoseconds: 15_000_000)
        XCTAssertEqual(bar.temporaryApp, "left")
        XCTAssertTrue(bar.markerHidden)
        XCTAssertTrue(hiding.wantsHidden)
        XCTAssertEqual(hiding.hiddenApplications, ["left", "second"])
        let bundles = Set(try bar.snapshot().bars.flatMap(\.items).map(\.bundle))
        XCTAssertTrue(bundles.contains("left"))
        XCTAssertFalse(bundles.contains("second"))
        hiding.endTemporaryReveal(lease)
        try await eventually { !hiding.isTransitioning }
        XCTAssertNil(bar.temporaryApp)
        XCTAssertEqual(bar.restores, restores)
        XCTAssertTrue(bar.errors.isEmpty)
    }

    func testExplicitRevealInvalidatesMenuLeaseSoLateCleanupCannotHideAgain() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let lease = try hiding.beginTemporaryReveal("left")
        XCTAssertTrue(hiding.show())
        let writes = bar.writes
        hiding.endTemporaryReveal(lease)
        XCTAssertEqual(bar.writes, writes)
        XCTAssertFalse(hiding.wantsHidden)
        XCTAssertFalse(bar.applicationsHidden)
    }

    func testSleepRehidesTemporaryAppBeforeResumingExistingTransaction() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        let lease = try hiding.beginTemporaryReveal("left")
        hiding.suspend()
        XCTAssertNil(bar.temporaryApp)
        XCTAssertTrue(bar.applicationsHidden)
        XCTAssertTrue(bar.markerHidden)
        let writes = bar.writes
        hiding.endTemporaryReveal(lease)
        hiding.resume()
        try await eventually { !hiding.isTransitioning }
        XCTAssertEqual(bar.writes, writes)
        XCTAssertTrue(hiding.wantsHidden)
    }

    func testMenuLeaseRejectsUnselectedAppAndConcurrentLease() async throws {
        let bar = MenuBar(), hiding = bar.controller()
        defer { hiding.stop() }
        hiding.hide()
        try await eventually { hiding.isHidden && !hiding.isTransitioning }
        XCTAssertThrowsError(try hiding.beginTemporaryReveal("right"))
        let lease = try hiding.beginTemporaryReveal("left")
        XCTAssertThrowsError(try hiding.beginTemporaryReveal("left"))
        hiding.endTemporaryReveal(lease)
    }

}
