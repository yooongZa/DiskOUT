import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

private final class CancellationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock(); values.append(value); lock.unlock()
    }

    var snapshot: [String] {
        lock.lock(); defer { lock.unlock() }
        return values
    }
}

@main
private enum SettingsBehaviorPolicyTests {
    static func main() {
        testShortcutUserChoiceWins()
        testShortcutStartupNormalization()
        testLegacyMigrationIsOrderIndependent()
        testIndependentForceChoices()
        testForcedSleepEjectIsExplicitOptIn()
        testTimedAutoEjectPause()
        testLibraryLedgerWaitsForEveryExactOwner()
        testLibraryLedgerConcurrentLastOwnerDrainsOnce()
        testCancelableRegistryBoundaries()
        testOneShotCallbackUnderConcurrency()
        testDriveMenuActionRequiresExactEjectClick()
        testDelayedFinderOpenDoesNotBlockOtherDrives()
        print("SettingsBehaviorPolicyTests: PASS")
    }

    private static func testShortcutUserChoiceWins() {
        let current = SettingsShortcutAssignments(eject: "A", mount: "B", ejectAndSleep: "C")
        let changedEject = SettingsShortcutConflictPolicy.assigning(
            "C", to: .eject, current: current, available: ["A", "B", "C", "D"]
        )
        expect(changedEject.assignments.eject == "C", "new eject choice wins")
        expect(changedEject.assignments.mount == "B", "unrelated mount stays")
        expect(changedEject.assignments.ejectAndSleep == "A", "colliding optional action moves")
        expect(changedEject.displacedRoles == [.ejectAndSleep], "displaced role reported")

        let changedSleep = SettingsShortcutConflictPolicy.assigning(
            "A", to: .ejectAndSleep, current: current, available: ["A", "B", "C", "D"]
        )
        expect(changedSleep.assignments.ejectAndSleep == "A", "new sleep choice wins")
        expect(changedSleep.assignments.eject == "C", "colliding eject moves")
        expect(Set([changedSleep.assignments.eject, changedSleep.assignments.mount,
                    changedSleep.assignments.ejectAndSleep!]).count == 3,
               "all three shortcuts stay distinct")
    }

    private static func testShortcutStartupNormalization() {
        let broken = SettingsShortcutAssignments(eject: "A", mount: "A", ejectAndSleep: "A")
        let fixed = SettingsShortcutConflictPolicy.normalized(broken, available: ["A", "B", "C", "D"])
        expect(fixed.assignments.eject == "A", "startup preserves eject priority")
        expect(fixed.assignments.mount == "B", "startup repairs mount")
        expect(fixed.assignments.ejectAndSleep == "C", "startup repairs optional action")
        expect(fixed.displacedRoles == [.mount, .ejectAndSleep], "startup reports both repairs")
    }

    private static func testLegacyMigrationIsOrderIndependent() {
        for legacy in [false, true] {
            let suite = "com.yongza.diskout.settings-migration.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(legacy, forKey: SleepEjectSettingsMigration.legacyLidKey)
            SleepEjectSettingsMigration.migrate(in: defaults)
            expect(defaults.object(forKey: SleepEjectSettingsMigration.sleepKey) as? Bool == legacy,
                   "legacy value migrates to sleep")
            expect(defaults.object(forKey: SleepEjectSettingsMigration.lidKey) as? Bool == legacy,
                   "legacy value migrates to lid")
            expect(defaults.object(forKey: SleepEjectSettingsMigration.legacyLidKey) == nil,
                   "legacy key removed after both values resolved")
        }

        let suite = "com.yongza.diskout.settings-existing.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: SleepEjectSettingsMigration.sleepKey)
        defaults.set(true, forKey: SleepEjectSettingsMigration.lidKey)
        defaults.set(true, forKey: SleepEjectSettingsMigration.legacyLidKey)
        SleepEjectSettingsMigration.migrate(in: defaults)
        expect(defaults.bool(forKey: SleepEjectSettingsMigration.sleepKey) == false,
               "modern sleep value is preserved")
        expect(defaults.bool(forKey: SleepEjectSettingsMigration.lidKey) == true,
               "modern lid value is preserved")
    }

    private static func testIndependentForceChoices() {
        let suite = "com.yongza.diskout.forcechoices.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let keys = SleepEjectSettingsMigration.self
        for legacy in [nil, true, false] as [Bool?] {
            for savedLid in [nil, true, false] as [Bool?] {
                defaults.set(legacy, forKey: keys.manualForceKey)
                defaults.set(savedLid, forKey: keys.lidForceKey)
                keys.migrate(in: defaults)
                let expected = savedLid ?? legacy ?? true
                expect(keys.allowsLidForce(in: defaults) == expected, "copy the prior opt-out only once")
                expect(defaults.object(forKey: keys.manualForceKey) as? Bool == legacy, "keep the manual setting")
                defaults.set(!expected, forKey: keys.manualForceKey)
                keys.migrate(in: defaults)
                expect(keys.allowsLidForce(in: defaults) == expected, "manual changes never alter lid authorization")
            }
        }
        defaults.set(true, forKey: "ejectOnDisplaySleep")
        keys.migrate(in: defaults)
        expect(!defaults.bool(forKey: ScreenSaverEject.key), "a display opt-in does not imply saver opt-in")
    }

