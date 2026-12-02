import Foundation

func diskProperties(_ input: inout HistoryInput) {
    retryIdentity(&input)
    protectionAndGrouping(&input)
    sleepDeadline(&input)
    lidAndWake(&input)
    activity(&input)
    callbackOwnership(&input)
    forceAndLateResults(&input)
    forcedSleepOwnership(&input)
    deferredMounts(&input)
}

// The 0.5.10 forced-sleep review found that filtering out active requests first
// could leave a second, apparently idle request targeting the same physical SSD.
private func forcedSleepOwnership(_ input: inout HistoryInput) {
    let count = 3 + input.index(5)
    let disks = (0..<count).map { "disk\($0)" }
    let states: [ForcedSleepActivityAssessment] = [.active, .idle, .unknown]
    var backings = disks.map { Set([$0]) }
    var activity = disks.map { _ in states[input.index(states.count)] }
    backings[0].insert(disks[1])
    activity[0] = input.bit() ? .active : .unknown
    activity[1] = .idle
    activity[2] = .idle
    for i in 3..<count where input.bit() {
        backings[i].insert(disks[input.index(count)])
    }
    let order = Array(disks.indices).shuffled(using: &input)
    let assessments = order.map { activity[$0] }
    var requests: [Set<String>?] = order.map { backings[$0] }
    let decision = ForcedSleepPhysicalBatchEligibilityPolicy.evaluate(
        backingPhysicalDisksByRequest: requests, assessments: assessments)
    for (i, original) in order.enumerated() {
        let overlaps = backings.indices.contains { other in
            other != original && !backings[original].isDisjoint(with: backings[other])
        }
        input.require(decision.allowedRequestIndices.contains(i) == (!overlaps && activity[original] == .idle)
                      && decision.ownershipBlockedRequestIndices.contains(i) == overlaps
                      && decision.activityBlockedRequestIndices.contains(i) == (!overlaps && activity[original] != .idle),
                      "forced sleep ownership request=\(i) order=\(order) backings=\(backings) activity=\(activity)")
    }
    let unresolved = input.index(count)
    for missing: Set<String>? in [nil, Set<String>()] {
        requests[unresolved] = missing
        let incomplete = ForcedSleepPhysicalBatchEligibilityPolicy.evaluate(
            backingPhysicalDisksByRequest: requests, assessments: assessments)
        input.require(incomplete.allowedRequestIndices.isEmpty
                      && incomplete.ownershipBlockedRequestIndices == Set(requests.indices),
                      "unresolved backing at \(unresolved) allowed a whole-disk request")
    }
}

// Only connections first seen during the current lid-close episode can have
// their automatic mount deferred. Opening should return exactly that set once.
private func deferredMounts(_ input: inout HistoryInput) {
    var state = SleepEpisodeCoordinator()
    var previous: UInt64?
    for round in 0..<3 {
        let episode = state.lidDidClose().generation
        var expected: Set<SleepRemountTarget> = []
        let count = 7 + input.index(6)
        for i in (0..<count).shuffled(using: &input) {
            let target = SleepRemountTarget(wholeDiskBSD: "disk\(i)", physicalGeneration: UInt64(round),
                                             mediaRegistryEntryID: input.next())
            let connection = [episode, previous, nil][i % 3]
            let enabled = i != 3 && (i <= 6 || input.bit())
            let eligible = enabled && connection == episode
            for _ in 0...input.index(3) {
                input.require(state.deferReconnectMount(target, connectedDuring: connection, enabled: enabled) == eligible,
                              "deferred mount eligibility episode=\(episode) disk=\(i) enabled=\(enabled)")
            }
            if eligible { expected.insert(target) }
        }
        input.require(state.wakeDidOccur(source: .screen) == nil, "screen wake released closed-lid mounts")
        guard let schedule = state.lidDidOpen(), let work = state.claimRemount(schedule.token) else {
            input.require(false, "opening lost deferred mounts episode=\(episode)")
            return
        }
        input.require(work.disks == expected && state.claimRemount(schedule.token) == nil,
                      "opening claimed wrong mounts episode=\(episode) expected=\(expected) actual=\(work.disks)")
        input.require(state.finishRemount(work.token, canceledDisks: []) == nil && state.lidDidOpen() == nil,
                      "completed deferred mount repeated episode=\(episode)")
        previous = episode
    }
}

