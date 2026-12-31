import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private func disk(_ bsd: String,
                  generation: UInt64 = 1,
                  mediaRegistryEntryID: UInt64? = nil) -> SleepRemountTarget {
    SleepRemountTarget(wholeDiskBSD: bsd,
                       physicalGeneration: generation,
                       mediaRegistryEntryID: mediaRegistryEntryID ?? generation)
}

@main
private enum SleepEpisodeCoordinatorTests {
    static func main() {
        testClosedLidRestart()
        testWorkspaceWakeCannotConsumeIOKitOwnedBoundary()
        testWakeMountWaitAndMenuPolicies()
        testSleepEjectTriggerPolicyForEveryCase()
        testSystemSleepTriggerClassification()
        testLidAttributionRequiresARecentPhysicalClose()
        testRepeatedCloseAndRealRecloseEpisodes()
        testAutomaticLibraryAppRelaunchOwnership()
        testAmphetamineLidOpenWithoutWakeSchedulesRemount()
        testSystemSleepDarkWakeWaitsForFullWake()
        testDisplayOnlyScreenWakeStillSchedulesRemount()
        testDisplayAndSystemSleepOverlapWaitsForFullWake()
        testLidOpenInsideSystemSleepWaitsForFullWake()
        testDeferredMountOnLidOpen()
        testWakeWhileClosedDoesNotRemount()
        testOpenBeforeCleanCallbackSchedulesWhenTargetArrives()
        testDuplicateWakeSchedulesOnce()
        testRecloseCancelsScheduledRemountWithoutLosingTargets()
        testRecloseDuringActiveRemountRequeuesCanceledTargets()
        testLateTargetDuringActiveRemountSchedulesFollowUp()
        testLateTargetAfterFinishedRemountStillSchedules()
        testManualTargetWaitsForNextWakeWithoutCancelingCurrentSchedule()
        testManualMountClearsOnlyItsOwnStagedTarget()
        testFailedEjectAndSleepTargetRemountsAtNextWake()
        testPhysicalGenerationRemainsPartOfRemountIdentity()
        testUnknownStaleCompletionCannotInjectTargets()
        testNewEjectInvalidatesStaleWakeRequest()
        testNewEjectDoesNotRescheduleCanceledRemountBeforeWake()
        testNewSystemSleepInvalidatesActiveRemountWithoutLosingTarget()
        testMatchingLidSleepGetsOnlyOneFailedEpisodeRetry()
        testNewCloseGenerationJoinedToActiveWorkRequiresFreshInventory()
        testRepeatedLidJoinPreservesEpisodeForceLedger()
        testCurrentLidRefreshPrefersItsEpisodeForceLedger()
        testPowerBoundaryWaitsForRefreshAndRetriesAtMostOnce()
        testClosedLidReconnectMounts()
        testExternalDesktop()
        testVirtualDisplays()
        testScreenSaverBoundaries()
        testLidSounds()
        testReconnectPartitionsAndReplacement()
        testReconnectCancellationAndWake()
        print("SleepEpisodeCoordinatorTests: PASS")
    }

    private static func testClosedLidRestart() {
        let suite = "com.yongza.diskout.recovery-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let boot = UUID()
        let original = disk("disk5", generation: 9, mediaRegistryEntryID: 720)
        let current = disk("disk5", generation: 1, mediaRegistryEntryID: 720)
        var before = SleepEpisodeCoordinator()
        before.setInitialLidState(closed: true)
        _ = before.recordCleanUnmountTargets([original], operationID: "old", reason: "lid")
        before.stageCleanUnmountTargetsForNextWake([disk("disk7")], operationID: "manual", reason: "manual")
        let record = ClosedLidRemountRecord(bootSession: boot, lidClosed: true, pending: before.pendingTargets)!
        ClosedLidRemountRecord.save(record, in: defaults)
        func read(_ boot: UUID?, _ closed: Bool = true) -> ClosedLidRemountRecord? {
            ClosedLidRemountRecord.read(from: defaults, bootSession: boot, lidClosed: closed)
        }
        expect(read(boot) == record && record.connections.count == 1, "only closed-lid automatic targets persist")
        expect(read(UUID()) == nil && read(nil) == nil && read(boot, false) == nil, "reject reboot, unknown boot and open lid")
        expect(record.matches(current, mountedWholeDisks: []), "accept a fresh DA generation on the same connection")
        expect(!record.matches(current, mountedWholeDisks: ["disk5"]), "already mounted")
        expect(!record.matches(disk("disk5", mediaRegistryEntryID: 721), mountedWholeDisks: []), "reused BSD name")
        expect(!record.matches(disk("disk6", mediaRegistryEntryID: 720), mountedWholeDisks: []), "different disk")
        var after = SleepEpisodeCoordinator()
        after.setInitialLidState(closed: true)
        expect(after.recordCleanUnmountTargets([current], operationID: "new", reason: "restored") == nil,
               "never mount at startup")
        expect(after.wakeDidOccur(source: .system) == nil && after.wakeDidOccur(source: .screen) == nil,
               "never mount on a closed-lid wake")
        let schedule = after.lidDidOpen()!
        expect(after.claimRemount(schedule.token)?.disks == [current], "mount only on actual opening")
        expect(after.claimRemount(schedule.token) == nil, "do not mount twice")
        ClosedLidRemountRecord.save(ClosedLidRemountRecord(bootSession: boot, lidClosed: false,
            pending: [current]), in: defaults)
        expect(defaults.object(forKey: ClosedLidRemountRecord.key) == nil, "clear on lid opening")
        defaults.set(Data([0, 1, 2]), forKey: ClosedLidRemountRecord.key)
        expect(read(boot) == nil, "malformed records cannot authorize a mount")
    }

    private static func testLidSounds() {
        for cue in [LidEjectCue.normal, .forced] {
            expect(cue.rechecked(inventoryUnchanged: false, unmountActive: false, forceClaimed: false) == .failed,
                   "a newly mounted volume invalidates the pending result")
            expect(cue.rechecked(inventoryUnchanged: true, unmountActive: true, forceClaimed: false) == .failed,
                   "an overlapping unmount cancels the completion tone")
            expect(cue.rechecked(inventoryUnchanged: true, unmountActive: false, forceClaimed: true) == .forced,
                   "a late force claim supersedes a normal tone")
        }
        for count in 0...3 {
            for success in 0...count {
                for failed in [false, true] {
                    for forced in [false, true] {
                        for verification in [LidUnmountVerification.clear, .remaining, .unknown] {
                            let cue = LidEjectCue.result(attempted: count, successful: success, failed: failed,
                                confirmedPhysicalTargets: success, forceUsed: forced, verification: verification)
                            if failed || count != success || verification == .unknown {
                                expect(cue == .failed, "uncertainty can never play the success sound")
                            } else if verification == .remaining {
                                expect(cue == .remaining, "a remaining disk overrides success")
                            } else if count == 0 {
                                expect(cue == nil, "no disks, no sound")
                            } else {
                                expect(cue == (forced ? .forced : .normal), "distinguish normal and forced results")
                            }
                        }
                    }
                }
            }
        }
        expect(LidEjectCue.result(attempted: 1, successful: 1, failed: false,
                                 confirmedPhysicalTargets: 0, forceUsed: false, verification: .clear) == .failed,
               "a volume name alone cannot authorize a success tone")
    }

