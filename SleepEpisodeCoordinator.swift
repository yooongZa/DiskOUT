import Foundation
import CoreGraphics

enum SystemWakeBoundarySourcePolicy {
    /// IOKit and NSWorkspace can deliver the same wake in different orders. Once IOKit is active,
    /// only its ordered HasPoweredOn stream may consume wake-owned transaction state.
    static func workspaceOwnsBoundary(powerObserverIsActive: Bool) -> Bool {
        !powerObserverIsActive
    }
}

enum RemountWakeBoundarySource: Equatable, Sendable {
    case system
    case screen
    case screenSaverStopped
}

enum WakeMountWaitEvent: Equatable, Sendable {
    case callbackSuccess
    case callbackFailure
    case identityChangedBeforeCallback
    case timedOutPending
    case unavailable
}

enum WakeMountWaitAction: Equatable, Sendable {
    case success
    case retryFailure
    case userDisconnected
    case awaitTerminalSilently
}

enum WakeMountWaitPolicy {
    /// A waiter timeout is not a Disk Arbitration terminal. The public request remains tracked by
    /// DAInventory, so reporting a mount failure or submitting an overlapping retry would both lie
    /// about the current OS state.
    static func action(for event: WakeMountWaitEvent) -> WakeMountWaitAction {
        switch event {
        case .callbackSuccess:
            return .success
        case .callbackFailure, .unavailable:
            return .retryFailure
        case .identityChangedBeforeCallback:
            return .userDisconnected
        case .timedOutPending:
            return .awaitTerminalSilently
        }
    }
}

enum WakeMenuPresentationPolicy {
    /// During DarkWake the OS can still expose a removed disk's pre-sleep IOMedia object. Do not
    /// offer that stale unmounted object as a user mount action until the ordered full-wake edge.
    /// Even after full wake, DA's disappeared callback can trail IORegistry briefly, so require
    /// current physical presence for each row as well.
    static func shouldExposeUnmountedDisk(systemSleepAwaitingWake: Bool,
                                          physicalMediaPresent: Bool) -> Bool {
        !systemSleepAwaitingWake && physicalMediaPresent
    }

    /// DA-backed rows carry an exact IOMedia ID so a replacement that reused diskN cannot inherit
    /// an old name/action. Cold-start diskutil rows have no captured ID and require live presence.
    static func physicalMediaMatches(expectedRegistryEntryID: UInt64?,
                                     actualRegistryEntryID: UInt64?) -> Bool {
        guard let actualRegistryEntryID else { return false }
        guard let expectedRegistryEntryID else { return true }
        return actualRegistryEntryID == expectedRegistryEntryID
    }
}

/// Typed provenance for an automatic or explicit sleep-eject request.
///
/// Force fallback is authorized only by a trigger whose intent is known. Unknown system sleep
/// remains normal-only so a missing classification cannot silently become destructive.
enum SleepEjectTrigger: Equatable, Sendable {
    case lidClose
    case systemForced
    case systemIdle
    case displaySleep
    case screenSaver(UInt64)
    case ejectAndSleep
    case powerOff
    case unknownSystemSleep

    static func systemSleep(isIdle: Bool?, lidAttributed: Bool) -> SleepEjectTrigger {
        if lidAttributed { return .lidClose }
        guard let isIdle else { return .unknownSystemSleep }
        return isIdle ? .systemIdle : .systemForced
    }

    /// Whether this trigger enters DiskOUT's established automatic/manual eject flow.
    ///
    /// Every app-managed sleep boundary enters the same Whole-normal eject flow. Trigger
    /// classification still decides whether Force is authorized; an unknown cause never grants it.
    var participatesInEjectFlow: Bool {
        true
    }

    /// Manual recovery is scoped to the explicitly confirmed busy disks. Neither the persisted
    /// manual preference nor a timeout grants consent by itself.
    func effectiveForceFallback(lidEnabled: Bool, confirmedManualRetry: Bool) -> Bool {
        switch self {
        case .lidClose: return lidEnabled
        case .ejectAndSleep: return confirmedManualRetry
        case .systemForced, .systemIdle, .displaySleep, .screenSaver, .powerOff, .unknownSystemSleep:
            return false
        }
    }

