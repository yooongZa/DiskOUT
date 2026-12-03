import Foundation

/// Explore a product of production state and independent property monitors to closure.
private func explore<State: Equatable, Input>(
    _ name: String, initial: State, inputs: [Input],
    step: (State, Input) -> State
) {
    var reachable = [initial]
    var index = 0
    while index < reachable.count {
        for input in inputs {
            let next = step(reachable[index], input)
            if !reachable.contains(next) { reachable.append(next) }
        }
        index += 1
    }
    print("PROVED \(name) states=\(reachable.count) edges=\(reachable.count * inputs.count)")
}

private let statuses: [SleepUnmountDissenterStatus] = [.busy, .exclusiveAccess, .unixBusy, .other(1)]

private func checkEvidence() {
    let events: [SleepUnmountEvidenceEvent] = [.callbackSuccess, .timeout, .disconnect, .unavailable]
        + statuses.map(SleepUnmountEvidenceEvent.callbackFailure)
    explore("unmount evidence", initial: SleepUnmountEvidenceState.pending, inputs: events) { state, event in
        let next = SleepUnmountEvidenceReducer.reduce(state, event: event)
        switch state {
        case .clean, .failure:
            precondition(next == state)
        case .pending, .pendingAfterTimeout:
            switch event {
            case .callbackSuccess: precondition(next == .clean)
            case .callbackFailure(let status): precondition(next == .failure(.callbackFailure(status)))
            case .timeout: precondition(next == .pendingAfterTimeout)
            case .disconnect: precondition(next == .failure(.disconnect))
            case .unavailable: precondition(next == .failure(.unavailable))
            }
        }
        return next
    }
}

private struct EscalationMonitor: Equatable {
    var state = SleepUnmountEscalationState.awaitingNormal
    var proposed = false
    var finished = false
}

private func checkEscalation() {
    let events: [SleepUnmountEscalationEvent] = [
        .normalCallbackSuccess, .normalCallbackTimedOut, .normalDisconnected, .normalUnavailable,
        .forceRequestAlreadyPending, .forceCallbackSuccess, .forceDisconnected, .forceUnavailable
    ] + statuses.map(SleepUnmountEscalationEvent.normalCallbackFailure)
      + statuses.map(SleepUnmountEscalationEvent.forceCallbackFailure)
    let inputs = events.flatMap { event in [false, true].map { (event, $0) } }
    explore("force proposal and terminal result", initial: EscalationMonitor(), inputs: inputs) { old, input in
        let (event, allowed) = input
        let transition = SleepUnmountEscalationPolicy.transition(from: old.state, event: event, allowsForceFallback: allowed)
        var next = old
        next.state = transition.state
        let eligible = event == .normalCallbackTimedOut || [.busy, .exclusiveAccess, .unixBusy].contains {
            event == .normalCallbackFailure($0)
        }
        precondition((transition.action == .submitForce) == (old.state == .awaitingNormal && allowed && eligible))
        switch transition.action {
        case .submitForce:
            precondition(!old.proposed && !old.finished)
            next.proposed = true
        case .finishClean(let forced):
            precondition(!old.finished && event == (forced ? .forceCallbackSuccess : .normalCallbackSuccess))
            next.finished = true
        case .finishFailure:
            precondition(!old.finished)
            next.finished = true
        case .none: break
        }
        precondition((next.state == .finished) == next.finished)
        return next
    }
}

private enum BoundaryEvent {
    case arm(UInt64), start(UInt64), failure(UInt64), sleep, wake
}

private enum CommandPhase { case idle, armed, started, sleeping }

private struct BoundaryMonitor: Equatable {
    var implementation = EjectAndSleepBoundaryState()
    var phase = CommandPhase.idle
    var owner: UInt64?
}