    private static func testScreenSaverBoundaries() {
        let auto = disk("disk5"), manual = disk("disk6")
        for stopBeforeWake in [false, true] {
            var state = SleepEpisodeCoordinator()
            state.stageCleanUnmountTargetsForNextWake([manual], operationID: "m", reason: "manual")
            let generation = state.screenSaverDidStart()!
            expect(state.screenSaverDidStart() == nil, "ignore duplicate saver start")
            expect(state.canSubmitScreenSaverEject(generation), "current generation can submit")
            state.automaticEjectDidStart(operationID: "s", reason: "screenSaver")
            _ = state.recordCleanUnmountTargets([auto], operationID: "s", reason: "screenSaver")
            state.displayDidSleep()
            if stopBeforeWake {
                expect(!state.screenSaverDidStop(), "saver ending in darkness is not a wake")
                expect(state.wakeDidOccur(source: .screenSaverStopped) == nil, "wait for the panel")
            }
            state.displayDidWake()
            var result = state.wakeDidOccur(source: .screen)
            if !stopBeforeWake {
                expect(result == nil, "screen wake must wait while the saver still runs")
                expect(state.screenSaverDidStop(), "saver stopped on awake panel")
                result = state.wakeDidOccur(source: .screenSaverStopped)
            }
            expect(!state.canSubmitScreenSaverEject(generation), "reject late submission")
            expect(result.flatMap { state.claimRemount($0.token) }?.disks == [auto, manual],
                   "real display wake remounts both eligible targets once")
            expect(!state.screenSaverDidStop(), "duplicate saver stop is inert")
        }
        var state = SleepEpisodeCoordinator()
        state.stageCleanUnmountTargetsForNextWake([manual], operationID: "m", reason: "manual")
        let first = state.screenSaverDidStart()!
        expect(state.screenSaverDidStop(), "saver ends independently")
        expect(state.wakeDidOccur(source: .screenSaverStopped) == nil, "wait for the late unmount")
        let late = state.recordCleanUnmountTargets([auto], operationID: "s", reason: "screenSaverLateClean")!
        expect(state.nextWakeTargets == [manual], "a saver does not undo a manual eject")
        state.displayDidSleep()
        expect(state.claimRemount(late.token) == nil, "stop then screen-off invalidates a queued timer")
        state.displayDidWake()
        let schedule = state.wakeDidOccur(source: .screen)!
        let second = state.screenSaverDidStart()!
        expect(second != first && !state.canSubmitScreenSaverEject(first), "restart rejects old authorization")
        expect(state.claimRemount(schedule.token) == nil, "saver restart cancels pending remount")
        state.systemSleepDidStart()
        expect(!state.canSubmitScreenSaverEject(second), "power boundary takes priority")
        _ = state.screenSaverDidStop()
        expect(state.wakeDidOccur(source: .screenSaverStopped) == nil, "no remount during system sleep")
        let wake = state.wakeDidOccur(source: .system)!
        expect(state.claimRemount(wake.token)?.disks == [manual, auto], "system wake preserves both targets")
        _ = state.lidDidClose()
        expect(state.screenSaverDidStart() == nil, "closed lid owns the boundary")

        var delayed = SleepEpisodeCoordinator()
        _ = delayed.screenSaverDidStart()
        _ = delayed.screenSaverDidStop()
        _ = delayed.wakeDidOccur(source: .screenSaverStopped)
        let dark = delayed.displayDidSleep()
        expect(delayed.reserveDisplayRefresh(dark) && !delayed.reserveDisplayRefresh(dark), "coalesce overlapping display sleep")
        expect(delayed.recordCleanUnmountTargets([auto], operationID: "late", reason: "late") == nil,
               "a late callback must not reopen a disk after saver stop followed by screen off")
        delayed.displayDidWake()
        expect(!delayed.consumeDisplayRefresh(dark), "wake cancels queued display work")
        let firstWake = delayed.wakeDidOccur(source: .screen)!
        let claimed = delayed.claimRemount(firstWake.token)!
        _ = delayed.screenSaverDidStart()
        _ = delayed.screenSaverDidStop()
        _ = delayed.wakeDidOccur(source: .screenSaverStopped)
        let nextDark = delayed.displayDidSleep()
        expect(!delayed.isRemountAllowed(claimed.token), "dark panel invalidates claimed remount")
        expect(delayed.finishRemount(claimed.token, canceledDisks: [auto]) == nil, "retain canceled work")
        expect(delayed.reserveDisplayRefresh(nextDark) && !delayed.consumeDisplayRefresh(dark)
            && delayed.consumeDisplayRefresh(nextDark) && !delayed.consumeDisplayRefresh(nextDark),
               "only the current display transition gets one refresh")
        delayed.displayDidWake()
        let final = delayed.wakeDidOccur(source: .screen)!
        expect(delayed.claimRemount(final.token)?.disks == [auto], "recover late disk on next real screen wake")
    }

    private static func testExternalDesktop() {
        let open = LidDiskMode.open, desktop = LidDiskMode.externalDesktop
        for bit in [false, true] {
            expect(open.updating(closed: true, causesSleep: bit, external: (true, true)) == desktop,
                   "active external display keeps disks usable regardless of the order of lid and power signals")
            expect(open.updating(closed: true, causesSleep: bit, external: (false, false)) == .closedForSleep,
                   "ordinary lid close keeps its eject policy")
        }
        expect(desktop.updating(closed: true, causesSleep: true, external: (true, false)) == desktop,
               "display sleep on the same dock is not a second lid close")
        expect(desktop.updating(closed: true, causesSleep: false, external: nil) == desktop,
               "an unavailable display list cannot eject an active desktop")
        expect(open.updating(closed: true, causesSleep: true, external: (true, false)) == .closedForSleep,
               "an inactive external screen alone does not start an external desktop")
        expect(desktop.updating(closed: true, causesSleep: false, external: (false, false)) == .closedForSleep,
               "undocking with the lid closed restores lid protection")
        expect(desktop.updating(closed: false, causesSleep: false, external: (true, true)) == .open,
               "physical open exits desktop mode")
    }