    private static func testTimedAutoEjectPause() {
        let suite = "com.yongza.diskout.pause.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        expect(AutoEjectPause.deadline(at: start, in: defaults) == nil, "default is active")
        ForcedSleepEject.setEnabled(true, in: defaults)
        for (duration, seconds) in [(AutoEjectPause.Duration.halfHour, 1800.0), (.hour, 3600), (.threeHours, 10800)] {
            AutoEjectPause.set(duration, at: start, in: defaults)
            let end = start.addingTimeInterval(seconds)
            expect(AutoEjectPause.deadline(at: end.addingTimeInterval(-1), in: UserDefaults(suiteName: suite)!) == end,
                   "pause survives reopening the defaults suite")
            expect(AutoEjectPause.deadline(at: end, in: defaults) == nil, "pause expires exactly at its deadline")
            expect(AutoEjectPause.deadline(at: end.addingTimeInterval(3600), in: defaults) == nil, "wake after expiry")
        }
        AutoEjectPause.set(nil, at: start, in: defaults)
        expect(AutoEjectPause.deadline(at: start, in: defaults) == nil, "immediate resume")
        expect(ForcedSleepEject.isEnabled(in: defaults), "pause does not rewrite saved switches")
    }

    private static func testForcedSleepEjectIsExplicitOptIn() {
        let suite = "com.yongza.diskout.forced-sleep.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        expect(!ForcedSleepEject.isEnabled(in: defaults),
               "forced-sleep eject must default off on a fresh or existing unstored profile")
        expect(defaults.object(forKey: ForcedSleepEject.defaultsKey) == nil,
               "reading the default must not silently opt the user in")
        ForcedSleepEject.setEnabled(true, in: defaults)
        expect(ForcedSleepEject.isEnabled(in: defaults),
               "the experimental path activates only after explicit opt-in")
        ForcedSleepEject.setEnabled(false, in: defaults)
        expect(!ForcedSleepEject.isEnabled(in: defaults),
               "the user can explicitly disable the experimental path again")
    }

    private static func testLibraryLedgerWaitsForEveryExactOwner() {
        let ledger = LibraryAppRelaunchLedger()
        let manual = LibraryAppRelaunchOwner(rawValue: "manual-1")
        let automatic = LibraryAppRelaunchOwner(rawValue: "automatic-1")
        ledger.retain(manual)
        ledger.retain(automatic)
        ledger.record(["Music", "Photos"])
        ledger.record([])
        ledger.record(["Music"])
        expect(ledger.finish(manual).isEmpty,
               "finishing manual work must not drain an overlapping automatic owner")
        expect(ledger.activeOwnerCount == 1 && !ledger.isEmpty,
               "the remaining owner must retain the complete bundle union")
        expect(ledger.finish(automatic) == ["Music", "Photos"],
               "the exact last owner receives the union once")
        expect(ledger.finish(automatic).isEmpty,
               "a duplicate owner completion must never drain a later ledger")
    }

    private static func testLibraryLedgerConcurrentLastOwnerDrainsOnce() {
        let ledger = LibraryAppRelaunchLedger()
        let owners = (0..<128).map {
            LibraryAppRelaunchOwner(rawValue: "owner-\($0)")
        }
        owners.forEach(ledger.retain)
        ledger.record(["Music", "Photos"])

        let winners = CancellationRecorder()
        let group = DispatchGroup()
        for owner in owners {
            group.enter()
            DispatchQueue.global().async {
                let bundleIDs = ledger.finish(owner)
                if !bundleIDs.isEmpty {
                    winners.append(bundleIDs.joined(separator: ","))
                }
                group.leave()
            }
        }
        expect(group.wait(timeout: .now() + 2) == .success,
               "every concurrent owner completion must finish")
        expect(winners.snapshot == ["Music,Photos"],
               "exactly one concurrent last owner may drain the bundle union")
        expect(ledger.activeOwnerCount == 0 && ledger.isEmpty,
               "concurrent completion must leave no owner or duplicate relaunch work")
    }

    private static func testCancelableRegistryBoundaries() {
        let registry = CancelableOperationRegistry()
        let recorder = CancellationRecorder()
        let first = UUID()
        let second = UUID()
        expect(registry.register(id: first) { recorder.append("first") }, "enabled registry accepts work")
        expect(registry.register(id: second) { recorder.append("second") }, "enabled registry accepts second work")
        registry.finish(id: first)
        registry.setEnabled(false)
        expect(recorder.snapshot == ["second"], "disable cancels only active work")
        expect(!registry.register(id: UUID()) { recorder.append("late") }, "disabled registry rejects queued work")
        registry.setEnabled(true)
        expect(registry.register(id: UUID()) { recorder.append("retry") }, "re-enable accepts new work")
    }

    private static func testOneShotCallbackUnderConcurrency() {
        let recorder = CancellationRecorder()
        let gate = OneShotBooleanCallback { recorder.append($0 ? "true" : "false") }
        let group = DispatchGroup()
        for index in 0..<100 {
            group.enter()
            DispatchQueue.global().async {
                gate.call(index.isMultiple(of: 2))
                group.leave()
            }
        }
        group.wait()
        expect(recorder.snapshot.count == 1, "racing URLSession completions publish exactly once")
    }

    private static func testDriveMenuActionRequiresExactEjectClick() {
        func action(click: DriveMenuClickKind = .primary,
                    command: Bool = false,
                    option: Bool = false,
                    control: Bool = false,
                    shift: Bool = false) -> DriveMenuAction {
            DriveMenuActionPolicy.action(
                click: click,
                hasCommand: command,
                hasOption: option,
                hasControl: control,
                hasShift: shift
            )
        }

        expect(action() == .openInFinder,
               "a plain primary click opens Finder")
        expect(action(click: .other) == .openInFinder,
               "a missing mouse event opens Finder")
        expect(action(click: .other, command: true) == .openInFinder,
               "keyboard or Accessibility activation cannot eject")
        expect(action(command: true) == .openInFinder,
               "a Command click opens Finder")
        expect(action(control: true) == .eject, "Control-click ejects")
        expect(action(click: .secondary) == .eject,
               "an unmodified secondary click ejects")
        expect(action(click: .secondary, command: true) == .openInFinder,
               "Command-secondary click fails safe to Finder")
        expect(action(click: .secondary, option: true) == .openInFinder,
               "Option-secondary click fails safe to Finder")
        expect(action(click: .secondary, control: true) == .eject,
               "a Control-click delivered as secondary also ejects")
        expect(action(click: .secondary, shift: true) == .openInFinder,
               "Shift-secondary click fails safe to Finder")
        expect(action(command: true, option: true) == .openInFinder,
               "Command-Option click fails safe to Finder")
        expect(action(command: true, control: true) == .openInFinder,
               "Command-Control click fails safe to Finder")
        expect(action(command: true, shift: true) == .openInFinder,
               "Command-Shift click fails safe to Finder")

        var openCount = 0
        var ejectCount = 0
        var notificationCount = 0
        DriveMenuActionExecutor.perform(
            action: .openInFinder,
            openInFinder: { openCount += 1; $0(true) },
            eject: { ejectCount += 1 },
            notifyOpenFailure: { notificationCount += 1 }
        )
        expect((openCount, ejectCount, notificationCount) == (1, 0, 0),
               "successful Finder open has no eject or failure notification side effect")

        DriveMenuActionExecutor.perform(
            action: .openInFinder,
            openInFinder: { openCount += 1; $0(false) },
            eject: { ejectCount += 1 },
            notifyOpenFailure: { notificationCount += 1 }
        )
        expect((openCount, ejectCount, notificationCount) == (2, 0, 1),
               "failed Finder open notifies exactly once without ejecting")

        DriveMenuActionExecutor.perform(
            action: .eject,
            openInFinder: { openCount += 1; $0(false) },
            eject: { ejectCount += 1 },
            notifyOpenFailure: { notificationCount += 1 }
        )
        expect((openCount, ejectCount, notificationCount) == (2, 1, 1),
               "eject action preserves the existing eject path without opening Finder")
    }

    private static func testDelayedFinderOpenDoesNotBlockOtherDrives() {
        var pending: ((Bool) -> Void)?
        var events: [String] = []
        DriveMenuActionExecutor.perform(
            action: .openInFinder,
            openInFinder: { pending = $0 },
            eject: { events.append("card eject") },
            notifyOpenFailure: { events.append("card error") }
        )
        expect(pending != nil && events.isEmpty, "a pending Finder request has no immediate side effects")

        for action in [DriveMenuAction.openInFinder, .eject] {
            DriveMenuActionExecutor.perform(
                action: action,
                openInFinder: { finish in events.append("SSD open"); finish(true) },
                eject: { events.append("SSD eject") },
                notifyOpenFailure: { events.append("SSD error") }
            )
        }
        expect(events == ["SSD open", "SSD eject"], "other drives can open and eject before Finder replies")
        pending?(false)
        pending?(false)
        expect(events == ["SSD open", "SSD eject", "card error"], "only the first late failure is reported")
    }
}
