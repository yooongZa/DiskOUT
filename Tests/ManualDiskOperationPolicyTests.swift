import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

@main
private enum ManualDiskOperationPolicyTests {
    static func main() throws {
        try verifyImageDependencies()
        verifyBatchUse()
        let session = UUID()
        let original = ManualDiskIdentity(session: session, wholeDiskBSD: "disk4", generation: 12, mediaRegistryEntryID: 50)
        let decoded = try JSONDecoder().decode(ManualDiskIdentity.self, from: JSONEncoder().encode(original))
        expect(original.matches(decoded), "notification round-trip retains the exact target")
        expect(!original.matches(nil), "a missing target never authorizes retry")
        for replacement in [
            ManualDiskIdentity(session: session, wholeDiskBSD: "disk4", generation: 13, mediaRegistryEntryID: 50),
            ManualDiskIdentity(session: session, wholeDiskBSD: "disk4", generation: 12, mediaRegistryEntryID: 51),
            ManualDiskIdentity(session: UUID(), wholeDiskBSD: "disk4", generation: 12, mediaRegistryEntryID: 50),
            ManualDiskIdentity(session: session, wholeDiskBSD: "disk5", generation: 12, mediaRegistryEntryID: 50)
        ] { expect(!original.matches(replacement), "replug, reused BSD, replacement, and relaunch invalidate old notifications") }

        let gate = ManualDiskCommandGate()
        let owner = gate.reserve()!
        DispatchQueue.concurrentPerform(iterations: 100) { _ in
            expect(gate.reserve() == nil, "a confirmation or pending request excludes every other command")
            gate.release(UUID())
        }
        expect(gate.isBusy, "stale completion must not release another command")
        gate.release(owner)
        let next = gate.reserve()!
        gate.release(owner)
        expect(gate.isBusy, "previous command cannot release its successor")
        gate.release(next)
        expect(!gate.isBusy, "real terminal completion releases reservation")

        let results = ManualDiskResultLedger()
        results.record(key: "A", name: "same name", outcome: .pending)
        results.record(key: "B", name: "same name", outcome: .failed)
        expect(results.snapshot.count == 2, "same-named volumes retain separate outcomes")
        expect(results.title == ManualDiskOutcome.pending.title, "a pending disk keeps the batch pending")
        results.record(key: "A", name: "same name", outcome: .forced)
        results.record(key: "A", name: "same name", outcome: .pending)
        results.record(key: "A", name: "same name", outcome: .failed)
        expect(results.snapshot.first?.outcome == .forced, "late waiter/failure cannot erase OS-confirmed forced success")
        results.record(key: "B", name: "same name", outcome: .ejected)
        expect(results.title == ManualDiskOutcome.forced.title, "late normal success settles a mixed forced/normal batch")
        let absent = ManualDiskResultLedger()
        absent.record(key: "gone", name: "gone", outcome: .absent)
        expect(!absent.snapshot[0].outcome.succeeded, "no request performed is not successful eject")
        let mount = ManualDiskResultLedger()
        mount.record(key: "C", name: "C", outcome: .pending)
        mount.record(key: "C", name: "C", outcome: .mounted)
        mount.record(key: "C", name: "C", outcome: .pending)
        expect(mount.title == ManualDiskOutcome.mounted.title, "a deadline racing the mount callback cannot undo completion")
        let overlapping = ManualDiskResultLedger()
        overlapping.record(key: "D", name: "D", outcome: .ejected)
        overlapping.record(key: "D", name: "D", outcome: .forced)
        expect(overlapping.title == ManualDiskOutcome.forced.title, "a late successful force request remains visible even when normal completed first")
        var updates = 0
        let batch = ManualDiskResultLedger { ledger in
            updates += 1
            expect(!ledger.snapshot.isEmpty, "observer can read the ledger outside its lock")
        }
        batch.record(key: "a", name: "Work (disk2)", outcome: .pending)
        batch.record(key: "b", name: "Work (disk3)", outcome: .failed)
        let waiting = batch.summary
        batch.record(key: "a", name: "Work (disk2)", outcome: .forced)
        batch.record(key: "a", name: "Work (disk2)", outcome: .forced)
        batch.record(key: "a", name: "Work (disk2)", outcome: .pending)
        expect(updates == 3, "identical and stale callbacks do not repaint the UI")
        let completed = batch.summary
        expect(waiting.pending == ["Work (disk2)"] && waiting.title == ManualDiskOutcome.pending.title,
               "a late callback cannot change an already captured presentation")
        expect(completed.failed == ["Work (disk3)"] && completed.forced == ["Work (disk2)"]
               && completed.succeeded == completed.forced && completed.pending.isEmpty,
               "notifications use the settled result and the same physical labels as the menu")
        let retry = ManualDiskResultLedger()
        let target = ManualEjectRetryTarget(path: "/Volumes/Work", name: "Work (disk4)",
                                            identity: original, mountedVolumeBSDs: ["disk4s1"])
        expect(target.matches(original, mountedVolumeBSDs: ["disk4s1"]), "same disk and layout")
        expect(!target.matches(nil, mountedVolumeBSDs: ["disk4s1"]), "missing disk")
        expect(!target.matches(original, mountedVolumeBSDs: ["disk4s1", "disk4s2"]), "new sibling")
        retry.rememberEjectTarget(target)
        retry.record(key: target.path, name: target.name, outcome: .failed)
        retry.record(key: "preflight", name: target.name, outcome: .failed)
        retry.record(key: "elsewhere", name: target.name, outcome: .pending)
        expect(retry.failedEjectTargets.isEmpty, "wait for terminal results before allowing retry")
        retry.record(key: "elsewhere", name: target.name, outcome: .forced)
        expect(retry.failedEjectTargets == [target], "only failed requests with known identity can retry")
        retry.record(key: target.path, name: target.name, outcome: .ejected)
        expect(retry.failedEjectTargets.isEmpty, "a late success revokes the retry")
        expect(retry.recoveryTargets.isEmpty, "late success revokes destructive choices too")
        let single = ManualDiskResultLedger()
        single.record(key: target.path, name: target.name, outcome: .failed)
        expect(single.recoveryTargets.isEmpty, "failure without a confirmed busy refusal cannot grant recovery")
        single.rememberEjectTarget(target)
        expect(single.recoveryTargets == [target], "only the refused target is recoverable")
        let sleep = ManualDiskResultLedger(requestsSleep: true)
        sleep.rememberBusyRefusal(target, paths: [target.path, "/Volumes/Sibling"])
        sleep.record(key: target.path, name: target.name, outcome: .failed)
        expect(sleep.sleepRecoveryTargets.isEmpty, "wait for the complete physical result")
        sleep.record(key: "/Volumes/Sibling", name: "Sibling", outcome: .failed)
        sleep.record(key: "Other", name: "Other", outcome: .pending)
        expect(sleep.sleepRecoveryTargets.isEmpty, "do not sleep while another request is pending")
        sleep.record(key: "Other", name: "Other", outcome: .ejected)
        expect(sleep.sleepRecoveryTargets == [target], "offer only the refused disk, not the ejected disk")
        sleep.record(key: "Failure", name: "Failure", outcome: .failed)
        expect(sleep.sleepRecoveryTargets.isEmpty, "an unrelated error prevents sleep continuation")
        let second = ManualEjectRetryTarget(path: "Failure", name: "Failure",
            identity: .init(session: original.session, wholeDiskBSD: "disk5", generation: 2, mediaRegistryEntryID: 5),
            mountedVolumeBSDs: ["disk5s1"])
        sleep.rememberBusyRefusal(second, paths: [second.path])
        expect(sleep.sleepRecoveryTargets == [target, second], "both busy disks require explicit confirmation")
        sleep.record(key: target.path, name: target.name, outcome: .ejected)
        expect(sleep.sleepRecoveryTargets.isEmpty, "a changed result revokes the combined retry")
        single.rememberBusyRefusal(target, paths: [target.path])
        expect(single.sleepRecoveryTargets.isEmpty, "individual recovery cannot request sleep")
        for scope in [ManualBatchScope.quick, .all] {
            let batch = ManualDiskResultLedger(batchScope: scope)
            batch.rememberEjectTarget(target)
            batch.record(key: target.path, name: target.name, outcome: .failed)
            expect(batch.recoveryTargets.isEmpty, "batch retry cannot offer force or quit")
        }
        for hasApps in [false, true] {
            for allow in [false, true] {
                let options = ManualEjectRecoveryAction.choices(hasQuittableApps: hasApps, allowsForce: allow)
                expect(options.first == .cancel && options.contains(.quitAndRetry) == hasApps
                       && options.contains(.force) == allow, "only safe choices, cancel by default")
            }
        }
        print("ManualDiskOperationPolicyTests: PASS")
    }