    var logLabel: String {
        switch self {
        case .lidClose: return "lidClose"
        case .systemForced: return "systemForced"
        case .systemIdle: return "systemIdle"
        case .displaySleep: return "displaySleep"
        case .screenSaver: return "screenSaver"
        case .ejectAndSleep: return "ejectAndSleep"
        case .powerOff: return "powerOff"
        case .unknownSystemSleep: return "unknownSystemSleep"
        }
    }

    var isDisplaySleep: Bool {
        self == .displaySleep
    }

    var isSystemSleep: Bool {
        switch self {
        case .lidClose, .systemForced, .systemIdle, .unknownSystemSleep:
            return true
        case .displaySleep, .screenSaver, .ejectAndSleep, .powerOff:
            return false
        }
    }
}

/// IOKit reports lid-close and external active sleep through the same forced-sleep boundary.
/// Only a recent physical close edge is safe to attribute to DiskOUT's lid workflow; merely being
/// closed is not evidence because clamshell mode may stay awake for hours.
enum SleepLidAttributionPolicy {
    static func updatedCloseTimestamp(previousNanoseconds: UInt64?,
                                      observedAtNanoseconds: UInt64,
                                      isNewPhysicalClose: Bool) -> UInt64? {
        isNewPhysicalClose ? observedAtNanoseconds : previousNanoseconds
    }

    static func isRecentClose(closedAtNanoseconds: UInt64?,
                              nowNanoseconds: UInt64,
                              windowNanoseconds: UInt64) -> Bool {
        guard let closedAtNanoseconds,
              nowNanoseconds >= closedAtNanoseconds else { return false }
        return nowNanoseconds - closedAtNanoseconds < windowNanoseconds
    }
}

enum LidUnmountVerification: Equatable, Sendable {
    case clear, remaining, unknown
}

/// Only positive evidence for the complete set of mounted disks can produce a normal tone.
enum LidEjectCue: Int, CaseIterable, Sendable {
    case normal, forced, remaining, failed

    /// Disk Arbitration can publish a new mount between verification and the main-thread sound.
    func rechecked(inventoryUnchanged: Bool, unmountActive: Bool, forceClaimed: Bool) -> Self {
        guard self == .normal || self == .forced else { return self }
        guard inventoryUnchanged, !unmountActive else { return .failed }
        return forceClaimed ? .forced : self
    }

    static func result(attempted: Int, successful: Int, failed: Bool,
                       confirmedPhysicalTargets: Int, forceUsed: Bool,
                       verification: LidUnmountVerification) -> Self? {
        guard !failed, attempted == successful, verification != .unknown else { return .failed }
        if verification == .remaining { return .remaining }
        guard attempted > 0 else { return nil }
        guard confirmedPhysicalTargets > 0 else { return .failed }
        return forceUsed ? .forced : .normal
    }
}

/// A remote desktop can be the only active display while the lid is closed.
/// Its presence must not count as connecting a dock or opening the lid.
struct LidDisplay {
    let builtIn: Bool
    let virtual: Bool?
    let active: Bool
    let mirrored: Bool
    let asleep: Bool

    // CoreDisplay metadata is optional, even on a supported OS. Preserve the
    // previous external-monitor policy when the driver omits this attribute.
    private typealias CopyInfo = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
    private static let copyInfo: CopyInfo? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2),
                                 "CoreDisplay_DisplayCreateInfoDictionary") else { return nil }
        return unsafeBitCast(symbol, to: CopyInfo.self)
    }()

    static func read(_ id: CGDirectDisplayID) -> Self {
        let builtIn = CGDisplayIsBuiltin(id) != 0
        var virtual: Bool?
        if !builtIn {
            let info = copyInfo?(id)?.takeRetainedValue() as NSDictionary?
            virtual = (info?["kCGDisplayIsVirtualDevice"] as? NSNumber)?.boolValue
            // Only the exact display identities used by our two local builds.
            if virtual == nil, CGDisplayVendorNumber(id) == 4711 {
                switch (CGDisplayModelNumber(id), CGDisplaySerialNumber(id)) {
                case (2202, 271022), (2101, 271016): virtual = true
                default: break
                }
            }
        }
        return Self(builtIn: builtIn, virtual: virtual, active: CGDisplayIsActive(id) != 0,
                    mirrored: CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay,
                    asleep: CGDisplayIsAsleep(id) != 0)
    }

    static func externalStatus(_ displays: [Self]) -> (online: Bool, active: Bool) {
        let external = displays.filter { !$0.builtIn && $0.virtual != true }
        return (!external.isEmpty, external.contains { $0.active || ($0.mirrored && !$0.asleep) })
    }
}