    private static func testVirtualDisplays() {
        let builtIn = LidDisplay(builtIn: true, virtual: false, active: true, mirrored: false, asleep: false)
        let remote = LidDisplay(builtIn: false, virtual: true, active: true, mirrored: false, asleep: false)
        let sleepingRemote = LidDisplay(builtIn: false, virtual: true, active: false, mirrored: true, asleep: true)
        let monitor = LidDisplay(builtIn: false, virtual: false, active: true, mirrored: false, asleep: false)
        let mirror = LidDisplay(builtIn: false, virtual: false, active: false, mirrored: true, asleep: false)
        let dark = LidDisplay(builtIn: false, virtual: false, active: false, mirrored: false, asleep: true)
        let unknown = LidDisplay(builtIn: false, virtual: nil, active: true, mirrored: false, asleep: false)
        for list in [[], [builtIn], [remote], [sleepingRemote], [builtIn, remote, sleepingRemote]] {
            let state = LidDisplay.externalStatus(list)
            expect(!state.online && !state.active, "virtual and built-in screens cannot stand in for a dock")
            for previous in [LidDiskMode.open, .closedForSleep, .externalDesktop] {
                for bit in [true, false] {
                    expect(previous.updating(closed: true, causesSleep: bit, external: state) == .closedForSleep,
                           "virtual screen cannot put a closed laptop into external desktop mode")
                }
            }
        }
        for list in [[remote, monitor], [monitor, remote], [mirror, remote], [unknown]] {
            let state = LidDisplay.externalStatus(list)
            expect(state.online && state.active, "physical screens, mirrors and missing metadata preserve the old rule")
            expect(LidDiskMode.closedForSleep.updating(closed: true, causesSleep: true, external: state) == .externalDesktop,
                   "connected hardware resumes external desktop mode")
            expect(LidDiskMode.externalDesktop.updating(closed: false, causesSleep: false, external: state) == .open,
                   "physical lid open takes precedence")
        }
        let state = LidDisplay.externalStatus([remote, dark])
        expect(state.online && !state.active, "virtual display cannot make a sleeping physical monitor active")
        expect(LidDiskMode.externalDesktop.updating(closed: true, causesSleep: true, external: state) == .externalDesktop,
               "a dark dock that remains attached retains its mode")
    }

    private static func testClosedLidReconnectMounts() {
        var reconnects = LidReconnectCoordinator()
        let original = disk("disk5", generation: 7, mediaRegistryEntryID: 70)
        expect(!reconnects.observeMountedVolume("disk5s1", target: original,
                                               closedLidGeneration: nil, enabled: true),
               "open-lid mount is remembered without ejecting")
        expect(!reconnects.observeMountedVolume("disk5s1", target: original,
                                               closedLidGeneration: 1, enabled: true),
               "same connected volume must not be re-ejected by a description or manual remount")
        let replugged = disk("disk5", generation: 8, mediaRegistryEntryID: 80)
        expect(reconnects.observeMountedVolume("disk5s1", target: replugged,
                                              closedLidGeneration: 1, enabled: true),
               "replug with the lid still closed must schedule an eject")
        expect(!reconnects.observeMountedVolume("disk5s1", target: replugged,
                                               closedLidGeneration: 1, enabled: true),
               "duplicate DA mount descriptions must not create multiple jobs")
        let batch = reconnects.takeBatch(closedLidGeneration: 1, enabled: true)
        expect(batch?.targets == [replugged], "only the new physical connection is selected")
        expect(!reconnects.hasPending, "claiming drains the queue without a retry loop")
        expect(!reconnects.observeMountedVolume("disk6s1", target: disk("disk6"),
                                               closedLidGeneration: 1, enabled: false),
               "disabled lid setting never queues a newly mounted disk")
        let connectedUnmounted = disk("disk7", generation: 30)
        reconnects.observeConnection(connectedUnmounted, closedLidGeneration: nil, enabled: true)
        expect(!reconnects.observeMountedVolume("disk7s1", target: connectedUnmounted,
                                               closedLidGeneration: 1, enabled: true),
               "manual first mount of a previously connected unmounted disk is preserved")
        let delayed = disk("disk8", generation: 31)
        reconnects.observeConnection(delayed, closedLidGeneration: 1, enabled: true)
        expect(reconnects.observeMountedVolume("disk8s1", target: delayed,
                                              closedLidGeneration: 1, enabled: true),
               "connection while closed remains eligible when its volume appears later")
    }

    private static func testReconnectPartitionsAndReplacement() {
        var reconnects = LidReconnectCoordinator()
        let a = disk("disk5", generation: 10)
        let b = disk("disk6", generation: 11)
        for volume in ["disk5s1", "disk5s2"] {
            reconnects.observeMountedVolume(volume, target: a, closedLidGeneration: 3, enabled: true)
        }
        reconnects.observeMountedVolume("disk6s1", target: b, closedLidGeneration: 3, enabled: true)
        expect(reconnects.takeBatch(closedLidGeneration: 3, enabled: true)?.targets == [a, b],
               "partition bursts collapse to one request per physical connection")
        expect(reconnects.observeMountedVolume("disk5s3", target: a,
                                              closedLidGeneration: 3, enabled: true),
               "a late first-mounted sibling requires a fresh protected snapshot")
        let replacement = disk("disk5", generation: 12)
        reconnects.observeMountedVolume("disk5s1", target: replacement,
                                        closedLidGeneration: 3, enabled: true)
        expect(reconnects.takeBatch(closedLidGeneration: 3, enabled: true)?.targets == [replacement],
               "BSD reuse replaces queued identity, never carries the old target forward")
    }

    private static func testReconnectCancellationAndWake() {
        let target = disk("disk5", generation: 20)
        let batch = LidReconnectBatch(lidGeneration: 4, targets: [target])
        expect(batch.isCurrent(closedLidGeneration: 4, enabled: true), "same closed episode may submit")
        expect(!batch.isCurrent(closedLidGeneration: nil, enabled: true), "opening cancels submission")
        expect(!batch.isCurrent(closedLidGeneration: 5, enabled: true), "reclose rejects old queued work")
        expect(!batch.isCurrent(closedLidGeneration: 4, enabled: false), "toggle off cancels submission")
        for current: UInt64? in [nil, 5] {
            var reconnects = LidReconnectCoordinator()
            reconnects.observeMountedVolume("disk5s1", target: target, closedLidGeneration: 4, enabled: true)
            expect(reconnects.takeBatch(closedLidGeneration: current, enabled: true) == nil,
                   "delayed main-queue mount event cannot survive its lid episode")
        }
        var reconnects = LidReconnectCoordinator()
        reconnects.observeMountedVolume("disk5s1", target: target, closedLidGeneration: 4, enabled: true)
        expect(reconnects.takeBatch(closedLidGeneration: 4, enabled: false) == nil,
               "disabled drain discards queued work")
        var wake = SleepEpisodeCoordinator()
        _ = wake.lidDidClose()
        wake.systemSleepDidStart()
        wake.automaticEjectDidStart(operationID: "reconnect", reason: "closedLidReconnect")
        expect(wake.recordCleanUnmountTargets([target], operationID: "reconnect",
                                               reason: "closedLidReconnect") == nil,
               "clean reconnect eject remains unmounted while lid is closed")
        expect(wake.wakeDidOccur(source: .screen) == nil, "DarkWake must not remount reconnect targets")
        expect(wake.lidDidOpen() == nil, "lid open during system sleep waits for full wake")
        expect(wake.wakeDidOccur(source: .system) != nil, "full wake restores clean reconnect targets")
    }