    private static func verifyImageDependencies() throws {
        func image(_ file: String, _ mount: String?) -> [String: Any] {
            ["image-path": file, "system-entities": mount.map { [["mount-point": $0, "dev-entry": "/dev/test"]] } ?? []]
        }
        let records = [
            image("/Volumes/Card copy/x.dmg", "/Volumes/Unrelated"),
            image("/Volumes/Elsewhere/Nested.dmg", "/Volumes/Child"),
            image("/Volumes/Card/Library.sparsebundle", "/Volumes/Card/Photos_SD"),
            image("/Volumes/Card/Archive.dmg", "/Volumes/Elsewhere"),
            image("/Volumes/Card/Another.dmg", nil),
            image("/Volumes/Child/Loop.dmg", "/Volumes/Elsewhere")
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: ["images": records], format: .xml, options: 0)
        let index = DriveImageIndex(plist: data)!
        let card = index.attached(to: "/Volumes/Card")
        expect(card.count == 5 && card.contains(where: { $0.mounts.isEmpty }), "include unmounted image once, stop cycles")
        expect(Set(card.flatMap { $0.mounts.keys }) == ["/Volumes/Card/Photos_SD", "/Volumes/Elsewhere", "/Volumes/Child"],
               "find images by backing file even when mounted elsewhere; no prefix collision")
        expect(index.attached(to: "/Volumes/SSD").isEmpty, "unrelated SSD has no image")
        expect(DriveImageIndex(plist: Data("invalid".utf8)) == nil, "unreadable inventory is unknown")
    }