/// The disk workflow treats a usable external desktop as awake even with the physical lid closed.
enum LidDiskMode {
    case open, externalDesktop, closedForSleep

    func updating(closed: Bool, causesSleep: Bool?, external: (online: Bool, active: Bool)?) -> Self {
        guard closed else { return .open }
        guard let external else {
            return self == .externalDesktop ? .externalDesktop : .closedForSleep
        }
        if external.active || (external.online && (self == .externalDesktop || causesSleep == false)) {
            return .externalDesktop
        }
        return .closedForSleep
    }
}

struct SleepRemountTarget: Hashable, Sendable, Comparable {
    let wholeDiskBSD: String
    let physicalGeneration: UInt64
    let mediaRegistryEntryID: UInt64

    static func < (lhs: SleepRemountTarget, rhs: SleepRemountTarget) -> Bool {
        if lhs.wholeDiskBSD != rhs.wholeDiskBSD {
            return lhs.wholeDiskBSD < rhs.wholeDiskBSD
        }
        if lhs.physicalGeneration != rhs.physicalGeneration {
            return lhs.physicalGeneration < rhs.physicalGeneration
        }
        return lhs.mediaRegistryEntryID < rhs.mediaRegistryEntryID
    }
}

/// Process-local DA generations do not survive an update. Only reconnect a saved
/// unmounted external device to a *new* generation after matching the boot and media.
struct ClosedLidRemountRecord: Codable, Equatable, Sendable {
    static let key = "diskout.closedLidRemount.v1"
    struct Connection: Codable, Hashable, Sendable {
        let wholeDiskBSD: String
        let mediaRegistryEntryID: UInt64

        init(_ target: SleepRemountTarget) {
            wholeDiskBSD = target.wholeDiskBSD
            mediaRegistryEntryID = target.mediaRegistryEntryID
        }
    }
    let bootSession: UUID
    let connections: Set<Connection>

    init?(bootSession: UUID?, lidClosed: Bool, pending: Set<SleepRemountTarget>) {
        guard let bootSession, lidClosed, !pending.isEmpty else { return nil }
        self.bootSession = bootSession
        connections = Set(pending.map(Connection.init))
    }

    static func read(from defaults: UserDefaults, bootSession: UUID?, lidClosed: Bool) -> Self? {
        guard lidClosed, let bootSession, let data = defaults.data(forKey: key),
              let record = try? PropertyListDecoder().decode(Self.self, from: data),
              record.bootSession == bootSession, !record.connections.isEmpty else { return nil }
        return record
    }