    private static func testWorkspaceWakeCannotConsumeIOKitOwnedBoundary() {
        expect(!SystemWakeBoundarySourcePolicy.workspaceOwnsBoundary(
            powerObserverIsActive: true
        ), "a late NSWorkspace wake must not consume a newer IOKit-owned sleep cycle")
        expect(SystemWakeBoundarySourcePolicy.workspaceOwnsBoundary(
            powerObserverIsActive: false
        ), "NSWorkspace must retain wake ownership when IOKit registration is unavailable")
    }

    private static func testWakeMountWaitAndMenuPolicies() {
        expect(WakeMountWaitPolicy.action(for: .callbackSuccess) == .success,
               "an explicit clean mount callback must complete the remount")
        expect(WakeMountWaitPolicy.action(for: .callbackFailure) == .retryFailure,
               "an explicit mount failure may enter the existing bounded retry flow")
        expect(WakeMountWaitPolicy.action(for: .unavailable) == .retryFailure,
               "an unavailable request may retry only after the next identity check")
        expect(WakeMountWaitPolicy.action(for: .identityChangedBeforeCallback) == .userDisconnected,
               "a changed physical identity must be handled as user disconnect")
        expect(WakeMountWaitPolicy.action(for: .timedOutPending) == .awaitTerminalSilently,
               "a live DA request whose waiter timed out must not become a failure alert")
        expect(WakeMenuPresentationPolicy.shouldExposeUnmountedDisk(
            systemSleepAwaitingWake: false,
            physicalMediaPresent: true
        ), "ordinary awake menus must keep the mountable-disk recovery section")
        expect(!WakeMenuPresentationPolicy.shouldExposeUnmountedDisk(
            systemSleepAwaitingWake: true,
            physicalMediaPresent: true
        ), "DarkWake menus must not expose a stale pre-sleep IOMedia object")
        expect(!WakeMenuPresentationPolicy.shouldExposeUnmountedDisk(
            systemSleepAwaitingWake: false,
            physicalMediaPresent: false
        ), "a DA row whose physical IOMedia disappeared must not remain mountable")
        expect(WakeMenuPresentationPolicy.physicalMediaMatches(
            expectedRegistryEntryID: 41,
            actualRegistryEntryID: 41
        ), "the exact cached IOMedia identity must remain mountable")
        expect(!WakeMenuPresentationPolicy.physicalMediaMatches(
            expectedRegistryEntryID: 41,
            actualRegistryEntryID: 42
        ), "a replacement media that reused diskN must not inherit the stale row")
        expect(WakeMenuPresentationPolicy.physicalMediaMatches(
            expectedRegistryEntryID: nil,
            actualRegistryEntryID: 42
        ), "a cold-start diskutil row may use a live IOMedia without a captured identity")
        expect(!WakeMenuPresentationPolicy.physicalMediaMatches(
            expectedRegistryEntryID: nil,
            actualRegistryEntryID: nil
        ), "an absent live IOMedia must never be shown as mountable")
    }

    private static func testSleepEjectTriggerPolicyForEveryCase() {
        let cases: [(trigger: SleepEjectTrigger,
                     participatesInEjectFlow: Bool,
                     force: Bool,
                     label: String,
                     display: Bool,
                     system: Bool)] = [
            (.lidClose, true, true, "lidClose", false, true),
            (.systemForced, true, false, "systemForced", false, true),
            (.systemIdle, true, false, "systemIdle", false, true),
            (.displaySleep, true, false, "displaySleep", true, false),
            (.screenSaver(1), true, false, "screenSaver", false, false),
            (.ejectAndSleep, true, true, "ejectAndSleep", false, false),
            (.powerOff, true, false, "powerOff", false, false),
            (.unknownSystemSleep, true, false, "unknownSystemSleep", false, true),
        ]

        for item in cases {
            expect(item.trigger.participatesInEjectFlow == item.participatesInEjectFlow,
                   "\(item.label) participation must match the established eject-flow policy")
            for lid in [false, true] {
                for consent in [false, true] {
                    let allowed = item.force && ((item.trigger == .lidClose && lid)
                        || (item.trigger == .ejectAndSleep && consent))
                    expect(item.trigger.effectiveForceFallback(lidEnabled: lid, confirmedManualRetry: consent) == allowed,
                           "\(item.label) must honor only the relevant authorization")
                }
            }
            expect(item.trigger.logLabel == item.label,
                   "\(item.label) must have a stable log label")
            expect(item.trigger.isDisplaySleep == item.display,
                   "\(item.label) display-sleep classification must be exact")
            expect(item.trigger.isSystemSleep == item.system,
                   "\(item.label) system-sleep classification must be exact")
        }

        expect(Set(cases.map { $0.trigger.logLabel }).count == cases.count,
               "every trigger must have a unique log label")
    }

    private static func testSystemSleepTriggerClassification() {
        expect(SleepEjectTrigger.systemSleep(isIdle: true, lidAttributed: false) == .systemIdle,
               "CanSystemSleep-origin sleep must remain idle and normal-only")
        expect(SleepEjectTrigger.systemSleep(isIdle: false, lidAttributed: false) == .systemForced,
               "WillSleep without an idle candidate must remain forced")
        expect(SleepEjectTrigger.systemSleep(isIdle: nil, lidAttributed: false) == .unknownSystemSleep,
               "an unclassified fallback must fail closed")
        expect(SleepEjectTrigger.systemSleep(isIdle: true, lidAttributed: true) == .lidClose,
               "a lid-attributed boundary must override an idle candidate")
        expect(SleepEjectTrigger.systemSleep(isIdle: false, lidAttributed: true) == .lidClose,
               "a lid-attributed forced boundary must use the lid policy")
        expect(SleepEjectTrigger.systemSleep(isIdle: nil, lidAttributed: true) == .lidClose,
               "a fallback boundary with positive lid attribution must use the lid policy")
    }