private func retryIdentity(_ input: inout HistoryInput) {
    let session = UUID()
    let original = ManualDiskIdentity(session: session, wholeDiskBSD: "disk\(input.index(40))",
                                      generation: input.next(), mediaRegistryEntryID: input.next())
    let archived = try! JSONEncoder().encode(original)
    let notification = try! JSONDecoder().decode(ManualDiskIdentity.self, from: archived)
    for changes in 0..<16 {
        let current = ManualDiskIdentity(session: changes & 1 == 0 ? session : UUID(),
                                        wholeDiskBSD: changes & 2 == 0 ? original.wholeDiskBSD : "disk99",
                                        generation: original.generation ^ UInt64((changes >> 2) & 1),
                                        mediaRegistryEntryID: original.mediaRegistryEntryID ^ UInt64(changes >> 3))
        input.require(notification.matches(current) == (changes == 0), "archived retry identity mask=\(changes)")
    }
    input.require(!notification.matches(nil), "absent retry target")
}

private func protectionAndGrouping(_ input: inout HistoryInput) {
    let diskCount = 2 + input.index(5)
    let protected = input.index(diskCount)
    var volumes: [SleepProtectionCandidate] = []
    var targets: [SleepUnmountTarget] = []
    for disk in 0..<diskCount {
        let bsd = "disk\(disk)"
        let partitionCount = (disk == protected ? 2 : 1) + input.index(5)
        for partition in 0..<partitionCount {
            volumes.append(.init(physicalDiskID: bsd, isEjectTarget: true,
                                 isProtected: disk == protected && partition == 0))
            targets.append(.init(name: "Shared", volumePath: "/Volumes/\(disk)-\(partition)",
                                 wholeDiskBSD: bsd, physicalGeneration: UInt64(disk), mediaRegistryEntryID: UInt64(disk)))
        }
    }
    volumes.shuffle(using: &input)
    let allowed = Set(volumes.indices.filter { volumes[$0].physicalDiskID != "disk\(protected)" })
    let decision = SleepProtectionPolicy.evaluate(volumes)
    input.require(decision.allowedTargetIndices == allowed && decision.skippedTargetCount == volumes.count - allowed.count,
                  "protected sibling or unrelated disk, protected=\(protected)")
    volumes.append(.init(physicalDiskID: nil, isEjectTarget: false, isProtected: true))
    input.require(SleepProtectionPolicy.evaluate(volumes).allowedTargetIndices.isEmpty, "unresolved protected sibling")

    targets.shuffle(using: &input)
    let requests = SleepUnmountPolicy.requests(for: targets, forceFallback: false)
    input.require(requests.count == diskCount && Set(requests.compactMap(\.wholeDiskBSD)).count == diskCount,
                  "multi-volume Whole request count")
    for request in requests {
        let expected = targets.filter { $0.wholeDiskBSD == request.wholeDiskBSD }
        input.require(request.targets == expected, "lost or crossed partitions \(request.key)")
    }
}

private func sleepDeadline(_ input: inout HistoryInput) {
    let count = 1 + input.index(5)
    let disks = (0..<count).map { EjectAndSleepDiskIdentity(wholeDiskBSD: "disk\($0)",
                                                           physicalGeneration: input.next(),
                                                           mediaRegistryEntryID: input.next()) }
    let start = UInt64(input.index(1_000_000))
    let budget: UInt64 = 10_000_000_000
    for delta in [budget - 1, budget, budget + 1] {
        for outcome in ["clean", "failed", "pending"] {
            var policy = EjectAndSleepPolicy()
            let id = policy.beginAttempt(targets: Set(disks), nowNanoseconds: start)!
            let problem = input.index(count)
            for i in disks.indices.shuffled(using: &input) {
                let disk = disks[i]
                let foreign = EjectAndSleepDiskIdentity(wholeDiskBSD: disk.wholeDiskBSD,
                                                        physicalGeneration: disk.physicalGeneration &+ 1,
                                                        mediaRegistryEntryID: disk.mediaRegistryEntryID)
                input.require(!policy.record(.clean(.normal), for: foreign, attemptID: id), "replacement produced clean evidence")
                if i == problem && outcome == "pending" { continue }
                let event: EjectAndSleepDiskEvent = i == problem && outcome == "failed" ? .failed(.init(.busy)) : .clean(.normal)
                policy.record(event, for: disk, attemptID: id)
                policy.record(event, for: disk, attemptID: id)
            }
            let decision = policy.evaluate(at: start + delta, attemptID: id)
            let detail = "sleep count=\(count) delta=\(delta) outcome=\(outcome)"
            if delta == budget - 1 && outcome == "clean" {
                input.require(decision == .requestSleep(wakeTargets: Set(disks)), detail)
                input.require(policy.evaluate(at: start + delta, attemptID: id) == .noAction, "duplicate sleep request")
            } else if delta < budget && outcome == "pending" {
                input.require(decision == .wait(remainingNanoseconds: 1), detail)
            } else {
                guard case .doNotSleep = decision else { input.require(false, detail); return }
                policy.record(.clean(.normal), for: disks[problem], attemptID: id)
                input.require(policy.evaluate(at: start + budget + 1, attemptID: id) == .noAction, "late automatic sleep")
            }
        }
    }
}

