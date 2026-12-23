// Compiled only into the disposable app by test-manual-disk-integration.py --history.
private func verifyHistory(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fputs("FAIL \(message)\n", stderr); exit(1) }
}

private extension LsofInspector {
    static func verifyVolumePaths() {
        let records = """
        p101
        cEditor
        f1
        ar
        n/Volumes/Work/notes.txt
        f2
        aw
        n/Volumes/Work Backup/similar.txt
        p102
        cOther
        n/Volumes/Work Backup/notes.txt
        p103
        cOther
        n/tmp/Volumes/Work/notes.txt
        p104
        cFinder
        f3
        au
        n/Volumes/Work
        pbad
        n/Volumes/Work/file
        """
        let processes = parse(Data(records.utf8), volumePath: "/Volumes/Work")
        let pids = processes.map(\.pid)
        verifyHistory(pids.sorted() == [101, 104], "blocker must belong to the selected volume, got \(pids)")
        verifyHistory(processes.first { $0.pid == 101 }?.access == ["r"] &&
                      processes.first { $0.pid == 104 }?.access == ["r", "w"], "access is scoped to matching files")
        let details = report(for: processes, volumePath: "/Volumes/Work")
        verifyHistory(details.contains("notes.txt") && !details.contains("similar.txt") &&
                      details.contains(String(localized: "Read and write access")), "localized open files")
    }
}

private func verifyForceFailureEvidence() {
    for normalSucceeded in [false, true] {
        let coordinator = SleepUnmountEscalationCoordinator()
        coordinator.consume(.normalCallbackTimedOut, allowsForceFallback: true)
        coordinator.consume(.forceCallbackFailure(.exclusiveAccess),
                            terminal: .evidence(.callbackFailure(.exclusiveAccess, "force"), requestWasForced: true),
                            allowsForceFallback: true)
        verifyHistory(coordinator.terminalSnapshot() == nil, "normal may still succeed")
        if normalSucceeded {
            coordinator.consume(.normalCallbackSuccess, terminal: .evidence(.callbackSuccess, requestWasForced: false),
                                allowsForceFallback: true)
            guard case .evidence(.callbackSuccess, false) = coordinator.wait(timeout: 0) else {
                verifyHistory(false, "late normal success must win")
                return
            }
        } else {
            coordinator.consume(.normalCallbackFailure(.busy),
                                terminal: .evidence(.callbackFailure(.busy, "normal"), requestWasForced: false),
                                allowsForceFallback: true)
            guard case .evidence(.callbackFailure(.exclusiveAccess, "force"), true) = coordinator.wait(timeout: 0) else {
                verifyHistory(false, "late normal decline replaced the original Force error")
                return
            }
        }
    }
}

private enum HistoryDiskFixture {
    // The test starts one command and waits for its reservation to finish before reconfiguring.
    static var identity: ManualDiskIdentity!
    static var replacement: ManualDiskIdentity!
    static var changeAt = 0
    static var reads = 0
    static var writing = false
    static var allowWrite = false
    static var confirmations = 0
    static var inspections = 0
    static var imageAttached = false
    static var attachDuringQuery = false
    static var busyVolume = ""
    static var ioActive = Set<String>()
    static var filesChecked = 0
    static var sample: ManualActivitySample {
        .init(counters: ["qa1": (0, 0), "qa2": (0, 0), "qa3": (0, 0)], recent: ioActive)
    }
    static var images: DriveImageIndex? {
        let entry: [String: Any] = ["image-path": "/Volumes/qa1/Library.sparsebundle",
            "system-entities": [["mount-point": "/Volumes/qa1/Photos_SD", "dev-entry": "/dev/disk90000"]]]
        let data = try! PropertyListSerialization.data(fromPropertyList: ["images": imageAttached ? [entry] : []],
                                                       format: .binary, options: 0)
        return DriveImageIndex(plist: data)
    }
    static func openFiles(_ path: String) -> ([BlockingProcess], String, Bool) {
        filesChecked += 1
        if attachDuringQuery { imageAttached = true }
        if path == busyVolume || path == "/Volumes/qa1/Photos_SD" {
            return ([BlockingProcess(pid: 999900, command: "FixturePhotos",
                        openFiles: [path + "/Library/Photo.jpg"], access: ["r"])], "", false)
        }
        return ([], "No blockers", false)
    }
    static var submitted: [SleepUnmountGroupKey] = []
    static var plannedRequests: [SleepUnmountRequest] = []
    static var failedDisks: Set<String>?
    static var inventory: SleepAutomaticInventorySnapshot?
    static var testingSleep = false
    static var finalMount = ""
    static var sleepExecutable: String { finalMount == "commandFailed" ? "/usr/bin/false" : "/usr/bin/true" }
    static var sleepLaunches = 0
    static var archives: [String] = []
    static var unchecked: Set<String> = []
    static var alerts: [String] = []
    static var icons: [String] = []
    static var libraryQuits = 0

    static func readIdentity() -> ManualDiskIdentity? {
        reads += 1
        return changeAt > 0 && reads >= changeAt ? replacement : identity
    }

    static func confirm() -> Bool {
        confirmations += 1
        return allowWrite
    }

}

extension AppDelegate {
    private func historyUnmount(_ requests: [SleepUnmountRequest], attempt: EjectAndSleepAttemptID?,
                                results: ManualDiskResultLedger?) -> SleepEjectBatchResult {
        if let scope = results?.batchScope {
            verifyHistory(requests.allSatisfy { !$0.allowsForceFallback && $0.enforceProtectionClosure == (scope == .quick) },
                          "safe batch must never force, including retry")
        }
        HistoryDiskFixture.plannedRequests = requests
        HistoryDiskFixture.submitted.append(contentsOf: requests.map(\.key))
        if let failed = HistoryDiskFixture.failedDisks {
            let labels = SleepUnmountBatchPresentationPolicy.labelsByRequest(requests)
            for request in requests {
                let outcome: ManualDiskOutcome = failed.contains(request.wholeDiskBSD ?? "") ? .failed : .ejected
                for (target, label) in zip(request.targets, labels[request.key] ?? []) {
                    results?.record(key: target.volumePath, name: label, outcome: outcome)
                }
            }
            let summary = results?.summary
            return SleepEjectBatchResult(attempted: requests.flatMap { $0.targets.map(\.name) },
                success: summary?.succeeded ?? [], failure: summary?.failed.map { ($0, "busy") } ?? [],
                remountTargets: [], manualAttemptID: nil)
        }
        var clean = Set<SleepRemountTarget>()
        for request in requests {
            guard let identity = Self.manualIdentity(for: request) else { continue }
            clean.insert(Self.sleepRemountTarget(for: identity))
            if let attempt {
                for target in request.targets {
                    results?.record(key: target.volumePath, name: target.name, outcome: .ejected)
                }
                recordManualEjectAndSleepEvent(.clean(.normal), identity: identity, attemptID: attempt)
            }
        }
        let names = requests.flatMap { $0.targets.map(\.name) }
        return SleepEjectBatchResult(attempted: names, success: names, failure: [],
                                     remountTargets: clean, manualAttemptID: attempt)
    }
}

private extension DAInventory {
    // Only the OS mount table and physical identity are synthetic. Run the app's final check.
    private func historyMountedVolumes() -> [String: DiskInfo]? {
        func volume(_ bsd: String, _ bus: String, _ name: String, internalDevice: Bool = false) -> DiskInfo {
            DiskInfo(bsd: bsd + "s1", wholeDiskBSD: bsd, mediaRegistryEntryID: nil,
                     isWholeDisk: false, isInternal: internalDevice, isRemovable: bus == "Secure Digital",
                     isEjectable: false, busProtocol: bus, mountPath: "/Volumes/" + name,
                     volumeName: name, volumeUUID: nil, mediaContent: nil)
        }
        physicalGenerations["disk99991"] = 700
        var rows = [volume("disk0", "PCI-Express", "System", internalDevice: true),
                    volume("disk1", "Disk Image", "Installer"), volume("disk2", "USB", "EFI")]
        switch HistoryDiskFixture.finalMount {
        case "new": rows.append(volume("disk99992", "USB", "Backup"))
        case "card": rows.append(volume("disk99993", "Secure Digital", "SD", internalDevice: true))
        case "original": rows.append(volume("disk99991", "USB", "A"))
        case "unavailable": return nil
        case "empty": return [:]
        case "clear", "commandFailed": break
        default: return nil
        }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.bsd, $0) })
    }
}

private enum HistoryMountSubmission {
    case request(StickyAsyncEvidence<SleepDAMountEvidence>), unavailable(String)
}

private enum HistoryMountFixture {
    static let disks = (1...2).map {
        SleepRemountTarget(wholeDiskBSD: "disk9999\($0)", physicalGeneration: 1, mediaRegistryEntryID: UInt64($0))
    }
    static var live = disks
    static var succeed = true
    static var opened: [String] = []

    static func target(_ bsd: String, _ entry: UInt64?) -> SleepRemountTarget? {
        live.first { $0.wholeDiskBSD == bsd && $0.mediaRegistryEntryID == entry }
    }

    static func paths(for target: SleepRemountTarget) -> [String] {
        guard let index = disks.firstIndex(of: target) else { return [] }
        return ["/Volumes/Shared-\(index + 1)"]
    }

    static func reply(to target: SleepRemountTarget) -> HistoryMountSubmission {
        let evidence = StickyAsyncEvidence<SleepDAMountEvidence>()
        evidence.finishOnce(succeed ? .callbackSuccess : .callbackFailure("fixture"))
        return .request(evidence)
    }