    private static func testLidAttributionRequiresARecentPhysicalClose() {
        let close: UInt64 = 1_000
        let window: UInt64 = 15_000
        let first = SleepLidAttributionPolicy.updatedCloseTimestamp(
            previousNanoseconds: nil,
            observedAtNanoseconds: close,
            isNewPhysicalClose: true
        )
        let duplicate = SleepLidAttributionPolicy.updatedCloseTimestamp(
            previousNanoseconds: first,
            observedAtNanoseconds: close + 10_000,
            isNewPhysicalClose: false
        )

        expect(first == close,
               "a new physical close must establish the attribution timestamp")
        expect(duplicate == close,
               "a repeated closed notification must not make an old lid edge recent again")

        expect(
            SleepLidAttributionPolicy.isRecentClose(
                closedAtNanoseconds: close,
                nowNanoseconds: close + window - 1,
                windowNanoseconds: window
            ),
            "a WillSleep inside the close window must retain lid ownership"
        )
        expect(
            !SleepLidAttributionPolicy.isRecentClose(
                closedAtNanoseconds: close,
                nowNanoseconds: close + window,
                windowNanoseconds: window
            ),
            "a lid that merely remains closed must not capture an outside active sleep"
        )
        expect(
            !SleepLidAttributionPolicy.isRecentClose(
                closedAtNanoseconds: nil,
                nowNanoseconds: close,
                windowNanoseconds: window
            ),
            "missing physical close evidence must pass through as non-lid"
        )
        expect(
            !SleepLidAttributionPolicy.isRecentClose(
                closedAtNanoseconds: close + 1,
                nowNanoseconds: close,
                windowNanoseconds: window
            ),
            "a synthetic backward monotonic clock must not create lid ownership"
        )
    }

    private static func testRepeatedCloseAndRealRecloseEpisodes() {
        var state = SleepEpisodeCoordinator()
        let first = state.lidDidClose()
        let duplicate = state.lidDidClose()
        _ = state.lidDidOpen()
        let second = state.lidDidClose()

        expect(first.isNewEpisode, "first close must create an episode")
        expect(!duplicate.isNewEpisode && duplicate.generation == first.generation,
               "repeated closed notification must join the same episode")
        expect(second.isNewEpisode && second.generation != first.generation,
               "open then close must create a new episode even within ten seconds")
    }

    private static func testAutomaticLibraryAppRelaunchOwnership() {
        var state = SleepEpisodeCoordinator()
        expect(!state.hasAutomaticLibraryAppRelaunchOwner,
               "an idle coordinator must not retain the shared library-app ledger")

        _ = state.lidDidClose()
        expect(!state.hasAutomaticLibraryAppRelaunchOwner,
               "a closed lid alone must not claim ownership when auto eject did not start")
        state.lidEjectDidStart()
        expect(state.hasAutomaticLibraryAppRelaunchOwner,
               "a started lid eject must retain relaunch ownership until lid open")

        state.displayEjectDidStart()
        _ = state.lidDidOpen()
        expect(state.hasAutomaticLibraryAppRelaunchOwner,
               "opening the lid must not drain an overlapping display-sleep owner")
        state.displayDidWake()
        expect(!state.hasAutomaticLibraryAppRelaunchOwner,
               "the final matching wake must release an empty automatic episode")

        let schedule = state.recordCleanUnmountTargets([disk("disk-owner")],
                                                        operationID: "owner",
                                                        reason: "displaySleep")!
        expect(state.hasAutomaticLibraryAppRelaunchOwner,
               "a pending clean target must retain ownership after the wake edge")
        let work = state.claimRemount(schedule.token)!
        expect(state.hasAutomaticLibraryAppRelaunchOwner,
               "an active remount must retain ownership after targets are claimed")
        _ = state.finishRemount(work.token, canceledDisks: [])
        expect(!state.hasAutomaticLibraryAppRelaunchOwner,
               "completed remount work must release automatic ownership")
    }

    private static func testAmphetamineLidOpenWithoutWakeSchedulesRemount() {
        var state = SleepEpisodeCoordinator()
        _ = state.lidDidClose()
        expect(state.recordCleanUnmountTargets([disk("disk7")], operationID: "op", reason: "clamshell") == nil,
               "closed lid must retain targets without remounting")
        let schedule = state.lidDidOpen()
        expect(schedule != nil, "lid open alone must schedule remount when no didWake is emitted")
        let work = schedule.flatMap { state.claimRemount($0.token) }
        expect(work?.disks == [disk("disk7")], "lid-open work must contain the clean target")
    }

    private static func testSystemSleepDarkWakeWaitsForFullWake() {
        var state = SleepEpisodeCoordinator()
        state.systemSleepDidStart()
        expect(state.systemSleepAwaitingWake,
               "system will-sleep must close the remount boundary")
        expect(state.recordCleanUnmountTargets([disk("disk-system")],
                                               operationID: "system",
                                               reason: "powerSleep") == nil,
               "a clean system-sleep target must remain pending before full wake")
        expect(state.wakeDidOccur(source: .screen) == nil,
               "DarkWake screen notification must not consume a system-sleep target")
        expect(state.pendingTargets == [disk("disk-system")],
               "the suppressed screen wake must preserve the exact target")

        let schedule = state.wakeDidOccur(source: .system)
        expect(schedule != nil,
               "the ordered full-system wake must schedule the preserved target")
        expect(!state.systemSleepAwaitingWake,
               "full wake must reopen the system remount boundary")
        expect(state.wakeDidOccur(source: .system) == nil,
               "a duplicate full-wake notification must not create another schedule")
        expect(schedule.flatMap { state.claimRemount($0.token) }?.disks == [disk("disk-system")],
               "full wake must claim exactly the pre-sleep physical target")
    }

    private static func testDisplayOnlyScreenWakeStillSchedulesRemount() {
        var state = SleepEpisodeCoordinator()
        state.displayEjectDidStart()
        _ = state.recordCleanUnmountTargets([disk("disk-display")],
                                            operationID: "display",
                                            reason: "displaySleep")
        state.displayDidWake()
        let schedule = state.wakeDidOccur(source: .screen)
        expect(schedule != nil,
               "a display-only sleep must continue to remount on screen wake")
        expect(schedule.flatMap { state.claimRemount($0.token) }?.disks == [disk("disk-display")],
               "screen wake must claim the display-only target")
    }

    private static func testDisplayAndSystemSleepOverlapWaitsForFullWake() {
        var state = SleepEpisodeCoordinator()
        state.displayEjectDidStart()
        state.systemSleepDidStart()
        _ = state.recordCleanUnmountTargets([disk("disk-overlap")],
                                            operationID: "overlap",
                                            reason: "powerSleep")
        state.displayDidWake()
        expect(state.wakeDidOccur(source: .screen) == nil,
               "display wake inside a system-sleep episode must remain DarkWake")
        expect(state.wakeDidOccur(source: .system) != nil,
               "the overlapping episode must become eligible at full-system wake")
    }

    private static func testLidOpenInsideSystemSleepWaitsForFullWake() {
        var state = SleepEpisodeCoordinator()
        _ = state.lidDidClose()
        state.systemSleepDidStart()
        _ = state.recordCleanUnmountTargets([disk("disk-lid-system")],
                                            operationID: "lid-system",
                                            reason: "clamshell")
        expect(state.lidDidOpen() == nil,
               "lid open before the ordered powered-on edge must not mount during DarkWake")
        expect(state.wakeDidOccur(source: .system) != nil,
               "full wake after lid open must schedule the retained target")
    }

