import Foundation

/// Notification targets belong to one app session and one physical appearance, never a path alone.
struct ManualDiskIdentity: Codable, Equatable, Sendable {
    let session: UUID
    let wholeDiskBSD: String
    let generation: UInt64
    let mediaRegistryEntryID: UInt64

    func matches(_ current: ManualDiskIdentity?) -> Bool { self == current }
}

/// The default button is always cancel. A recovery action belongs to the single refused
/// request, not a setting that would authorize subsequent operations.
enum ManualEjectRecoveryAction: Equatable, Sendable {
    case cancel, quitAndRetry, force

    static func choices(hasQuittableApps: Bool, allowsForce: Bool) -> [Self] {
        var result: [Self] = [.cancel]
        if hasQuittableApps { result.append(.quitAndRetry) }
        if allowsForce { result.append(.force) }
        return result
    }
}

/// Captured from the original disk request, never reconstructed from a display name.
struct ManualEjectRetryTarget: Equatable, Sendable {
    let path: String
    let name: String
    let identity: ManualDiskIdentity
    let mountedVolumeBSDs: Set<String>

    func matches(_ current: ManualDiskIdentity?, mountedVolumeBSDs currentVolumes: Set<String>) -> Bool {
        identity.matches(current) && mountedVolumeBSDs == currentVolumes
    }
}

/// Both recovery choices stay bound to the refused disk through the final fresh inventory.
struct ManualEjectRecovery: Sendable {
    let target: ManualEjectRetryTarget
    let forceIfBusy: Bool
}

/// A command owns its reservation through confirmation dialogs and real OS completion.
final class ManualDiskCommandGate: @unchecked Sendable {
    private let lock = NSLock()
    private var owner: UUID?

    func reserve() -> UUID? {
        lock.lock(); defer { lock.unlock() }
        guard owner == nil else { return nil }
        let token = UUID()
        owner = token
        return token
    }

    func release(_ token: UUID) {
        lock.lock(); defer { lock.unlock() }
        if owner == token { owner = nil }
    }

    var isBusy: Bool {
        lock.lock(); defer { lock.unlock() }
        return owner != nil
    }
}

/// Both batch actions leave busy disks mounted. Only the shortcut on the status item
/// also respects the automatic exclusion list. A retry retains the original scope.
enum ManualBatchScope: Sendable {
    case quick, all
}

/// A mounted image can be outside the volume containing its file. Walk the backing
/// files, not the spelling of the mount points. Include attached but unmounted images.
struct DriveImageIndex: Equatable {
    struct Image: Equatable {
        let sources: [String]
        let mounts: [String: String]
    }
    let images: [Image]

    init?(plist: Data) {
        guard let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let records = root["images"] as? [[String: Any]] else { return nil }
        var parsed: [Image] = []
        for entry in records {
            guard let source = entry["image-path"] as? String,
                  let entities = entry["system-entities"] as? [[String: Any]] else { return nil }
            let sources = [source, entry["shadow-path"] as? String].compactMap { $0 }
                .filter { $0.hasPrefix("/") }.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
            var mounts: [String: String] = [:]
            for entity in entities {
                guard let path = entity["mount-point"] as? String, !path.isEmpty else { continue }
                guard path.hasPrefix("/"), path != "/", let device = entity["dev-entry"] as? String else { return nil }
                mounts[path] = device
            }
            parsed.append(Image(sources: sources, mounts: mounts))
        }
        images = parsed
    }

    func attached(to path: String) -> [Image] {
        var roots = Set([path])
        var seen = Set<Int>()
        var result: [Image] = []
        repeat {
            let matches = images.indices.filter { index in
                !seen.contains(index) && images[index].sources.contains { file in
                    roots.contains { file == $0 || file.hasPrefix($0 + "/") }
                }
            }
            if matches.isEmpty { break }
            for index in matches {
                seen.insert(index)
                let image = images[index]
                result.append(image)
                roots.formUnion(image.mounts.keys)
            }
        } while true
        return result
    }
}

