// Appended to an isolated AppDelegate copy; the runner replaces inventory and traps the DA boundary.
private func reconnectExpect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

private enum LidReconnectQA {
    static var snapshot: SleepAutomaticInventorySnapshot?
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
        SettingsStore.forceFallbackEnabled = false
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
        print("LidReconnectAppIntegration: PASS (completed lid episode, coalescing, manual mount, exact target, protected siblings, automatic/manual overlap, BSD reuse, force budget, open/reclose, setting cancellation)")
    }
}

// Only the isolated integration binary substitutes the kernel syscall and recognizes its
// own disposable disk image as an external SSD. All DA requests and inventories below are real.
private enum ImageForceQA {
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
    fileprivate func knowsImage(_ uuid: String) -> Bool {
        queue.sync { knownSSDLayouts[uuid] != nil }
    }
    fileprivate func mountedBackup(_ uuid: String) -> Bool {
        queue.sync { currentMountedDiskInfosOnQueue()?.values.first { $0.volumeUUID == uuid }?.isTimeMachine == true }
    }
}

extension AppDelegate {
    fileprivate func verifyImageCommands(uuid: String, path: String) {
        let inventory = DAInventory.shared
        configureSSDMountDeferral()
        inventory.start()
        var oldTarget: SleepRemountTarget?
        func reply(_ value: String) { print(value); fflush(stdout) }
        reply("READY")
        while let command = readLine() {
            switch command {
            case "known": reply(inventory.knowsImage(uuid) ? "yes" : "no")
            case let line where line.hasPrefix("backup:"):
                reply(inventory.mountedBackup(String(line.dropFirst("backup:".count))) ? "yes" : "no")
            case "exclude": ExcludedVolumes.add(uuid); reply("ok")
            case let line where line.hasPrefix("exclude:"):
                ExcludedVolumes.add(String(line.dropFirst("exclude:".count))); reply("ok")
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
                let work = schedule.flatMap { sleepEpisodeCoordinator.claimRemount($0.token) }
                autoEjectStateLock.unlock()
                for target in work?.disks ?? [] {
                    _ = tryRemount(target: target, delays: [0])
                }
                autoEjectStateLock.lock()
                if let work { _ = sleepEpisodeCoordinator.finishRemount(work.token, canceledDisks: []) }
                autoEjectStateLock.unlock()
                reply("ok")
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
        defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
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
            AppDelegate().verifyLidReconnectIntegration()
        }
    }
}