    private static func testDeferredMountOnLidOpen() {
        var state = SleepEpisodeCoordinator()
        let target = SleepRemountTarget(wholeDiskBSD: "disk7", physicalGeneration: 2, mediaRegistryEntryID: 19)
        let generation = state.lidDidClose().generation
        expect(!state.deferReconnectMount(target, connectedDuring: nil, enabled: true), "existing connection")
        expect(!state.deferReconnectMount(target, connectedDuring: generation, enabled: false), "setting off")
        expect(state.deferReconnectMount(target, connectedDuring: generation, enabled: true), "new connection")
        expect(state.deferReconnectMount(target, connectedDuring: generation, enabled: true), "duplicate request")
        expect(state.wakeDidOccur(source: .screen) == nil, "screen wake while closed")
        let schedule = state.lidDidOpen()!
        expect(!state.deferReconnectMount(target, connectedDuring: generation, enabled: true), "open lid")
        expect(state.claimRemount(schedule.token)?.disks == [target], "restore exact target once")
        _ = state.lidDidClose()
        expect(!state.deferReconnectMount(target, connectedDuring: generation, enabled: true), "stale lid episode")
    }

    private static func testWakeWhileClosedDoesNotRemount() {
        var state = SleepEpisodeCoordinator()
        _ = state.lidDidClose()
        _ = state.recordCleanUnmountTargets([disk("disk2")], operationID: "op", reason: "clamshell")
        expect(state.wakeDidOccur() == nil, "dark wake while lid is closed must not mount")
        expect(state.pendingTargets == [disk("disk2")], "suppressed dark wake must retain target")
    }

    private static func testOpenBeforeCleanCallbackSchedulesWhenTargetArrives() {
        var state = SleepEpisodeCoordinator()
        _ = state.lidDidClose()
        expect(state.lidDidOpen() == nil, "open before callback has no target yet")
        let schedule = state.recordCleanUnmountTargets([disk("disk10")], operationID: "late", reason: "clamshell")
        expect(schedule != nil, "late clean callback after open must schedule remount")
    }

    private static func testDuplicateWakeSchedulesOnce() {
        var state = SleepEpisodeCoordinator()
        _ = state.recordCleanUnmountTargets([disk("disk4")], operationID: "display", reason: "displaySleep")
        let first = state.wakeDidOccur(source: .screen)
        let second = state.wakeDidOccur(source: .system)
        expect(first != nil && second == nil, "didWake and screensDidWake must share one scheduled token")
    }

    private static func testRecloseCancelsScheduledRemountWithoutLosingTargets() {
        var state = SleepEpisodeCoordinator()
        _ = state.recordCleanUnmountTargets([disk("disk8")], operationID: "op", reason: "sleep")
        let scheduled = state.wakeDidOccur()!
        _ = state.lidDidClose()
        expect(state.claimRemount(scheduled.token) == nil, "stale timer must be rejected after re-close")
        expect(state.pendingTargets == [disk("disk8")], "cancelled scheduled work must retain targets")
    }

    private static func testRecloseDuringActiveRemountRequeuesCanceledTargets() {
        var state = SleepEpisodeCoordinator()
        _ = state.recordCleanUnmountTargets([disk("disk1"), disk("disk3")], operationID: "op", reason: "sleep")
        let schedule = state.wakeDidOccur()!
        let work = state.claimRemount(schedule.token)!
        _ = state.lidDidClose()
        expect(!state.isRemountAllowed(work.token), "active token must become invalid when lid closes")
        expect(state.finishRemount(work.token, canceledDisks: [disk("disk3")]) == nil,
               "canceled disk must stay pending while closed")
        expect(state.pendingTargets == [disk("disk3")], "only canceled work must be requeued")
        expect(state.lidDidOpen() != nil, "next lid open must reschedule the requeued disk")
    }

    private static func testLateTargetDuringActiveRemountSchedulesFollowUp() {
        var state = SleepEpisodeCoordinator()
        _ = state.recordCleanUnmountTargets([disk("diskA")], operationID: "op", reason: "clamshell")
        let first = state.wakeDidOccur()!
        let work = state.claimRemount(first.token)!

        expect(state.recordCleanUnmountTargets([disk("diskB")], operationID: "op", reason: "clamshell") == nil,
               "a second clean target must wait while the first remount is active")
        let followUp = state.finishRemount(work.token, canceledDisks: [])
        expect(followUp != nil, "finishing the active remount must schedule the late clean target")
        let secondWork = followUp.flatMap { state.claimRemount($0.token) }
        expect(secondWork?.disks == [disk("diskB")], "follow-up work must contain only the late target")
    }

    private static func testLateTargetAfterFinishedRemountStillSchedules() {
        var state = SleepEpisodeCoordinator()
        _ = state.recordCleanUnmountTargets([disk("diskA")], operationID: "op", reason: "clamshell")
        let first = state.wakeDidOccur()!
        let work = state.claimRemount(first.token)!
        expect(state.finishRemount(work.token, canceledDisks: []) == nil,
               "a completed batch with no pending target needs no immediate follow-up")

        let late = state.recordCleanUnmountTargets([disk("diskB")], operationID: "op", reason: "clamshell")
        expect(late != nil, "a clean target arriving after the prior worker finished must still schedule")
        let lateWork = late.flatMap { state.claimRemount($0.token) }
        expect(lateWork?.disks == [disk("diskB")], "post-finish late callback must not be stranded")
    }

    private static func testManualTargetWaitsForNextWakeWithoutCancelingCurrentSchedule() {
        var coordinator = SleepEpisodeCoordinator()
        let automatic = disk("disk30", generation: 1)
        let manual = disk("disk31", generation: 2)

        _ = coordinator.recordCleanUnmountTargets(
            [automatic],
            operationID: "automatic",
            reason: "lidClose"
        )
        let currentSchedule = coordinator.wakeDidOccur()
        expect(currentSchedule != nil, "the current automatic target must schedule at wake")

        coordinator.stageCleanUnmountTargetsForNextWake(
            [manual],
            operationID: "manual",
            reason: "manualEject"
        )
        expect(coordinator.nextWakeTargets == [manual],
               "manual eject must remain isolated in the next-wake ledger")
        expect(coordinator.pendingTargets == [automatic],
               "manual eject must not enter the already-open automatic wake batch")

        let currentWork = coordinator.claimRemount(currentSchedule!.token)
        expect(currentWork?.disks == [automatic],
               "staging a manual target must not cancel or modify the current schedule")
        expect(coordinator.finishRemount(currentSchedule!.token, canceledDisks: []) == nil,
               "finishing the current remount must not consume the next-wake target")

        let nextSchedule = coordinator.wakeDidOccur()
        expect(nextSchedule != nil, "the following wake must promote the manual target")
        expect(coordinator.nextWakeTargets.isEmpty,
               "promotion must consume the next-wake ledger exactly once")
        expect(coordinator.claimRemount(nextSchedule!.token)?.disks == [manual],
               "the following wake must remount exactly the manually ejected target")
    }