enum ManualDiskOutcome: Equatable, Sendable {
    case pending, ejected, forced, mounted, absent, reselect, canceled, failed
    case excluded, inUse, attachedImage, unchecked

    var keptMounted: Bool {
        self == .excluded || self == .inUse || self == .attachedImage || self == .unchecked
    }

    var title: String {
        switch self {
        case .pending: return String(localized: "Waiting for macOS…")
        case .ejected: return String(localized: "Ejected")
        case .forced: return String(localized: "Ejected with force")
        case .mounted: return String(localized: "Mounted")
        case .absent: return String(localized: "Disk is no longer mounted")
        case .reselect: return String(localized: "Select the disk again")
        case .canceled: return String(localized: "Eject canceled")
        case .failed: return String(localized: "Disk operation failed")
        case .excluded: return String(localized: "Excluded from auto-eject")
        case .inUse: return String(localized: "In use")
        case .attachedImage: return String(localized: "Disk image attached")
        case .unchecked: return String(localized: "Couldn’t verify drive use")
        }
    }
    var succeeded: Bool { self == .ejected || self == .forced || self == .mounted }
}

/// Read the counters without advancing the menu's sampling window. Unknown or reset
/// counters cannot establish that a disk stayed idle during the file checks.
struct ManualActivitySample: Sendable {
    let counters: [String: (read: UInt64, write: UInt64)]
    let recent: Set<String>

    func holdReason(for disks: Set<String>, since first: Self) -> ManualDiskOutcome? {
        guard !disks.isEmpty else { return .unchecked }
        guard recent.isDisjoint(with: disks), first.recent.isDisjoint(with: disks) else { return .inUse }
        for disk in disks {
            guard let a = first.counters[disk], let b = counters[disk],
                  b.read >= a.read, b.write >= a.write else { return .unchecked }
            if a.write != b.write || a.read != b.read { return .inUse }
        }
        return nil
    }
}

/// All mounted siblings share one whole-disk unmount. A protected sibling, a live
/// image or an open file keeps that disk mounted without canceling unrelated requests.
struct ManualVolumeUse {
    let whole: String
    let backing: Set<String>?
    let protected: Bool
    var use: ManualDiskOutcome?

    static func holdReason(whole: String, scope: ManualBatchScope, volumes: [Self],
                           first: ManualActivitySample, latest: ManualActivitySample) -> ManualDiskOutcome? {
        let siblings = volumes.filter { $0.whole == whole }
        if scope == .quick && siblings.contains(where: \.protected) { return .excluded }
        guard !siblings.isEmpty, siblings.allSatisfy({ $0.backing?.isEmpty == false }) else { return .unchecked }
        let disks = Set(siblings.flatMap { $0.backing ?? [] })
        let related = volumes.filter { $0.backing?.isDisjoint(with: disks) == false }
        if scope == .quick {
            if related.contains(where: \.protected) { return .excluded }
            if volumes.contains(where: { $0.protected && $0.backing?.isEmpty != false }) { return .unchecked }
        }
        for reason in [ManualDiskOutcome.attachedImage, .inUse, .unchecked] {
            if related.contains(where: { $0.use == reason }) { return reason }
        }
        return latest.holdReason(for: disks, since: first)
    }
}

/// Late OS evidence may settle a timeout; a stale waiter must never overwrite that evidence.
final class ManualDiskResultLedger: @unchecked Sendable {
    struct Entry: Equatable {
        let name: String
        let outcome: ManualDiskOutcome
    }
    /// Derive all parts of a presentation from a single read, even if callbacks are still arriving.
    struct Summary {
        let entries: [Entry]

        var pending: [String] { names(with: .pending) }
        var forced: [String] { names(with: .forced) }
        var failed: [String] { names(with: .failed) }
        var kept: [Entry] { entries.filter { $0.outcome.keptMounted } }
        var details: [String] { entries.map { "\($0.name) — \($0.outcome.title)" } }
        var reselect: [String] { names(with: .reselect) }
        var succeeded: [String] { entries.filter { $0.outcome.succeeded }.map(\.name) }

