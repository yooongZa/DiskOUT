import Foundation

func presentationProperties(_ input: inout HistoryInput) {
    updateConsent(&input)
    shortcutsAndClicks(&input)
    settingsAndLanguage(&input)
    crashReports(&input)
    sleepAnimation(&input)
    purchaseRevisions(&input)
}

private enum UpdateEvent: String, CaseIterable, CustomStringConvertible {
    case begin, install, skip, cancel, ready, staleInstall, staleCancel, relaunch
    var description: String { rawValue }
}

private func updateConsent(_ input: inout HistoryInput) {
    // Keep the original regression as a prefix while varying competing callbacks.
    let events: [UpdateEvent] = [.begin, .install, .ready, .ready] + (0..<8).map { _ in
        UpdateEvent.allCases[input.index(UpdateEvent.allCases.count)]
    }
    input.checkTrace(events, named: "Sparkle consent") { trace in
        var consent = UpdateInstallationConsent()
        var current: UUID?
        var old = UUID()
        var authorized = false
        var overlapping = false
        for event in trace {
            switch event {
            case .begin:
                if let current { old = current; overlapping = true }
                current = consent.begin()
                authorized = false
            case .install, .skip:
                consent.record(install: event == .install, for: current ?? old)
                authorized = current != nil && event == .install
            case .cancel:
                consent.invalidate(session: current ?? old)
                if let current { old = current }
                current = nil
                authorized = false
            case .ready:
                guard consent.consumeInstallRequest() == (authorized && !overlapping) else { return false }
                if overlapping { continue }
                if let current { old = current }
                current = nil
                authorized = false
            case .staleInstall: consent.record(install: true, for: old)
            case .staleCancel: consent.invalidate(session: old)
            case .relaunch:
                consent = UpdateInstallationConsent()
                overlapping = false
                if let current { old = current }
                current = nil
                authorized = false
            }
        }
        return consent.consumeInstallRequest() == (authorized && !overlapping)
    }
}

private func shortcutsAndClicks(_ input: inout HistoryInput) {
    let available = Array(0..<4).shuffled(using: &input)
    let roles = SettingsShortcutRole.allCases
    let current = SettingsShortcutAssignments(eject: input.index(4), mount: input.index(4),
                                             ejectAndSleep: input.bit() ? input.index(4) : nil)
    let repaired = SettingsShortcutConflictPolicy.normalized(current, available: available).assignments
    input.require(repaired.eject == current.eject && SettingsShortcutConflictPolicy.normalized(repaired, available: available).assignments == repaired,
                  "startup shortcut repair")
    for role in roles {
        let chosen = input.index(4)
        let result = SettingsShortcutConflictPolicy.assigning(chosen, to: role, current: repaired, available: available).assignments
        let values = roles.compactMap { result.value(for: $0) }
        input.require(values.count == Set(values).count && result.value(for: role) == chosen,
                      "lost shortcut assignment \(role) \(chosen)")
    }
    for click in [DriveMenuClickKind.primary, .secondary, .other] {
        for mask in 0..<16 {
            let action = DriveMenuActionPolicy.action(click: click, hasCommand: mask & 1 != 0,
                                                     hasOption: mask & 2 != 0, hasControl: mask & 4 != 0, hasShift: mask & 8 != 0)
            var opened = 0, ejected = 0, errors = 0
            let canOpen = input.bit()
            DriveMenuActionExecutor.perform(action: action, openInFinder: { opened += 1; return canOpen },
                                            eject: { ejected += 1 }, notifyOpenFailure: { errors += 1 })
            let wantsEject = (click == .primary && mask == 4) || (click == .secondary && [0, 4].contains(mask))
            input.require(ejected == (wantsEject ? 1 : 0) && opened == (wantsEject ? 0 : 1)
                          && errors == (!wantsEject && !canOpen ? 1 : 0), "drive click=\(click) modifiers=\(mask)")
        }
    }
}