    private static func testManualMountClearsOnlyItsOwnStagedTarget() {
        var state = SleepEpisodeCoordinator()
        let target = disk("disk3")
        let replacement = disk("disk3", generation: 2)
        let other = disk("disk4")
        state.stageCleanUnmountTargetsForNextWake([target, other], operationID: "manual", reason: "eject")
        state.manualMountDidSucceed(replacement)
        expect(state.nextWakeTargets == [target, other], "a reused BSD must not clear the original request")
        state.manualMountDidSucceed(target)
        let schedule = state.wakeDidOccur()
        expect(schedule.flatMap { state.claimRemount($0.token) }?.disks == [other],
               "wake must not mount the same manually restored disk twice")
        state.manualMountDidSucceed(other)
        expect(state.hasRemountWork, "manual completion cannot cancel a claimed wake batch")
    }

    private static func testFailedEjectAndSleepTargetRemountsAtNextWake() {
        var coordinator = SleepEpisodeCoordinator()
        let cleanBeforeSleepFailure = disk("disk32", generation: 4)

        coordinator.stageCleanUnmountTargetsForNextWake(
            [cleanBeforeSleepFailure],
            operationID: "eject-and-sleep-failed",
            reason: "pmsetFailed"
        )
        expect(coordinator.pendingTargets.isEmpty,
               "a failed sleep request must not remount its clean disk without a wake")

        let schedule = coordinator.wakeDidOccur()
        expect(schedule != nil,
               "the next independent wake must promote a disk cleanly unmounted before sleep failed")
        expect(coordinator.claimRemount(schedule!.token)?.disks == [cleanBeforeSleepFailure],
               "the wake must remount the exact clean media from the failed command")
    }

    private static func testPhysicalGenerationRemainsPartOfRemountIdentity() {
        var state = SleepEpisodeCoordinator()
        let original = disk("disk7", generation: 8)
        let replacement = disk("disk7", generation: 9)
        _ = state.recordCleanUnmountTargets([original, replacement], operationID: "op", reason: "sleep")
        let schedule = state.wakeDidOccur()!
        let work = state.claimRemount(schedule.token)!

        expect(work.disks == [original, replacement],
               "a reused BSD name must not collapse two physical generations during remount")
    }

    private static func testUnknownStaleCompletionCannotInjectTargets() {
        var state = SleepEpisodeCoordinator()
        _ = state.recordCleanUnmountTargets([disk("disk1")], operationID: "op", reason: "sleep")
        _ = state.wakeDidOccur()
        let unknown = SleepEpisodeCoordinator.RemountToken(lidGeneration: 999, nonce: 999)

        expect(state.finishRemount(unknown, canceledDisks: [disk("replacement")]) == nil,
               "an unknown stale worker must not schedule work")
        expect(!state.pendingTargets.contains(disk("replacement")),
               "an unknown stale worker must not inject a disk into the current episode")
    }

    private static func testNewEjectInvalidatesStaleWakeRequest() {
        var state = SleepEpisodeCoordinator()
        state.automaticEjectDidStart(operationID: "old", reason: "sleep")
        expect(state.wakeDidOccur() == nil, "wake with no clean target has nothing to schedule")
        state.automaticEjectDidStart(operationID: "new", reason: "ejectAndSleep")
        expect(state.recordCleanUnmountTargets([disk("disk5")], operationID: "new", reason: "ejectAndSleep") == nil,
               "a later eject must not inherit an unrelated stale wake request")
    }

    private static func testNewEjectDoesNotRescheduleCanceledRemountBeforeWake() {
        var state = SleepEpisodeCoordinator()
        state.automaticEjectDidStart(operationID: "old", reason: "sleep")
        _ = state.recordCleanUnmountTargets([disk("disk6")], operationID: "old", reason: "sleep")
        let schedule = state.wakeDidOccur()!
        let work = state.claimRemount(schedule.token)!

        state.automaticEjectDidStart(operationID: "new", reason: "displaySleep")
        expect(state.finishRemount(work.token, canceledDisks: work.disks) == nil,
               "a new eject must keep canceled targets pending until its next wake")
        expect(state.pendingTargets == [disk("disk6")], "canceled target must remain preserved")
        expect(state.wakeDidOccur() != nil, "the next real wake must schedule the preserved target")
    }

    private static func testNewSystemSleepInvalidatesActiveRemountWithoutLosingTarget() {
        var state = SleepEpisodeCoordinator()
        let target = disk("disk-resleep")
        _ = state.recordCleanUnmountTargets([target], operationID: "old", reason: "displaySleep")
        let schedule = state.wakeDidOccur(source: .screen)!
        let work = state.claimRemount(schedule.token)!

        state.systemSleepDidStart()
        expect(!state.isRemountAllowed(work.token),
               "a new system sleep must cancel an active wake worker")
        expect(state.hasAutomaticLibraryAppRelaunchOwner,
               "an invalidated worker must retain library ownership until it requeues its target")
        expect(state.finishRemount(work.token, canceledDisks: [target]) == nil,
               "the canceled worker must requeue its target behind the new sleep boundary")
        expect(state.scheduleAfterObservedWake() == nil,
               "an old deferred callback must not clear the newer system-sleep gate")
        expect(state.wakeDidOccur(source: .screen) == nil,
               "DarkWake of the newer sleep must remain suppressed")
        let nextSchedule = state.wakeDidOccur(source: .system)
        expect(nextSchedule != nil,
               "the newer full wake must schedule the requeued target")
        let nextWork = nextSchedule.flatMap { state.claimRemount($0.token) }
        expect(nextWork?.disks == [target],
               "the newer wake must claim the exact target returned by the canceled worker")
        _ = nextWork.flatMap { state.finishRemount($0.token, canceledDisks: []) }
        expect(!state.hasAutomaticLibraryAppRelaunchOwner,
               "library ownership may end only after the replacement remount finishes")
    }

    private static func testMatchingLidSleepGetsOnlyOneFailedEpisodeRetry() {
        expect(
            SleepLidRetryPolicy.shouldStartPowerRetry(
                priorSucceeded: false,
                isSleepBoundaryTrigger: true,
                retryAlreadyStarted: false,
                hasActiveOperation: false
            ),
            "a failed lid eject must get one retry at its matching recent sleep boundary"
        )
        expect(
            !SleepLidRetryPolicy.shouldStartPowerRetry(
                priorSucceeded: false,
                isSleepBoundaryTrigger: false,
                retryAlreadyStarted: false,
                hasActiveOperation: false
            ),
            "duplicate clamshell notifications must not retry a failed episode"
        )
        expect(
            !SleepLidRetryPolicy.shouldStartPowerRetry(
                priorSucceeded: false,
                isSleepBoundaryTrigger: true,
                retryAlreadyStarted: true,
                hasActiveOperation: false
            ),
            "the late sleep boundary must not start a second retry"
        )
        expect(
            !SleepLidRetryPolicy.shouldStartPowerRetry(
                priorSucceeded: true,
                isSleepBoundaryTrigger: true,
                retryAlreadyStarted: false,
                hasActiveOperation: false
            ),
            "a successful close-time eject must be joined without retry"
        )
        expect(
            !SleepLidRetryPolicy.shouldStartPowerRetry(
                priorSucceeded: false,
                isSleepBoundaryTrigger: true,
                retryAlreadyStarted: false,
                hasActiveOperation: true
            ),
            "a sleep boundary must join an active eject instead of overlapping it"
        )
    }