private func lidAndWake(_ input: inout HistoryInput) {
    let target = SleepRemountTarget(wholeDiskBSD: "disk\(input.index(20))", physicalGeneration: input.next(),
                                   mediaRegistryEntryID: input.next())
    let episode = input.next()
    var mode = LidDiskMode.open
    var reconnects = LidReconnectCoordinator()
    for _ in 0...input.index(10) {
        let hints: [Bool?] = [true, false, nil]
        mode = mode.updating(closed: true, causesSleep: hints[input.index(hints.count)], external: (true, true))
        input.require(mode == .externalDesktop, "active external display")
        reconnects.observeMountedVolume("\(target.wholeDiskBSD)s1", target: target, closedLidGeneration: nil, enabled: true)
    }
    input.require(reconnects.takeBatch(closedLidGeneration: episode, enabled: true) == nil, "external desktop queued eject")
    let replacement = SleepRemountTarget(wholeDiskBSD: target.wholeDiskBSD, physicalGeneration: target.physicalGeneration &+ 1,
                                        mediaRegistryEntryID: target.mediaRegistryEntryID &+ 1)
    for i in 1...3 {
        for disk in [target, replacement] where i == 1 || disk == replacement {
            reconnects.observeMountedVolume("\(disk.wholeDiskBSD)s\(i)", target: disk,
                                             closedLidGeneration: episode, enabled: true)
        }
    }
    let batch = reconnects.takeBatch(closedLidGeneration: episode, enabled: true)
    input.require(batch?.targets == [replacement] && batch?.isCurrent(closedLidGeneration: episode &+ 1, enabled: true) == false,
                  "replacement/reclose")
    input.require(!reconnects.hasPending, "batch drained")
    var state = SleepEpisodeCoordinator()
    state.stageCleanUnmountTargetsForNextWake([target], operationID: "op", reason: "eject")
    state.systemSleepDidStart()
    for _ in 0...input.index(8) {
        input.require(state.wakeDidOccur(source: .screen) == nil, "DarkWake consumed a disk")
    }
    let work = state.wakeDidOccur(source: .system).flatMap { state.claimRemount($0.token) }
    input.require(work?.disks == [target], "full wake lost original disk")
    if let work {
        input.require(state.claimRemount(work.token) == nil, "same wake claimed twice")
    }
    input.require(!WakeMenuPresentationPolicy.physicalMediaMatches(expectedRegistryEntryID: target.mediaRegistryEntryID,
                                                                  actualRegistryEntryID: replacement.mediaRegistryEntryID),
                  "ghost menu item")
}