    static func save(_ record: Self?, in defaults: UserDefaults) {
        if let record, let data = try? PropertyListEncoder().encode(record) {
            defaults.set(data, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    func matches(_ target: SleepRemountTarget, mountedWholeDisks: Set<String>) -> Bool {
        target.mediaRegistryEntryID != 0 && !mountedWholeDisks.contains(target.wholeDiskBSD)
            && connections.contains(Connection(target))
    }
}

/// A mount observed while a particular physical lid-close episode was active. The immutable
/// identities also scope the fresh protection snapshot and every later DA submission.
struct LidReconnectBatch: Equatable, Sendable {
    let lidGeneration: UInt64
    let targets: Set<SleepRemountTarget>

    func isCurrent(closedLidGeneration: UInt64?, enabled: Bool) -> Bool {
        enabled && closedLidGeneration == lidGeneration && !targets.isEmpty
    }
}

/// Main-queue owned. Remember each volume's physical connection even while the lid is open so
/// manual/automatic remounts do not start an eject loop. A late first mount of another partition
/// still schedules a fresh pass, including when it arrives during an older unmount request.
struct LidReconnectCoordinator {
    private var connections: [String: (target: SleepRemountTarget, lidGeneration: UInt64?)] = [:]
    private var observedVolumes: [String: SleepRemountTarget] = [:]
    private var pending: [SleepRemountTarget: UInt64] = [:]

    var hasPending: Bool { !pending.isEmpty }

    mutating func observeConnection(_ target: SleepRemountTarget,
                                     closedLidGeneration: UInt64?, enabled: Bool) {
        guard connections[target.wholeDiskBSD]?.target != target else { return }
        connections[target.wholeDiskBSD] = (target, enabled ? closedLidGeneration : nil)
        // A replacement connection must not inherit queued work for the old diskN.
        pending = pending.filter { $0.key.wholeDiskBSD != target.wholeDiskBSD }
    }

    @discardableResult
    mutating func observeMountedVolume(_ volumeBSD: String,
                                       target: SleepRemountTarget,
                                       closedLidGeneration: UInt64?,
                                       enabled: Bool) -> Bool {
        observeConnection(target, closedLidGeneration: closedLidGeneration, enabled: enabled)
        guard observedVolumes[volumeBSD] != target else { return false }
        observedVolumes[volumeBSD] = target
        guard enabled, let generation = closedLidGeneration,
              connections[target.wholeDiskBSD]?.lidGeneration == generation else { return false }
        pending[target] = generation
        return true
    }

    mutating func takeBatch(closedLidGeneration: UInt64?, enabled: Bool) -> LidReconnectBatch? {
        defer { pending.removeAll() }
        guard enabled, let generation = closedLidGeneration else { return nil }
        let targets = Set(pending.filter { $0.value == generation }.keys)
        guard !targets.isEmpty else { return nil }
        return LidReconnectBatch(lidGeneration: generation, targets: targets)
    }

    mutating func cancelPending() {
        pending.removeAll()
    }
}

/// A failed close-time eject may be retried once when its matching recent lid sleep boundary arrives.
enum SleepLidRetryPolicy {
    static func shouldStartPowerRetry(priorSucceeded: Bool?,
                                      isSleepBoundaryTrigger: Bool,
                                      retryAlreadyStarted: Bool,
                                      hasActiveOperation: Bool) -> Bool {
        isSleepBoundaryTrigger
            && priorSucceeded == false
            && !retryAlreadyStarted
            && !hasActiveOperation
    }
}

enum SleepLidInventoryPolicy {
    /// Joining an operation from another close generation is only an ordering barrier; the new
    /// close still needs a fresh inventory after that older operation completes.
    static func needsRefreshAfterJoiningActive(previousGeneration: UInt64?,
                                               requestedGeneration: UInt64) -> Bool {
        previousGeneration != requestedGeneration
    }

    /// Repeated joins for the same close generation must preserve the episode-local force ledger.
    /// A new generation or a missing ledger receives a fresh/requested instance instead.
    static func shouldReplaceForceClaimLedger(previousGeneration: UInt64?,
                                              requestedGeneration: UInt64,
                                              hasExistingLedger: Bool) -> Bool {
        previousGeneration != requestedGeneration || !hasExistingLedger
    }

    /// A fresh inventory for the current lid episode keeps that episode's ledger even when an
    /// older power-boundary chain offers its own ledger as a fallback.
    static func shouldPreferExistingForceClaimLedger(episodeGeneration: UInt64?,
                                                     requestedGeneration: UInt64,
                                                     hasExistingLedger: Bool) -> Bool {
        episodeGeneration == requestedGeneration && hasExistingLedger
    }

    /// Power ACK may finish only after the current closed-lid generation has completed its fresh
    /// inventory. A newly joined physical close generation keeps the boundary open until then.
    static func needsBoundaryRefresh(currentClosedGeneration: UInt64?,
                                     completedInventoryGeneration: UInt64?,
                                     generationRefreshPending: Bool) -> Bool {
        guard let currentClosedGeneration else { return false }
        return generationRefreshPending
            || completedInventoryGeneration != currentClosedGeneration
    }
}

enum PowerBoundaryEjectAction: Equatable, Sendable {
    case waitForActive
    case refreshInventory
    case retry
    case finish
}

enum PowerBoundaryEjectPolicy {
    static func nextAction(deadlineRemaining: Bool,
                           hasDifferentActiveOperation: Bool,
                           inventoryRefreshPending: Bool,
                           hasRunFreshBoundaryInventory: Bool,
                           lastAttemptSucceeded: Bool,
                           retryAlreadyStarted: Bool,
                           lidBoundaryExpired: Bool = false) -> PowerBoundaryEjectAction {
        guard deadlineRemaining else { return .finish }
        if hasDifferentActiveOperation { return .waitForActive }
        guard !lidBoundaryExpired else { return .finish }
        if inventoryRefreshPending || !hasRunFreshBoundaryInventory {
            return .refreshInventory
        }
        if !lastAttemptSucceeded && !retryAlreadyStarted {
            return .retry
        }
        return .finish
    }
}

/// lid close → clean unmount → lid/wake remount 한 사건의 순서를 보존하는 pure state machine.
/// AppDelegate 는 한 lock 아래에서만 이 값을 변경하고, 지연 작업에는 generation token 을 전달한다.
struct SleepEpisodeCoordinator: Sendable {
    struct RemountToken: Equatable, Hashable, Sendable {
        let lidGeneration: UInt64
        let nonce: UInt64
    }

    struct RemountSchedule: Equatable, Sendable {
        let token: RemountToken
    }

    struct RemountOrigin: Equatable, Sendable {
        let operationID: String
        let reason: String
    }

    struct RemountWork: Equatable, Sendable {
        let token: RemountToken
        let origins: [SleepRemountTarget: RemountOrigin]
        var disks: Set<SleepRemountTarget> { Set(origins.keys) }
    }

    enum LidCloseTransition: Equatable, Sendable {
        case newEpisode(UInt64)
        case repeated(UInt64)

        var generation: UInt64 {
            switch self {
            case let .newEpisode(value), let .repeated(value): return value
            }
        }

        var isNewEpisode: Bool {
            if case .newEpisode = self { return true }
            return false
        }
    }

    /// The lid gate for disk operations. An active external desktop leaves this gate open.
    private(set) var isLidClosed = false
    private(set) var lidGeneration: UInt64 = 0
    private var pending: [SleepRemountTarget: RemountOrigin] = [:]
    var pendingTargets: Set<SleepRemountTarget> { Set(pending.keys) }
    /// User-commanded ejects are intentionally separate from the active automatic episode.
    /// They become eligible only at the next real wake/open boundary, so a manual eject cannot
    /// cancel an already scheduled automatic remount or remount itself immediately.
    private var nextWake: [SleepRemountTarget: RemountOrigin] = [:]
    var nextWakeTargets: Set<SleepRemountTarget> { Set(nextWake.keys) }
    private(set) var operationID: String?
    private(set) var operationReason: String?
    /// A lid/display automatic eject episode owns the shared Music/Photos relaunch ledger until
    /// its matching open/wake edge. A failed manual Eject and Sleep must not drain that ledger.
    private(set) var lidEjectEpisodeActive = false
    private(set) var displayEjectEpisodeActive = false
    private var displayAsleep = false
    private var nextSaverGeneration: UInt64 = 0
    private(set) var screenSaverGeneration: UInt64?
    private var saverStopObserved = false
    private var displayGeneration: UInt64 = 0
    private var displayRefreshPending = false

    /// Preserve pending targets when the saver restarts before the wake timer fires.
    mutating func screenSaverDidStart() -> UInt64? {
        guard screenSaverGeneration == nil, !isLidClosed, !systemSleepAwaitingWake, !displayAsleep else { return nil }
        nextSaverGeneration &+= 1
        screenSaverGeneration = nextSaverGeneration
        saverStopObserved = false
        remountRequested = false
        scheduledRemount = nil
        activeRemount = nil
        return nextSaverGeneration
    }

    func canSubmitScreenSaverEject(_ generation: UInt64) -> Bool {
        screenSaverGeneration == generation && !isLidClosed && !systemSleepAwaitingWake
    }

    mutating func screenSaverDidStop() -> Bool {
        guard screenSaverGeneration != nil else { return false }
        screenSaverGeneration = nil
        saverStopObserved = true
        return !displayAsleep
    }

    /// Observe display-off even when the user only enabled the saver. A saver stopping
    /// as the panel powers off is not a wake.
    @discardableResult
    mutating func displayDidSleep() -> UInt64 {
        if !displayAsleep { displayGeneration &+= 1 }
        displayAsleep = true
        // Stop can precede both display-off and the first unmount callback. Invalidate
        // even an already claimed timer without inspecting log labels or pending targets.
        if waitingForSaver {
            scheduledRemount = nil
            activeRemount = nil
        }
        return displayGeneration
    }

    private var waitingForSaver: Bool { screenSaverGeneration != nil || (displayAsleep && saverStopObserved) }

    var currentDisplayGeneration: UInt64? { displayAsleep ? displayGeneration : nil }

    mutating func reserveDisplayRefresh(_ generation: UInt64) -> Bool {
        guard currentDisplayGeneration == generation, !displayRefreshPending else { return false }
        displayRefreshPending = true
        return true
    }

    mutating func consumeDisplayRefresh(_ generation: UInt64) -> Bool {
        guard currentDisplayGeneration == generation, displayRefreshPending else { return false }
        displayRefreshPending = false
        return !isLidClosed && !systemSleepAwaitingWake
    }

    /// Set at the ordered system-will-sleep edge and cleared only by the matching full wake.
    /// WillNotSleep belongs to a prior CanSystemSleep attempt and must not clear this state. Screen
    /// wake during this interval is DarkWake UI, not permission to consume remount targets.
    private(set) var systemSleepAwaitingWake = false

    private var remountRequested = false
    private var nextRemountNonce: UInt64 = 0
    private var scheduledRemount: RemountToken?
    private var activeRemount: RemountToken?
    // Invalidated workers retain their claimed identities until their single completion arrives.
    private var claimed: [RemountToken: RemountWork] = [:]

    /// Read by the caller under its existing coordinator lock; no remount state is changed.
    var hasRemountWork: Bool {
        scheduledRemount != nil || !claimed.isEmpty
    }

    mutating func setInitialLidState(closed: Bool) {
        isLidClosed = closed
        if closed, lidGeneration == 0 {
            lidGeneration = 1
        }
    }

    mutating func lidDidClose() -> LidCloseTransition {
        if isLidClosed {
            return .repeated(lidGeneration)
        }
        isLidClosed = true
        lidGeneration &+= 1
        if lidGeneration == 0 { lidGeneration = 1 }
        remountRequested = false
        scheduledRemount = nil
        activeRemount = nil
        return .newEpisode(lidGeneration)
    }

    /// Mount approval and lid transitions use the owner's same lock. A denied mount needs
    /// the same exact-connection wake handling as a successful automatic unmount.
    mutating func deferReconnectMount(_ target: SleepRemountTarget, connectedDuring episode: UInt64?,
                                      enabled: Bool) -> Bool {
        guard enabled, isLidClosed, episode == lidGeneration else { return false }
        if pending[target] == nil {
            pending[target] = RemountOrigin(operationID: "lid-\(lidGeneration)", reason: "deferredReconnect")
        }
        return true
    }

    mutating func lidDidOpen() -> RemountSchedule? {
        isLidClosed = false
        lidEjectEpisodeActive = false
        activateNextWakeTargets()
        remountRequested = true
        return makeScheduleIfNeeded()
    }

    mutating func systemSleepDidStart() {
        systemSleepAwaitingWake = true
        remountRequested = false
        scheduledRemount = nil
        activeRemount = nil
    }

    mutating func lidEjectDidStart() {
        guard isLidClosed else { return }
        lidEjectEpisodeActive = true
    }

    mutating func displayEjectDidStart() {
        displayEjectEpisodeActive = true
    }

    mutating func displayDidWake() {
        displayAsleep = false
        displayRefreshPending = false
        saverStopObserved = false
        displayEjectEpisodeActive = false
    }

    /// Whether an automatic episode still owns the shared library-app relaunch boundary. Pending
    /// or in-flight remount work remains an owner after the physical wake/open edge.
    var hasAutomaticLibraryAppRelaunchOwner: Bool {
        lidEjectEpisodeActive
            || displayEjectEpisodeActive
            || waitingForSaver
            || !pending.isEmpty
            || scheduledRemount != nil
            || !claimed.isEmpty
    }

    /// 새 automatic eject가 시작되면 이전 wake 요청/timer를 무효화한다. 이미 clean-unmounted인
    /// target은 보존해 다음 실제 wake/open에서 다시 처리한다.
    mutating func automaticEjectDidStart(operationID: String, reason: String) {
        self.operationID = operationID
        operationReason = reason
        remountRequested = false
        scheduledRemount = nil
        activeRemount = nil
    }

    /// Explicit DA clean callback 을 받은 whole BSD만 추가한다. 기존 target 은 덮어쓰지 않는다.
    /// open/wake가 callback보다 먼저 왔다면 이 시점에 지연 remount를 예약한다.
    mutating func recordCleanUnmountTargets(_ disks: Set<SleepRemountTarget>,
                                            operationID: String,
                                            reason: String) -> RemountSchedule? {
        let origin = RemountOrigin(operationID: operationID, reason: reason)
        for disk in disks { pending[disk] = origin }
        self.operationID = operationID
        operationReason = reason
        // wake/open을 이미 소비한 active remount 도중 다른 disk의 clean callback이 늦게 오면,
        // 현재 worker 종료 직후 그 새 target을 위한 follow-up schedule이 필요하다.
        if activeRemount != nil, !isLidClosed {
            remountRequested = true
        }
        return makeScheduleIfNeeded()
    }

    /// Stages an ordinary app eject without mutating the currently scheduled/active automatic
    /// remount. The staged targets are promoted atomically by the next wake/open boundary.
    mutating func stageCleanUnmountTargetsForNextWake(
        _ disks: Set<SleepRemountTarget>,
        operationID: String,
        reason: String
    ) {
        let origin = RemountOrigin(operationID: operationID, reason: reason)
        for disk in disks { nextWake[disk] = origin }
    }

    /// An explicit mount fulfilled the earlier manual eject. Never consume automatic work
    /// or an entry for a different physical connection that happens to share the same BSD name.
    mutating func manualMountDidSucceed(_ target: SleepRemountTarget) {
        nextWake.removeValue(forKey: target)
    }

    /// Ordered full-system wake or screen-only wake. A screen notification inside an active system
    /// sleep boundary is DarkWake and must not consume the pending target ledger.
    mutating func wakeDidOccur(source: RemountWakeBoundarySource = .system) -> RemountSchedule? {
        switch source {
        case .system:
            systemSleepAwaitingWake = false
        case .screen:
            guard !systemSleepAwaitingWake else { return nil }
        case .screenSaverStopped:
            guard !systemSleepAwaitingWake, !displayAsleep, !waitingForSaver else { return nil }
        }
        guard !isLidClosed else { return nil }
        // Dismissing a saver alone must not undo a deliberate manual eject.
        if source != .screenSaverStopped { activateNextWakeTargets() }
        remountRequested = true
        return makeScheduleIfNeeded()
    }

    /// Deferred callbacks after an already-observed wake may ask for work without consuming a new
    /// wake boundary. This prevents an old worker from clearing a newer system-sleep gate.
    mutating func scheduleAfterObservedWake() -> RemountSchedule? {
        makeScheduleIfNeeded()
    }

    mutating func claimRemount(_ token: RemountToken) -> RemountWork? {
        guard scheduledRemount == token,
              activeRemount == nil,
              !isLidClosed, !waitingForSaver,
              !systemSleepAwaitingWake,
              remountRequested,
              !pending.isEmpty else { return nil }

        scheduledRemount = nil
        activeRemount = token
        // open/wake eligibility는 이 한 batch가 끝나도 유지한다. 여러 DA callback이 수십 초
        // 간격으로 도착할 수 있어, 마지막 worker 종료 뒤 온 clean target도 즉시 예약해야 한다.
        let work = RemountWork(token: token, origins: pending)
        pending.removeAll()
        claimed[token] = work
        return work
    }

    func isRemountAllowed(_ token: RemountToken) -> Bool {
        activeRemount == token && !isLidClosed && !systemSleepAwaitingWake && !waitingForSaver
    }

    /// lid가 다시 닫혀 중단한 disk만 requeue한다. 성공/사용자 분리/mount 실패는 기존처럼 종료한다.
    mutating func finishRemount(_ token: RemountToken,
                                canceledDisks: Set<SleepRemountTarget>) -> RemountSchedule? {
        guard let work = claimed.removeValue(forKey: token) else { return nil }
        if activeRemount == token { activeRemount = nil }
        for target in canceledDisks where pending[target] == nil {
            pending[target] = work.origins[target]
        }
        return makeScheduleIfNeeded()
    }

    private mutating func activateNextWakeTargets() {
        guard !nextWake.isEmpty else { return }
        pending.merge(nextWake) { existing, _ in existing }
        nextWake.removeAll()
        let first = pending.values.first
        let common = pending.values.allSatisfy { $0 == first } ? first : nil
        operationID = common?.operationID
        operationReason = common?.reason
    }

    private mutating func makeScheduleIfNeeded() -> RemountSchedule? {
        guard remountRequested,
              !isLidClosed, !waitingForSaver,
              !systemSleepAwaitingWake,
              !pending.isEmpty,
              scheduledRemount == nil,
              activeRemount == nil else { return nil }
        nextRemountNonce &+= 1
        if nextRemountNonce == 0 { nextRemountNonce = 1 }
        let token = RemountToken(lidGeneration: lidGeneration,
                                 nonce: nextRemountNonce)
        scheduledRemount = token
        return RemountSchedule(token: token)
    }
}
