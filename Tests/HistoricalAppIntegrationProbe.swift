// Compiled only into the disposable app by test-manual-disk-integration.py --history.
private func verifyHistory(_ value: @autoclosure () -> Bool, _ message: String) {
    guard value() else { fputs("FAIL \(message)\n", stderr); exit(1) }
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
    static var submitted: [SleepUnmountGroupKey] = []
    static var inventory: SleepAutomaticInventorySnapshot?

    static func readIdentity() -> ManualDiskIdentity? {
        reads += 1
        return changeAt > 0 && reads >= changeAt ? replacement : identity
    }

    static func confirm() -> Bool {
        confirmations += 1
        return allowWrite
    }

    static func record(_ requests: [SleepUnmountRequest]) -> SleepEjectBatchResult {
        submitted.append(contentsOf: requests.map(\.key))
        let names = requests.flatMap { $0.targets.map(\.name) }
        return SleepEjectBatchResult(attempted: names, success: names, failure: [], remountTargets: [], manualAttemptID: nil)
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
                }
            }
        }
        verifyHistoricalMenu()
        verifyFinderTarget()
        verifyUpdateFocus()
        verifyBackupProtection()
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
                        startManualMount([candidate], context: command, openInFinder: open)
                        let end = Date().addingTimeInterval(3)
                        while manualDiskCommands.isBusy && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
                        let expected = present && success && open ? ["/Volumes/Shared-\(disk.mediaRegistryEntryID)"] : []
                        verifyHistory(!manualDiskCommands.isBusy && HistoryMountFixture.opened == expected,
                                      "Finder target \(disk), present=\(present), success=\(success), open=\(open)")
                    }
                }
            }
        }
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

            let send = Timer(timeInterval: 0.03, repeats: false) { _ in
                guard let window = row.window else { return }
                row.layoutSubtreeIfNeeded()
                let buttons = row.subviews.compactMap { $0 as? NSButton }
                verifyHistory(buttons.count == 2 && buttons.allSatisfy { $0.accessibilityLabel()?.contains(name) == true },
                              "accessible drive and eject controls")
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
                    NSApp.postEvent(key, atStart: false)
                    return
                }
                let x = gesture == "button" ? buttons[1].frame.midX : buttons[0].frame.midX
                let types: [NSEvent.EventType] = gesture == "right" || gesture == "replaced"
                    ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp]
                let flags: NSEvent.ModifierFlags = gesture == "control" ? .control : (gesture == "command" ? .command : [])
                for type in types {
                    let releaseX = gesture == "dragAcross" && type == .leftMouseUp ? buttons[1].frame.midX : x
                    let point = row.convert(NSPoint(x: releaseX, y: row.bounds.midY), to: nil)
                    let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
                    NSApp.postEvent(event, atStart: false)
                }
            }
            let timeout = Timer(timeInterval: 1.5, repeats: false) { _ in menu.cancelTracking() }
            for timer in [send, timeout] { RunLoop.main.add(timer, forMode: .eventTracking) }
            menu.popUp(positioning: item, at: NSPoint(x: 10, y: 10), in: anchor.contentView)
            send.invalidate()
            timeout.invalidate()
            var menuActionDelivered = false
            DispatchQueue.main.async { menuActionDelivered = true }
            let deadline = Date().addingTimeInterval(3)
            while (!menuActionDelivered || manualDiskCommands.isBusy) && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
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
        _ = NSApplication.shared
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