    private static func verifyBatchUse() {
        let idle = ManualActivitySample(counters: ["sd": (100, 100), "ssd": (20, 20)], recent: [])
        func volume(_ id: String, _ backing: Set<String>?, protected: Bool = false,
                    _ use: ManualDiskOutcome? = nil) -> ManualVolumeUse {
            .init(whole: id, backing: backing, protected: protected, use: use)
        }
        let sd = volume("8", ["sd"])
        let ssd = volume("5", ["ssd"])
        let protected = volume("8", ["sd"], protected: true)
        func check(_ key: String, _ observed: [ManualVolumeUse], _ scope: ManualBatchScope = .quick,
                   _ sample: ManualActivitySample? = nil) -> ManualDiskOutcome? {
            ManualVolumeUse.holdReason(whole: key, scope: scope, volumes: observed, first: idle, latest: sample ?? idle)
        }
        expect(check("8", [sd, ssd]) == nil, "idle drive eligible")
        expect(check("8", [protected, ssd]) == .excluded && check("5", [protected, ssd]) == nil, "automatic exclusion for quick eject")
        expect(check("8", [protected, ssd], .all) == nil, "explicit all includes an idle excluded drive")
        expect(check("5", [ssd, volume("5", ["ssd"], protected: true)]) == .excluded, "protected sibling")
        expect(check("5", [ssd, volume("9", ["ssd"], protected: true)]) == .excluded, "different container on same media")
        for reason in [ManualDiskOutcome.inUse, .attachedImage, .unchecked] {
            let busy = volume("8", ["sd"], reason)
            expect(check("8", [busy, ssd]) == reason && check("5", [busy, ssd]) == nil, "independent holds")
            expect(check("8", [busy, protected], .all) == reason, "all cannot bypass occupancy")
        }
        expect(check("8", [volume("8", nil)]) == .unchecked && check("8", [volume("8", [])]) == .unchecked,
               "unknown physical disk fails closed")
        for totals: (UInt64, UInt64) in [(101, 100), (100, 101), (99, 101)] {
            let changed = ManualActivitySample(counters: ["sd": totals, "ssd": (20,20)], recent: [])
            expect(check("8", [sd, ssd], .quick, changed) == (totals.0 < 100 ? .unchecked : .inUse),
                   "new activity and counter resets are protected")
            expect(check("5", [sd, ssd], .quick, changed) == nil, "SD activity does not inhibit SSD")
        }
        let busy = ManualActivitySample(counters: idle.counters, recent: ["sd"])
        expect(check("8", [sd], .quick, busy) == .inUse && idle.holdReason(for: ["sd"], since: busy) == .inUse,
               "preserve activity at both boundaries")
        let ledger = ManualDiskResultLedger(batchScope: .quick)
        ledger.record(key: "sd", name: "Card", outcome: .excluded)
        ledger.record(key: "ssd", name: "Work", outcome: .ejected)
        expect(ledger.summary.kept.map(\.name) == ["Card"] && ledger.summary.succeeded == ["Work"] &&
               ledger.failedEjectTargets.isEmpty, "excluded is neither success nor failure")
    }
}