    static func open(_ path: String) -> Bool { opened.append(path); return true }
}

private enum HistoryFocusFixture {
    static var calls = 0
    static var timers: [(delay: Double, action: () -> Void)] = []

    static func schedule(after delay: Double, action: @escaping () -> Void) {
        timers.append((delay, action))
    }

    static func deliver() {
        let pending = timers
        timers = []
        for timer in pending.sorted(by: { $0.delay < $1.delay }) { timer.action() }
    }
}

private final class HistoryStatusWindow: NSWindow {
    static var fixture: HistoryStatusWindow?
    var frontRequests = 0
    override func orderFrontRegardless() { frontRequests += 1 }
}

// Only the disposable QA application uses this subclass. Queue the entire gesture
// when AppKit first asks for tracking input, before other events can select a row.
private final class HistoryMenuApplication: NSApplication {
    var beginGesture: (() -> Void)?

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?,
                            inMode mode: RunLoop.Mode, dequeue flag: Bool) -> NSEvent? {
        if mode == .eventTracking, flag, let beginGesture {
            self.beginGesture = nil
            beginGesture()
        }
        return super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: flag)
    }
}

// The runner records entry into the real row handlers in its temporary copy.
// In particular a lost mouse-up must not count as a successful drag cancellation.
enum HistoryMenuInput {
    static var observe: ((NSEvent) -> Void)?

    static func verify(_ received: [NSEvent], expected: [NSEvent], gesture: String, timedOut: Bool) {
        let details = "menu input \(gesture) expected=\(expected.map { $0.type.rawValue }) " +
                      "received=\(received.map { $0.type.rawValue }) timeout=\(timedOut)"
        verifyHistory(received.count == expected.count, details)
        for (actual, sent) in zip(received, expected) {
            verifyHistory(actual.type == sent.type, details)
            verifyHistory(actual.windowNumber == sent.windowNumber && abs(actual.timestamp - sent.timestamp) < 0.000001,
                          "unrelated event in \(details)")
            verifyHistory(actual.locationInWindow == sent.locationInWindow && actual.modifierFlags == sent.modifierFlags,
                          "changed position or modifiers in \(details)")
            if sent.type == .keyDown { verifyHistory(actual.keyCode == sent.keyCode, "wrong key in \(details)") }
        }
        verifyHistory(!timedOut, details)
    }
}

private enum HistoryCacheFixture {
    static var daInventory: (drives: [ExternalDrive], unmounted: [UnmountedExternal])?
    static var daTimestamp: Date?
    static var fallbackList: DiskUtilExternalList?
    static var diskListFailed = false
    static var mounted = MountedExternalDrives(drives: [], mountedWholeDiskBSDs: [])
    static let started = DispatchSemaphore(value: 0)
    static let continueLoad = DispatchSemaphore(value: 0)
    static func transportInfo(for bsd: String) -> [String: Any]? {
        switch bsd {
        case "disk99980": return ["BusProtocol": "Disk Image"]
        case "disk99981": return ["BusProtocol": "Virtual Interface"]
        case "disk99982": return nil
        default: return ["BusProtocol": "USB", "VirtualOrPhysical": "Virtual"]
        }
    }

    static func diskList() -> DiskUtilExternalList? {
        if let fallbackList { return fallbackList }
        started.signal()
        verifyHistory(continueLoad.wait(timeout: .now() + 5) == .success, "unexpected background inventory load")
        return diskListFailed ? nil : DiskUtilExternalList(entries: [])
    }
}

private enum HistoryLoginFixture {
    static var status = SMAppService.Status.notRegistered
}

extension OnboardingWindowController {
    fileprivate func verifyLoginStatus(_ expected: SMAppService.Status) {
        refreshAll()
        let registered = expected == .enabled || expected == .requiresApproval
        verifyHistory(loginToggle.state == (registered ? .on : .off), "login toggle status=\(expected.rawValue)")
        verifyHistory(loginHint.alphaValue == (expected == .requiresApproval ? 1 : 0),
                      "login help status=\(expected.rawValue)")
    }
}

extension AppDelegate {
    fileprivate func verifyHistoricalCommands() {
        LsofInspector.verifyVolumePaths()
        verifyForceFailureEvidence()
        let window = HistoryStatusWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        HistoryStatusWindow.fixture = window
        setupStatusItem()
        defer { statusCharacterAnimator.invalidate(); NSStatusBar.system.removeStatusItem(statusItem) }
        verifyHistory(window.frame.height > 0 && window.frontRequests == 1, "zero-height status window was not registered")
        verifyCacheRefresh()
        verifyFailedMenuRefresh()
        verifyMenuInvariants()
        verifyInventoryOrder()
        let fixture = HistoryDiskFixture.self
        let url = URL(fileURLWithPath: "/Volumes/DiskOUT-History-Fixture")
        let drive = ExternalDrive(name: "같은 이름", url: url, kind: .disk, volumeUUID: nil, isTimeMachine: false)
        // Change at initial read, background validation, after quitting, or final DA snapshot.
        for stage in 0...4 {
            for changedField in ["generation", "media", "bsd"] {
                for decision in ["idle", "cancel", "confirm"] {
                    let bsd = "disk99991"
                    let original = ManualDiskIdentity(session: diskIdentitySession, wholeDiskBSD: bsd,
                                                      generation: 700, mediaRegistryEntryID: 71)
                    let other = ManualDiskIdentity(session: diskIdentitySession,
                                                   wholeDiskBSD: changedField == "bsd" ? "disk99992" : bsd,
                                                   generation: changedField == "generation" ? 701 : 700,
                                                   mediaRegistryEntryID: changedField == "media" ? 72 : 71)
                    fixture.identity = original
                    fixture.replacement = other
                    fixture.changeAt = stage < 4 ? stage : 0
                    fixture.reads = 0
                    fixture.confirmations = 0
                    fixture.inspections = 0
                    fixture.writing = decision != "idle"
                    fixture.allowWrite = decision == "confirm"
                    fixture.submitted = []
                    let current = stage == 0 ? original : other
                    let disk = SleepDiskIdentity(wholeDiskBSD: current.wholeDiskBSD, generation: current.generation,
                                                 mediaRegistryEntryID: current.mediaRegistryEntryID)
                    fixture.inventory = .init(volumes: [.init(drive: drive, identity: disk, isEjectTarget: true)], revision: 1)
                    startManualEject(url: url, name: drive.name, expected: original, appsToQuit: ["invalid.diskout.history.fixture"])
                    let deadline = Date().addingTimeInterval(3)
                    while manualDiskCommands.isBusy && Date() < deadline {
                        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                    }
                    let detail = "stage=\(stage) field=\(changedField) decision=\(decision)"
                    verifyHistory(!manualDiskCommands.isBusy, "stuck reservation \(detail)")
                    let shouldSubmit = stage == 0 && decision != "cancel"
                    let expected: [SleepUnmountGroupKey] = shouldSubmit ? [.physicalDisk(bsd: bsd, generation: 700, mediaRegistryEntryID: 71)] : []
                    verifyHistory(fixture.submitted == expected, "wrong unmount \(detail), recorded=\(fixture.submitted)")
                    let shouldConfirm = (stage == 0 || stage == 4) && decision != "idle"
                    verifyHistory(fixture.confirmations == (shouldConfirm ? 1 : 0), "write recheck \(detail)")
                    let shouldInspect = stage != 1 && stage != 2
                    verifyHistory(fixture.inspections == (shouldInspect ? 1 : 0), "stale blocker recheck \(detail)")
                    let expectedOutcome: ManualDiskOutcome
                    if shouldConfirm && decision == "cancel" {
                        expectedOutcome = .canceled
                    } else {
                        expectedOutcome = shouldSubmit ? .ejected : .absent
                    }
                    while manualOperationTitle != expectedOutcome.title && Date() < deadline {
                        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                    }
                    verifyHistory(manualOperationTitle == expectedOutcome.title,
                                  "wrong retry result \(detail), got \(manualOperationTitle ?? "nil")")
                }
            }
        }
        verifyHistoricalMenu()
        verifyFinderTarget()
        verifyMixedMountResults()
        verifyUpdateFocus()
        verifyBackupProtection()
        verifySleepTransitions()
        verifyDriveTools()
        verifySeparateEjectChoices()
    }