private func settingsAndLanguage(_ input: inout HistoryInput) {
    let suite = "test.diskout.history.\(UUID())"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let flags: [Bool?] = [true, false, nil]
    let legacy = flags[input.index(3)], sleep = flags[input.index(3)], lid = flags[input.index(3)]
    let keys = SleepEjectSettingsMigration.self
    defaults.set(legacy, forKey: keys.legacyLidKey)
    defaults.set(sleep, forKey: keys.sleepKey)
    defaults.set(lid, forKey: keys.lidKey)
    for _ in 0...input.index(3) {
        keys.migrate(in: defaults)
        input.require(defaults.object(forKey: keys.legacyLidKey) == nil &&
                      defaults.object(forKey: keys.sleepKey) as? Bool == (sleep ?? legacy) &&
                      defaults.object(forKey: keys.lidKey) as? Bool == (lid ?? sleep ?? legacy),
                      "settings migration sleep=\(String(describing: sleep)), lid=\(String(describing: lid)), legacy=\(String(describing: legacy))")
    }
    let languages = [("ko-KR", "ko"), ("ja", "ja"), ("en-US", "en"), ("zh-CN", "zh-Hans")]
    let ordered = languages.shuffled(using: &input)
    let preferred = ["fr-FR", "zh-Hant-TW"] + ordered.map(\.0)
    let chosen = ordered.last!.1
    AppLanguagePolicy.setSettingsSelection(chosen, in: defaults)
    input.require(AppLanguagePolicy.applyAtLaunch(in: defaults, preferredLanguagesProvider: { preferred }) == chosen, "explicit launch language")
    AppLanguagePolicy.setSettingsSelection("system", in: defaults)
    input.require(AppLanguagePolicy.applyAtLaunch(in: defaults, preferredLanguagesProvider: { preferred }) == ordered[0].1, "system launch language")
}

private func crashReports(_ input: inout HistoryInput) {
    let good = "valid-\(input.index(5000))"
    let invalidIndex = input.bit() ? -1 - input.index(100) : 1 + input.index(100)
    let invalid: [String: Any] = ["imageIndex": invalidIndex, "symbol": "bad"]
    let valid: [String: Any] = ["imageIndex": 0, "symbol": good]
    let count = 1 + input.index(5)
    let frames = Array(repeating: invalid, count: count) + [valid]
    let raw: [String: Any] = ["usedImages": [["name": "DiskOUT"]], "threads": [["frames": frames]], "faultingThread": invalidIndex]
    for limit in [0, count, count + 1, count + 2] {
        let trace = CrashReportParsing.backtrace(from: raw, topFrameLimit: limit)
        input.require(trace.frames == Array((Array(repeating: "?  bad", count: count) + ["DiskOUT  \(good)"]).prefix(limit))
                      && trace.topAppSymbol == (limit > count ? good : nil), "invalid report indices \(invalidIndex), limit \(limit)")
    }
}

private func sleepAnimation(_ input: inout HistoryInput) {
    let start = Double(input.index(1000))
    let frames = 1 + input.index(12)
    var timeline = CharacterMotionTimeline()
    timeline.setState(.rest, at: start)
    let quietPose = StatusCharacterSleepSchedule.pose(timeline: timeline, time: start + 4, frameCount: frames)
    let elapsed = 5 + Double(input.index(1400)) / 100
    input.require(StatusCharacterSleepSchedule.pose(timeline: timeline, time: start + elapsed, frameCount: frames) == quietPose,
                  "quiet animation changed at \(elapsed)")
    let delay = StatusCharacterSleepSchedule.nextDelay(elapsed: elapsed)
    input.require(delay > 0 && abs(elapsed + delay - 20) < 0.0001, "idle timer delay \(delay)")
}

private func purchaseRevisions(_ input: inout HistoryInput) {
    verifyPurchaseRevisions(&input, schema: 3, packs: [.baseMotion, .halloween])
    if let christmas = CharacterPack(rawValue: "christmas_2026_v1") {
        verifyPurchaseRevisions(&input, schema: 4, packs: [.baseMotion, .halloween, christmas])
    }
}

private func verifyPurchaseRevisions(_ input: inout HistoryInput, schema: Int, packs: [CharacterPack]) {
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let active = Set(packs.filter { _ in input.bit() })
    let entries = packs.shuffled(using: &input).map {
        CharacterEntitlementPayload.Entry(id: $0.rawValue, status: active.contains($0) ? .active : .refunded)
    }
    let revision = Int64(10 + input.index(10_000))
    func lease(_ rev: Int64, _ issued: TimeInterval, _ items: [CharacterEntitlementPayload.Entry]) -> CharacterEntitlementPayload {
        .init(schemaVersion: schema, installID: "fixture", revision: rev, issuedAt: now.addingTimeInterval(issued),
              expiresAt: now.addingTimeInterval(60), entitlements: items)
    }
    let accepted = lease(revision, 0, entries)
    input.require(accepted.accepts(installID: "fixture", now: now) && accepted.activePacks == active, "independent pack grants")
    for offset in [-1, 0, 1] {
        for time in [-1.0, 0, 1] {
            let next = lease(revision + Int64(offset), time, entries.reversed())
            input.require(next.accepts(installID: "fixture", now: now, previous: accepted) == (offset >= 0 && time >= 0),
                          "entitlement response order revision delta=\(offset) time delta=\(time)")
            input.require(!next.accepts(installID: "another", now: now), "wrong installation")
        }
    }
}