private func forceAndLateResults(_ input: inout HistoryInput) {
    // If normal completion beats delivery of a queued force proposal, no
    // destructive submission may be claimed afterwards (0.5.11).
    for normalWon in [true, false] {
        var runtime = SleepUnmountEscalationRuntime()
        let proposal = runtime.consume(.normalCallbackTimedOut, allowsForceFallback: true)
        input.require(proposal == .submitForce, "watchdog did not propose force")
        if normalWon {
            input.require(runtime.consume(.normalCallbackSuccess, allowsForceFallback: true)
                          == .finishClean(requestWasForced: false), "late normal success lost")
        }
        for attempt in 0..<(2 + input.index(4)) {
            input.require(runtime.claimForceSubmission() == (!normalWon && attempt == 0),
                          "stale or duplicate force claim normalWon=\(normalWon) attempt=\(attempt)")
        }
        let completion = runtime.consume(.forceCallbackSuccess, allowsForceFallback: true)
        input.require(completion == (normalWon ? .none : .finishClean(requestWasForced: true)),
                      "late or missing force completion normalWon=\(normalWon)")
    }
    let callbacks: [SleepUnmountEscalationEvent] = [.normalCallbackTimedOut, .normalCallbackFailure(.busy),
        .normalCallbackSuccess, .normalDisconnected, .normalCallbackFailure(.other(1)),
        .forceCallbackSuccess, .forceCallbackFailure(.busy)]
    let trace = (0..<10).map { _ in callbacks[input.index(callbacks.count)] }
    for enabled in [true, false] {
        input.checkTrace(trace, named: "overlapping normal and force callbacks; force=\(enabled)") { events in
            var runtime = SleepUnmountEscalationRuntime()
            var proposals = 0, terminals = 0
            for event in events {
                let action = runtime.consume(event, allowsForceFallback: enabled)
                switch action {
                case .submitForce:
                    proposals += 1
                    guard enabled, proposals == 1, terminals == 0,
                          event == .normalCallbackTimedOut || event == .normalCallbackFailure(.busy),
                          runtime.claimForceSubmission(), !runtime.claimForceSubmission() else { return false }
                case .finishClean(let forced):
                    guard event == (forced ? .forceCallbackSuccess : .normalCallbackSuccess) else { return false }
                    terminals += 1
                case .finishFailure: terminals += 1
                case .none: break
                }
                if terminals > 1 { return false }
            }
            return true
        }
    }
    let ledger = ManualDiskResultLedger()
    let successful: [ManualDiskOutcome] = [.ejected, .forced, .mounted]
    let selected = successful[input.index(successful.count)]
    let first = "A", second = "B", name = "Shared"
    ledger.record(key: first, name: name, outcome: selected)
    ledger.record(key: second, name: name, outcome: .pending)
    for late in [ManualDiskOutcome.failed, .absent, .pending].shuffled(using: &input) {
        ledger.record(key: first, name: name, outcome: late)
        input.require(ledger.snapshot.map(\.outcome) == [selected, .pending] && ledger.title == ManualDiskOutcome.pending.title,
                      "late \(late) overwrote \(selected) or merged same-name disks")
    }
}

private func activity(_ input: inout HistoryInput) {
    let limit = 1 + input.index(8)
    var state = DiskActivityState(inactivePollLimit: limit)
    let disk = "disk\(input.index(40))"
    let survivor: Set<String> = ["disk88"]
    let both = survivor.union([disk])
    _ = state.update(detectedWriting: both, detectedReading: both, observedWriting: both, observedReading: both, presentDisks: both)
    let remainder = state.reconcilePresentDisks(survivor)
    input.require(remainder == DiskActivitySnapshot(writing: survivor, reading: survivor), "unmount left blue dot")
    for tick in 1...limit {
        let result = state.update(detectedWriting: [], detectedReading: [], observedWriting: [], observedReading: survivor,
                                  presentDisks: survivor)
        input.require(result.writing == (tick < limit ? survivor : []) && result.reading == survivor,
                      "independent activity decay tick=\(tick) limit=\(limit)")
    }
    let flags: [Bool?] = [true, false, nil]
    for removable in flags {
        for ejectable in flags {
            for bus in ["USB", "Thunderbolt", "Secure Digital", "PCI"] {
                for isInternal in [false, true] {
                    let allowed = ExternalMediaPolicy.shouldInclude(isInternal: isInternal, busProtocol: bus,
                                                                   isRemovable: removable, isEjectable: ejectable)
                    input.require(allowed == (!isInternal || (bus == "Secure Digital" && (removable == true || ejectable == true))),
                                  "external media classification \(bus) \(isInternal) \(String(describing: removable)) \(String(describing: ejectable))")
                }
            }
        }
    }
}

private func callbackOwnership(_ input: inout HistoryInput) {
    let count = 2 + input.index(5)
    let owners = (0..<count).map { LibraryAppRelaunchOwner(rawValue: "op-\($0)") }
    let ledger = LibraryAppRelaunchLedger()
    let apps = ["Music", "Photos"]
    for owner in owners {
        ledger.retain(owner)
        ledger.record(apps.shuffled(using: &input))
    }
    for (index, owner) in owners.shuffled(using: &input).enumerated() {
        let released = ledger.finish(owner)
        input.require(Set(released) == (index + 1 == count ? Set(apps) : []) && released.count == Set(released).count,
                      "relaunch ownership index=\(index)")
        input.require(ledger.finish(owner).isEmpty, "duplicate app relaunch")
    }

    var power = PowerSleepCycleDeduplicator()
    let id = input.index(1000)
    for _ in 0...input.index(5) {
        let idle = input.bit()
        if idle { power.recordCanSystemSleep() }
        input.require(power.beginWillSleep(notificationID: id) == (idle ? .idle : .forced), "power epoch classification")
        for _ in 0...input.index(4) {
            input.require(power.beginWillSleep(notificationID: id) == nil, "duplicate power notification")
        }
        power.advanceEpoch()
    }
}