        private func names(with outcome: ManualDiskOutcome) -> [String] {
            entries.filter { $0.outcome == outcome }.map(\.name)
        }

        var title: String {
            let outcomes = entries.map(\.outcome)
            if outcomes.contains(.pending) { return ManualDiskOutcome.pending.title }
            if outcomes.contains(.failed) {
                return outcomes.contains(where: \.succeeded)
                    ? String(localized: "Some disk operations failed") : ManualDiskOutcome.failed.title
            }
            if !kept.isEmpty && !outcomes.contains(.reselect) {
                return succeeded.isEmpty ? String(localized: "No drives ejected") : String(localized: "Some drives stayed mounted")
            }
            for outcome in [ManualDiskOutcome.reselect, .forced, .ejected, .mounted, .absent, .canceled] where outcomes.contains(outcome) {
                return outcome.title
            }
            return String(localized: "No disk operation performed")
        }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var ejectTargets: [String: ManualEjectRetryTarget] = [:]
    private var refusedPaths: Set<String> = []
    let batchScope: ManualBatchScope?
    let requestsSleep: Bool
    private let onChange: ((ManualDiskResultLedger) -> Void)?

    init(batchScope: ManualBatchScope? = nil, requestsSleep: Bool = false,
         onChange: ((ManualDiskResultLedger) -> Void)? = nil) {
        self.batchScope = batchScope
        self.requestsSleep = requestsSleep
        self.onChange = onChange
    }

    func rememberEjectTarget(_ target: ManualEjectRetryTarget) {
        lock.lock(); defer { lock.unlock() }
        ejectTargets[target.path] = target
    }

    /// Only terminal busy refusals may contribute to an explicit Eject and Sleep retry.
    /// One physical request can account for several mounted volume paths.
    func rememberBusyRefusal(_ target: ManualEjectRetryTarget, paths: [String]) {
        lock.lock(); defer { lock.unlock() }
        guard batchScope == nil, paths.contains(target.path) else { return }
        ejectTargets[target.path] = target
        refusedPaths.formUnion(paths)
    }

    var sleepRecoveryTargets: [ManualEjectRetryTarget] {
        lock.lock(); defer { lock.unlock() }
        guard requestsSleep, batchScope == nil, !refusedPaths.isEmpty,
              entries.values.allSatisfy({ $0.outcome.succeeded || $0.outcome == .failed }),
              Set(entries.filter { $0.value.outcome == .failed }.keys) == refusedPaths else { return [] }
        return ejectTargets.values.filter { refusedPaths.contains($0.path) }.sorted { $0.path < $1.path }
    }

    /// Re-evaluate after late callbacks. Pending requests and unidentified failures cannot retry.
    var failedEjectTargets: [ManualEjectRetryTarget] {
        lock.lock(); defer { lock.unlock() }
        guard !entries.values.contains(where: { $0.outcome == .pending }) else { return [] }
        return ejectTargets.values.filter { entries[$0.path]?.outcome == .failed }
            .sorted { $0.path < $1.path }
    }

    /// Batches expose their existing normal retry only. For individual and Eject and Sleep
    /// commands only a terminal busy refusal registers a target, including a late callback.
    var recoveryTargets: [ManualEjectRetryTarget] {
        batchScope == nil ? failedEjectTargets : []
    }

    func record(key: String, name: String, outcome: ManualDiskOutcome) {
        let entry = Entry(name: name, outcome: outcome)
        lock.lock()
        if let previous = entries[key],
           previous == entry
            || (previous.outcome.succeeded && !(previous.outcome == .ejected && outcome == .forced))
            || (outcome == .pending && previous.outcome != .pending) {
            lock.unlock()
            return
        }
        entries[key] = entry
        lock.unlock()
        onChange?(self)
    }

    var snapshot: [Entry] {
        lock.lock(); defer { lock.unlock() }
        return entries.sorted { $0.key < $1.key }.map(\.value)
    }

    var summary: Summary { Summary(entries: snapshot) }
    var title: String { summary.title }
}