private func checkSleepBoundary() {
    let inputs: [BoundaryEvent] = [.sleep, .wake] + [UInt64(0), 1, 2].flatMap {
        [BoundaryEvent.arm($0), .start($0), .failure($0)]
    }
    explore("sleep command ownership", initial: BoundaryMonitor(), inputs: inputs) { old, event in
        var next = old
        switch event {
        case .arm(let token):
            let accepted = old.phase == .idle && token != 0
            precondition(next.implementation.arm(nonce: token) == accepted)
            if accepted { next.phase = .armed; next.owner = token }
        case .start(let token):
            let accepted = old.owner == token && old.phase == .armed
            precondition(next.implementation.beginSleepCommand(nonce: token) == accepted)
            if accepted { next.phase = .started }
        case .sleep:
            precondition(next.implementation.observeSleepBoundary() == (old.phase != .idle))
            if old.phase != .idle { next.phase = .sleeping }
        case .failure(let token):
            let canceled = old.owner == token && old.phase != .sleeping
            precondition(next.implementation.commandFailed(nonce: token) == (canceled ? .keepUnmounted(nonce: token) : .noAction))
            if canceled { next.phase = .idle; next.owner = nil }
        case .wake:
            let result = next.implementation.systemDidWake()
            if old.phase == .sleeping, let owner = old.owner {
                precondition(result == .commitForWake(nonce: owner))
                next.phase = .idle
                next.owner = nil
            } else {
                precondition(result == .noAction)
            }
        }
        precondition(next.implementation.isArmed == (next.phase != .idle))
        return next
    }
}

private enum SubmissionEvent: CaseIterable { case reserve, submit, outsideSleep, reset }
private enum SubmissionPhase { case idle, preparing, submitting, canceled, closed }

private struct SubmissionMonitor: Equatable {
    var gate = EjectAndSleepUnmountGate()
    var phase = SubmissionPhase.idle
}

private func checkSubmissionGate() {
    explore("unmount submission gate", initial: SubmissionMonitor(), inputs: SubmissionEvent.allCases) { old, event in
        var next = old
        switch event {
        case .reserve:
            precondition(next.gate.reserve() == (old.phase == .idle))
            if old.phase == .idle { next.phase = .preparing }
        case .submit:
            let open = old.phase == .preparing || old.phase == .submitting
            precondition(next.gate.authorizeDestructiveIO() == open)
            if open { next.phase = .submitting }
        case .outsideSleep:
            precondition(next.gate.observeOutsideSleepBoundary() == (old.phase == .preparing))
            if old.phase == .preparing { next.phase = .canceled }
            if old.phase == .submitting { next.phase = .closed }
        case .reset:
            next.gate.reset()
            next.phase = .idle
        }
        precondition(next.gate.shouldAbortBeforeDestructiveIO == (next.phase == .canceled))
        return next
    }
}

private func checkMenuClicks() {
    let kinds: [DriveMenuClickKind] = [.primary, .secondary, .other]
    for kind in kinds {
        for mask in 0..<16 {
            let action = DriveMenuActionPolicy.action(click: kind, hasCommand: mask & 1 != 0,
                                                      hasOption: mask & 2 != 0, hasControl: mask & 4 != 0,
                                                      hasShift: mask & 8 != 0)
            let eject = (kind == .primary && mask == 4) || (kind == .secondary && [0, 4].contains(mask))
            precondition(action == (eject ? .eject : .openInFinder))
            for opens in [false, true] {
                var calls: [String] = []
                DriveMenuActionExecutor.perform(action: action, openInFinder: { calls.append("open"); return opens },
                                                eject: { calls.append("eject") }, notifyOpenFailure: { calls.append("error") })
                precondition(calls == (eject ? ["eject"] : (opens ? ["open"] : ["open", "error"])))
            }
        }
    }
    print("PROVED menu click and dispatch inputs=96")
}

private func checkSettingsAndMedia() {
    let values: [Bool?] = [nil, false, true]
    let suite = "DiskOUT-InvariantAudit-" + UUID().uuidString
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let migration = SleepEjectSettingsMigration.self
    let keys = [migration.sleepKey, migration.lidKey, migration.legacyLidKey]
    for sleep in values {
        for lid in values {
            for legacy in values {
                for (key, value) in zip(keys, [sleep, lid, legacy]) { defaults.set(value, forKey: key) }
                let expected: [Bool?] = [sleep ?? legacy, lid ?? sleep ?? legacy, nil]
                for _ in 0..<2 {
                    migration.migrate(in: defaults)
                    precondition(keys.map { defaults.object(forKey: $0) as? Bool } == expected)
                }
            }
        }
    }
    print("PROVED migration fixed point inputs=27")
    for internalDisk in [false, true] {
        for bus: String? in [nil, "Secure Digital", "PCI"] {
            for removable in values {
                for ejectable in values {
                    let actual = ExternalMediaPolicy.shouldInclude(isInternal: internalDisk, busProtocol: bus,
                                                                  isRemovable: removable, isEjectable: ejectable)
                    let expected = !internalDisk || (bus == "Secure Digital" && [removable, ejectable].contains(true))
                    precondition(actual == expected)
                }
            }
        }
    }
    print("PROVED external media inputs=54")
}

