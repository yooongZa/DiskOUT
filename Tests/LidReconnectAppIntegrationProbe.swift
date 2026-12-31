// Appended to an isolated AppDelegate copy; the runner replaces inventory and traps the DA boundary.
private func reconnectExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

private enum LidReconnectQA {
    static var snapshot: SleepAutomaticInventorySnapshot?
    static var libraryApps: [(bundleIdentifier: String?, isTerminated: Bool)] = []
    static var libraryChecks = 0
    static var quitCalls = 0
    static let lock = NSLock()
    static var records: [(LidReconnectBatch?, [SleepUnmountRequest], SleepEpisodeForceClaimLedger)] = []

    static func record(_ requests: [SleepUnmountRequest], failures: [(String, String)],
                       batch: LidReconnectBatch?, forceClaims: SleepEpisodeForceClaimLedger) -> SleepEjectBatchResult {
        lock.lock()
        records.append((batch, requests, forceClaims))
        lock.unlock()
        reconnectExpect(failures.isEmpty, "synthetic protected inventory should not have preflight errors")
        return SleepEjectBatchResult(attempted: [], success: [], failure: [],
                                     remountTargets: [], manualAttemptID: nil)
    }

    static var count: Int {
        lock.lock(); defer { lock.unlock() }
        return records.count
    }
}