    private static func testNewCloseGenerationJoinedToActiveWorkRequiresFreshInventory() {
        expect(
            SleepLidInventoryPolicy.needsRefreshAfterJoiningActive(
                previousGeneration: 4,
                requestedGeneration: 5
            ),
            "a new close generation must take a fresh inventory after older active work"
        )
        expect(
            !SleepLidInventoryPolicy.needsRefreshAfterJoiningActive(
                previousGeneration: 5,
                requestedGeneration: 5
            ),
            "duplicate callbacks in the same close generation must only join"
        )
        expect(
            SleepLidInventoryPolicy.needsBoundaryRefresh(
                currentClosedGeneration: 6,
                completedInventoryGeneration: 5,
                generationRefreshPending: false
            ),
            "a newer close generation must keep the power boundary open until its inventory completes"
        )
        expect(
            !SleepLidInventoryPolicy.needsBoundaryRefresh(
                currentClosedGeneration: 6,
                completedInventoryGeneration: 6,
                generationRefreshPending: false
            ),
            "the current close generation may finish after its own inventory completes"
        )
        expect(
            SleepLidInventoryPolicy.needsBoundaryRefresh(
                currentClosedGeneration: 6,
                completedInventoryGeneration: 6,
                generationRefreshPending: true
            ),
            "a mounted-media event must override a completed generation"
        )
    }

    private static func testRepeatedLidJoinPreservesEpisodeForceLedger() {
        expect(
            !SleepLidInventoryPolicy.shouldReplaceForceClaimLedger(
                previousGeneration: 9,
                requestedGeneration: 9,
                hasExistingLedger: true
            ),
            "a repeated WillSleep join must not overwrite the current lid episode force ledger"
        )
        expect(
            SleepLidInventoryPolicy.shouldReplaceForceClaimLedger(
                previousGeneration: 8,
                requestedGeneration: 9,
                hasExistingLedger: true
            ),
            "a new physical close generation must receive a new force ledger"
        )
        expect(
            SleepLidInventoryPolicy.shouldReplaceForceClaimLedger(
                previousGeneration: 9,
                requestedGeneration: 9,
                hasExistingLedger: false
            ),
            "a missing current-generation ledger must be initialized"
        )
    }

    private static func testCurrentLidRefreshPrefersItsEpisodeForceLedger() {
        expect(
            SleepLidInventoryPolicy.shouldPreferExistingForceClaimLedger(
                episodeGeneration: 12,
                requestedGeneration: 12,
                hasExistingLedger: true
            ),
            "a boundary refresh must not overwrite the current close episode ledger"
        )
        expect(
            !SleepLidInventoryPolicy.shouldPreferExistingForceClaimLedger(
                episodeGeneration: 11,
                requestedGeneration: 12,
                hasExistingLedger: true
            ),
            "a stale generation ledger must not bleed into a new close episode"
        )
        expect(
            !SleepLidInventoryPolicy.shouldPreferExistingForceClaimLedger(
                episodeGeneration: 12,
                requestedGeneration: 12,
                hasExistingLedger: false
            ),
            "a missing current-generation ledger must use the supplied or fresh fallback"
        )
    }

    private static func testPowerBoundaryWaitsForRefreshAndRetriesAtMostOnce() {
        for refresh in [true, false] {
            for active in [true, false] {
                expect(PowerBoundaryEjectPolicy.nextAction(
                    deadlineRemaining: true, hasDifferentActiveOperation: active,
                    inventoryRefreshPending: refresh, hasRunFreshBoundaryInventory: !refresh,
                    lastAttemptSucceeded: false, retryAlreadyStarted: false, lidBoundaryExpired: true
                ) == (active ? .waitForActive : .finish),
                "opening the lid cancels both refresh and retry without dropping a newer active task")
            }
        }
        expect(
            PowerBoundaryEjectPolicy.nextAction(
                deadlineRemaining: true,
                hasDifferentActiveOperation: true,
                inventoryRefreshPending: true,
                hasRunFreshBoundaryInventory: false,
                lastAttemptSucceeded: true,
                retryAlreadyStarted: false
            ) == .waitForActive,
            "a power boundary must first wait for any newer active eject"
        )
        expect(
            PowerBoundaryEjectPolicy.nextAction(
                deadlineRemaining: true,
                hasDifferentActiveOperation: false,
                inventoryRefreshPending: true,
                hasRunFreshBoundaryInventory: true,
                lastAttemptSucceeded: true,
                retryAlreadyStarted: false
            ) == .refreshInventory,
            "pending media refresh must remain inside the power ACK chain"
        )
        expect(
            PowerBoundaryEjectPolicy.nextAction(
                deadlineRemaining: true,
                hasDifferentActiveOperation: false,
                inventoryRefreshPending: false,
                hasRunFreshBoundaryInventory: false,
                lastAttemptSucceeded: true,
                retryAlreadyStarted: false
            ) == .refreshInventory,
            "joining an older task must still run a fresh power-boundary inventory"
        )
        expect(
            PowerBoundaryEjectPolicy.nextAction(
                deadlineRemaining: true,
                hasDifferentActiveOperation: false,
                inventoryRefreshPending: false,
                hasRunFreshBoundaryInventory: true,
                lastAttemptSucceeded: false,
                retryAlreadyStarted: false
            ) == .retry,
            "one failed fresh boundary attempt may retry within the deadline"
        )
        expect(
            PowerBoundaryEjectPolicy.nextAction(
                deadlineRemaining: true,
                hasDifferentActiveOperation: false,
                inventoryRefreshPending: false,
                hasRunFreshBoundaryInventory: true,
                lastAttemptSucceeded: false,
                retryAlreadyStarted: true
            ) == .finish,
            "a second failed boundary attempt must not start another retry"
        )
        expect(
            PowerBoundaryEjectPolicy.nextAction(
                deadlineRemaining: false,
                hasDifferentActiveOperation: true,
                inventoryRefreshPending: true,
                hasRunFreshBoundaryInventory: false,
                lastAttemptSucceeded: false,
                retryAlreadyStarted: false
            ) == .finish,
            "the absolute power deadline must stop the chain"
        )
    }
}