private func checkHistoricalCounterexamples() {
    let names = ["X", "X", "X (disk2)"]
    let targets = names.enumerated().map { index, name in
        SleepUnmountTarget(name: name, volumePath: "/Volumes/QA-\(index)", wholeDiskBSD: "disk\(index + 2)",
                           physicalGeneration: 1, mediaRegistryEntryID: UInt64(index + 1))
    }
    let requests = SleepUnmountPolicy.requests(for: targets, forceFallback: false)
    let labels = SleepUnmountBatchPresentationPolicy.labelsByRequest(requests)
    let displayed = requests.flatMap { labels[$0.key]! }
    precondition(displayed.count == targets.count && Set(displayed).count == displayed.count, "\(displayed)")

    func title(first: ManualDiskOutcome, second: ManualDiskOutcome) -> String {
        let ledger = ManualDiskResultLedger()
        ledger.record(key: "/Volumes/A", name: "A", outcome: first)
        ledger.record(key: "/Volumes/B", name: "B", outcome: second)
        return ledger.title
    }
    let a = title(first: .absent, second: .ejected)
    let b = title(first: .ejected, second: .absent)
    precondition(a == b && a == ManualDiskOutcome.ejected.title)

    let disks = [2, 3].map { SleepRemountTarget(wholeDiskBSD: "disk\($0)", physicalGeneration: 1, mediaRegistryEntryID: UInt64($0)) }
    var episode = SleepEpisodeCoordinator()
    for (disk, label) in zip(disks, ["A", "B"]) {
        episode.stageCleanUnmountTargetsForNextWake([disk], operationID: label, reason: label)
    }
    let schedule = episode.wakeDidOccur()!
    let work = episode.claimRemount(schedule.token)!
    precondition(work.origins[disks[0]]?.operationID == "A" && work.origins[disks[1]]?.operationID == "B")
    _ = episode.lidDidClose()
    _ = episode.finishRemount(work.token, canceledDisks: [disks[0]])
    let retry = episode.lidDidOpen()!
    let retried = episode.claimRemount(retry.token)!
    precondition(retried.disks == [disks[0]] && retried.origins[disks[0]]?.reason == "A")

    var consent = UpdateInstallationConsent()
    _ = consent.begin()
    let second = consent.begin()
    consent.record(install: true, for: second)
    precondition(!consent.consumeInstallRequest() && !consent.consumeInstallRequest())
    consent.invalidate()
    let fresh = consent.begin()
    consent.record(install: true, for: fresh)
    precondition(consent.consumeInstallRequest() && !consent.consumeInstallRequest())

    let disk = EjectAndSleepDiskIdentity(wholeDiskBSD: "disk2", physicalGeneration: 1, mediaRegistryEntryID: 2)
    var policy = EjectAndSleepPolicy()
    let attempt = policy.beginAttempt(targets: [disk], nowNanoseconds: 0)!
    _ = policy.evaluate(at: EjectAndSleepDeadline.manualBudgetNanoseconds, attemptID: attempt)
    let unchanged = policy.evaluate(at: .max, attemptID: attempt) == .noAction
    precondition(unchanged && !policy.canBeginAttempt)
    _ = policy.record(.clean(.normal), for: disk, attemptID: attempt)
    precondition(policy.canBeginAttempt)
    print("PASS batch labels, outcome title, remount origins, update consent and retry safety")
}

@main
private enum PolicyInvariantAudit {
    static func main() {
        checkEvidence()
        checkEscalation()
        checkSleepBoundary()
        checkSubmissionGate()
        checkMenuClicks()
        checkSettingsAndMedia()
        checkHistoricalCounterexamples()
    }
}