extension AppDelegate {
    fileprivate func verifyClosedLidStartup() {
        sleepEpisodeCoordinator.setInitialLidState(closed: true)
        configureSSDMountDeferral()
        configureLidReconnectObservation()
        let inventory = DAInventory.shared
        let original = SleepRemountTarget(wholeDiskBSD: "disk99991", physicalGeneration: 1, mediaRegistryEntryID: 10)
        let replug = SleepRemountTarget(wholeDiskBSD: "disk99991", physicalGeneration: 2, mediaRegistryEntryID: 20)
        let emit = inventory.onExternalMediaObserved!
        let episodes = inventory.startupEpisodes(original, replug)
        emit("disk99991s1", original, episodes.old)
        RunLoop.main.run(until: Date().addingTimeInterval(0.55))
        emit("disk99991s2", original, episodes.old)
        AutoEjectPause.set(.halfHour)
        let paused = SleepRemountTarget(wholeDiskBSD: "disk99992", physicalGeneration: 3, mediaRegistryEntryID: 30)
        emit(nil, paused, nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        AutoEjectPause.set(nil)
        emit("disk99992s1", paused, nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        reconnectExpect(!lidReconnectCoordinator.hasPending && !lidReconnectDrainScheduled &&
                        LidReconnectQA.count == 0 && lidEpisodeGeneration == nil,
                        "existing and paused connections never start the reconnect worker")
        let token = manualDiskCommands.reserve()!
        emit("disk99991s1", replug, episodes.new)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let batch = lidReconnectCoordinator.takeBatch(closedLidGeneration: currentClosedLidGeneration(), enabled: true)
        reconnectExpect(batch?.targets == [replug], "only the real replug with a reused BSD may be queued")
        finishManualDiskCommand(ManualDiskCommandContext(token: token, results: ManualDiskResultLedger()))
        inventory.onExternalMediaObserved = nil
        print("Closed lid startup: PASS (existing, late volume, pause, replug with reused BSD)")
    }

    fileprivate func verifyLidReconnectIntegration() {
        func target(_ bsd: String, _ generation: UInt64) -> SleepRemountTarget {
            SleepRemountTarget(wholeDiskBSD: bsd, physicalGeneration: generation,
                               mediaRegistryEntryID: generation * 10)
        }
        func volume(_ name: String, _ target: SleepRemountTarget, timeMachine: Bool = false,
                    uuid: String? = nil) -> SleepAutomaticVolumeSnapshot {
            SleepAutomaticVolumeSnapshot(
                drive: ExternalDrive(name: name, url: URL(fileURLWithPath: "/Volumes/QA-\(name)"),
                                     kind: .disk, volumeUUID: uuid, isTimeMachine: timeMachine),
                identity: SleepDiskIdentity(wholeDiskBSD: target.wholeDiskBSD,
                                            generation: target.physicalGeneration,
                                            mediaRegistryEntryID: target.mediaRegistryEntryID),
                isEjectTarget: true
            )
        }
        func pump(_ seconds: TimeInterval = 0.4) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        func waitForWorker(_ expectedCount: Int) {
            let end = Date().addingTimeInterval(5)
            while Date() < end {
                pump(0.02)
                if LidReconnectQA.count >= expectedCount && currentSleepEjectTask() == nil { return }
            }
            reconnectExpect(false, "reconnect worker must complete without blocking main/DA queues")
        }
        let a = target("disk99991", 1)
        let b = target("disk99992", 2)
        let protected = target("disk99993", 3)
        let excluded = target("disk99994", 4)
        LidReconnectQA.snapshot = SleepAutomaticInventorySnapshot(volumes: [
            volume("new", a), volume("unrelated", b),
            volume("ordinary-sibling", protected), volume("backup", protected, timeMachine: true),
            volume("excluded", excluded, uuid: "QA-EXCLUDED"), volume("excluded-sibling", excluded)
        ], revision: 1)
        UserDefaults.standard.set(["QA-EXCLUDED"], forKey: "excludedVolumeUUIDs")
        // Exercise the AppDelegate transition, including a queued lid request when a display wakes.
        let desktop = AppDelegate()
        if Self.externalDisplayStatus()?.active == true {
            DisplaySleepEject.enabled = true
            desktop.screensDidSleep()
            reconnectExpect(desktop.currentSleepEjectTask() == nil, "an early display sleep cannot eject an active desktop")
            DisplaySleepEject.enabled = false
            for sleepBit in [0, clamshellSleepBit] {
                desktop.handleClamshellMessage(messageType: ioPMMessageClamshellStateChange,
                    messageArgument: UnsafeMutableRawPointer(bitPattern: clamshellStateBit | sleepBit))
                reconnectExpect(desktop.lidDiskMode == .externalDesktop, "real active external display exempts both lid messages")
            }
            print("CoreGraphics: active external display detected; both simulated IOKit lid messages skipped eject")
        } else {
            desktop.applyLidDiskMode(.externalDesktop)
        }
        reconnectExpect(desktop.currentClosedLidGeneration() == nil && desktop.currentSleepEjectTask() == nil,
                        "closing onto an external desktop starts no lid eject")
        reconnectExpect(desktop.attributedSystemSleepTrigger(isIdle: true) == .systemIdle &&
                        desktop.attributedSystemSleepTrigger(isIdle: false) == .systemForced,
                        "real system sleep retains the independent system policy in desktop mode")
        desktop.lidDiskMode = .closedForSleep
        let former = desktop.sleepEpisodeCoordinator.lidDidClose().generation
        desktop._lastClamshellCloseAtNanoseconds = DispatchTime.now().uptimeNanoseconds
        desktop.applyLidDiskMode(.externalDesktop)
        for force in [false, true] {
            _ = desktop.authorizeLidSubmission(former, forced: force) {
                reconnectExpect(false, "queued lid unmount must not submit once the desktop becomes active")
            }
        }
        reconnectExpect(desktop.attributedSystemSleepTrigger(isIdle: false) == .systemForced,
                        "external desktop clears even a recent lid-close attribution")
        desktop.beginSystemSleepRemountBoundary()
        _ = desktop.sleepEpisodeCoordinator.recordCleanUnmountTargets([a], operationID: "qa", reason: "systemSleep")
        reconnectExpect(desktop.sleepEpisodeCoordinator.wakeDidOccur(source: .screen) == nil,
                        "a screen wake during system sleep must not remount the SSD")
        let wake = desktop.sleepEpisodeCoordinator.wakeDidOccur(source: .system)
        reconnectExpect(wake.flatMap { desktop.sleepEpisodeCoordinator.claimRemount($0.token) }?.disks == [a],
                        "full system wake restores the desktop's SSD while its lid is still closed")
        let alreadyConnected = target("disk99990", 90)
        externalMediaObserved(nil, target: alreadyConnected, observedLidGeneration: nil, enabled: true)
        let generation = sleepEpisodeCoordinator.lidDidClose().generation
        externalMediaObserved("disk99990s1", target: alreadyConnected,
                              observedLidGeneration: generation, enabled: true)
        pump()
        reconnectExpect(LidReconnectQA.count == 0, "manual mount of a pre-existing connection is preserved")
        // Completed close-time work must not swallow this connection's new mount event.
        lidEpisodeGeneration = generation
        lidEpisodeGroup = DispatchGroup()
        lidEpisodeOperationID = "already-completed-close"
        lidEpisodeOutcome = SleepEjectOutcomeBox()
        lidEpisodeOutcome?.finish(true)
        lidEpisodeTrigger = .lidClose
        lidEpisodeForceClaims = SleepEpisodeForceClaimLedger()
        externalMediaObserved("disk99991s1", target: a, observedLidGeneration: generation, enabled: true)
        externalMediaObserved("disk99991s1", target: a, observedLidGeneration: generation, enabled: true)
        externalMediaObserved("disk99993s1", target: protected, observedLidGeneration: generation, enabled: true)
        externalMediaObserved("disk99994s1", target: excluded, observedLidGeneration: generation, enabled: true)
        waitForWorker(1)
        reconnectExpect(LidReconnectQA.count == 1, "mount burst must coalesce")
        reconnectExpect(LidReconnectQA.records[0].1.map(\.wholeDiskBSD) == [a.wholeDiskBSD],
                        "exact new target only; unrelated, Time Machine and excluded siblings stay mounted")
        externalMediaObserved("disk99991s1", target: a, observedLidGeneration: generation, enabled: true)
        pump()
        reconnectExpect(LidReconnectQA.count == 1, "same-connection remount must not loop")

        // Wait behind an actual task reservation and resume when its group terminates.
        let busy = DispatchGroup(); busy.enter()
        activeSleepEjectOperationID = "busy"
        activeSleepEjectGroup = busy
        activeSleepEjectOutcome = SleepEjectOutcomeBox()
        activeSleepEjectTrigger = .displaySleep
        activeSleepEjectForceClaims = SleepEpisodeForceClaimLedger()
        externalMediaObserved("disk99992s1", target: b, observedLidGeneration: generation, enabled: true)
        pump()
        reconnectExpect(LidReconnectQA.count == 1 && lidReconnectCoordinator.hasPending,
                        "overlapping automatic worker must retain the queued reconnect")
        activeSleepEjectOperationID = nil; activeSleepEjectGroup = nil
        activeSleepEjectOutcome = nil; activeSleepEjectTrigger = nil; activeSleepEjectForceClaims = nil
        busy.leave()
        waitForWorker(2)
        reconnectExpect(LidReconnectQA.records[1].1.map(\.wholeDiskBSD) == [b.wholeDiskBSD],
                        "waiting reconnect is not lost")
        reconnectExpect(LidReconnectQA.records[0].2 === LidReconnectQA.records[1].2,
                        "reconnect batches share the current lid episode's force budget")

        let manualToken = manualDiskCommands.reserve()!
        let stale = target("disk99991", 99) // Same BSD, wrong physical identity for the snapshot.
        externalMediaObserved("disk99991s1", target: stale,
                              observedLidGeneration: generation, enabled: true)
        pump()
        reconnectExpect(LidReconnectQA.count == 2 && lidReconnectCoordinator.hasPending,
                        "manual reservation must defer reconnect eject")
        finishManualDiskCommand(ManualDiskCommandContext(token: manualToken, results: ManualDiskResultLedger()))
        waitForWorker(3)
        reconnectExpect(LidReconnectQA.records[2].1.isEmpty,
                        "a reused BSD with different physical identity must not receive the stale request")

        let batch = LidReconnectBatch(lidGeneration: generation, targets: [a])
        var submitted = 0
        _ = authorizeLidSubmission(batch.lidGeneration, forced: false) { submitted += 1 }
        reconnectExpect(submitted == 1, "valid normal submission reaches the DA boundary")
        SettingsStore.manualForceEnabled = false
        SettingsStore.lidForceEnabled = true
        var forceCount = 0
        _ = authorizeLidSubmission(batch.lidGeneration, forced: true) { forceCount += 1 }
        reconnectExpect(forceCount == 1, "manual force off must not disable the independent lid choice")
        SettingsStore.manualForceEnabled = true
        SettingsStore.lidForceEnabled = false
        _ = authorizeLidSubmission(batch.lidGeneration, forced: true) { submitted += 1 }
        reconnectExpect(submitted == 1, "force setting OFF rejects a queued force submission")
        _ = sleepEpisodeCoordinator.lidDidOpen()
        _ = authorizeLidSubmission(batch.lidGeneration, forced: false) { submitted += 1 }
        reconnectExpect(submitted == 1, "lid-open rejects already-queued normal requests")
        let next = sleepEpisodeCoordinator.lidDidClose().generation
        _ = authorizeLidSubmission(batch.lidGeneration, forced: false) { submitted += 1 }
        reconnectExpect(submitted == 1, "reclose cannot revive prior-episode authorization")

        // Opening before the debounce fires cancels the job, with no worker or disk request.
        let late = target("disk99995", 5)
        externalMediaObserved("disk99995s1", target: late, observedLidGeneration: next, enabled: true)
        _ = sleepEpisodeCoordinator.lidDidOpen()
        pump()
        reconnectExpect(LidReconnectQA.count == 3 && !lidReconnectCoordinator.hasPending,
                        "lid-open before execution drops the pending job")
        let last = sleepEpisodeCoordinator.lidDidClose().generation
        externalMediaObserved("disk99996s1", target: target("disk99996", 6),
                              observedLidGeneration: last, enabled: true)
        LidCloseEject.enabled = false
        pump()
        reconnectExpect(LidReconnectQA.count == 3, "turning the setting off cancels pending reconnects")
        // Both the app list and quit operation are intercepted by the test runner.
        LidCloseEject.enabled = true
        LibraryAppManagement.enabled = true
        defer { LibraryAppManagement.enabled = false }
        func checkLibrary(_ id: String?, terminated: Bool = false, scans: Int, quits: Int) {
            LidReconnectQA.libraryApps = id.map { [($0, terminated)] } ?? []
            LidReconnectQA.libraryChecks = 0
            LidReconnectQA.quitCalls = 0
            let worker = AppDelegate()
            let generation = worker.sleepEpisodeCoordinator.lidDidClose().generation
            let before = LidReconnectQA.count
            _ = worker.performSystemSleepEject(operation: "qa-library", totalStarted: Date(),
                reason: "qa", trigger: .lidClose, forceClaims: SleepEpisodeForceClaimLedger(),
                deadline: Date().addingTimeInterval(5), lidGeneration: generation)
            reconnectExpect(LidReconnectQA.libraryChecks == scans && LidReconnectQA.quitCalls == quits,
                            "library pre-scan or quit count for " + (id ?? "no apps"))
            reconnectExpect(LidReconnectQA.count == before + 1, "always take final eject inventory")
        }
        checkLibrary(nil, scans: 0, quits: 0)
        checkLibrary("com.apple.Finder", scans: 0, quits: 0)
        checkLibrary("com.apple.Music", terminated: true, scans: 0, quits: 0)
        checkLibrary("com.apple.Music", scans: 1, quits: 1)
        checkLibrary("com.apple.Photos", scans: 1, quits: 1)
        LidReconnectQA.snapshot = SleepAutomaticInventorySnapshot(volumes: [
            volume("excluded", excluded, uuid: "QA-EXCLUDED"), volume("backup", protected, timeMachine: true)
        ], revision: 2)
        checkLibrary("com.apple.Photos", scans: 1, quits: 0)
        print("Lid library checks: PASS (absent, unrelated, terminated, Music, Photos, protected only)")
        print("LidReconnectAppIntegration: PASS (completed lid episode, coalescing, manual mount, exact target, protected siblings, automatic/manual overlap, BSD reuse, force budget, open/reclose, setting cancellation)")
    }
}

// Only the isolated integration binary substitutes the kernel syscall and recognizes its
// own disposable disk image as an external SSD. All DA requests and inventories below are real.
private enum ImageForceQA {
    static var layoutScans = 0
    static var fullScans = 0
    static var handoff = false
    static var recovery: ManualEjectRecoveryAction?
    static var sleepLaunches = 0
    static var dialogs = 0
    static var cancellations = 0
    static var revoke = false
    static var cues: [LidEjectCue] = []
    static var denyCall = 0
    static var calls = 0
    @available(macOS 26.0, *)
    static func force(_ fd: Int32) -> Int32 {
        calls += 1
        if calls == denyCall { errno = EPERM; return -1 }
        return funmount(fd, MNT_FORCE)
    }
}

extension DAInventory {
    fileprivate func startupEpisodes(_ old: SleepRemountTarget, _ new: SleepRemountTarget)
        -> (old: UInt64?, new: UInt64?) {
        queue.sync {
            startupMediaIDs = [old.mediaRegistryEntryID]
            defer { startupMediaIDs = nil }
            let oldEpisode = reconnectEpisode(wholeBSD: old.wholeDiskBSD, entryID: old.mediaRegistryEntryID)
            let newEpisode = reconnectEpisode(wholeBSD: new.wholeDiskBSD, entryID: new.mediaRegistryEntryID)
            reconnectExpect(oldEpisode == nil && newEpisode != nil, "identity, not the initial scan timer, decides")
            return (oldEpisode, newEpisode)
        }
    }

    fileprivate func knowsImage(_ uuid: String) -> Bool {
        queue.sync { knownSSDLayouts[uuid] != nil }
    }
    fileprivate func checkLidInventory(_ uuid: String) -> String {
        queue.sync {
            let batch = LidUnmountBatch()
            ImageForceQA.fullScans = 0
            guard let mounted = currentMountedDiskInfosOnQueue(lidBatch: batch),
                  let disk = mounted.values.first(where: { $0.volumeUUID == uuid }),
                  currentMountedDiskInfosOnQueue(lidBatch: batch) != nil else { return "missing" }
            let stable = ImageForceQA.fullScans
            batch.wholeIDs[disk.wholeDiskBSD] = 0
            guard currentMountedDiskInfosOnQueue(lidBatch: batch) != nil else { return "lost" }
            let changed = ImageForceQA.fullScans
            ImageForceQA.layoutScans = 0
            refreshLidSSDLayouts(in: mounted)
            let known = knownSSDLayouts[uuid] != nil
            return "stable=\(stable) changed=\(changed) layout=\(ImageForceQA.layoutScans) known=\(known)"
        }
    }

    // Only the runner's temporary image participates. The two extra labels model
    // a mixed listing while the *real* mounted root has just acquired a backup marker.
    fileprivate func checkChangedSiblings(_ uuid: String, cold: Bool) -> String {
        queue.sync {
            guard let mounted = currentMountedDiskInfosOnQueue(),
                  let disk = mounted.values.first(where: { $0.volumeUUID == uuid }),
                  let layout = knownSSDLayouts[uuid] else { return "missing" }
            if cold {
                forgetSSDLayout(layout)
                ImageForceQA.layoutScans = 0
                refreshLidSSDLayouts(in: mounted)
                return ImageForceQA.layoutScans == 1 && knownSSDLayouts[uuid] != nil ? "learned" : "failed"
            }
            for extraID: String? in [nil, "QA-UNLEARNED"] {
                let other = DiskInfo(bsd: "qa-unmounted-sibling", wholeDiskBSD: disk.wholeDiskBSD,
                    mediaRegistryEntryID: nil, isWholeDisk: false, isInternal: false,
                    isRemovable: disk.isRemovable, isEjectable: disk.isEjectable,
                    busProtocol: disk.busProtocol, mountPath: disk.mountPath,
                    volumeName: disk.volumeName, volumeUUID: extraID, mediaContent: disk.mediaContent)
                for order in [[disk, other], [other, disk]] {
                    knownSSDLayouts[uuid] = layout
                    refreshLidSSDLayouts(in: Dictionary(uniqueKeysWithValues: order.map { ($0.bsd, $0) }))
                    guard knownSSDLayouts[uuid] == nil else { return "stale" }
                }
            }
            return "evicted"
        }
    }

    fileprivate func mountedBackup(_ uuid: String) -> Bool {
        queue.sync { currentMountedDiskInfosOnQueue()?.values.first { $0.volumeUUID == uuid }?.isTimeMachine == true }
    }
}

extension AppDelegate {
    fileprivate func verifyImageCommands(uuid: String, path: String) {
        let inventory = DAInventory.shared
        configureSSDMountDeferral()
        if ProcessInfo.processInfo.environment["DISKOUT_QA_RESTART"] == "1" {
            lidDiskMode = .closedForSleep
            sleepEpisodeCoordinator.setInitialLidState(closed: true)
        }
        inventory.start()
        startClosedLidRecovery()
        var oldTarget: SleepRemountTarget?
        func reply(_ value: String) { print(value); fflush(stdout) }
        reply("READY")
        while let command = readLine() {
            switch command {
            case "cold", "mixed": reply(inventory.checkChangedSiblings(uuid, cold: command == "cold"))
            case "lid-inventory": reply(inventory.checkLidInventory(uuid))
            case "known": reply(inventory.knowsImage(uuid) ? "yes" : "no")
            case let line where line.hasPrefix("backup:"):
                reply(inventory.mountedBackup(String(line.dropFirst("backup:".count))) ? "yes" : "no")
            case "exclude": ExcludedVolumes.add(uuid); reply("ok")
            case let line where line.hasPrefix("exclude:"):
                ExcludedVolumes.add(String(line.dropFirst("exclude:".count))); reply("ok")
            case "handoff":
                lidRecoveryWrites.sync {}
                let saved = ClosedLidRemountRecord.read(from: .standard, bootSession: Self.currentBootSession(), lidClosed: true)
                guard saved?.connections.count == 1 else { reply("missing record"); continue }
                ImageForceQA.handoff = true
                reply("saved")
                return
            case "restored":
                RunLoop.main.run(until: Date().addingTimeInterval(1.1))
                lidRecoveryWrites.sync {}
                let saved = ClosedLidRemountRecord.read(from: .standard, bootSession: Self.currentBootSession(), lidClosed: true)
                autoEjectStateLock.lock()
                let count = sleepEpisodeCoordinator.pendingTargets.count
                autoEjectStateLock.unlock()
                reply("held=\(count) saved=\(saved?.connections.count ?? 0)")
            case "real-open-handler":
                applyLidDiskMode(.open)
                lidRecoveryWrites.sync {}
                RunLoop.main.run(until: Date().addingTimeInterval(3.5))
                reply(UserDefaults.standard.object(forKey: ClosedLidRemountRecord.key) == nil ? "cleared" : "stale")
            case "refresh":
                _ = inventory.automaticSleepVolumeSnapshot(selectedVolumePaths: [path])
                reply("ok")
            case "clear": ExcludedVolumes.uuids = []; reply("ok")
            case "desktop":
                applyLidDiskMode(lidDiskMode.updating(closed: true, causesSleep: true, external: (true, true)))
                reply(currentClosedLidGeneration() == nil && currentSleepEjectTask() == nil ? "ok" : "blocked")
            case "close":
                lidDiskMode = .closedForSleep
                autoEjectStateLock.lock()
                _ = sleepEpisodeCoordinator.lidDidClose()
                autoEjectStateLock.unlock()
                reply("ok")
            case "held":
                autoEjectStateLock.lock()
                let targets = sleepEpisodeCoordinator.pendingTargets
                autoEjectStateLock.unlock()
                oldTarget = targets.first
                reply(String(targets.count))
            case "old-current": reply(oldTarget.map(inventory.isCurrentPhysicalGeneration) == true ? "yes" : "no")
            case "open":
                lidDiskMode = .open
                autoEjectStateLock.lock()
                let schedule = sleepEpisodeCoordinator.lidDidOpen()
                saveClosedLidRecoveryLocked()
                let work = schedule.flatMap { sleepEpisodeCoordinator.claimRemount($0.token) }
                autoEjectStateLock.unlock()
                for target in work?.disks ?? [] {
                    _ = tryRemount(target: target, delays: [0])
                }
                autoEjectStateLock.lock()
                if let work { _ = sleepEpisodeCoordinator.finishRemount(work.token, canceledDisks: []) }
                autoEjectStateLock.unlock()
                reply("ok")
            case "lid-copy-normal", "lid-copy-force", "lid-idle":
                guard path.hasPrefix("/Volumes/DiskOUTQA-"),
                      let first = inventory.automaticSleepVolumeSnapshot(selectedVolumePaths: [path])?.volumes.first,
                      first.drive.volumeUUID == uuid, first.drive.url.path == path,
                      first.identity.mountedVolumeBSDs.count == 1 else { reply("invalid copy target"); continue }
                let enabled = command == "lid-copy-force"
                ImageForceQA.denyCall = 0
                ImageForceQA.calls = 0
                SettingsStore.lidForceEnabled = enabled
                SettingsStore.manualForceEnabled = !enabled
                autoEjectStateLock.lock()
                let generation = sleepEpisodeCoordinator.lidDidClose().generation
                autoEjectStateLock.unlock()
                let claims = SleepEpisodeForceClaimLedger()
                let batch = ejectAllForSleep(operationID: "qa-controlled-lid", context: "lidCopy",
                                             trigger: .lidClose, forceClaims: claims,
                                             deadline: Date().addingTimeInterval(12),
                                             selectedVolumePaths: [path], lidGeneration: generation)
                ImageForceQA.cues = []
                SettingsStore.lidSoundsEnabled = false
                reportLidResult(batch, generation: generation, claims: claims)
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                reconnectExpect(ImageForceQA.cues.isEmpty, "disabled sounds stay silent")
                SettingsStore.lidSoundsEnabled = true
                reportLidResult(batch, generation: generation, claims: claims)
                reportLidResult(batch, generation: generation, claims: claims)
                RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                SettingsStore.lidSoundsEnabled = false
                reconnectExpect(ImageForceQA.cues.count == 1, "one sound for duplicate completion")
                let cue = ImageForceQA.cues.first
                recordAutomaticUnmountTargets(batch.remountTargets, operationID: "qa-controlled-lid", reason: "clamshell")
                reply("clean=\(batch.success.count) failed=\(batch.failure.count) force=\(ImageForceQA.calls) cue=\(cue.map { String(describing: $0) } ?? "none")")
            case "lid-remaining":
                // An excluded drive can still be pulled with the hub. No normal tone here.
                guard let first = inventory.automaticSleepVolumeSnapshot(selectedVolumePaths: [path])?.volumes.first,
                      first.drive.volumeUUID == uuid else { reply("missing fixture"); continue }
                autoEjectStateLock.lock()
                let generation = sleepEpisodeCoordinator.lidDidClose().generation
                autoEjectStateLock.unlock()
                ImageForceQA.cues = []
                SettingsStore.lidSoundsEnabled = true
                let empty = SleepEjectBatchResult(attempted: [], success: [], failure: [],
                                                  remountTargets: [], manualAttemptID: nil)
                reportLidResult(empty, generation: generation, claims: SleepEpisodeForceClaimLedger())
                RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                SettingsStore.lidSoundsEnabled = false
                reply(ImageForceQA.cues == [.remaining] ? "remaining" : "unexpected cue")
            case "late-refusal":
                // Supply a pending request without submitting it. Complete it locally after
                // the caller returns. A late busy callback has no live force submitter.
                guard let first = inventory.automaticSleepVolumeSnapshot(selectedVolumePaths: [path])?.volumes.first,
                      first.drive.volumeUUID == uuid, first.drive.url.path == path,
                      let session = DASessionCreate(nil),
                      let disk = DADiskCreateFromVolumePath(nil, session, URL(fileURLWithPath: path) as CFURL)
                else { reply("invalid delayed target"); continue }
                let id = first.identity
                let token = SleepDAPhysicalToken(wholeDiskBSD: id.wholeDiskBSD, generation: id.generation,
                                                 mediaRegistryEntryID: id.mediaRegistryEntryID)
                let request = PendingSleepDAUnmount(session: session, disk: disk, token: token, target: path,
                                                    force: false, modeLabel: "QA", inventory: inventory)
                let ledger = ManualDiskResultLedger()
                ledger.record(key: path, name: "QA", outcome: .pending)
                let result = unmountRequestForSleep(volumePath: path,
                    requestKey: .physicalDisk(bsd: id.wholeDiskBSD, generation: id.generation,
                                              mediaRegistryEntryID: id.mediaRegistryEntryID),
                    wholeDiskBSDName: id.wholeDiskBSD, expectedGeneration: id.generation,
                    expectedMediaRegistryEntryID: id.mediaRegistryEntryID,
                    expectedMountedVolumeBSDs: id.mountedVolumeBSDs, enforceProtectionClosure: false,
                    allowForceFallback: true, forceClaims: SleepEpisodeForceClaimLedger(),
                    context: "qa-late", deadline: Date().addingTimeInterval(0.05),
                    preparedNormalRequest: .request(request),
                    submissionAuthorizer: { _, _ in fatalError("no force submitter after a deadline") },
                    allowTimeoutForce: false, onManualOutcome: { ledger.record(key: path, name: "QA", outcome: $0) })
                reconnectExpect(result.awaitsPendingRequestTerminal, "pending normal must await macOS")
                request.finishOnce(.callbackFailure(.busy, "QA"))
                reply(ledger.snapshot.first?.outcome == .failed ? "settled" : "stuck")
            case "sleep-disabled", "sleep-cancel", "sleep-revoke", "sleep-force":
                guard path.hasPrefix("/Volumes/DiskOUTQA-"),
                      let snapshot = inventory.automaticSleepVolumeSnapshot(selectedVolumePaths: [path]),
                      snapshot.volumes.count == 1, let first = snapshot.volumes.first,
                      first.drive.url.path == path, first.drive.volumeUUID == uuid,
                      first.identity.mountedVolumeBSDs.count == 1 else { reply("target changed"); continue }
                let hold = Darwin.open(path + "/sleep-hold", O_CREAT | O_RDWR, 0o600)
                reconnectExpect(hold >= 0, "hold only the disposable image")
                defer { Darwin.close(hold) }
                let test = AppDelegate()
                test.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                test.statusItem.isVisible = false
                defer { NSStatusBar.system.removeStatusItem(test.statusItem) }
                let force = command == "sleep-force"
                SettingsStore.manualForceEnabled = command != "sleep-disabled"
                ImageForceQA.denyCall = 0
                ImageForceQA.calls = 0
                ImageForceQA.dialogs = 0
                ImageForceQA.sleepLaunches = 0
                ImageForceQA.revoke = command == "sleep-revoke"
                ImageForceQA.cancellations = 0
                ImageForceQA.recovery = (force || ImageForceQA.revoke) ? .force : .cancel
                defer { ImageForceQA.recovery = nil }
                test.ejectAndSleep(caller: "image")
                let end = Date().addingTimeInterval(19)
                while Date() < end {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                    if ImageForceQA.dialogs > 0 && !test.manualDiskCommands.isBusy && test.inspectingRecoveryID == nil
                        && (!force || test.manualOperationTitle == ManualDiskOutcome.forced.title) { break }
                }
                if !ImageForceQA.revoke {
                    reconnectExpect(ImageForceQA.cancellations == (force ? 0 : 1), "no premature or duplicate cancellation")
                }
                if force && ImageForceQA.sleepLaunches == 1 {
                    reconnectExpect(test.manualOperationTitle == ManualDiskOutcome.forced.title, "forced outcome visible")
                    reconnectExpect(test.cancelArmedManualEjectAndSleep(reason: "qa"), "finish intercepted sleep")
                }
                reply("dialogs=\(ImageForceQA.dialogs) force=\(ImageForceQA.calls) sleep=\(ImageForceQA.sleepLaunches)")
            case "manual-recovery":
                // The driver verifies the UUID belongs to its own temporary image. The script
                // also traps every request outside this exact path, UUID and operation ID.
                guard let original = capturedManualIdentity(at: path),
                      let first = inventory.automaticSleepVolumeSnapshot(selectedVolumePaths: [path])?.volumes
                        .first(where: { $0.drive.url.path == path }),
                      first.drive.volumeUUID == uuid, first.identity.mountedVolumeBSDs.count == 1
                else { reply("target changed"); continue }
                let hold = Darwin.open(path + "/manual-hold", O_CREAT | O_RDWR, 0o600)
                reconnectExpect(hold >= 0, "hold a file open only on the disposable image")
                defer { Darwin.close(hold) }
                ImageForceQA.denyCall = 0
                ImageForceQA.calls = 0
                SettingsStore.lidForceEnabled = true
                SettingsStore.manualForceEnabled = true
                let normal = ManualDiskResultLedger()
                let initial = manualWholeDiskUnmount(volumePath: path, expectedIdentity: original,
                                                      manualResults: normal, operationID: "qa-explicit-manual")
                let limit = Date().addingTimeInterval(5)
                while normal.snapshot.first?.outcome == .pending && Date() < limit { Thread.sleep(forTimeInterval: 0.02) }
                guard normal.snapshot.first?.outcome == .failed, normal.recoveryTargets.count == 1,
                      let retry = normal.recoveryTargets.first, retry.path == path, ImageForceQA.calls == 0,
                      original.matches(capturedManualIdentity(at: path)) else {
                    reply("normal=\(initial) targets=\(normal.recoveryTargets.count) force=\(ImageForceQA.calls)")
                    continue
                }
                func retryOnce(_ target: ManualEjectRetryTarget) -> ManualDiskOutcome {
                    manualWholeDiskUnmount(volumePath: path, expectedIdentity: original,
                                            manualResults: ManualDiskResultLedger(),
                                            manualRecovery: .init(target: target, forceIfBusy: true),
                                            operationID: "qa-explicit-manual")
                }
                let changed = ManualEjectRetryTarget(path: retry.path, name: retry.name, identity: retry.identity,
                                                     mountedVolumeBSDs: retry.mountedVolumeBSDs.union(["unexpected"]))
                reconnectExpect(retryOnce(changed) == .absent, "refuse changed partition set")
                SettingsStore.manualForceEnabled = false
                reconnectExpect(retryOnce(retry) == .absent && ImageForceQA.calls == 0, "respect revoked force consent")
                SettingsStore.manualForceEnabled = true
                let final = retryOnce(retry)
                reply("normal=failed changed=rejected disabled=rejected retry=\(final) direct=\(ImageForceQA.calls)")
            case "direct", "permission", "partial-permission", "normal":
                guard let identity = inventory.sleepIdentity(at: path),
                      let disk = DADiskCreateFromVolumePath(nil, DASessionCreate(nil)!, URL(fileURLWithPath: path) as CFURL),
                      let bsd = DADiskGetBSDName(disk).map({ String(cString: $0) }),
                      path.hasPrefix("/Volumes/DiskOUTQA-") else { reply("missing target"); continue }
                let hold = command == "normal" ? -1 : Darwin.open(path + "/hold", O_CREAT | O_RDWR, 0o600)
                if command != "normal" { reconnectExpect(hold >= 0, "hold test file open") }
                ImageForceQA.denyCall = command == "partial-permission" ? 2 : (command == "permission" ? 1 : 0)
                ImageForceQA.calls = 0
                var siblings = Set([bsd])
                var siblingHold: Int32 = -1
                if command == "partial-permission",
                   let second = DADiskCreateFromVolumePath(nil, DASessionCreate(nil)!, URL(fileURLWithPath: path + "-sibling") as CFURL),
                   let secondBSD = DADiskGetBSDName(second) {
                    siblings.insert(String(cString: secondBSD))
                    siblingHold = Darwin.open(path + "-sibling/hold", O_CREAT | O_RDWR, 0o600)
                    reconnectExpect(siblingHold >= 0, "hold sibling busy during normal whole-disk unmount")
                }
                let result = unmountRequestForSleep(volumePath: path,
                    requestKey: .physicalDisk(bsd: identity.wholeDiskBSD, generation: identity.generation,
                                              mediaRegistryEntryID: identity.mediaRegistryEntryID),
                    wholeDiskBSDName: identity.wholeDiskBSD, expectedGeneration: identity.generation,
                    expectedMediaRegistryEntryID: identity.mediaRegistryEntryID,
                    expectedMountedVolumeBSDs: siblings, enforceProtectionClosure: true,
                    allowForceFallback: command != "normal", forceClaims: SleepEpisodeForceClaimLedger(),
                    context: "isolatedImage", deadline: Date().addingTimeInterval(15))
                if hold >= 0 { Darwin.close(hold) }
                if siblingHold >= 0 { Darwin.close(siblingHold) }
                reply("success=\(result.success) forced=\(result.requestWasForced) direct=\(ImageForceQA.calls) \(result.errorMessage ?? "")")
            default: return
            }
        }
    }
}

@main
private enum LidReconnectQAMain {
    static func main() {
        let domain = Bundle.main.bundleIdentifier!
        reconnectExpect(domain.hasPrefix("com.yongza.diskout.reconnect-qa."), "use only an isolated QA domain")
        defer { if !ImageForceQA.handoff { UserDefaults.standard.removePersistentDomain(forName: domain) } }
        SettingsStore.crashReportingEnabled = false
        UserDefaults.standard.set(false, forKey: "manageLibraryApps")
        UserDefaults.standard.set(false, forKey: "settings.notifications.enabled")
        LidCloseEject.enabled = true
        SleepEject.enabled = false
        ForcedSleepEject.enabled = false
        DisplaySleepEject.enabled = false
        _ = NSApplication.shared
        if let uuid = ProcessInfo.processInfo.environment["DISKOUT_QA_UUID"],
           let path = ProcessInfo.processInfo.environment["DISKOUT_QA_PATH"] {
            AppDelegate().verifyImageCommands(uuid: uuid, path: path)
        } else {
            AppDelegate().verifyClosedLidStartup()
            AppDelegate().verifyLidReconnectIntegration()
        }
    }
}
