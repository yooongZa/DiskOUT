import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fputs("FAIL: \(message)\n", stderr); exit(1) }
}

@main
private enum ManualDiskOperationPolicyTests {
    static func main() throws {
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
        print("ManualDiskOperationPolicyTests: PASS")
    }
}