    private func verifySeparateEjectChoices() {
        let app = AppDelegate()
        app.statusItem = statusItem
        let f = HistoryDiskFixture.self
        f.testingSleep = true
        f.changeAt = 0
        f.imageAttached = false
        f.attachDuringQuery = false
        f.busyVolume = ""
        f.ioActive = []
        f.submitted = []
        f.failedDisks = nil
        f.libraryQuits = 0
        f.identity = .init(session: app.diskIdentitySession, wholeDiskBSD: "disk99991",
                           generation: 700, mediaRegistryEntryID: 71)
        func drive(_ n: UInt64) -> SleepAutomaticVolumeSnapshot {
            .init(drive: ExternalDrive(name: "QA\(n)", url: URL(fileURLWithPath: "/Volumes/qa\(n)"),
                    kind: .disk, volumeUUID: "test-\(n)", isTimeMachine: false),
                  identity: .init(wholeDiskBSD: "disk9999\(n)", generation: 700,
                                  mediaRegistryEntryID: 70 + n, mountedVolumeBSDs: ["disk9999\(n)s1"]),
                  isEjectTarget: true)
        }
        f.inventory = .init(volumes: [drive(1), drive(2)], revision: 1)
        let path = drive(1).drive.url.path
        let retry = ManualEjectRetryTarget(path: path, name: "QA1", identity: f.identity,
                                            mountedVolumeBSDs: ["disk99991s1"])
        defer {
            f.testingSleep = false
            f.failedDisks = nil
            ScreenSaverEject.enabled = false
            AutoEjectPause.set(nil)
        }
        ExcludedVolumes.uuids = []
        AutoEjectPause.set(nil)
        ForcedSleepEject.enabled = true
        func forcedSleep(_ active: Set<String>, unknown: Set<String> = [], exclude: Set<String> = [],
                         submitted: Int, expected: [String], revision: UInt64 = 7) {
            let forced = AppDelegate()
            forced.statusItem = statusItem
            f.inventory = .init(volumes: [drive(1), drive(2)], revision: revision)
            f.ioActive = active
            f.unchecked = unknown
            ExcludedVolumes.uuids = exclude
            f.submitted = []
            f.archives = []
            f.alerts = []
            let allowed = forced.performForcedSleepEject(operation: "archive", totalStarted: Date(),
                forceClaims: SleepEpisodeForceClaimLedger(), deadline: Date().addingTimeInterval(3))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            verifyHistory(allowed && f.submitted.count == submitted, "forced sleep must acknowledge without forcing")
            verifyHistory(f.alerts.count == (expected.isEmpty ? 0 : 1) && f.archives.count == f.alerts.count,
                          "one archive per sleep with remaining drives")
            if let body = f.archives.first {
                verifyHistory(body.components(separatedBy: "\n").sorted() == expected.sorted(),
                              "unexpected causes or names: \(body) vs \(expected)")
            }
        }
        forcedSleep(["qa1"], submitted: 1, expected: ["QA1 — \(ManualDiskOutcome.inUse.title)"])
        forcedSleep(["qa2"], unknown: ["qa1"], submitted: 0, expected: [
            "QA1 — \(ManualDiskOutcome.unchecked.title)", "QA2 — \(ManualDiskOutcome.inUse.title)"])
        forcedSleep([], exclude: ["test-1"], submitted: 1, expected: ["QA1 — \(ManualDiskOutcome.excluded.title)"])
        let missing = String(localized: "Eject not confirmed")
        forcedSleep([], submitted: 0, expected: ["QA1 — \(missing)", "QA2 — \(missing)"], revision: 8)
        forcedSleep([], submitted: 2, expected: [])
        ForcedSleepEject.enabled = false
        f.inventory = .init(volumes: [drive(1), drive(2)], revision: 1)
        f.submitted = []
        print("Forced sleep archives: PASS (busy, unknown, excluded, changed, clear)")
        for lid in [true, false] {
            for manual in [true, false] {
                SettingsStore.lidForceEnabled = lid
                SettingsStore.manualForceEnabled = manual
                _ = app.manualWholeDiskUnmount(volumePath: path, expectedIdentity: f.identity,
                                                manualResults: ManualDiskResultLedger())
                verifyHistory(f.plannedRequests.count == 1 && !f.plannedRequests[0].allowsForceFallback,
                              "manual eject never authorizes automatic force")
                _ = app.ejectAllForSleep(operationID: "test", applyExcludeFilter: false, trigger: .ejectAndSleep,
                        forceClaims: SleepEpisodeForceClaimLedger(), manualResults: ManualDiskResultLedger())
                verifyHistory(f.plannedRequests.count == 2 && f.plannedRequests.allSatisfy { !$0.allowsForceFallback },
                              "Eject and Sleep must start normally even if the manual option is enabled")
                _ = app.ejectAllForSleep(operationID: "test", trigger: .lidClose, forceClaims: SleepEpisodeForceClaimLedger())
                verifyHistory(f.plannedRequests.count == 2 && f.plannedRequests.allSatisfy { $0.allowsForceFallback == lid },
                              "lid force follows the lid switch only")
                f.plannedRequests = []
                let stale = ManualEjectRetryTarget(path: path, name: retry.name, identity: retry.identity,
                                                    mountedVolumeBSDs: ["different-sibling"])
                _ = app.manualWholeDiskUnmount(volumePath: path, expectedIdentity: f.identity,
                                                manualResults: ManualDiskResultLedger(),
                                                manualRecovery: .init(target: stale, forceIfBusy: false))
                verifyHistory(f.plannedRequests.isEmpty, "reject changed siblings after waiting for apps to quit")
                _ = app.manualWholeDiskUnmount(volumePath: path, expectedIdentity: f.identity,
                                                manualResults: ManualDiskResultLedger(),
                                                manualRecovery: .init(target: retry, forceIfBusy: false))
                verifyHistory(f.plannedRequests.count == 1 && !f.plannedRequests[0].allowsForceFallback,
                              "quit apps and retry remains normal only")
                f.plannedRequests = []
                _ = app.manualWholeDiskUnmount(volumePath: path, expectedIdentity: f.identity,
                                                manualResults: ManualDiskResultLedger(),
                                                manualRecovery: .init(target: retry, forceIfBusy: true))
                verifyHistory(manual ? f.plannedRequests.count == 1 && f.plannedRequests[0].allowsForceFallback :
                              f.plannedRequests.isEmpty, "one authorized retry cannot affect the second disk")
            }
        }
        let second = ManualEjectRetryTarget(path: drive(2).drive.url.path, name: "QA2",
            identity: .init(session: app.diskIdentitySession, wholeDiskBSD: "disk99992",
                            generation: 700, mediaRegistryEntryID: 72), mountedVolumeBSDs: ["disk99992s1"])
        func retrySleep(_ targets: [ManualEjectRetryTarget], enabled: Bool, force: Bool, count: Int) {
            SettingsStore.manualForceEnabled = enabled
            f.plannedRequests = []
            let result = app.ejectAllForSleep(operationID: "retry", applyExcludeFilter: false,
                trigger: .ejectAndSleep, forceClaims: SleepEpisodeForceClaimLedger(),
                manualAttemptStartedAtNanoseconds: DispatchTime.now().uptimeNanoseconds,
                sleepRetry: SleepRetry(targets: targets, forceIfBusy: force),
                manualResults: ManualDiskResultLedger(requestsSleep: true))
            verifyHistory(f.plannedRequests.count == count && f.plannedRequests.allSatisfy { $0.allowsForceFallback == force },
                          "wrong retry targets enabled=\(enabled) force=\(force) expected=\(count) got=\(f.plannedRequests) errors=\(result.failure)")
            verifyHistory((result.manualAttemptID != nil) == (count > 0), "never arm sleep on a stale retry")
            if let id = result.manualAttemptID {
                guard case .requestSleep = app.evaluateManualEjectAndSleepAttempt(id) else {
                    verifyHistory(false, "fully confirmed retries should reach the sleep gate")
                    return
                }
                _ = app.manualEjectAndSleepPolicy.finishSleepRequest(succeeded: true, attemptID: id)
            }
        }
        retrySleep([retry], enabled: true, force: true, count: 0)
        retrySleep([retry, second], enabled: false, force: true, count: 0)
        retrySleep([retry, second], enabled: true, force: false, count: 2)
        retrySleep([retry, second], enabled: true, force: true, count: 2)
        print("Sleep recovery scope: PASS (new drive, force disabled, normal retry, two explicit busy targets)")
        LibraryAppManagement.enabled = true
        LidCloseEject.enabled = true
        DisplaySleepEject.enabled = true
        ExcludedVolumes.uuids = ["test-1", "test-2"]
        f.submitted = []
        _ = app.performSystemSleepEject(operation: "protected", totalStarted: Date(), reason: "clamshell",
            trigger: .lidClose, forceClaims: SleepEpisodeForceClaimLedger(), deadline: Date().addingTimeInterval(3))
        let protectedScreen = app.sleepEpisodeCoordinator.displayDidSleep()
        _ = app.performDisplaySleepEject(operation: "protected", displayGeneration: protectedScreen, totalStarted: Date(),
            forceClaims: SleepEpisodeForceClaimLedger(), deadline: Date().addingTimeInterval(3))
        app.sleepEpisodeCoordinator.displayDidWake()
        verifyHistory(f.submitted.isEmpty && f.libraryQuits == 0, "skip library quit if all drives are protected")
        ExcludedVolumes.uuids = []
        let prefix = "com.yongza.diskout.qa." + UUID().uuidString
        let start = Notification(name: .init(prefix + ".start"))
        let stop = Notification(name: .init(prefix + ".stop"))
        ScreenSaverEject.enabled = false
        app.screenSaverStarted(start)
        verifyHistory(app.currentSleepEjectTask() == nil, "display setting must not enable saver")
        DisplaySleepEject.enabled = false
        ScreenSaverEject.enabled = true
        AutoEjectPause.set(.halfHour)
        app.screenSaverStarted(start)
        verifyHistory(app.currentSleepEjectTask() == nil, "pause also disables screen saver")
        AutoEjectPause.set(nil)
        f.ioActive = ["qa1"]
        app.screenSaverStarted(start)
        app.screenSaverStarted(start)
        let done = DispatchSemaphore(value: 0)
        app.sleepEjectQueue.async { done.signal() }
        verifyHistory(done.wait(timeout: .now() + 5) == .success, "saver worker finished")
        verifyHistory(f.submitted == [.physicalDisk(bsd: "disk99992", generation: 700, mediaRegistryEntryID: 72)]
                      && f.plannedRequests.first?.allowsForceFallback == false && f.libraryQuits == 0,
                      "saver start must be idempotent, skip busy, never force or quit")
        let current = app.sleepEpisodeCoordinator.screenSaverGeneration!
        var sent = 0
        _ = app.authorizeScreenSaverSubmission(current, forced: true) { sent += 1 }
        _ = app.authorizeScreenSaverSubmission(current, forced: false) { sent += 1 }
        app.screensDidSleep()
        app.screenSaverStopped(stop)
        _ = app.authorizeScreenSaverSubmission(current, forced: false) { sent += 1 }
        verifyHistory(sent == 1 && !app.sleepEpisodeCoordinator.hasRemountWork,
                      "reject force, late submission and early remount when the panel is dark")
        verifyHistory(!SettingsStore.lidSoundsEnabled, "default is silent")
        verifyHistory(Self.accessibilityValue(forResultSymbol: "checkmark.circle.fill") ==
                      String(localized: "Disk operation completed"), "one success is not an all-clear")
        // Use private notification names. Never simulate a real screen saver for other apps.
        let observer = AppDelegate()
        observer.statusItem = statusItem
        let center = DistributedNotificationCenter.default()
        observer.setupScreenSaverObservers(start: start.name, stop: stop.name)
        defer { center.removeObserver(observer) }
        f.inventory = .init(volumes: [], revision: 2)
        func waitForSignal(_ condition: () -> Bool) {
            let limit = Date().addingTimeInterval(3)
            while !condition() && Date() < limit {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            verifyHistory(condition(), "distributed notification did not reach the app")
        }
        func drain(_ instance: AppDelegate) {
            let returned = DispatchSemaphore(value: 0)
            instance.sleepEjectQueue.async { returned.signal() }
            verifyHistory(returned.wait(timeout: .now() + 5) == .success, "queued sleep work timed out")
        }
        center.postNotificationName(start.name, object: nil, userInfo: ["force": "true"], deliverImmediately: true)
        waitForSignal { observer.sleepEpisodeCoordinator.screenSaverGeneration != nil }
        drain(observer)
        center.postNotificationName(stop.name, object: nil, userInfo: nil, deliverImmediately: true)
        waitForSignal { observer.sleepEpisodeCoordinator.screenSaverGeneration == nil }

        // Hold the old saver before it can submit, then deliver the next event and release it.
        // The worker must read a new snapshot only for an event that is still current.
        f.inventory = .init(volumes: [drive(2)], revision: 3)
        LibraryAppManagement.enabled = false
        DisplaySleepEject.enabled = true
        for transition in ["display", "wake", "restart", "disable"] {
            let racing = AppDelegate()
            racing.statusItem = statusItem
            f.submitted = []
            racing.sleepEjectQueue.suspend()
            racing.screenSaverStarted(start)
            if transition == "restart" {
                racing.screenSaverStopped(stop)
                racing.screenSaverStarted(start)
            } else {
                racing.screensDidSleep()
                racing.screensDidSleep()
                racing.screenSaverStopped(stop)
                if transition == "wake" { racing.screensDidWake() }
                if transition == "disable" { DisplaySleepEject.enabled = false }
            }
            racing.sleepEjectQueue.resume()
            drain(racing)
            // notify(queue: .main) is queued before the serial worker returned.
            var drained = false
            DispatchQueue.main.async { drained = true }
            waitForSignal { drained }
            drain(racing)
            let expected = (transition == "display" || transition == "restart") ? 1 : 0
            verifyHistory(f.submitted.count == expected && f.plannedRequests.allSatisfy { !$0.allowsForceFallback },
                          "missed/duplicate or stale eject for \(transition) \(f.submitted.count)")
            DisplaySleepEject.enabled = true
        }
        print("Eject choices: PASS (4 switch combinations, distributed events, 4 saver races, pause, protected apps, accessibility)")
    }

    private func verifyDriveTools() {
        let fixture = HistoryDiskFixture.self
        let app = AppDelegate()
        app.statusItem = statusItem
        fixture.testingSleep = true
        fixture.writing = false
        fixture.changeAt = 0
        fixture.submitted = []
        fixture.identity = .init(session: app.diskIdentitySession, wholeDiskBSD: "disk99991",
                                 generation: 700, mediaRegistryEntryID: 71)
        fixture.replacement = .init(session: app.diskIdentitySession, wholeDiskBSD: "disk99991",
                                    generation: 701, mediaRegistryEntryID: 72)
        defer {
            app.inspectionWindow?.close()
            fixture.testingSleep = false
            fixture.failedDisks = nil
            AutoEjectPause.set(nil)
        }
        func volume(_ n: UInt64, generation: UInt64 = 700) -> SleepAutomaticVolumeSnapshot {
            let drive = ExternalDrive(name: "QA SSD", url: URL(fileURLWithPath: "/Volumes/qa\(n)"),
                                      kind: .disk, volumeUUID: nil, isTimeMachine: false)
            return .init(drive: drive, identity: .init(wholeDiskBSD: "disk9999\(n)", generation: generation,
                         mediaRegistryEntryID: 70 + n, mountedVolumeBSDs: ["disk9999\(n)s1"]), isEjectTarget: true)
        }
        func menu() -> NSMenu {
            let menu = NSMenu()
            app.populateMenu(menu, snapshot: .init(drives: [volume(1).drive, volume(2).drive],
                             unmounted: [], createdAt: Date(), refreshError: nil), isRefreshing: false)
            verifyHistory(menu.size.width < 700, "localized menu width")
            return menu
        }
        func waitFor(_ message: String, until ready: () -> Bool) {
            let end = Date().addingTimeInterval(4)
            while !ready() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            verifyHistory(ready(), message)
        }
        let choices = menu().items.first { $0.title == String(localized: "Apps Using Drives") }?.submenu
        verifyHistory(choices?.items.map(\.title) == ["/Volumes/qa1", "/Volumes/qa2"], "same-name inspection menu")
        let originalAppearance = NSApp.appearance
        for changed in [false, true] {
            NSApp.appearance = NSAppearance(named: changed ? .darkAqua : .aqua)
            fixture.reads = 0
            fixture.changeAt = changed ? 2 : 0
            app.inspectDriveApps(choices!.items[0])
            let text = app.inspectionText
            let scroll = text?.enclosingScrollView
            let expected = changed
                ? String(localized: "The original disk is no longer available. Choose the disk from the menu.")
                : "No blockers"
            waitFor("inspection on changed disk \(changed)") { text?.string == expected }
            verifyHistory(text?.isEditable == false && (scroll?.bounds.width ?? 0) >= UI.inspectionMinimumSize.width,
                          "read-only inspection layout")
            if !changed {
                let button = app.inspectionRefresh!
                verifyHistory(button.isEnabled && button.keyEquivalent == "r", "refresh is available")
                fixture.imageAttached = true
                let previousCount = fixture.filesChecked
                app.refreshDriveApps(button)
                app.refreshDriveApps(button)
                waitFor("nested image refresh") { button.isEnabled }
                verifyHistory(text?.string.contains("Photos_SD") == true && text?.string.contains("FixturePhotos") == true &&
                              text?.string.contains("Library/Photo.jpg") == true && fixture.filesChecked == previousCount + 2,
                              "one refresh includes application, relative file and mounted image")
                fixture.imageAttached = false
                app.refreshDriveApps(button)
                waitFor("cleared image") { button.isEnabled && text?.string == "No blockers" }
            } else {
                verifyHistory(app.inspectionRefresh?.isEnabled == false, "stale drive cannot refresh")
            }
            app.inspectionWindow?.close()
        }
        NSApp.appearance = originalAppearance
        fixture.changeAt = 0
        let options = menu().items.first { $0.title == String(localized: "Pause Auto-Eject") }?.submenu
        verifyHistory(options?.items.map(\.tag) == [30, 60, 180], "pause choices")
        app.changeAutoEjectPause(options!.items[0])
        let paused = app.autoEjectPauseItem()
        verifyHistory(AutoEjectPause.isPaused && paused.title != options?.title, "visible pause deadline")
        DisplaySleepEject.enabled = true
        ForcedSleepEject.enabled = true
        LibraryAppManagement.enabled = true
        fixture.libraryQuits = 0
        let sleeping = AppDelegate()
        sleeping.screensDidSleep()
        sleeping.applyLidDiskMode(.closedForSleep)
        sleeping.systemWillSleep()
        verifyHistory(sleeping.currentSleepEjectTask() == nil && !ForcedSleepEject.allowsEject &&
                      !LidCloseEject.allowsEject && fixture.libraryQuits == 0 && fixture.submitted.isEmpty,
                      "paused automatic paths and inspection must not quit apps or eject disks")
        let first = SleepUnmountGroupKey.physicalDisk(bsd: "disk99991", generation: 700, mediaRegistryEntryID: 71)
        let second = SleepUnmountGroupKey.physicalDisk(bsd: "disk99992", generation: 700, mediaRegistryEntryID: 72)
        for scenario in ["excluded", "allIncludesExcluded", "open", "readWrite", "image", "lateImage", "both", "neither"] {
            app.lastEjectAt = .distantPast
            let original = volume(1)
            let drive = ExternalDrive(name: "Card", url: original.drive.url, kind: .sdCard,
                                      volumeUUID: "test-card", isTimeMachine: false)
            fixture.inventory = .init(volumes: [.init(drive: drive, identity: original.identity, isEjectTarget: true),
                                               volume(2)], revision: 1)
            fixture.failedDisks = []
            fixture.confirmations = 0
            fixture.submitted = []
            fixture.imageAttached = scenario == "image"
            fixture.attachDuringQuery = scenario == "lateImage"
            fixture.busyVolume = scenario == "open" ? "/Volumes/qa1" : ""
            fixture.ioActive = scenario == "both" ? ["qa1", "qa2"] : (scenario == "readWrite" ? ["qa1"] : [])
            ExcludedVolumes.setExcluded(["excluded", "allIncludesExcluded"].contains(scenario), for: "test-card")
            let all = scenario == "allIncludesExcluded"
            app.ejectAll(caller: all ? "menu" : "rightclick", scope: all ? .all : .quick)
            waitFor("safe batch \(scenario)") { !app.manualDiskCommands.isBusy }
            let full = all || scenario == "neither"
            let expected = full ? [first,second] : (scenario == "both" ? [] : [second])
            verifyHistory(fixture.confirmations == 0 && fixture.submitted == expected,
                          "selective submission \(scenario): \(fixture.submitted)")
            let result = app.lastEjectAllResults!.summary
            verifyHistory(result.failed.isEmpty && result.succeeded.count == expected.count &&
                          result.kept.count == 2 - expected.count, "distinct results \(scenario)")
            if !full {
                let reason: ManualDiskOutcome = scenario == "excluded" ? .excluded :
                    (["image", "lateImage"].contains(scenario) ? .attachedImage : .inUse)
                verifyHistory(result.kept.allSatisfy { $0.outcome == reason }, "hold reason \(scenario)")
                let titles = menu().items.map(\.title)
                verifyHistory(result.details.allSatisfy(titles.contains), "visible drive results \(scenario)")
            }
        }
        for scenario in ["replaced", "changedAtSubmission", "newSibling", "inventoryUnavailable", "busy", "confirm"] {
            app.lastEjectAt = .distantPast
            fixture.inventory = .init(volumes: [volume(1), volume(2)], revision: 1)
            fixture.failedDisks = ["disk99991"]
            fixture.submitted = []
            fixture.writing = false
            fixture.ioActive = []
            app.ejectAll(caller: "qa")
            waitFor("manual eject while paused") { !app.manualDiskCommands.isBusy }
            verifyHistory(fixture.submitted.count == 2, "manual eject must remain available")
            let retry = menu().items.first { $0.action == #selector(retryFailedEjections(_:)) }
            verifyHistory(retry != nil, "partial failure exposes retry")
            fixture.failedDisks = []
            fixture.submitted = []
            fixture.ioActive = scenario == "busy" ? ["qa1"] : []
            fixture.confirmations = 0
            fixture.changeAt = scenario == "replaced" ? 1 : 0
            let original = volume(1, generation: scenario == "changedAtSubmission" ? 701 : 700)
            let changed = SleepAutomaticVolumeSnapshot(drive: original.drive, identity: .init(
                wholeDiskBSD: "disk99991", generation: 700, mediaRegistryEntryID: 71,
                mountedVolumeBSDs: ["disk99991s1", "disk99991s2"]), isEjectTarget: true)
            fixture.inventory = scenario == "inventoryUnavailable" ? nil :
                .init(volumes: [scenario == "newSibling" ? changed : original, volume(2), volume(3)], revision: 2)
            app.retryFailedEjections(retry!)
            waitFor("retry \(scenario)") { !app.manualDiskCommands.isBusy }
            verifyHistory(fixture.submitted == (scenario == "confirm" ? [first] : []),
                          "retry touched a success, a replacement or an added disk")
            let expected: ManualDiskOutcome = scenario == "confirm" ? .ejected : (scenario == "busy" ? .inUse :
                (scenario == "inventoryUnavailable" ? .failed : .reselect))
            verifyHistory(app.lastEjectAllResults?.snapshot.first?.outcome == expected && fixture.confirmations == 0,
                          "retry result for \(scenario)")
            app.retryFailedEjections(retry!)
            verifyHistory(!app.manualDiskCommands.isBusy, "old retry action expired")
            fixture.changeAt = 0
        }
        app.changeAutoEjectPause(paused.submenu!.items[0])
        verifyHistory(!AutoEjectPause.isPaused && ForcedSleepEject.allowsEject && DisplaySleepEject.enabled &&
                      LidCloseEject.allowsEject && LibraryAppManagement.enabled, "early resume keeps settings")
        print("Drive tools: PASS (image lookup, refresh, replaced volume, pause, 8 selective batches, failed-only retry, resume)")
    }

    private func verifySleepTransitions() {
        let fixture = HistoryDiskFixture.self
        fixture.testingSleep = true
        defer { fixture.testingSleep = false }
        func volume(_ n: UInt64, backup: Bool = false, uuid: String? = nil) -> SleepAutomaticVolumeSnapshot {
            let name = "QA-\(n)-\(backup)"
            return .init(drive: ExternalDrive(name: name, url: URL(fileURLWithPath: "/Volumes/" + name),
                         kind: .disk, volumeUUID: uuid, isTimeMachine: backup),
                         identity: SleepDiskIdentity(wholeDiskBSD: "disk9999\(n)", generation: 700,
                                                     mediaRegistryEntryID: 70 + n), isEjectTarget: true)
        }
        let a = SleepRemountTarget(wholeDiskBSD: "disk99991", physicalGeneration: 700, mediaRegistryEntryID: 71)
        let b = SleepRemountTarget(wholeDiskBSD: "disk99992", physicalGeneration: 700, mediaRegistryEntryID: 72)
        ExcludedVolumes.uuids = ["qa-excluded"]
        DisplaySleepEject.enabled = true
        LibraryAppManagement.enabled = true
        for remaining in [true, false] {
            let app = AppDelegate()
            _ = app.sleepEpisodeCoordinator.recordCleanUnmountTargets([a], operationID: "prior", reason: "displaySleep")
            let timer = app.sleepEpisodeCoordinator.wakeDidOccur(source: .screen)!
            let protected = [volume(3), volume(3, backup: true), volume(4, uuid: "qa-excluded")]
            fixture.inventory = .init(volumes: remaining ? protected + [volume(2)] : protected, revision: 1)
            fixture.submitted = []
            fixture.libraryQuits = 0
            app.screensDidSleep()
            let task = app.currentSleepEjectTask()
            verifyHistory(task?.group.wait(timeout: .now() + 3) != .timedOut, "display eject did not finish")
            // The worker leaves its group before releasing the delegate. Keep the fixture
            // on the main thread until that block returns, including an already-cleared task.
            let workerReturned = DispatchSemaphore(value: 0)
            app.sleepEjectQueue.async { workerReturned.signal() }
            verifyHistory(workerReturned.wait(timeout: .now() + 3) == .success, "display eject worker did not return")
            let expected: [SleepUnmountGroupKey] = remaining ? [.physicalDisk(bsd: "disk99992", generation: 700, mediaRegistryEntryID: 72)] : []
            verifyHistory(fixture.submitted == expected, "display re-sleep missed a mounted disk or touched a protected sibling")
            verifyHistory(fixture.libraryQuits == 0, "pending remounts must not quit library apps again")
            verifyHistory(app.sleepEpisodeCoordinator.claimRemount(timer.token) == nil &&
                          app.autoEjectedDisks == (remaining ? [a, b] : [a]), "keep both clean targets and cancel the stale timer")
            app.screensDidSleep()
            verifyHistory(app.currentSleepEjectTask() == nil && fixture.submitted == expected,
                          "a duplicate screen sleep without a wake must not reissue the eject")
            app.sleepEpisodeCoordinator.displayDidWake()
            let next = app.sleepEpisodeCoordinator.wakeDidOccur(source: .screen)
            verifyHistory(next.flatMap { app.sleepEpisodeCoordinator.claimRemount($0.token) }?.disks ==
                          (remaining ? [a, b] : [a]), "next screen wake must restore exactly the clean drives")
        }
        DisplaySleepEject.enabled = false
        LibraryAppManagement.enabled = false
        fixture.inventory = .init(volumes: [volume(1)], revision: 1)
        for state in ["new", "card", "original", "unavailable", "empty", "commandFailed", "clear"] {
            let app = AppDelegate()
            app.statusItem = statusItem
            fixture.finalMount = state
            fixture.submitted = []
            fixture.sleepLaunches = 0
            fixture.alerts = []
            fixture.icons = []
            app.ejectAndSleep(caller: "history")
            let end = Date().addingTimeInterval(4)
            while Date() < end && (fixture.alerts.isEmpty || app.manualDiskCommands.isBusy) {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            let clear = state == "clear"
            verifyHistory(fixture.submitted == [.physicalDisk(bsd: "disk99991", generation: 700, mediaRegistryEntryID: 71)],
                          "a newly attached disk was included in the original command")
            verifyHistory(fixture.sleepLaunches == (clear || state == "commandFailed" ? 1 : 0), "incorrect sleep launch for \(state)")
            let title = clear ? String(localized: "All drives ejected") : String(localized: "Couldn't start sleep")
            verifyHistory(fixture.alerts == [title], "unexpected sleep notification for \(state): \(fixture.alerts)")
            verifyHistory(app.manualOperationTitle == (clear ? ManualDiskOutcome.ejected.title : title),
                          "menu and final sleep outcome disagree for \(state)")
            verifyHistory(fixture.icons.contains("checkmark.circle.fill") == clear, "premature green check for \(state)")
            verifyHistory(!app.manualDiskCommands.isBusy && app.manualEjectAndSleepCommandInFlight == clear,
                          "incorrect sleep reservation for \(state)")
            if clear { _ = app.cancelArmedManualEjectAndSleep(reason: "history") }
        }
        print("Sleep transitions: PASS (display re-sleep, duplicate events, protected siblings, wake, 7 final sleep checks)")
    }

    private func verifyBackupProtection() {
        // A hidden backup sibling participates in protection even when it has no menu row.
        for count in 2...5 {
            for protected in 0..<count {
                var volumes: [SleepAutomaticVolumeSnapshot] = []
                var allowed = Set<SleepUnmountGroupKey>()
                for n in 0..<count {
                    let bsd = "disk\(99900 + n)"
                    let identity = SleepDiskIdentity(wholeDiskBSD: bsd, generation: 1, mediaRegistryEntryID: UInt64(n + 1))
                    for partition in 1...2 {
                        let backup = n == protected && partition == 2
                        let drive = ExternalDrive(name: backup ? "Backup" : "Shared",
                            url: URL(fileURLWithPath: "/Volumes/QA-\(n)-\(partition)"),
                            kind: .disk, volumeUUID: nil, isTimeMachine: backup)
                        volumes.append(.init(drive: drive, identity: identity, isEjectTarget: !backup))
                    }
                    if n != protected {
                        allowed.insert(.physicalDisk(bsd: bsd, generation: 1, mediaRegistryEntryID: UInt64(n + 1)))
                    }
                }
                for inventory in [volumes, Array(volumes.reversed())] {
                    HistoryDiskFixture.inventory = .init(volumes: inventory, revision: 1)
                    HistoryDiskFixture.submitted = []
                    _ = ejectAllForSleep(operationID: "fixture", trigger: .lidClose, forceClaims: SleepEpisodeForceClaimLedger())
                    let actual = HistoryDiskFixture.submitted
                    verifyHistory(actual.count == allowed.count && Set(actual) == allowed, "Time Machine siblings count=\(count) protected=\(protected)")
                }
            }
        }
    }

    private func verifyCacheRefresh() {
        var firstLoad = true
        for synchronousOwner in [true, false] {
            for invalidateDuringLoad in [false, true] {
                for joins in [1, 2, 5] {
                    let label = "sync=\(synchronousOwner) invalidate=\(invalidateDuringLoad) joins=\(joins)"
                    var delivered: [Int] = []
                    func join(_ subscriber: Int) {
                        let state = DiskMenuSnapshotCache.currentForMenu { _ in delivered.append(subscriber) }
                        verifyHistory(state.isRefreshing, "subscriber did not join refresh \(label)")
                    }
                    // Exercise the first cold load, then use an expired snapshot.
                    // A still-fresh cache can legitimately satisfy a menu read immediately.
                    if !firstLoad {
                        DiskMenuSnapshotCache.invalidate()
                        HistoryCacheFixture.daInventory = ([], [])
                        HistoryCacheFixture.daTimestamp = .distantPast
                        let cached = DiskMenuSnapshotCache.currentIfInstant()
                        verifyHistory(cached?.createdAt == .distantPast, "could not preload stale menu \(label)")
                        HistoryCacheFixture.daTimestamp = nil
                        HistoryCacheFixture.daInventory = nil
                    }
                    firstLoad = false
                    DiskMenuSnapshotCache.invalidate()
                    if synchronousOwner {
                        DispatchQueue.global().async { _ = DiskMenuSnapshotCache.current() }
                    } else {
                        join(0)
                    }
                    verifyHistory(HistoryCacheFixture.started.wait(timeout: .now() + 3) == .success,
                                  "inventory load never started \(label)")
                    for subscriber in (synchronousOwner ? 0 : 1)..<joins { join(subscriber) }
                    if invalidateDuringLoad { DiskMenuSnapshotCache.invalidate() }
                    HistoryCacheFixture.continueLoad.signal()
                    let deadline = Date().addingTimeInterval(3)
                    while delivered.count < joins && Date() < deadline {
                        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                    }
                    verifyHistory(delivered.sorted() == Array(0..<joins), "refresh callbacks \(delivered) \(label)")
                    verifyHistory((DiskMenuSnapshotCache.currentIfInstant() == nil) == invalidateDuringLoad,
                                  "incorrect cache freshness \(label)")
                }
            }
        }
    }

    private func verifyFailedMenuRefresh() {
        for count in [0, 1, 3] {
            let drives = (0..<count).map { i in
                ExternalDrive(name: "QA \(i)", url: URL(fileURLWithPath: "/Volumes/QA-\(i)"),
                              kind: .disk, volumeUUID: nil, isTimeMachine: false)
            }
            DiskMenuSnapshotCache.invalidate()
            HistoryCacheFixture.daInventory = (drives, [])
            _ = DiskMenuSnapshotCache.currentIfInstant()
            HistoryCacheFixture.daInventory = nil
            for failed in [true, true, false] {
                HistoryCacheFixture.diskListFailed = failed
                DiskMenuSnapshotCache.invalidate()
                var reply: DiskMenuSnapshot?
                let loading = DiskMenuSnapshotCache.currentForMenu { reply = $0 }
                verifyHistory(loading.isRefreshing && HistoryCacheFixture.started.wait(timeout: .now() + 3) == .success,
                              "cache could not retry after a failed refresh")
                HistoryCacheFixture.continueLoad.signal()
                let deadline = Date().addingTimeInterval(3)
                while reply == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
                guard let reply else { verifyHistory(false, "missing refresh reply"); return }
                verifyHistory((reply.refreshError != nil) == failed && reply.drives.map(\.url) == (failed ? drives.map(\.url) : []),
                              "cached drives or error state after refresh count=\(count) failed=\(failed)")
                let menu = NSMenu()
                populateMenu(menu, snapshot: reply, isRefreshing: false)
                let failures = menu.items.filter { $0.title == String(localized: "Disk status update failed") }
                verifyHistory(failures.count == (failed ? 1 : 0) && failures.allSatisfy { !$0.isEnabled },
                              "refresh failure row count=\(count) failed=\(failed)")
            }
        }
    }

    private func verifyMenuInvariants() {
        func drive(_ suffix: String) -> ExternalDrive {
            ExternalDrive(name: "Shared", url: URL(fileURLWithPath: "/Volumes/QA-" + suffix),
                          kind: .disk, volumeUUID: nil, isTimeMachine: false)
        }
        let known = drive("new")
        let other = drive("old")
        defer {
            HistoryCacheFixture.daInventory = nil
            HistoryCacheFixture.diskListFailed = false
            HistoryCacheFixture.mounted = MountedExternalDrives(drives: [], mountedWholeDiskBSDs: [])
        }

        func sortedPaths(_ drives: [ExternalDrive]) -> [URL] {
            HistoryCacheFixture.daInventory = (drives, [])
            return DiskMenuSnapshot.load().drives.map(\.url)
        }
        let forward = sortedPaths([known, other])
        let backward = sortedPaths([other, known])
        verifyHistory(forward == backward && Set(forward) == [known.url, other.url], "tie order for mounted drives")
        let unmounted = ["disk99991", "disk99992"].map { UnmountedExternal(bsdName: $0, displayName: "Shared", kind: .disk) }
        for permutation in [unmounted, Array(unmounted.reversed())] {
            HistoryCacheFixture.daInventory = ([], permutation)
            verifyHistory(DiskMenuSnapshot.load().unmounted.map(\.bsdName) == unmounted.map(\.bsdName),
                          "tie order for unmounted drives")
        }

        DiskMenuSnapshotCache.invalidate()
        HistoryCacheFixture.daInventory = ([known], [])
        verifyHistory(DiskMenuSnapshotCache.currentIfInstant()?.drives.first?.url == known.url, "cache setup")
        HistoryCacheFixture.daInventory = nil
        DiskMenuSnapshotCache.invalidate()
        HistoryCacheFixture.diskListFailed = true
        // Let the synchronous fixture return immediately. Consume its start notification below.
        HistoryCacheFixture.continueLoad.signal()
        let failed = DiskMenuSnapshotCache.current()
        verifyHistory(HistoryCacheFixture.started.wait(timeout: .now() + 3) == .success && failed.refreshError != nil,
                      "expected synchronous inventory error")
        let retained = DiskMenuSnapshotCache.currentIfInstant()?.drives.map(\.url)
        verifyHistory(retained == [known.url] && failed.drives.map(\.url) == [known.url],
                      "synchronous failure lost the last known drives")

        HistoryCacheFixture.diskListFailed = false
        HistoryCacheFixture.mounted = MountedExternalDrives(drives: [other], mountedWholeDiskBSDs: [])
        DiskMenuSnapshotCache.invalidate()
        var reply: DiskMenuSnapshot?
        _ = DiskMenuSnapshotCache.currentForMenu { reply = $0 }
        verifyHistory(HistoryCacheFixture.started.wait(timeout: .now() + 3) == .success, "fallback did not start")
        HistoryCacheFixture.daInventory = ([known], [])
        DiskMenuSnapshotCache.invalidate()
        verifyHistory(DiskMenuSnapshotCache.currentIfInstant()?.drives.first?.url == known.url, "missing newer DA observation")
        HistoryCacheFixture.continueLoad.signal()
        let deadline = Date().addingTimeInterval(3)
        while reply == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        verifyHistory(reply != nil, "missing asynchronous inventory reply")
        let last = DiskMenuSnapshotCache.currentIfInstant()?.drives.first?.url
        verifyHistory(last == known.url && reply?.drives.first?.url == known.url, "older fallback replaced newer DA observation")
    }

    private func verifyInventoryOrder() {
        // Natural name order must survive the transition from diskutil to Disk Arbitration.
        let expected = ["Drive 1", "Drive 2", "Drive 10"]
        for first in expected.indices {
            for second in expected.indices where second != first {
                let last = expected.indices.first { $0 != first && $0 != second }!
                let drives = [first, second, last].map { index in
                    ExternalDrive(name: expected[index], url: URL(fileURLWithPath: "/Volumes/QA-\(index)"),
                                  kind: .disk, volumeUUID: nil, isTimeMachine: false)
                }
                let unmounted = [last, second, first].map { index in
                    UnmountedExternal(bsdName: "disk\(99990 + index)", displayName: expected[index], kind: .disk)
                }
                HistoryCacheFixture.mounted = MountedExternalDrives(drives: drives, mountedWholeDiskBSDs: [])
                HistoryCacheFixture.fallbackList = DiskUtilExternalList(entries: unmounted.map {
                    ["DeviceIdentifier": $0.bsdName, "VolumeName": $0.displayName]
                })
                for ready in [false, true] {
                    HistoryCacheFixture.daInventory = ready ? (drives, unmounted) : nil
                    let snapshot = DiskMenuSnapshot.load()
                    let label = "DA=\(ready) permutation=\([first, second, last])"
                    verifyHistory(snapshot.drives.map(\.name) == expected, "mounted order \(label)")
                    verifyHistory(snapshot.unmounted.map(\.displayName) == expected, "unmounted order \(label)")
                }
            }
        }
        // The same volume name is valid on a physical SSD. Filter by transport on first launch.
        let name = "iOS 27.2 Simulator"
        HistoryCacheFixture.daInventory = nil
        HistoryCacheFixture.fallbackList = DiskUtilExternalList(entries: (99980...99983).map {
            ["DeviceIdentifier": "disk\($0)", "APFSVolumes": [["VolumeName": name]]]
        })
        let coldRows = DiskMenuSnapshot.load().unmounted
        verifyHistory(coldRows.map(\.bsdName) == ["disk99983"] && coldRows.first?.displayName == name,
                      "cold inventory exposes only the USB-backed APFS volume")
        HistoryCacheFixture.daInventory = nil
        HistoryCacheFixture.fallbackList = nil
        HistoryCacheFixture.mounted = MountedExternalDrives(drives: [], mountedWholeDiskBSDs: [])
    }

    private func verifyFinderTarget() {
        for disk in HistoryMountFixture.disks {
            for present in [true, false] {
                for success in [true, false] {
                    for open in [true, false] {
                        HistoryMountFixture.live = present ? HistoryMountFixture.disks : HistoryMountFixture.disks.filter { $0 != disk }
                        HistoryMountFixture.opened = []
                        HistoryMountFixture.succeed = success
                        let candidate = UnmountedExternal(bsdName: disk.wholeDiskBSD, displayName: "Shared", kind: .disk,
                                                          mediaRegistryEntryID: disk.mediaRegistryEntryID)
                        let command = beginManualDiskCommand(title: "QA")!
                        autoEjectStateLock.lock()
                        sleepEpisodeCoordinator.stageCleanUnmountTargetsForNextWake(
                            Set(HistoryMountFixture.disks), operationID: "previous", reason: "manualEject")
                        autoEjectStateLock.unlock()
                        startManualMount([candidate], context: command, openInFinder: open)
                        let end = Date().addingTimeInterval(3)
                        while manualDiskCommands.isBusy && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
                        let expected = present && success && open ? ["/Volumes/Shared-\(disk.mediaRegistryEntryID)"] : []
                        verifyHistory(!manualDiskCommands.isBusy && HistoryMountFixture.opened == expected,
                                      "Finder target \(disk), present=\(present), success=\(success), open=\(open)")
                        autoEjectStateLock.lock()
                        let staged = sleepEpisodeCoordinator.nextWakeTargets
                        autoEjectStateLock.unlock()
                        let remaining = HistoryMountFixture.disks.filter { $0 != disk || !present || !success }
                        verifyHistory(staged == Set(remaining), "only a successful manual mount settles its own wake target")
                    }
                }
            }
        }
    }

    private func verifyMixedMountResults() {
        let disks = HistoryMountFixture.disks
        let candidates = disks.map {
            UnmountedExternal(bsdName: $0.wholeDiskBSD, displayName: "Shared", kind: .disk,
                              mediaRegistryEntryID: $0.mediaRegistryEntryID)
        }
        HistoryMountFixture.live = [disks[0]]
        HistoryMountFixture.succeed = true
        let command = beginManualDiskCommand(title: "QA")!
        startManualMount(candidates, context: command, openInFinder: false)
        let end = Date().addingTimeInterval(3)
        while manualDiskCommands.isBusy && Date() < end {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        let summary = command.results.summary
        verifyHistory(!manualDiskCommands.isBusy && summary.pending.isEmpty,
                      "partial mount must finish after both disks settle")
        verifyHistory(summary.succeeded == ["Shared (\(disks[0].wholeDiskBSD))"]
                      && summary.failed == ["Shared (\(disks[1].wholeDiskBSD))"],
                      "same-name disks must have distinct success and failure labels")
        verifyHistory(manualOperationTitle == summary.title && summary.entries.allSatisfy {
            manualOperationDetail?.contains("\($0.name): \($0.outcome.title)") == true
        }, "menu and notification must identify the same disks")
    }

    private func verifyUpdateFocus() {
        for count in [1, 3, 7] {
            HistoryFocusFixture.calls = 0
            userInitiatedUpdateCheckState = .presenting
            for _ in 0..<count { scheduleUserInitiatedUpdateFocus(includeModalWindow: false) }
            HistoryFocusFixture.deliver()
            verifyHistory(HistoryFocusFixture.calls == 4, "only current presentation gets four focus attempts count=\(count)")
            scheduleUserInitiatedUpdateFocus(includeModalWindow: false)
            finishUserInitiatedUpdatePresentation()
            HistoryFocusFixture.deliver()
            verifyHistory(HistoryFocusFixture.calls == 4, "dismissed update received focus")
        }
    }

    private func verifyHistoricalMenu() {
        let onboarding = OnboardingWindowController(onClosed: {})
        let states: [SMAppService.Status] = [.enabled, .requiresApproval, .notRegistered, .notFound]
        for status in states + states.reversed() {
            HistoryLoginFixture.status = status
            onboarding.verifyLoginStatus(status)
            let menu = NSMenu()
            populateMenu(menu, snapshot: DiskMenuSnapshot(drives: [], unmounted: [], createdAt: Date(), refreshError: nil),
                         isRefreshing: false)
            let warnings = menu.items.filter { $0.action == #selector(openLoginItemSettings) }
            verifyHistory(warnings.count == (status == .requiresApproval ? 1 : 0), "login approval warning status=\(status.rawValue)")
        }
        for count in [0, 1, 3] {
            let names = ["  QA SSD  ", "한글·日本語", "  QA SSD  "]
            let drives = (0..<count).map { i in ExternalDrive(name: names[i],
                url: URL(fileURLWithPath: "/Volumes/QA-history-\(i)"), kind: .disk, volumeUUID: nil, isTimeMachine: false) }
            let menu = NSMenu()
            DiskMenuSnapshotCache.invalidate()
            HistoryCacheFixture.daInventory = (drives, [])
            menuWillOpen(menu)
            let payloads = menu.items.compactMap { $0.representedObject as? DriveMenuItemPayload }
            verifyHistory(payloads.count == count && drives.allSatisfy { drive in
                payloads.contains { $0.url == drive.url && $0.displayName == drive.name }
            }, "menu actions must retain exact names and paths count=\(count)")
            let rows = menu.items.filter { $0.view is MountedDriveMenuRow }
            verifyHistory(rows.count == count && rows.allSatisfy { !$0.title.contains("\n") },
                          "one compact row per mounted drive")
            verifyHistory(!menu.items.contains { $0.action == #selector(checkForUpdatesFromMenu(_:)) },
                          "manual update check belongs in Settings")
        }
        verifyMountedDriveGestures()
        for symbol in ["checkmark.circle.fill", "exclamationmark.circle.fill", "xmark.circle.fill"] {
            flashIcon(symbol: "circle.dashed", duration: 0)
            setPersistentIcon(symbol: symbol)
            // Observe both posted icon changes and the zero-delay reset on the main queue.
            var drained = false
            DispatchQueue.main.async { DispatchQueue.main.async { drained = true } }
            let deadline = Date().addingTimeInterval(1)
            while !drained && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
            verifyHistory(drained && lastResultSymbol == symbol && !isTransientStatusIconVisible, "late flash erased \(symbol)")
        }
    }
    /// Send window-local events through AppKit's menu tracking loop. Finder and
    /// Disk Arbitration calls terminate at the fixture boundaries in this executable.
    private func verifyMountedDriveGestures() {
        let application = NSApp as! HistoryMenuApplication
        let anchor = NSWindow(contentRect: NSRect(x: 120, y: 160, width: 20, height: 20),
                              styleMask: .borderless, backing: .buffered, defer: false)
        let name = "QA SSD"
        let url = URL(fileURLWithPath: "/Volumes/QA-gesture")
        let drive = ExternalDrive(name: name, url: url, kind: .disk, volumeUUID: nil, isTimeMachine: false)
        let original = ManualDiskIdentity(session: diskIdentitySession, wholeDiskBSD: "disk99991",
                                          generation: 700, mediaRegistryEntryID: 71)
        let key = SleepUnmountGroupKey.physicalDisk(bsd: original.wholeDiskBSD, generation: 700, mediaRegistryEntryID: 71)
        HistoryDiskFixture.identity = original
        HistoryDiskFixture.changeAt = 0
        HistoryDiskFixture.writing = false
        HistoryDiskFixture.inventory = .init(volumes: [.init(drive: drive, identity: .init(
            wholeDiskBSD: original.wholeDiskBSD, generation: 700, mediaRegistryEntryID: 71), isEjectTarget: true)], revision: 1)
        for gesture in ["click", "command", "right", "control", "button", "dragAcross", "replaced", "keyboard", "axOpen", "axEject"] {
            HistoryDiskFixture.reads = 0
            HistoryDiskFixture.changeAt = 0
            HistoryDiskFixture.submitted.removeAll()
            HistoryMountFixture.opened.removeAll()
            let menu = NSMenu()
            populateMenu(menu, snapshot: .init(drives: [drive], unmounted: [], createdAt: Date(), refreshError: nil), isRefreshing: false)
            let item = menu.items.first { $0.view is MountedDriveMenuRow }!
            let row = item.view as! MountedDriveMenuRow
            if gesture == "replaced" { HistoryDiskFixture.changeAt = HistoryDiskFixture.reads + 1 }

            var received: [NSEvent] = []
            var expected: [NSEvent] = []
            var sent = false
            var timedOut = false
            HistoryMenuInput.observe = { event in
                received.append(event)
                if gesture == "dragAcross", event.type == .leftMouseUp {
                    // This cancelled drag leaves the menu open. Let the row finish first.
                    DispatchQueue.main.async { menu.cancelTracking() }
                }
            }
            application.beginGesture = {
                guard let window = row.window else {
                    verifyHistory(false, "menu row missing window for \(gesture)")
                    return
                }
                row.layoutSubtreeIfNeeded()
                let buttons = row.subviews.compactMap { $0 as? NSButton }
                verifyHistory(buttons.count == 2 && buttons.allSatisfy { $0.accessibilityLabel()?.contains(name) == true },
                              "accessible drive and eject controls")
                sent = true
                if gesture == "axOpen" || gesture == "axEject" {
                    _ = buttons[gesture == "axOpen" ? 0 : 1].accessibilityPerformPress()
                    return
                }
                if gesture == "keyboard" {
                    // The popup is positioned on this row. Return activates the selection.
                    verifyHistory(menu.highlightedItem === item, "keyboard focus starts on the test drive")
                    let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                        isARepeat: false, keyCode: 36)!
                    expected = [key]
                    NSApp.postEvent(key, atStart: true)
                    return
                }
                let x = gesture == "button" ? buttons[1].frame.midX : buttons[0].frame.midX
                let types: [NSEvent.EventType] = gesture == "right" || gesture == "replaced"
                    ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
                let flags: NSEvent.ModifierFlags = gesture == "control" ? .control : (gesture == "command" ? .command : [])
                expected = types.map { type in
                    let releaseX = gesture == "dragAcross" && type == .leftMouseUp ? buttons[1].frame.midX : x
                    let point = row.convert(NSPoint(x: releaseX, y: row.bounds.midY), to: nil)
                    return NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
                }
                // Inserting at the front in reverse order delivers down before up.
                for event in expected.reversed() { NSApp.postEvent(event, atStart: true) }
            }
            let timeout = Timer(timeInterval: 1.5, repeats: false) { _ in
                timedOut = true
                menu.cancelTracking()
            }
            RunLoop.main.add(timeout, forMode: .eventTracking)
            menu.popUp(positioning: item, at: NSPoint(x: 10, y: 10), in: anchor.contentView)
            application.beginGesture = nil
            HistoryMenuInput.observe = nil
            timeout.invalidate()
            var menuActionDelivered = false
            DispatchQueue.main.async { menuActionDelivered = true }
            let deadline = Date().addingTimeInterval(3)
            while (!menuActionDelivered || manualDiskCommands.isBusy) && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            verifyHistory(sent, "menu closed before sending \(gesture)")
            HistoryMenuInput.verify(received, expected: expected, gesture: gesture, timedOut: timedOut)
            verifyHistory(menuActionDelivered && !manualDiskCommands.isBusy, "unfinished action for \(gesture)")
            if gesture == "replaced" {
                verifyHistory(HistoryDiskFixture.reads >= HistoryDiskFixture.changeAt, "replacement identity not checked")
            }
            let shouldOpen = ["click", "command", "keyboard", "axOpen"].contains(gesture)
            verifyHistory(HistoryMountFixture.opened == (shouldOpen ? [url.path] : []), "Finder target for \(gesture)")
            verifyHistory(HistoryDiskFixture.submitted == (shouldOpen || ["replaced", "dragAcross"].contains(gesture) ? [] : [key]),
                          "single-disk eject for \(gesture), got \(HistoryDiskFixture.submitted)")
        }
    }

}

@main
private enum HistoricalAppQA {
    // 7dc5a45b: a timed-out process may leave a descendant holding either pipe.
    // Let the descendant close its descriptors only AFTER the runner returns.
    private static func verifyInheritedPipes() throws {
        let files = FileManager.default
        for (held, parentWaits) in [("stdout", true), ("stderr", true), ("both", true), ("both", false)] {
            let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? files.removeItem(at: directory) }
            let script = """
            (
              trap '' TERM
              case "$2" in stdout) exec 2>/dev/null;; stderr) exec >/dev/null;; esac
              cd "$1" || exit 1
              touch ready
              for ((i=0; i<120; i++)); do
                if [[ -f release ]]; then touch done; exit 0; fi
                /bin/sleep 0.05
              done
              touch expired done
            ) &
            if [[ "$3" == wait ]]; then wait; fi
            """
            func waitFor(_ marker: String) -> Bool {
                let deadline = DispatchTime.now() + 3
                let path = directory.appendingPathComponent(marker).path
                while !files.fileExists(atPath: path) && DispatchTime.now() < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                return files.fileExists(atPath: path)
            }
            let result = ProcessRunner.run(executable: "/bin/bash", arguments: ["-c", script, "fixture", directory.path, held, parentWaits ? "wait" : "exit"],
                                           timeout: 0.05) { launch in
                try launch()
                verifyHistory(waitFor("ready"), "pipe fixture did not start \(held)")
                return true
            }
            try Data().write(to: directory.appendingPathComponent("release"))
            verifyHistory(waitFor("done") && !files.fileExists(atPath: directory.appendingPathComponent("expired").path),
                          "runner waited for inherited \(held) to close after timeout")
            verifyHistory(result.timedOut && !result.success, "timeout reported success for inherited \(held)")
        }
    }

    static func main() throws {
        let domain = Bundle.main.bundleIdentifier!
        defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
        UserDefaults.standard.set(false, forKey: "settings.notifications.enabled")
        _ = HistoryMenuApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let expectedLanguage = URL(fileURLWithPath: CommandLine.arguments[1]).lastPathComponent
        let settingsLabel = ["en": "Login Items", "ko": "로그인 항목", "ja": "ログイン項目", "zh-Hans": "登录项"]
        verifyHistory(localizedLoginItemUpdateFailure().contains(settingsLabel[expectedLanguage]!),
                      "login item guidance language=\(expectedLanguage)")
        AppDelegate().verifyHistoricalCommands()
        for content in ["EFI", "Recovery", "Apple_RAID", "Apple_Boot", "Microsoft Reserved"] {
            for name in ["EFI", "Boot OS X", "Recovery HD", "Data"] {
                let helper = ["Content": content, "VolumeName": name]
                let user = ["VolumeName": "자료", "VolumeUUID": "fixture", "MountPoint": "/Volumes/Q A"]
                for parts in [[user, helper], [helper, user]] {
                    let volumes = DiskUtilExternalList.userVolumes(in: ["Partitions": parts])
                    verifyHistory(volumes.map(\.name) == ["자료"] && volumes[0].mountPoint == "/Volumes/Q A",
                                  "helper partitions changed user inventory \(content) \(name)")
                }
            }
        }
        for n in [1, 9, 10, 127] {
            verifyHistory(BSDName.wholeDisk(from: "disk\(n)s4s1") == "disk\(n)", "synthesized APFS identity")
            verifyHistory(DiskImages.isKnownDiskImageMountPath("/Library/Developer/CoreSimulator/Volumes/iOS_\(n)"), "simulator DMG")
            verifyHistory(!DiskImages.isKnownDiskImageMountPath("/Volumes/iOS_\(n)"), "external disk mistaken for simulator")
        }
        for size in [1, 1024, 131072] {
            let result = ProcessRunner.run(executable: "/usr/bin/head", arguments: ["-c", String(size), "/dev/zero"], timeout: 5)
            verifyHistory(result.success && result.stdout.count == size, "pipe drain \(result.stdout.count)/\(size)")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let bytes = Data((0..<200_000).map { UInt8(65 + $0 % 26) })
        try bytes.write(to: file)
        let both = ProcessRunner.run(executable: "/bin/sh", arguments: ["-c",
            "/bin/cat \"$1\"; /bin/cat \"$1\" >&2; exit 7", "fixture", file.path], timeout: 5)
        verifyHistory(both.terminationStatus == 7 && !both.timedOut && both.stdout == bytes &&
                      both.errorMessage == String(decoding: bytes, as: UTF8.self), "pipe bytes or stream order changed")
        for timeout in [0.01, 0.04] {
            let result = ProcessRunner.run(executable: "/bin/sleep", arguments: ["1"], timeout: timeout)
            verifyHistory(result.timedOut && !result.success, "timeout incorrectly succeeded")
        }
        try verifyInheritedPipes()
        print("HistoricalAppIntegration: PASS (45 retries, 16 Finder scenarios, 10 mounted-drive menu gestures, cache invalidation, update focus, inventory, process I/O)")
    }
}
