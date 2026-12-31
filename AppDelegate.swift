//
//  AppDelegate.swift
//  DiskOUT — 혼자 쓰는 초간단 버전 (구 EjectDrives)
//
//  - 메뉴바 아이콘 + 드라이브 목록 + 모두 추출
//  - 잠자기 진입 시 자동 추출 + wake 시 자동 재마운트 한 쌍
//  - DMG / sparseimage 는 자동 제외 (Chrome.dmg 같은 마운트 보호)
//  - 전역 단축키 ⌥⌘E
//  - 메뉴바 우클릭은 자동 제외 장치와 사용 중인 장치를 유지
//  - 추출 결과 알림
//

import Cocoa
import UserNotifications
import Carbon.HIToolbox
import Darwin
import DiskArbitration
import IOKit
import IOKit.pwr_mgt
import os
import ServiceManagement
import Sparkle

/// 통합 로깅 (unified logging) — Console.app 에서 다음 명령으로 확인:
///   log stream --predicate 'subsystem == "com.yongza.ejectdrives"' --info
private let log = Logger(subsystem: "com.yongza.ejectdrives", category: "app")

/// 디자인 토큰 — UI 전반에서 공유하는 시각 상수의 단일 출처.
/// 새 UI 를 만들 때는 여기 값을 먼저 쓰고, 없는 값이 필요하면 여기에 추가한다.
/// 표기 컨벤션 (Title Case · "…" · 이모지 금지 등) 은 CLAUDE.md "UI 컨벤션" 참조.
enum UI {
    // 간격
    static let spacing: CGFloat = 14          // 표준 stack 간격 (설정/온보딩 공통)
    static let rowSpacing: CGFloat = 10       // 행 내부 요소 간격
    static let windowPadding: CGFloat = 24    // 창 가장자리 콘텐츠 여백

    static let compactSpacing: CGFloat = 4
    static let cardPadding: CGFloat = 16
    static let cardCornerRadius: CGFloat = 10
    static let settingsPaneWidth: CGFloat = 540
    static let inspectionSize = NSSize(width: 540, height: 320)
    static let inspectionMinimumSize = NSSize(width: 330, height: 160)
    static let settingsContentWidth = settingsPaneWidth - windowPadding * 2
    static let characterPreviewSize: CGFloat = 21 * 1.15 // Slightly larger than the menu bar for easier previewing.
    static let characterOfferTextWidth: CGFloat = 280
    static let characterAnnouncementHeight: CGFloat = 44
    static let characterAnnouncementFooterHeight: CGFloat = 20
    static let characterAnnouncementMinWidth: CGFloat = 360
    static let characterAnnouncementPadding: CGFloat = 12
    static let characterAnnouncementSpacing: CGFloat = 8
    static let characterAnnouncementTipSize: CGFloat = 6
    static let characterAnnouncementCloseSize: CGFloat = 18

    // 폰트 크기 (메뉴/메뉴바는 ofSize: 0 = 시스템 기본을 그대로 사용)
    static let titleSize: CGFloat = 16        // 창 헤더 타이틀
    static let bodySize: CGFloat = 13         // 본문/카드 타이틀
    static let captionSize: CGFloat = 11      // 보조 설명 — 최소 가독 크기, 더 줄이지 않는다

    // 메뉴바 상태점 (활동/업데이트)
    static let statusCountSize: CGFloat = 9   // Premium 캐릭터 옆 보조 숫자
    static let dotSize: CGFloat = 8           // 색점 글리프 크기
    static let dotBaselineOffset: CGFloat = 2 // 색점을 숫자/텍스트 광학 중심에 맞추는 오프셋

}

private let ioMessageCanSystemSleep: UInt32 = 0xe0000270
private let ioMessageSystemWillSleep: UInt32 = 0xe0000280
private let ioMessageSystemWillNotSleep: UInt32 = 0xe0000290
private let ioMessageSystemHasPoweredOn: UInt32 = 0xe0000300
private let ioPMMessageClamshellStateChange = UInt32(bitPattern: Int32(-536657664))
private let clamshellStateBit = 1 << 0
private let clamshellSleepBit = 1 << 1
/// willSleep 핸들러가 '이 잠자기가 뚜껑 닫음으로 인한 것인지' 판정하는 시간 창.
/// 뚜껑 닫힘 → 시스템 willSleep 은 보통 1~2초 내 도착하므로 넉넉히 15초.
/// 오래 닫혀 있다는 사실만으로는 Apple 메뉴/외부 앱의 적극적 sleep과 구분할 수 없으므로,
/// 이 monotonic window 안의 실제 close edge만 lid-caused로 본다.
private let clamshellSleepAttributionWindowNanoseconds: UInt64 = 15_000_000_000

private enum UserInitiatedUpdateCheckState: Equatable {
    case idle
    case waitingForMenuClose
    case queuedForPresentation
    case presenting
}

/// Bind eject to the device that was displayed when the menu opened.
private final class DriveMenuItemPayload: NSObject {
    let url: URL
    let displayName: String

    private(set) var identity: ManualDiskIdentity?

    init(url: URL, displayName: String, identity: ManualDiskIdentity?) {
        self.identity = identity
        self.url = url
        self.displayName = displayName
    }

    func bindIfPending(_ resolved: ManualDiskIdentity) {
        if identity == nil { identity = resolved }
    }
}

/// One mount, including its connection generation. Only the main thread mutates
/// presentation state. A new mount gets a new instance even if its path is reused.
private final class MenuVolume {
    // DA can identify a mounted child before its parent. Complete once on the
    // inventory queue, without replacing this mount or restarting its reads.
    let identification = StickyAsyncEvidence<SleepDiskIdentity>()
    var identity: SleepDiskIdentity? { identification.snapshot() }
    let bsd: String
    let readTimeMachine: () -> Bool
    var isTimeMachine: Bool?
    var physicalDisks: Set<String> = []
    var capacity: (free: String, usage: String?)?
    var loading = false
    var checkingBackup = false
    weak var item: NSMenuItem?
    weak var inspectItem: NSMenuItem?
    var observingIdentity = false

    init(identity: SleepDiskIdentity?, bsd: String, readTimeMachine: @escaping () -> Bool) {
        if let identity { identification.finishOnce(identity) }
        self.bsd = bsd
        self.readTimeMachine = readTimeMachine
    }
}

private final class UnmountedMenuItemPayload: NSObject {
    let bsdName: String
    let mediaRegistryEntryID: UInt64?

    init(bsdName: String, mediaRegistryEntryID: UInt64?) {
        self.bsdName = bsdName
        self.mediaRegistryEntryID = mediaRegistryEntryID
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {

    private var statusItem: NSStatusItem!
    private let statusCharacterAnimator = StatusCharacterAnimator()
    private var characterSelection = CharacterSelection(defaults: .standard)
    private var characterActivity = CharacterActivityPolicy()
    private var previousCharacterPacks = Set<CharacterPack>()
    private let characterPromotionStore = CharacterPromotionStore(monthlyArtwork: MonthlyArtworkStore.shared.availablePacks)
    private var nextCharacterBoundary: Date?
    private let characterAnnouncement = CharacterAnnouncementController()
    private let characterPromotionDiskActivity = CharacterPromotionActivityTracker()
    private var characterTrialExpiryWorkItem: DispatchWorkItem?
    private var characterAnnouncementWorkItem: DispatchWorkItem?
    private var characterPromotionObservers: [NSObjectProtocol] = []
    private var characterMenuOpen = false
    private var characterPromotionGeneration: UInt = 0
    private var characterPromotionDisplayAwake = true
    private var characterPromotionSystemAwake = true
    private var characterPromotionExistingInstall = false
    private var characterCheckoutOpenedThisSession = false

    private var currentCharacterVisual: CharacterVisual {
        let owned = billingController?.ownedCharacterPacks ?? []
        var displayPacks = owned
        if let trialPack = characterPromotionStore.activePack() { displayPacks.insert(trialPack) }
        return CharacterPresentationPolicy.visual(
            selection: characterPromotionStore.effectiveSelection(saved: characterSelection, owned: owned),
            owned: displayPacks, count: mountedDriveCount)
    }
    private var currentCharacterMotion: CharacterMotionState {
        characterActivity.current(at: ProcessInfo.processInfo.systemUptime, diskCount: mountedDriveCount)
    }
    private func saveCharacterSelection(_ value: CharacterSelection) {
        characterPromotionStore.cancelTrial()
        scheduleCharacterTrialExpiry()
        characterSelection = value; value.save(to: .standard)
        applyCountTitle(); settingsWindowController?.refreshExternalState()
    }
    private func characterAccessChanged() {
        let packs = billingController?.ownedCharacterPacks ?? []
        if let trialPack = characterPromotionStore.activePack(), packs.contains(trialPack) {
            // Only a still-active preview becomes the paid selection. Explicit user choices
            // already canceled the preview and are therefore never overwritten here.
            if let collection = CharacterCollection.allCases.first(where: { $0.paidPack == trialPack }) {
                characterSelection = CharacterSelection(display: .characters, collection: collection)
            }
            characterPromotionStore.cancelTrial()
            characterAnnouncement.dismiss()
            scheduleCharacterTrialExpiry()
        }
        let lost = previousCharacterPacks.subtracting(packs)
        if let selectedPack = characterSelection.collection.paidPack, lost.contains(selectedPack) { characterSelection.collection = .basic }
        previousCharacterPacks = packs
        characterSelection.save(to: .standard)
        applyCountTitle(); settingsWindowController?.refreshExternalState()
    }

    private var characterPurchasablePacks: Set<CharacterPack> {
        Set(CharacterPack.allCases.filter { billingController?.canPurchase($0) == true })
    }

    private var characterAnnouncementContext: CharacterAnnouncementContext {
        autoEjectStateLock.lock()
        let systemSleeping = sleepEpisodeCoordinator.systemSleepAwaitingWake
        let lidClosed = lidDiskMode != .open
        let remountBusy = sleepEpisodeCoordinator.hasRemountWork
        autoEjectStateLock.unlock()
        manualEjectAndSleepLock.lock()
        let manualSleepBusy = manualEjectAndSleepCommandInFlight || armedManualEjectAndSleep != nil
            || manualEjectAndSleepPolicy.hasUnresolvedPendingRequest
        manualEjectAndSleepLock.unlock()
        let busy = characterPromotionDiskActivity.isBusy || manualDiskCommands.isBusy
            || sleepUnmountActivityTracker.activeCount > 0
            || currentSleepEjectTask() != nil || remountBusy || manualSleepBusy || powerOffEjectInProgress
        return CharacterAnnouncementContext(
            menuOpen: characterMenuOpen,
            diskBusy: busy || isTransientStatusIconVisible,
            sleeping: systemSleeping || lidClosed || !characterPromotionSystemAwake || !characterPromotionDisplayAwake,
            otherUIVisible: settingsWindowController?.window?.isVisible == true
                || onboardingWindowController?.window?.isVisible == true || NSApp.modalWindow != nil
                || characterCheckoutOpenedThisSession || isPurchaseInProgress || isOpeningPurchaseDetails || isCheckingPurchaseStatus || isRestoringPurchase
                || userInitiatedUpdateCheckState != .idle,
            terminating: isTerminating,
            onboardingComplete: characterPromotionExistingInstall
                && SettingsStore.onboardingCompletedVersion >= OnboardingWindowController.version)
    }

    private func dismissCharacterAnnouncement() {
        precondition(Thread.isMainThread)
        characterPromotionGeneration &+= 1
        characterAnnouncementWorkItem?.cancel(); characterAnnouncementWorkItem = nil
        characterAnnouncement.dismiss()
    }

    private func dismissCharacterAnnouncementForDiskAction() {
        if Thread.isMainThread { dismissCharacterAnnouncement() }
        else { DispatchQueue.main.async { [weak self] in self?.dismissCharacterAnnouncement() } }
    }

    private func setupCharacterPromotion() {
        characterPromotionExistingInstall = SettingsStore.onboardingCompletedVersion > 0
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification] {
            characterPromotionObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                if name == NSWorkspace.willSleepNotification { self.characterPromotionSystemAwake = false }
                if name == NSWorkspace.didWakeNotification {
                    self.characterPromotionSystemAwake = true
                    self.billingController?.reconcileLease()
                }
                if name == NSWorkspace.screensDidSleepNotification { self.characterPromotionDisplayAwake = false }
                if name == NSWorkspace.screensDidWakeNotification { self.characterPromotionDisplayAwake = true }
                if name == NSWorkspace.willSleepNotification || name == NSWorkspace.screensDidSleepNotification {
                    self.dismissCharacterAnnouncement()
                } else { self.reconcileCharacterTrial() }
            })
        }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.sessionDidResignActiveNotification] {
            characterPromotionObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.dismissCharacterAnnouncement()
            })
        }
        characterPromotionObservers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.dismissCharacterAnnouncement() })
        for name in [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            characterPromotionObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                self?.billingController?.reconcileLease()
                self?.reconcileCharacterTrial(forceCalendarRefresh: true)
            })
        }
        reconcileCharacterTrial()
    }

    private func reconcileCharacterTrial(forceCalendarRefresh: Bool = false) {
        precondition(Thread.isMainThread)
        guard statusItem != nil, !isTerminating else { return }
        let now = Date()
        let crossedBoundary = nextCharacterBoundary.map { $0 <= now } ?? false
        let calendarChanged = crossedBoundary || forceCalendarRefresh
        if characterPromotionStore.expireTrial(at: now) || calendarChanged {
            dismissCharacterAnnouncement()
            applyCountTitle()
            settingsWindowController?.refreshExternalState()
        }
        if crossedBoundary { billingController?.refresh() }
        scheduleCharacterTrialExpiry(at: now)
    }

    private func scheduleCharacterTrialExpiry(at now: Date = Date()) {
        characterTrialExpiryWorkItem?.cancel(); characterTrialExpiryWorkItem = nil
        nextCharacterBoundary = CharacterSaleWindow.nextBoundary(after: now,
            packs: MonthlyArtworkStore.shared.availablePacks)
        let deadlines = [characterPromotionStore.expiration, nextCharacterBoundary].compactMap { $0 }
        guard !isTerminating, let expiry = deadlines.min() else { return }
        let item = DispatchWorkItem { [weak self] in self?.reconcileCharacterTrial() }
        characterTrialExpiryWorkItem = item
        // A single wall-clock deadline covers an open settings pane even without an active trial.
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(0.05, expiry.timeIntervalSinceNow), execute: item)
    }

    private func scheduleCharacterAnnouncement(afterMenuGeneration generation: UInt) {
        guard let campaign = CharacterLaunchCampaign.current(purchasable: characterPurchasablePacks,
              monthlyArtwork: MonthlyArtworkStore.shared.availablePacks),
              characterPromotionStore.shouldAnnounce(campaign,
            owned: billingController?.ownedCharacterPacks ?? [],
            purchasable: characterPurchasablePacks, context: characterAnnouncementContext),
              characterPromotionStore.status(for: campaign.pack, owned: billingController?.ownedCharacterPacks ?? [],
                purchasable: characterPurchasablePacks) == .available else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, generation == self.characterPromotionGeneration,
                  self.characterPromotionStore.shouldAnnounce(campaign,
                    owned: self.billingController?.ownedCharacterPacks ?? [],
                    purchasable: self.characterPurchasablePacks, context: self.characterAnnouncementContext),
                  self.characterPromotionStore.status(for: campaign.pack, owned: self.billingController?.ownedCharacterPacks ?? [],
                    purchasable: self.characterPurchasablePacks) == .available,
                  let button = self.statusItem.button else { return }
            let shown = self.characterAnnouncement.show(campaign: campaign, kind: .release, relativeTo: button,
                canRemainVisible: { [weak self] in
                    guard let self else { return false }
                    return self.characterAnnouncementContext.allowsPresentation
                        && self.characterPromotionStore.status(for: campaign.pack,
                            owned: self.billingController?.ownedCharacterPacks ?? [],
                            purchasable: self.characterPurchasablePacks) == .available
                },
                onPrimaryAction: { [weak self] in self?.showCharacterCampaign(campaign) },
                onReturn: {})
            if shown { self.characterPromotionStore.markAnnounced(campaign) }
        }
        characterAnnouncementWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    private func showCharacterCampaign(_ campaign: CharacterLaunchCampaign) {
        showPremiumSettings(nil)
        settingsWindowController?.previewCharacterCollection(campaign.collection)
    }

    private func startCharacterTrial(_ pack: CharacterPack) {
        guard let campaign = CharacterLaunchCampaign.campaign(for: pack), characterPromotionStore.startTrial(campaign,
            owned: billingController?.ownedCharacterPacks ?? [], purchasable: characterPurchasablePacks) else { return }
        applyCountTitle(); settingsWindowController?.refreshExternalState()
        scheduleCharacterTrialExpiry()
        // The settings window already confirms the trial; do not layer another popup over it.
        if settingsWindowController?.window?.isVisible != true, let button = statusItem.button {
            characterAnnouncement.show(campaign: campaign, kind: .trialStarted, relativeTo: button,
                canRemainVisible: { [weak self] in self?.characterAnnouncementContext.allowsPresentation == true },
                onPrimaryAction: { [weak self] in self?.showCharacterCampaign(campaign) },
                onReturn: { [weak self] in self?.endCharacterTrial() })
        }
    }

    private func endCharacterTrial() {
        characterPromotionStore.cancelTrial()
        dismissCharacterAnnouncement()
        scheduleCharacterTrialExpiry()
        applyCountTitle(); settingsWindowController?.refreshExternalState()
    }

    private func setCharacterAnnouncementsEnabled(_ enabled: Bool) {
        characterPromotionStore.announcementsEnabled = enabled
        if !enabled { dismissCharacterAnnouncement() }
    }
    private var billingController: PaddleBillingController?
    private let hadPreferencesAtLaunch: Bool
    private var lifecycleTelemetryController: AppLifecycleTelemetryController?
    private var earlyAcquisitionURL: URL?
    private var earlyUpdateMarker: (source: AppLifecycleBuild, target: AppLifecycleBuild, date: Date)?
    private var pendingPremiumRefreshCallback = false
    private var isTerminating = false
    private var isPurchaseInProgress = false
    private var isOpeningPurchaseDetails = false
    private var isCheckingPurchaseStatus = false
    private var isRestoringPurchase = false
    private var recoveryCodeClipboardClearWorkItem: DispatchWorkItem?
    private var recoveryCodeClipboardChangeCount: Int?
    /// 진행/결과 symbol 이 Premium animation tick 에 덮이지 않도록 main-thread 에서만 갱신.
    private var isTransientStatusIconVisible = false

    // MARK: - Sparkle (자동 업데이트)
    //
    // 조용한 알림(gentle reminder) 패턴 — 자동 체크에서 새 버전 발견되어도 다이얼로그를
    // 즉시 띄우지 않고 메뉴바 아이콘에 빨간 점 + 메뉴 안 항목으로만 표시.
    // 사용자가 그 항목 클릭하거나 "업데이트 확인…" 메뉴 클릭 시 표준 Sparkle 다이얼로그 띄움.
    //
    // 구성 요소:
    //   updaterController       : Sparkle 표준 컨트롤러 (UI = 시스템 기본 다이얼로그)
    //   pendingUpdate           : 자동 체크에서 발견된 미설치 업데이트.
    //                             nil ↔ 값 변화 시 메뉴바 아이콘(applyCountTitle) 즉시 갱신.
    private var updaterController: DiskOUTUpdaterController!
    private var userInitiatedUpdateCheckState: UserInitiatedUpdateCheckState = .idle
    private var userInitiatedUpdateCheckGeneration: UInt = 0
    private var pendingUpdate: SUAppcastItem? {
        didSet {
            // 메뉴바 빨간 점 표시/제거 — 반드시 main thread.
            DispatchQueue.main.async { [weak self] in
                self?.applyCountTitle()
            }
        }
    }

    private let globalHotkeys = GlobalHotkeyController()
    private var unavailableHotkeys: [String] = []
    private let manualDiskCommands = ManualDiskCommandGate()
    private let diskIdentitySession = UUID()
    private var lastManualCommandID: UUID?
    private var lastEjectAllResults: ManualDiskResultLedger?
    private var recoveryResults: ManualDiskResultLedger?
    private var offeredRecoveryID: UUID?
    private var inspectingRecoveryID: UUID?
    private var inspectionWindow: NSWindow?
    private var inspectionTarget: DriveMenuItemPayload?
    private weak var inspectionText: NSTextView?
    private weak var inspectionRefresh: NSButton?
    private var manualOperationTitle: String?
    private var manualOperationDetail: String?
    private weak var manualOperationMenuItem: NSMenuItem?
    private var settingsWindowController: SettingsWindowController?
    private var onboardingWindowController: OnboardingWindowController?
    /// 언어 변경 재시작은 새 인스턴스의 ready 신호를 받은 경우에만 현재 앱을 종료한다.
    /// 모든 callback 은 main queue 에서 token 을 대조해 timeout/늦은 응답 경쟁을 차단한다.
    private var languageRelaunchAttempt = AppLanguageRelaunchAttempt()
    private var acceptedLanguageRelaunchToken: String?
    private var languageRelaunchReadyObserver: NSObjectProtocol?
    private var languageRelaunchTimeoutWorkItem: DispatchWorkItem?
    private var languageRelaunchCandidate: NSRunningApplication?
    private var languagePredecessorObserver: NSKeyValueObservation?
    private var lastEjectAt: Date = .distantPast
    /// 마지막 추출 결과 symbol (wake 후 복원용). nil 이면 default ⏏ 표시.
    private var lastResultSymbol: String?
    /// flashIcon 의 지연 reset 이 그 사이 set 된 결과 아이콘을 덮어쓰는 race 방지용.
    /// flashIcon 호출 시 +1, reset 시점에 같은 값이면 그대로 reset, 다르면 skip.
    /// setPersistentIcon / resetIcon 도 +1 해서 진행중인 reset 무효화.
    private var iconFlashGeneration: Int = 0
    /// 자동 추출 / wake remount 관련 state — `sleepEjectQueue` 와 main thread 양쪽에서 접근하므로
    /// 반드시 `autoEjectStateLock` 으로 감싼다. 직접 storage 는 _ prefix, public 접근은 computed
    /// property 로 lock 자동 적용.
    private let autoEjectStateLock = NSLock()
    private var lidRecoveryBootSession: UUID?
    private let lidRecoveryWrites = DispatchQueue(label: "com.yongza.ejectdrives.lid-recovery")
    /// Serializes physical lid transitions with background retry/refresh reservations.
    private let lidTransitionGate = NSLock()
    /// automatic remount의 token 확인→DADiskMount 제출과 새 lid/sleep/eject invalidation을
    /// 원자화한다. 이미 macOS에 제출된 요청의 완료를 기다리지는 않는다.
    private let automaticRemountCommandGate = NSLock()
    /// Explicit Eject and Sleep owns a separate transaction until a real wake or canceled sleep
    /// boundary. If sleep never starts, its clean disks move to the ordinary next-wake ledger.
    private let manualEjectAndSleepLock = NSLock()
    private var manualEjectAndSleepPolicy = EjectAndSleepPolicy()
    private var manualEjectAndSleepCommandInFlight = false
    private var manualEjectAndSleepSupersededBySystemSleep = false
    private var manualEjectAndSleepSupersedingTrigger: SleepEjectTrigger?
    private var manualEjectAndSleepUnmountGate = EjectAndSleepUnmountGate()
    private var manualEjectAndSleepAutomaticWakeContexts:
        [EjectAndSleepAttemptID: (operationID: String, reason: String)] = [:]
    private var nextManualEjectAndSleepNonce: UInt64 = 0
    private var manualEjectAndSleepBoundaryState = EjectAndSleepBoundaryState()
    private var armedManualEjectAndSleep: ManualEjectAndSleepArmed?
    /// 자동 추출 대상과 lid/remount generation 을 한 lock 아래에서 변경한다. 수동 추출은
    /// 현재 automatic episode와 분리된 next-wake ledger만 사용한다.
    private var sleepEpisodeCoordinator = SleepEpisodeCoordinator()
    /// Owners whose matching wake/open edge occurred. They are released only after every
    /// automatic unmount worker/DA callback is terminal and any clean targets finish remounting.
    /// Mutated under `autoEjectStateLock`.
    private var automaticLibraryOwnersAwaitingRemount = Set<LibraryAppRelaunchOwner>()
    private let sleepUnmountActivityTracker = SleepUnmountActivityTracker()
    private var nextAutomaticLibraryOwnerNonce: UInt64 = 0
    private var currentSystemSleepLibraryAppOwner: LibraryAppRelaunchOwner?
    private var currentDisplaySleepLibraryAppOwner: LibraryAppRelaunchOwner?
    private var autoEjectedDisks: Set<SleepRemountTarget> {
        autoEjectStateLock.lock()
        defer { autoEjectStateLock.unlock() }
        return sleepEpisodeCoordinator.pendingTargets
    }
    /// 자동 추출부터 wake/remount 까지 같은 사건을 묶는 진단용 ID.
    private var autoEjectOperationID: String? {
        autoEjectStateLock.lock()
        defer { autoEjectStateLock.unlock() }
        return sleepEpisodeCoordinator.operationID
    }
    private var autoEjectOperationReason: String? {
        autoEjectStateLock.lock()
        defer { autoEjectStateLock.unlock() }
        return sleepEpisodeCoordinator.operationReason
    }
    /// 마지막으로 뚜껑이 닫힌 시각. willSleep 의 원인(lid-caused) 판정용 — 두 토글 분리의 핵심 상태.
    private var _lastClamshellCloseAtNanoseconds: UInt64?
    private var lastClamshellCloseAtNanoseconds: UInt64? {
        autoEjectStateLock.lock()
        defer { autoEjectStateLock.unlock() }
        return _lastClamshellCloseAtNanoseconds
    }
    private var powerRootPort: io_connect_t = 0
    private var powerNotifyPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    private var powerSleepAckCoordinator: PowerSleepAckCoordinator?
    private let powerSleepCycleLock = NSLock()
    private var powerSleepCycleDeduplicator = PowerSleepCycleDeduplicator()
    private var clamshellRootDomain: io_service_t = 0
    private var lidDiskMode = LidDiskMode.open  // Main run loop, alongside the IOKit lid observer.
    private var clamshellNotifier: io_object_t = 0
    private let sleepEjectQueue = DispatchQueue(label: "com.yongza.ejectdrives.sleep.eject")
    /// Serializes task reservation itself. Lid refresh holds this gate while consuming its pending
    /// flag, so display/workspace triggers cannot slip a different task into that claim→start gap.
    private let sleepEjectStartGate = NSLock()
    private let sleepEjectStateLock = NSLock()
    private typealias SleepEjectTask = (
        operationID: String,
        group: DispatchGroup,
        outcome: SleepEjectOutcomeBox,
        started: Bool,
        reason: String,
        trigger: SleepEjectTrigger,
        forceClaims: SleepEpisodeForceClaimLedger
    )
    private var activeSleepEjectGroup: DispatchGroup?
    private var activeSleepEjectOperationID: String?
    private var activeSleepEjectReason: String?
    private var activeSleepEjectTrigger: SleepEjectTrigger?
    private var activeSleepEjectForceClaims: SleepEpisodeForceClaimLedger?
    private var activeSleepEjectOutcome: SleepEjectOutcomeBox?
    /// lid가 닫혀 있는 동안 해당 close episode의 completed group을 보관해, matching recent
    /// willSleep이나 mounted-media refresh가 같은 unmount cycle을 안전하게 join하도록 한다.
    private var lidEpisodeGeneration: UInt64?
    private var lidEpisodeGroup: DispatchGroup?
    private var lidEpisodeOperationID: String?
    private var lidEpisodeOutcome: SleepEjectOutcomeBox?
    private var lidEpisodeTrigger: SleepEjectTrigger?
    private var lidEpisodeForceClaims: SleepEpisodeForceClaimLedger?
    // Accessed on the main thread. A second power notification is not a new lid close.
    private var lastLidCue: (generation: UInt64, cue: LidEjectCue, targets: Set<SleepRemountTarget>)?
    /// 현재 close generation에 실제 fresh inventory worker가 끝났다는 positive proof.
    /// Power ACK는 이 값이 current closed generation과 같아질 때까지 refresh를 연쇄한다.
    private var lidEpisodeInventoryCompletedGeneration: UInt64?
    private var lidEpisodePowerRetryStarted = false
    private var lidEpisodeNeedsGenerationRefresh = false
    /// DA mount observations are consumed on main; the worker receives an immutable batch.
    private var lidReconnectCoordinator = LidReconnectCoordinator()
    private var lidReconnectDrainScheduled = false
    /// logout/restart/shutdown 전 자동 추출은 현재 제품 가치가 낮아 기본 비활성화.
    private let powerOffAutoEjectEnabled = false
    /// logout/restart/shutdown 직전 자동 추출 상태.
    private var powerOffEjectInProgress = false
    private var powerOffEjectCompleted = false
    private var shouldEjectBeforeTerminate = false
    private var pendingTerminateReplyApp: NSApplication?
    /// 현재 마운트된 외장 저장장치(물리 디바이스) 개수 — 메뉴바에 숫자(텍스트)로 표시.
    /// launch / mount·unmount 노티 / wake 시 갱신. main thread 에서만 접근.
    private var mountedDriveCount: Int = 0
    /// count 아이콘 refresh debounce 토큰 — 다중 파티션 디스크의 연쇄 노티 coalescing.
    private var countIconRefreshToken: Int = 0
    /// 마지막으로 확인한 알림 권한 상태. `getNotificationSettings` 가 비동기라 메뉴에서
    /// 동기 표시할 수 없어 캐싱. launch / menu 열 때 background refresh.
    private var lastKnownNotificationStatus: UNAuthorizationStatus = .notDetermined
    /// 알림 권한을 launch 시가 아니라 "첫 알림 직전"에 1회 요청하기 위한 가드.
    private let notificationAuthorizationLock = NSLock()
    private var didRequestNotificationAuthorization = false
    /// 현재 쓰기/읽기 I/O 가 진행 중인 외장 **물리** whole-disk BSD 집합 (예: ["disk7","disk8"]).
    /// `DiskIOMonitor` 가 갱신. 메뉴에서 각 볼륨의 backing 물리 디스크와 교집합으로 "이 디스크가
    /// 쓰는 중/읽는 중" 을 판정. main thread 에서만 접근.
    private var writingPhysicalBSDs: Set<String> = []
    private var readingPhysicalBSDs: Set<String> = []
    private var openMenuDrives: [ExternalDrive] = []
    /// 외장 어딘가에 읽기/쓰기가 진행 중인지 — 메뉴바 숫자 옆 systemBlue `●` + tooltip 표시 여부.
    /// (읽기·쓰기 모두 "분리하면 작업 깨짐" 이므로 닷은 동일, 종류 구분은 tooltip 문구로.)
    private var isDiskActive: Bool { !writingPhysicalBSDs.isEmpty || !readingPhysicalBSDs.isEmpty }

    // MARK: - Lifecycle

    init(hadPreferencesAtLaunch: Bool = true) {
        self.hadPreferencesAtLaunch = hadPreferencesAtLaunch
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Register before didFinishLaunching so a custom URL that cold-launches this LSUIElement
        // app cannot arrive before the Apple Event handler exists.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleApplicationURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // Resolve the legacy lid-only preference before any sleep callback or Settings view can
        // read either modern key. Doing both values in one pass removes getter-order dependence.
        SleepEjectSettingsMigration.migrate(in: .standard)
        ReportEndpoint.setReportingEnabled(SettingsStore.crashReportingEnabled)

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // 추출 실패 시 "끄고 재시도" 액션 카테고리 — launch 시 등록해야 첫 알림부터 버튼이 뜬다.
        let retryAction = UNNotificationAction(
            identifier: EjectNotification.retryAction,
            title: String(localized: "Quit apps and retry"),
            options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: EjectNotification.retryCategory,
                                   actions: [retryAction],
                                   intentIdentifiers: [],
                                   options: [])
        ])
        // 알림 권한은 launch 시 요청하지 않는다 — 사용자가 아무것도 안 했는데 팝업이 뜨는 안티패턴.
        // 요청 시점: 온보딩 카드의 "허용" 버튼, 또는 첫 알림 직전 (ensureNotificationAuthorizationRequested).
        // 여기선 메뉴 권한 경고 표시용으로 현재 상태만 읽어 캐싱.
        center.getNotificationSettings { [weak self] settings in
            log.notice("notif settings: authStatus=\(settings.authorizationStatus.rawValue, privacy: .public) alert=\(settings.alertSetting.rawValue, privacy: .public) center=\(settings.notificationCenterSetting.rawValue, privacy: .public)")
            // authStatus: 0=notDetermined 1=denied 2=authorized 3=provisional 4=ephemeral
            DispatchQueue.main.async {
                self?.lastKnownNotificationStatus = settings.authorizationStatus
            }
        }

        setupStatusItem()
        setupPremiumStatusPresentation()
        if pendingPremiumRefreshCallback {
            pendingPremiumRefreshCallback = false
            billingController?.refreshAfterPurchaseCallback()
        }
        setupSparkleUpdater()
        setupSleepObserver()
        setupPowerSleepObserver()
        setupClamshellObserver()
        // DA inventory 가 0.5s 내 ready 되면 DiskMenuSnapshotCache.warm() 가 자동으로
        // DA 경로 사용. 그 전엔 diskutil fallback. 순서 보장 위해 start() 가 warm() 보다 먼저.
        // 메뉴바 숫자 자가 보정: DA 인벤토리 변경 시마다 재계산. start() 보다 먼저 hook 을
        // 걸어야 초기 enumeration 이벤트(기존 디스크들)도 빠짐없이 받는다.
        DAInventory.shared.onInventoryChanged = { [weak self] _ in
            DispatchQueue.main.async {
                // An already-unmounted disk can disappear without an NSWorkspace volume event.
                // DA is authoritative for that transition, so the menu cache must not keep the
                // removed disk as a mountable row for up to its normal five-second TTL.
                DiskMenuSnapshotCache.invalidate()
                self?.settingsWindowController?.refreshExcludedDisks()
                self?.scheduleMountedDriveCountRefresh()
            }
        }
        configureSSDMountDeferral()
        configureLidReconnectObservation()
        DAInventory.shared.start()
        startClosedLidRecovery()
        // 외장 쓰기 활동 표시 — 모니터 폴링은 updateMountedDriveCount 가 외장 유무로 start/stop.
        DiskIOMonitor.shared.onCharacterActivity = { [weak self] sample in
            guard let self else { return }
            _ = self.characterActivity.consume(sample)
            self.updateAnimatedStatusCharacterFrame()
        }
        DiskIOMonitor.shared.onActivityChanged = { [weak self] writingBSDs, readingBSDs in
            self?.setDiskActivity(writing: writingBSDs, reading: readingBSDs)
        }
        DiskMenuSnapshotCache.warm()
        // launch 시 초기 1회 — DA hook 이 enumeration 중 트리거하지만, DA 가 끝내 ready
        // 안 되는 환경 대비 안전망.
        scheduleMountedDriveCountRefresh(after: 0.7)
        log.notice("EjectDrives launched")

        // 크래시 사후 수확 — macOS 가 적어둔 `.ips` 중 새 것만 스캔·스크럽·전송. 절대 launch 를 막지 않음
        // (백그라운드 utility 큐, best-effort, 모든 에러 swallow). crashReportingEnabled OFF 면 전부 no-op.
        CrashReporter.harvestIfEnabled()

        // 권한 온보딩 — 콘텐츠 버전이 올라갔거나 처음이면 1회 표시. 비차단 (앱은 이미 동작 중).
        // 메뉴바 아이콘이 자리잡은 뒤 살짝 지연해서 띄운다.
        let onboardingDone = SettingsStore.onboardingCompletedVersion
        setupCharacterPromotion()
        log.notice("onboarding gate: completedVersion=\(onboardingDone, privacy: .public) appVersion=\(OnboardingWindowController.version, privacy: .public)")
        if onboardingDone < OnboardingWindowController.version {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.showOnboardingWindow()
            }
        }

        // 언어 변경으로 띄운 새 인스턴스만 고유 token 을 돌려준다. 기존 인스턴스는 이 신호를
        // 받은 뒤에만 종료하므로 open 접수만 성공하고 실제 launch 가 실패하는 경우에도 유지된다.
        let arguments = CommandLine.arguments
        if let token = AppLanguageRelaunch.token(in: arguments) {
            // The prior app keeps its hotkeys and file lock until it receives this token.
            // Observe the original process before posting so even a fast exit is handled.
            if let pid = AppLanguageRelaunch.predecessorPID(in: arguments),
               let predecessor = NSRunningApplication(processIdentifier: pid),
               predecessor.bundleIdentifier == Bundle.main.bundleIdentifier {
                languagePredecessorObserver = predecessor.observe(\.isTerminated, options: [.initial, .new]) {
                    [weak self, predecessor] _, _ in
                    guard predecessor.isTerminated else { return }
                    DispatchQueue.main.async {
                        guard let self, self.languagePredecessorObserver != nil else { return }
                        self.startExclusiveServices()
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + AppLanguageRelaunch.predecessorTimeout) { [weak self] in
                    guard let self, self.languagePredecessorObserver != nil else { return }
                    if predecessor.isTerminated {
                        self.startExclusiveServices()
                    } else {
                        // A lost ready notification must leave only the original app running.
                        self.languagePredecessorObserver = nil
                        log.error("Language relaunch predecessor still running; closing candidate")
                        NSApp.terminate(nil)
                    }
                }
            }
            DistributedNotificationCenter.default().postNotificationName(
                AppLanguageRelaunch.readyNotification,
                object: nil,
                userInfo: ["token": token],
                deliverImmediately: true
            )
            log.notice("Language relaunch ready: \(token, privacy: .public)")
            if languagePredecessorObserver != nil { return }
        }
        startExclusiveServices()
    }

    private func startExclusiveServices() {
        guard !isTerminating, lifecycleTelemetryController == nil else { return }
        languagePredecessorObserver = nil
        let controller = AppLifecycleTelemetryController.live()
        lifecycleTelemetryController = controller
        installHotkey()
        if let url = earlyAcquisitionURL {
            earlyAcquisitionURL = nil
            _ = controller.acceptAcquisitionURL(url)
        }

        // Reaching this boundary means the menu-bar app completed its normal startup setup.
        // Telemetry is persisted before its best-effort send and cannot block the launch path.
        if let currentBuild = AppLifecycleTelemetryController.currentBuild() {
            controller.recordSuccessfulLaunch(
                current: currentBuild,
                priorAppStateExists: hadPreferencesAtLaunch || Bundle.main.bundleIdentifier == nil
            )
        }
        if let marker = earlyUpdateMarker {
            earlyUpdateMarker = nil
            controller.markPendingUpdate(source: marker.source, target: marker.target, now: marker.date)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard !isTerminating else { return }
        billingController?.reconcileLease()
        reconcileCharacterTrial()
        lifecycleTelemetryController?.flush()
        settingsWindowController?.refreshExternalState()
        billingController?.refreshAfterReturningFromCheckout()
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        languagePredecessorObserver = nil
        lidRecoveryWrites.sync {}
        globalHotkeys.invalidate()
        dismissCharacterAnnouncement()
        characterTrialExpiryWorkItem?.cancel(); characterTrialExpiryWorkItem = nil
        for observer in characterPromotionObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            NotificationCenter.default.removeObserver(observer)
        }
        characterPromotionObservers.removeAll()
        userInitiatedUpdateCheckState = .idle
        userInitiatedUpdateCheckGeneration &+= 1
        isPurchaseInProgress = false
        isOpeningPurchaseDetails = false
        isCheckingPurchaseStatus = false
        isRestoringPurchase = false
        recoveryCodeClipboardClearWorkItem?.cancel()
        recoveryCodeClipboardClearWorkItem = nil
        clearCopiedRecoveryCodeIfUnchanged()
        statusCharacterAnimator.invalidate()
        billingController?.stop()
        lifecycleTelemetryController?.stop()
        lifecycleTelemetryController = nil
        NSAppleEventManager.shared().removeEventHandler(
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
        clearLanguageRelaunchAttempt(terminateCandidate: acceptedLanguageRelaunchToken == nil)
        tearDownPowerSleepObserver()
    }

    /// `diskout://premium/refresh` can be invoked by any local process, so it is deliberately a
    /// parameter-free, exact-match hint. It cannot mutate billing state or unlock Premium; it only
    /// starts the normal authenticated request whose Ed25519 response is verified by the controller.
    @objc private func handleApplicationURL(
        _ event: NSAppleEventDescriptor,
        withReplyEvent replyEvent: NSAppleEventDescriptor
    ) {
        guard !isTerminating,
              let rawURL = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue,
              let url = URL(string: rawURL) else { return }
        if let controller = lifecycleTelemetryController {
            if controller.acceptAcquisitionURL(url) { return }
        } else if AppLaunchAcquisition.token(from: url) != nil {
            if earlyAcquisitionURL == nil { earlyAcquisitionURL = url }
            return
        }
        guard PremiumRefreshCallbackPolicy.accepts(url) else {
            log.error("Rejected malformed application callback")
            return
        }

        guard let billingController else {
            pendingPremiumRefreshCallback = true
            return
        }
        log.notice("Accepted Premium refresh callback")
        billingController.refreshAfterPurchaseCallback()
    }

    // MARK: - Status Bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            applyCountTitle()
            // 좌클릭 + 우클릭 둘 다 button.action 으로 받음.
            // action handler 안에서 NSApp.currentEvent.type 으로 분기.
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            // mouse event mask 는 button 과 cell 양쪽에 설정 — NSStatusBarButton 에서
            // 한쪽만 설정하면 무시되는 케이스 보호.
            // .leftMouseDown/.rightMouseDown 으로 down 시점에 발화 (메뉴 표시 timing 일치).
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
            (button.cell as? NSButtonCell)?.sendAction(on: [.leftMouseDown, .rightMouseDown])

            // macOS 26 워크어라운드: NSStatusBarWindow 의 height=0 갇힘 방지.
            // WindowServer 에 등록 안 되거나 frame 이 0 으로 갇히는 케이스에서 메뉴바 아이콘이
            // 표시 안 됨. setFrame + orderFrontRegardless 로 강제 등록 + frame 보장.
            // (이 두 줄이 빠지면 일부 환경에서 메뉴바 아이콘 자체가 안 보임 — 자세한 내용은 README 참조)
            if let win = button.window {
                let thickness = NSStatusBar.system.thickness
                win.setFrame(NSRect(x: 0, y: 0, width: 32, height: thickness),
                             display: true, animate: false)
                win.orderFrontRegardless()
            }
        }
    }

    /// Verified Paddle access changes only the status-item presentation. Disk discovery,
    /// eject, mount, sleep, update, and notification behavior stay outside this gate.
    private func setupPremiumStatusPresentation() {
        statusCharacterAnimator.onFrameChanged = { [weak self] in
            self?.updateAnimatedStatusCharacterFrame()
        }

        let controller = PaddleBillingController(monthlyArtwork: MonthlyArtworkStore.shared.availablePacks)
        controller.onMonthlyOffersChanged = { [weak self] in self?.settingsWindowController?.refreshExternalState() }
        controller.onAccessChanged = { [weak self] granted in
            guard let self else { return }
            log.info("Premium status presentation access → \(granted, privacy: .public)")
            self.applyCountTitle()
            self.settingsWindowController?.refreshExternalState()
        }
        controller.onPurchasePollingChanged = { [weak self] polling in
            self?.isPurchaseInProgress = polling
            self?.settingsWindowController?.refreshExternalState()
        }
        controller.onCharacterPacksChanged = { [weak self] in self?.characterAccessChanged() }
        billingController = controller
        let hadSavedSelection = UserDefaults.standard.string(forKey: "character.display") != nil
        controller.start()
        if !hadSavedSelection {
            characterSelection.display = SettingsStore.onboardingCompletedVersion > 0 && !controller.hasPremiumAccess ? .numbers : .characters
            characterSelection.save(to: .standard)
        }
    }

    /// Animation may update only the image portion. The right-side count and activity/update
    /// dots are owned by applyCountTitle(), and transient/result symbols always take priority.
    private func updateAnimatedStatusCharacterFrame() {
        guard Thread.isMainThread, !isTransientStatusIconVisible, lastResultSymbol == nil else { return }
        statusCharacterAnimator.configure(visual: currentCharacterVisual, state: currentCharacterMotion)
        if let image = statusCharacterAnimator.currentImage(), statusItem.button?.image !== image {
            statusItem.button?.image = image
        }
    }

    /// `DISKOUT_PREMIUM_PREVIEW` opens only the character presentation for a local demo build.
    /// Distributable builds omit the flag and continue to require a verified signed lease.
    private var hasPremiumStatusPresentationAccess: Bool {
        PremiumRuntimeMode.hasPresentationAccess(
            verifiedBillingAccess: billingController?.hasPremiumAccess == true
        )
    }

    // MARK: - Sparkle Updater Setup

    /// Sparkle 자동 업데이트 컨트롤러 초기화.
    /// start() → 자체 스케줄 (24h, Info.plist `SUScheduledCheckInterval`) 시작.
    /// userDriverDelegate: gentle reminder 패턴을 위해 self 가 응답.
    private func setupSparkleUpdater() {
        updaterController = DiskOUTUpdaterController(
            updaterDelegate: self,
            userDriverDelegate: self
        )
        do {
            try updaterController.updater.start()
        } catch {
            log.error("Sparkle: failed to start updater: \(error.localizedDescription, privacy: .public)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.updaterController.userDriver.showUpdaterError(error, acknowledgement: {})
            }
            return
        }
        log.notice("Sparkle: updater started (auto-check interval=\(self.updaterController.updater.updateCheckInterval, privacy: .public)s, automaticallyChecks=\(self.updaterController.updater.automaticallyChecksForUpdates, privacy: .public))")
    }

    /// 메뉴의 "업데이트 확인…" 항목 — 사용자 직접 트리거.
    /// userInitiated 라서 SPUStandardUserDriverDelegate 가 다이얼로그 가로채지 않음.
    @objc func checkForUpdatesFromMenu(_ sender: Any?) {
        log.notice("Sparkle: user-initiated check")
        requestUserInitiatedUpdateCheck(afterMenuCloses: sender is NSMenuItem)
    }

    /// 자동 체크에서 발견되어 보류 중인 업데이트 다이얼로그 표시.
    /// checkForUpdates 를 다시 호출하면 Sparkle 이 캐시된 업데이트를 즉시 표시함.
    @objc func showPendingUpdate(_ sender: Any?) {
        log.notice("Sparkle: user clicked pending-update menu item")
        requestUserInitiatedUpdateCheck(afterMenuCloses: sender is NSMenuItem)
    }

    /// 사용자 클릭으로 띄우는 Sparkle 창만 foreground 로 가져온다.
    /// LSUIElement 앱은 창이 없을 때 activate 호출만으로 active 앱이 되지 않을 수 있으므로,
    /// Sparkle이 각 단계의 창을 만든 뒤 공개 showUpdateInFocus 경로를 제한적으로 재호출한다.
    private func requestUserInitiatedUpdateCheck(afterMenuCloses: Bool) {
        guard !isTerminating, userInitiatedUpdateCheckState == .idle else { return }
        userInitiatedUpdateCheckGeneration &+= 1

        if afterMenuCloses {
            userInitiatedUpdateCheckState = .waitingForMenuClose
            return
        }

        userInitiatedUpdateCheckState = .queuedForPresentation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.userInitiatedUpdateCheckState == .queuedForPresentation else { return }
            self.beginUserInitiatedUpdatePresentation()
        }
    }

    private func beginUserInitiatedUpdatePresentation() {
        guard !isTerminating,
              userInitiatedUpdateCheckState == .waitingForMenuClose ||
                  userInitiatedUpdateCheckState == .queuedForPresentation else { return }

        guard updaterController.updater.canCheckForUpdates else {
            userInitiatedUpdateCheckState = .idle
            cancelUserInitiatedUpdateFocusRetries()
            log.notice("Sparkle: user-initiated check skipped while another check is active")
            return
        }

        userInitiatedUpdateCheckState = .presenting
        updaterController.checkForUpdates(nil)
        scheduleUserInitiatedUpdateFocus(includeModalWindow: false)
    }

    /// Sparkle 2의 checking/result/status 창 전환은 비동기다. 네 번의 고정된 main-turn 재시도만
    /// 허용하고 generation이 바뀌면 오래된 retry는 즉시 무효화한다.
    private func scheduleUserInitiatedUpdateFocus(includeModalWindow: Bool) {
        guard !isTerminating, userInitiatedUpdateCheckState == .presenting else { return }
        userInitiatedUpdateCheckGeneration &+= 1
        let generation = userInitiatedUpdateCheckGeneration

        if includeModalWindow {
            RunLoop.main.perform(inModes: [.modalPanel]) { [weak self] in
                guard let self,
                      !self.isTerminating,
                      self.userInitiatedUpdateCheckState == .presenting,
                      self.userInitiatedUpdateCheckGeneration == generation,
                      let modalWindow = NSApp.modalWindow else { return }

                modalWindow.makeKeyAndOrderFront(nil)
                modalWindow.orderFrontRegardless()
                self.activateForUserInitiatedUpdate()
                self.updaterController.userDriver.showUpdateInFocus()
            }
            return
        }

        for delay in [0.0, 0.1, 0.3, 0.7] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self,
                      !self.isTerminating,
                      self.userInitiatedUpdateCheckState == .presenting,
                      self.userInitiatedUpdateCheckGeneration == generation else { return }

                self.updaterController.userDriver.showUpdateInFocus()
                self.activateForUserInitiatedUpdate()
            }
        }
    }

    private func activateForUserInitiatedUpdate() {
        if #available(macOS 14.0, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func cancelUserInitiatedUpdateFocusRetries() {
        userInitiatedUpdateCheckGeneration &+= 1
    }

    private func finishUserInitiatedUpdatePresentation() {
        userInitiatedUpdateCheckState = .idle
        cancelUserInitiatedUpdateFocusRetries()
    }

    @objc private func purchasePremiumStatusIcons(_ sender: Any?) {
        guard canPresentBillingUI,
              !isPurchaseInProgress,
              !isCheckingPurchaseStatus,
              !isRestoringPurchase else { return }
        guard let billingController, let checkoutURL = billingController.checkoutURL else { return }
        guard NSWorkspace.shared.open(checkoutURL) else {
            showBillingBrowserError()
            return
        }
        billingController.startPurchasePolling()
    }

    private func purchaseCharacterPack(_ pack: CharacterPack) {
        guard canPresentBillingUI, !isPurchaseInProgress, !isCheckingPurchaseStatus, !isRestoringPurchase,
              let billingController, let url = billingController.checkoutURL(for: pack) else { return }
        guard NSWorkspace.shared.open(url) else { showBillingBrowserError(); return }
        characterCheckoutOpenedThisSession = true
        dismissCharacterAnnouncement()
        billingController.startPurchasePolling(for: pack)
    }

    @objc private func stopPremiumPurchaseCheck(_ sender: Any?) {
        guard canPresentBillingUI,
              isPurchaseInProgress,
              let billingController else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Stop Checking for Purchase?")
        alert.informativeText = String(localized: "This does not cancel an open Paddle checkout. Close that checkout before starting another purchase.")
        alert.addButton(withTitle: String(localized: "Stop Checking"))
        alert.addButton(withTitle: String(localized: "Keep Checking"))
        guard alert.runModal() == .alertFirstButtonReturn,
              canPresentBillingUI else { return }
        billingController.cancelPurchasePolling()
    }

    @objc private func viewPremiumPurchaseDetails(_ sender: Any?) {
        guard canPresentBillingUI,
              !isOpeningPurchaseDetails,
              let billingController else { return }
        isOpeningPurchaseDetails = true
        settingsWindowController?.refreshExternalState()
        billingController.requestPurchaseDetailsURL { [weak self] portalURL in
            guard let self else { return }
            self.isOpeningPurchaseDetails = false
            self.settingsWindowController?.refreshExternalState()
            guard self.canPresentBillingUI else { return }
            guard let portalURL, NSWorkspace.shared.open(portalURL) else {
                self.showBillingBrowserError()
                return
            }
        }
    }

    @objc private func copyPremiumRecoveryCode(_ sender: Any?) {
        guard canPresentBillingUI,
              let recoveryCode = billingController?.recoveryCode else { return }
        recoveryCodeClipboardClearWorkItem?.cancel()
        recoveryCodeClipboardClearWorkItem = nil
        recoveryCodeClipboardChangeCount = nil
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(recoveryCode, forType: .string) else { return }
        recoveryCodeClipboardChangeCount = pasteboard.changeCount
        let clearWorkItem = DispatchWorkItem { [weak self] in
            self?.clearCopiedRecoveryCodeIfUnchanged()
        }
        recoveryCodeClipboardClearWorkItem = clearWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: clearWorkItem)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Recovery Code Copied")
        alert.informativeText = String(localized: "Keep this code private—it can move Premium. The clipboard clears after two minutes, but clipboard managers may retain it.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private func clearCopiedRecoveryCodeIfUnchanged() {
        defer {
            recoveryCodeClipboardChangeCount = nil
            recoveryCodeClipboardClearWorkItem = nil
        }
        guard let expectedChangeCount = recoveryCodeClipboardChangeCount else { return }
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount == expectedChangeCount else { return }
        pasteboard.clearContents()
    }

    @objc private func restorePremiumPurchase(_ sender: Any?) {
        guard canPresentBillingUI,
              !isPurchaseInProgress,
              !isRestoringPurchase,
              !isCheckingPurchaseStatus,
              let billingController,
              billingController.isConfigured else { return }

        let input = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        input.placeholderString = "DOUT1.…"
        input.setAccessibilityLabel(String(localized: "Restore Purchase"))

        let prompt = NSAlert()
        prompt.alertStyle = .informational
        prompt.messageText = String(localized: "Restore Purchase")
        prompt.informativeText = String(localized: "Paste the recovery code from your previous Mac. Restoring moves Premium to this Mac.")
        prompt.accessoryView = input
        prompt.addButton(withTitle: String(localized: "Restore"))
        prompt.addButton(withTitle: String(localized: "Cancel"))
        prompt.window.initialFirstResponder = input
        guard prompt.runModal() == .alertFirstButtonReturn else { return }

        let recoveryCode = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recoveryCode.isEmpty else { return }
        isRestoringPurchase = true
        settingsWindowController?.refreshExternalState()
        billingController.restorePurchase(using: recoveryCode) { [weak self] outcome in
            guard let self else { return }
            self.isRestoringPurchase = false
            self.settingsWindowController?.refreshExternalState()
            guard self.canPresentBillingUI else { return }

            let result = NSAlert()
            switch outcome {
            case .restored:
                result.alertStyle = .informational
                result.messageText = String(localized: "Premium Was Restored")
                result.informativeText = String(localized: "Premium has moved to this Mac. The previous Mac will lose access when it next checks online.")
            case .refreshed:
                result.alertStyle = .informational
                result.messageText = String(localized: "Restore Status")
                result.informativeText = String(localized: "Purchased packs are available in Character settings.")
            case .unconfirmed:
                result.alertStyle = .informational
                result.messageText = String(localized: "Restore Status")
                result.informativeText = String(localized: "No active pack could be confirmed for this recovery code. Check your packs in Settings → Characters.")
            case .failed:
                result.alertStyle = .warning
                result.messageText = String(localized: "Couldn’t Restore Purchase")
                result.informativeText = String(localized: "Check the recovery code and internet connection, then try again.")
            }
            result.addButton(withTitle: String(localized: "OK"))
            result.runModal()
        }
    }

    /// This checks only the current installation-bound entitlement. Cross-device transfer is a
    /// separate recovery-code flow and still requires a fresh signed entitlement before unlock.
    @objc private func checkPremiumPurchaseStatus(_ sender: Any?) {
        guard canPresentBillingUI,
              !isPurchaseInProgress,
              !isCheckingPurchaseStatus,
              !isRestoringPurchase,
              let billingController,
              billingController.isConfigured else { return }
        isCheckingPurchaseStatus = true
        settingsWindowController?.refreshExternalState()
        billingController.refresh { [weak self] success in
            guard let self else { return }
            self.isCheckingPurchaseStatus = false
            self.settingsWindowController?.refreshExternalState()
            guard self.canPresentBillingUI else { return }
            let hasPremiumAccess = self.billingController?.hasPremiumAccess == true

            let alert = NSAlert()
            if success && hasPremiumAccess {
                alert.alertStyle = .informational
                alert.messageText = String(localized: "Premium is active")
                alert.informativeText = String(localized: "Purchased packs are available in Character settings.")
            } else if success {
                alert.alertStyle = .informational
                alert.messageText = String(localized: "No active purchase was found")
                alert.informativeText = String(localized: "This checks purchases linked to this DiskOUT installation.")
            } else {
                alert.alertStyle = .warning
                alert.messageText = String(localized: "Couldn’t check purchase status")
                alert.informativeText = String(localized: "Check your internet connection and try again.")
            }
            alert.addButton(withTitle: String(localized: "OK"))
            alert.runModal()
        }
    }

    private func showBillingBrowserError() {
        guard canPresentBillingUI else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Couldn’t open billing")
        alert.informativeText = String(localized: "Check your internet connection and try again.")
        alert.addButton(withTitle: String(localized: "OK"))
        alert.runModal()
    }

    private var canPresentBillingUI: Bool {
        !isTerminating && pendingTerminateReplyApp == nil
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        dismissCharacterAnnouncement()
        let event = NSApp.currentEvent
        let typeStr: String
        switch event?.type {
        case .leftMouseDown:  typeStr = "leftDown"
        case .leftMouseUp:    typeStr = "leftUp"
        case .rightMouseDown: typeStr = "rightDown"
        case .rightMouseUp:   typeStr = "rightUp"
        case .otherMouseDown: typeStr = "otherDown"
        case .none:           typeStr = "nil"
        default:              typeStr = "other(\(event!.type.rawValue))"
        }
        log.debug("statusItemClicked — currentEvent.type=\(typeStr, privacy: .public)")

        let isRightClick = (event?.type == .rightMouseDown || event?.type == .rightMouseUp)
        // ctrl+좌클릭도 우클릭으로 간주 (macOS 표준)
        let isCtrlLeftClick = (event?.type == .leftMouseDown || event?.type == .leftMouseUp)
            && (event?.modifierFlags.contains(.control) ?? false)

        if isRightClick || isCtrlLeftClick {
            log.info("RIGHTCLICK on status item enabled=\(SettingsStore.rightClickEjectEnabled, privacy: .public)")
            // 우클릭 추출이 꺼져 있으면 좌클릭처럼 메뉴를 띄운다.
            // 실수 우클릭으로 작업 중인 외장이 한꺼번에 빠지는 사고 방지.
            guard SettingsStore.rightClickEjectEnabled else {
                showStatusMenu()
                return
            }
            // 별도 ack 플래시 없음 — ejectAll 이 즉시 진행 플래시(회전 화살표)를 띄운다.
            ejectAll(caller: "rightclick", scope: .quick)
            return
        }

        showStatusMenu()
    }

    /// 메뉴바 아이콘 클릭 시 임시 menu 부착 → popup → 닫히면 nil 복원.
    /// (status item 의 menu 를 영구 set 하면 좌클릭 = action handler 가 아닌 menu popup 으로 변해
    ///  우클릭 분기 등 커스텀 처리가 안 됨 — 그래서 임시 부착 패턴 유지.)
    private func showStatusMenu() {
        dismissCharacterAnnouncement()
        reconcileCharacterTrial()
        characterMenuOpen = true
        let promotionGeneration = characterPromotionGeneration
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusItem.menu = nil
            if promotionGeneration == self.characterPromotionGeneration {
                self.characterMenuOpen = false
                self.scheduleCharacterAnnouncement(afterMenuGeneration: promotionGeneration)
            } else {
                self.characterMenuOpen = false
            }

            // performClick has returned and the temporary menu has been detached. Only now may
            // Sparkle create its checking window without competing with menu tracking.
            guard self.userInitiatedUpdateCheckState == .waitingForMenuClose else { return }
            self.userInitiatedUpdateCheckState = .queuedForPresentation
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.userInitiatedUpdateCheckState == .queuedForPresentation else { return }
                self.beginUserInitiatedUpdatePresentation()
            }
        }
    }

    // MARK: - Menu

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for case let row as MountedDriveMenuRow in menu.items.compactMap(\.view) {
            row.needsDisplay = true
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if SettingsStore.notificationsEnabled { refreshNotificationAuthorizationStatus() }
        // Display-only snapshots never probe a filesystem or enter the policy cache.
        if let snapshot = DiskMenuSnapshot.loadFromDA(displayOnly: true) {
            populateMenu(menu, snapshot: snapshot, isRefreshing: false)
            return
        }
        // Cold start (DA 미준비 — diskutil 로드는 느림) fallback: placeholder 를 먼저 보여주고
        // 도착하면 다시 채운다. 이쪽은 메뉴가 커지는 방향이라 빈 칸 잔상이 없다.
        let state = DiskMenuSnapshotCache.currentForMenu { [weak self, weak menu] snapshot in
            guard let self, let menu else { return }
            self.populateMenu(menu, snapshot: DiskMenuSnapshot.loadFromDA(displayOnly: true) ?? snapshot,
                              isRefreshing: false)
        }
        populateMenu(menu, snapshot: state.snapshot, isRefreshing: state.isRefreshing)
    }

    /// 메뉴 상단에 표시할 권한 경고 항목들. 빈 배열이면 표시 안 함.
    private func permissionWarnings() -> [(title: String, action: Selector)] {
        var warnings: [(String, Selector)] = []
        if SettingsStore.notificationsEnabled,
           lastKnownNotificationStatus == .denied {
            warnings.append((String(localized: "Allow notifications to see eject results"),
                             #selector(openPermissionsFromMenu)))
        }
        return warnings
    }

    @objc private func openLoginItemSettings() {
        LoginItem.openSystemSettings()
    }

    private static func capacityDetail(forVolumeURL url: URL) -> (free: String, usage: String?)? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              let available = values.volumeAvailableCapacity else { return nil }
        return formattedCapacity(available: available, total: values.volumeTotalCapacity)
    }

    private static func formattedCapacity(available: Int, total: Int?) -> (free: String, usage: String?) {
        let freeStr = ByteCountFormatter.string(fromByteCount: Int64(available), countStyle: .file)
        let free = String(localized: "\(freeStr) free")
        guard let total, total > 0 else { return (free, nil) }
        let used = max(0, min(100, Int((Double(total - available) / Double(total) * 100).rounded())))
        let percent = "\(used)%"
        return (free, String(localized: "\(freeStr) free · \(percent) used"))
    }

    /// 읽기/쓰기 활동에 따른 "분리 금지" tooltip 문구. 둘 다 없으면 nil.
    /// 닷(●)은 활동이 있으면 동일하게 띄우고, 읽기/쓰기 구분은 이 문구로만 전달한다.
    private func activityTooltip(writing: Bool, reading: Bool) -> String? {
        switch (writing, reading) {
        case (true, true):   return String(localized: "Reading and writing an external disk — don't disconnect")
        case (true, false):  return String(localized: "Writing to an external disk — don't disconnect")
        case (false, true):  return String(localized: "Reading from an external disk — don't disconnect")
        case (false, false): return nil
        }
    }

    /// 활동/업데이트 표시용 작은 색점(" ●"). 메뉴바 아이콘에 사용한다.
    /// baselineOffset 으로 본문 텍스트의 광학 중심에 맞춘다 (베이스라인에 그대로 두면 점이 처져 보임).
    private func activityDot(color: NSColor) -> NSAttributedString {
        let dot = NSMutableAttributedString(string: " ")
        dot.append(NSAttributedString(
            string: "●",
            attributes: [.foregroundColor: color,
                         .font: NSFont.systemFont(ofSize: UI.dotSize),
                         .baselineOffset: UI.dotBaselineOffset]))
        return dot
    }

    fileprivate struct PhysicalWholeDiskResolution {
        let disks: Set<String>
        let isComplete: Bool

        static let unresolved = PhysicalWholeDiskResolution(disks: [], isComplete: false)
    }

    fileprivate static func protectionStores(for wholeBSD: String) -> Set<String>? {
        let resolution = physicalWholeDiskResolution(bsd: wholeBSD)
        return resolution.isComplete && !resolution.disks.isEmpty ? resolution.disks : nil
    }

    /// 볼륨의 backing 물리 whole-disk BSD 집합. IOService plane 에서 볼륨 IOMedia 의 부모 방향으로
    /// 거슬러 올라가 `IOBlockStorageDriver` 를 가진 whole `IOMedia` 들을 수집.
    ///
    /// direct(NTFS disk6 → {disk6}) · APFS synthesized(disk5s1 → 물리 store) · RAID(여러 멤버 →
    /// {disk7,disk8}) 를 모두 균일하게 처리. `DiskIOMonitor` 가 보고하는 물리 BSD 집합과 교집합으로
    /// "이 볼륨이 쓰는 중" 을 판정한다. 메뉴/인벤토리 갱신 시 드라이브당 1회 호출한다.
    private func physicalWholeDisks(forVolumeURL url: URL) -> Set<String> {
        physicalWholeDiskResolution(forVolumeURL: url).disks
    }

    /// activity filter용 해석. parent traversal이 일부라도 실패하면 nonempty partial 결과도
    /// complete로 사용하지 않는다. 기존 메뉴 항목 표시는 위 wrapper의 best-effort Set을 유지한다.
    private func physicalWholeDiskResolution(forVolumeURL url: URL) -> PhysicalWholeDiskResolution {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
              let bsdC = DADiskGetBSDName(disk) else { return .unresolved }
        return Self.physicalWholeDiskResolution(bsd: String(cString: bsdC))
    }

    fileprivate static func physicalWholeDiskResolution(bsd: String) -> PhysicalWholeDiskResolution {
        guard let match = IOBSDNameMatching(kIOMainPortDefault, 0, bsd) else { return .unresolved }
        let start = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard start != IO_OBJECT_NULL else { return .unresolved }

        var result = Set<String>()
        var visited = Set<UInt64>()
        var isComplete = true
        var queue = [start]   // 각 dequeue 시 1회 release. IOIteratorNext 가 준 retain 을 소비.
        while !queue.isEmpty {
            let e = queue.removeFirst()
            defer { IOObjectRelease(e) }
            var id: UInt64 = 0
            if IORegistryEntryGetRegistryEntryID(e, &id) != KERN_SUCCESS {
                // Registry ID 실패도 탐색 자체는 계속하되, filter에는 partial 결과를 사용하지 않는다.
                isComplete = false
                id = UInt64(e) | (UInt64(1) << 63)
            }
            guard visited.insert(id).inserted else { continue }
            var isWholeMedia = false
            if IOObjectConformsTo(e, "IOMedia") != 0 {
                if let isWhole = IORegistryEntryCreateCFProperty(
                    e, "Whole" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? Bool {
                    isWholeMedia = isWhole
                } else {
                    isComplete = false
                }
            }

            var parents: [io_registry_entry_t] = []
            var pit: io_iterator_t = 0
            if IORegistryEntryGetParentIterator(e, kIOServicePlane, &pit) == KERN_SUCCESS {
                var p = IOIteratorNext(pit)
                while p != IO_OBJECT_NULL { parents.append(p); p = IOIteratorNext(pit) }
                // A partial parent list cannot establish that two volumes are independent.
                if IOIteratorIsValid(pit) == 0 { isComplete = false }
                IOObjectRelease(pit)
            } else {
                isComplete = false
            }
            if isWholeMedia,
               parents.contains(where: { IOObjectConformsTo($0, "IOBlockStorageDriver") != 0 }) {
                if let bsd = IORegistryEntryCreateCFProperty(
                    e, "BSD Name" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? String {
                    result.insert(bsd)
                } else {
                    isComplete = false
                }
            }
            queue.append(contentsOf: parents)
        }
        return PhysicalWholeDiskResolution(
            disks: result,
            isComplete: isComplete && !result.isEmpty
        )
    }

    /// 주어진 볼륨의 읽기/쓰기 활동 — backing 물리 디스크와 모니터 보고 집합의 교집합.
    private func menuPresentation(_ drive: ExternalDrive)
        -> (icon: NSImage?, status: String?, free: String?, active: Bool, help: String) {
        let volume = drive.menuVolume
        let backup = volume?.isTimeMachine ?? drive.isTimeMachine
        let status = backup ? "Time Machine" :
            (ExcludedVolumes.isExcluded(drive.volumeUUID) ? String(localized: "auto-eject excluded") : nil)
        let icon = menuSymbol(backup ? "clock.arrow.circlepath" : drive.kind.symbolName, fallback: "externaldrive")
        let disks = volume?.physicalDisks ?? []
        let writing = !disks.isDisjoint(with: writingPhysicalBSDs)
        let reading = !disks.isDisjoint(with: readingPhysicalBSDs)
        let detail = volume?.capacity
        let actionHint = String(localized: "Click to open in Finder. Right-click or Control-click to eject.")
        let help = [drive.name, status, detail?.usage ?? detail?.free,
                    activityTooltip(writing: writing, reading: reading), actionHint]
            .compactMap { $0 }.joined(separator: "\n")
        return (icon, status, detail?.free, writing || reading, help)
    }

    private func updateMenuRow(_ drive: ExternalDrive) {
        guard let item = drive.menuVolume?.item, item.menu != nil,
              let row = item.view as? MountedDriveMenuRow else { return }
        let info = menuPresentation(drive)
        row.update(name: drive.name, icon: info.icon, status: info.status,
                   freeSpace: info.free, active: info.active, help: info.help)
        item.toolTip = info.help
        item.setAccessibilityHelp(info.help)
    }

    private func refreshMenuVolume(_ drive: ExternalDrive, item: NSMenuItem, inspectItem: NSMenuItem) {
        guard let volume = drive.menuVolume else { return }
        // Reopening the menu while the filesystem stalls only changes the receiving row.
        volume.item = item
        volume.inspectItem = inspectItem
        if !item.isEnabled && !volume.observingIdentity {
            volume.observingIdentity = true
            volume.identification.observe { [weak self, weak volume] identity in
                DispatchQueue.main.async {
                    guard let self, let volume, DAInventory.shared.isCurrentMenuVolume(volume),
                          let item = volume.item, item.menu != nil,
                          let row = item.view as? MountedDriveMenuRow,
                          let payload = item.representedObject as? DriveMenuItemPayload else { return }
                    payload.bindIfPending(self.manualIdentity(identity))
                    item.action = #selector(self.openDriveMenuItem(_:))
                    item.isEnabled = true
                    row.enableActions()
                    volume.inspectItem?.isEnabled = true
                }
            }
        }
        guard !volume.loading else { return }
        volume.loading = true
        refreshBackupStatus(drive)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let disks = Self.physicalWholeDiskResolution(bsd: volume.bsd).disks
            DispatchQueue.main.async {
                guard DAInventory.shared.isCurrentMenuVolume(volume) else { return }
                volume.physicalDisks = disks
                self?.updateMenuRow(drive)
            }
            let detail = Self.capacityDetail(forVolumeURL: drive.url)
            DispatchQueue.main.async {
                volume.loading = false
                guard DAInventory.shared.isCurrentMenuVolume(volume) else { return }
                volume.capacity = detail
                self?.updateMenuRow(drive)
            }
        }
    }

    // The menu and the activity monitor share one marker lookup per mount.
    // Automatic eject decisions still check protection at submission time.
    private func refreshBackupStatus(_ drive: ExternalDrive) {
        guard let volume = drive.menuVolume, !volume.checkingBackup else { return }
        volume.checkingBackup = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let backup = volume.readTimeMachine()
            DispatchQueue.main.async {
                volume.checkingBackup = false
                guard let self, DAInventory.shared.isCurrentMenuVolume(volume) else { return }
                volume.isTimeMachine = backup
                if backup { self.autoExcludeNewTimeMachineDisk(drive) }
                self.updateMenuRow(drive)
            }
        }
    }

    private func menuIdentity(for drive: ExternalDrive) -> ManualDiskIdentity? {
        return drive.menuVolume?.identity.map(manualIdentity)
    }

    private func manualIdentity(_ identity: SleepDiskIdentity) -> ManualDiskIdentity {
        return ManualDiskIdentity(session: diskIdentitySession, wholeDiskBSD: identity.wholeDiskBSD,
                                  generation: identity.generation, mediaRegistryEntryID: identity.mediaRegistryEntryID)
    }

    /// 주어진 볼륨이 지금 쓰기 중인지 — eject 가드용(쓰기 중 분리는 손상 위험, 읽기는 제외).
    private func isWritingVolume(_ physicalDisks: Set<String>) -> Bool {
        !physicalDisks.isDisjoint(with: writingPhysicalBSDs)
    }

    func menuDidClose(_ menu: NSMenu) {
        openMenuDrives.removeAll()
    }

    private func populateMenu(_ menu: NSMenu, snapshot: DiskMenuSnapshot, isRefreshing: Bool) {
        let started = Date()
        // 메뉴 열면 추출 결과 아이콘 reset — 사용자가 결과 확인했다고 간주
        resetIcon()

        menu.removeAllItems()

        // 권한 누락 경고 — 클릭 시 시스템 설정의 해당 페이지로 이동.
        // 자주 보이지 않게 (사용자가 거부했으면 매번 권유하기보다 메뉴 상단에 조용히 표시).
        let warnings = permissionWarnings()
        for warning in warnings {
            let item = NSMenuItem(title: warning.title, action: warning.action, keyEquivalent: "")
            item.target = self
            item.image = menuSymbol("exclamationmark.triangle.fill", fallback: "exclamationmark.triangle")
            menu.addItem(item)
        }
        if !warnings.isEmpty {
            menu.addItem(NSMenuItem.separator())
        }

        if let title = manualOperationTitle {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.toolTip = manualOperationDetail
            menu.addItem(item)
            manualOperationMenuItem = item
            if let results = recoveryResults, !manualDiskCommands.isBusy {
                for item in recoveryItems(for: results) {
                    let resolve = NSMenuItem(title: String(localized: "Resolve failed eject for \(item.names)…"),
                                             action: #selector(resolveFailedEjectFromMenu(_:)), keyEquivalent: "")
                    resolve.target = self
                    resolve.representedObject = item
                    menu.addItem(resolve)
                }
            }
            if let results = lastEjectAllResults, !manualDiskCommands.isBusy {
                let summary = results.summary
                if !summary.kept.isEmpty {
                    for line in summary.details {
                        let resultItem = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                        resultItem.isEnabled = false
                        resultItem.indentationLevel = 1
                        menu.addItem(resultItem)
                    }
                }
                let retryTargets = results.failedEjectTargets
                if !retryTargets.isEmpty {
                    let retry = NSMenuItem(title: String(localized: "Retry Failed Ejections"),
                                           action: #selector(retryFailedEjections(_:)), keyEquivalent: "")
                    retry.target = self
                    retry.representedObject = results
                    retry.toolTip = retryTargets.map(\.name).joined(separator: "\n")
                    menu.addItem(retry)
                }
            }
            menu.addItem(NSMenuItem.separator())
        }
        if !unavailableHotkeys.isEmpty {
            let item = NSMenuItem(title: String(localized: "Shortcut unavailable"),
                                 action: #selector(showDiskSettings(_:)), keyEquivalent: "")
            item.target = self
            item.toolTip = unavailableHotkeys.joined(separator: ", ")
            menu.addItem(item)
        }
        let drives = snapshot.drives
        openMenuDrives = isRefreshing ? [] : drives

        if isRefreshing {
            let updating = NSMenuItem(title: String(localized: "Updating Disk Status…"),
                                      action: nil, keyEquivalent: "")
            updating.isEnabled = false
            menu.addItem(updating)
            menu.addItem(NSMenuItem.separator())
        } else if snapshot.refreshError != nil {
            let failed = NSMenuItem(title: String(localized: "Disk status update failed"),
                                    action: nil,
                                    keyEquivalent: "")
            failed.isEnabled = false
            failed.toolTip = localizedOperationFailure()
            menu.addItem(failed)
            menu.addItem(NSMenuItem.separator())
        }

        if drives.isEmpty {
            let empty = NSMenuItem(title: String(localized: "No External Drives"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for drive in drives where drive.isTimeMachine { autoExcludeNewTimeMachineDisk(drive) }

            let inspect = NSMenuItem(title: String(localized: "Apps Using Drives"), action: nil, keyEquivalent: "")
            let volumes = NSMenu(title: inspect.title)
            volumes.autoenablesItems = false
            let nameCounts = Dictionary(grouping: drives, by: \.name)
            for drive in drives {
                let info = menuPresentation(drive)
                let payload = DriveMenuItemPayload(url: drive.url, displayName: drive.name,
                                                   identity: menuIdentity(for: drive))
                let label = nameCounts[drive.name]?.count == 1 ? drive.name : drive.url.path
                let inspectDrive = NSMenuItem(title: label, action: #selector(inspectDriveApps(_:)), keyEquivalent: "")
                inspectDrive.target = self
                inspectDrive.representedObject = payload
                inspectDrive.isEnabled = !isRefreshing && payload.identity != nil
                volumes.addItem(inspectDrive)
                let item = NSMenuItem(title: drive.name, action: #selector(openDriveMenuItem(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = payload
                item.isEnabled = !isRefreshing && payload.identity != nil
                if !item.isEnabled { item.action = nil }
                item.view = MountedDriveMenuRow(name: drive.name, icon: info.icon, status: info.status,
                    freeSpace: info.free, active: info.active, help: info.help,
                    enabled: item.isEnabled) { [weak self] action in
                        self?.performDriveMenuAction(action, payload: payload)
                    }
                item.toolTip = info.help
                item.setAccessibilityHelp(info.help)
                menu.addItem(item)
                if !isRefreshing { refreshMenuVolume(drive, item: item, inspectItem: inspectDrive) }
            }
            menu.addItem(NSMenuItem.separator())
            inspect.submenu = volumes
            menu.addItem(inspect)
            let ejectHotkey = SettingsStore.ejectHotkey
            // 단축키는 keyEquivalent 가 메뉴 우측에 표시 — 제목 안 괄호 중복 표기 금지 (UI 컨벤션).
            let ejectAllItem = NSMenuItem(title: String(localized: "Eject All"),
                                          action: #selector(ejectAllAction(_:)),
                                          keyEquivalent: "e")
            ejectAllItem.keyEquivalentModifierMask = ejectHotkey.flags
            ejectAllItem.target = self
            ejectAllItem.isEnabled = !isRefreshing
            // 우클릭 안내는 tooltip 으로 — 우클릭 즉시 추출을 켠 경우에만 의미가 있다.
            if SettingsStore.rightClickEjectEnabled {
                ejectAllItem.toolTip = String(localized: "Eject All includes drives excluded from auto-eject. Right-clicking the menu bar icon skips them. Both leave busy drives mounted.")
            }
            menu.addItem(ejectAllItem)

            let ejectAndSleepItem = NSMenuItem(title: String(localized: "Eject and Sleep"),
                                               action: #selector(ejectAndSleepAction(_:)),
                                               keyEquivalent: "")
            ejectAndSleepItem.target = self
            ejectAndSleepItem.isEnabled = !isRefreshing
            menu.addItem(ejectAndSleepItem)
        }

        // Mount 섹션 — 마운트 안 된 외장이 있을 때만 표시.
        // 사용자가 추출 후 다시 쓰고 싶거나, macOS 가 wake 후 자동 mount 못 한 케이스 회복용.
        let systemSleepAwaitingWake = isSystemSleepAwaitingFullWake
        let unmounted = snapshot.unmounted.filter { disk in
            WakeMenuPresentationPolicy.shouldExposeUnmountedDisk(
                systemSleepAwaitingWake: systemSleepAwaitingWake,
                physicalMediaPresent: ioRegistryHasBSDDisk(
                    disk.bsdName,
                    expectedRegistryEntryID: disk.mediaRegistryEntryID
                )
            )
        }
        let suppressedUnmountedCount = snapshot.unmounted.count - unmounted.count
        if suppressedUnmountedCount > 0 {
            log.info("menuWillOpen: suppressing \(suppressedUnmountedCount, privacy: .public) stale/unavailable unmounted rows systemSleepAwaitingWake=\(systemSleepAwaitingWake, privacy: .public)")
        }
        if !unmounted.isEmpty {
            menu.addItem(NSMenuItem.separator())
            let header: NSMenuItem
            if #available(macOS 14.0, *) {
                header = NSMenuItem.sectionHeader(title: String(localized: "Unmounted Drives"))
            } else {
                header = NSMenuItem(title: String(localized: "Unmounted Drives"),
                                    action: nil, keyEquivalent: "")
                header.isEnabled = false
            }
            menu.addItem(header)

            for u in unmounted {
                let item = NSMenuItem(title: u.displayName,
                                      action: #selector(mountOne(_:)),
                                      keyEquivalent: "")
                item.target = self
                item.representedObject = UnmountedMenuItemPayload(
                    bsdName: u.bsdName,
                    mediaRegistryEntryID: u.mediaRegistryEntryID
                )
                item.isEnabled = !isRefreshing && u.mediaRegistryEntryID != nil
                item.image = menuSymbol(u.kind.unmountedSymbolName, fallback: "externaldrive.badge.plus")
                item.toolTip = String(localized: "Click to mount.  ⌘+click to also open in Finder.")
                menu.addItem(item)
            }

            if unmounted.count >= 2 {
                let mountHotkey = SettingsStore.mountHotkey
                let mountAllItem = NSMenuItem(title: String(localized: "Mount All"),
                                              action: #selector(mountAllAction(_:)),
                                              keyEquivalent: "e")
                mountAllItem.keyEquivalentModifierMask = mountHotkey.flags
                mountAllItem.target = self
                mountAllItem.isEnabled = !isRefreshing
                menu.addItem(mountAllItem)
            }
        }

        menu.addItem(NSMenuItem.separator())
        menu.addItem(autoEjectPauseItem())

        // requiresApproval 인 경우만 메뉴에서 경고 표시 — 사용자가 모르는 사이 로그인 자동 실행이
        // 막혀 있는 상황을 알아챌 수 있도록.
        if LoginItem.status == .requiresApproval {
            let approve = NSMenuItem(title: String(localized: "Login item needs approval"),
                                     action: #selector(openLoginItemSettings),
                                     keyEquivalent: "")
            approve.target = self
            approve.image = menuSymbol("exclamationmark.triangle.fill", fallback: "exclamationmark.triangle")
            approve.toolTip = String(localized: "Approve in System Settings → General → Login Items")
            menu.addItem(approve)
        }

        // Sparkle 자동 업데이트 — gentle reminder.
        // pendingUpdate 가 있으면 (자동 체크에서 발견된 미설치 업데이트) 메뉴 안에서도 강조 표시.
        // 메뉴바 아이콘 옆 빨간 점과 짝을 이뤄, 사용자가 메뉴 열면 즉시 발견 가능.
        if let pending = pendingUpdate {
            let title = String(localized: "Update to \(pending.displayVersionString)…")
            let pendingItem = NSMenuItem(title: title,
                                         action: #selector(showPendingUpdate(_:)),
                                         keyEquivalent: "")
            pendingItem.target = self
            pendingItem.toolTip = String(localized: "Click to install")
            // 메뉴바의 업데이트 점(systemRed ●)과 같은 시각 언어 — 이모지(🔴) 대신 attributed 색점.
            // 이모지는 시스템 메뉴 어휘(SF Symbol/텍스트)와 톤이 어긋난다 (UI 컨벤션: 이모지 금지).
            let attr = NSMutableAttributedString(
                string: "●",
                attributes: [.foregroundColor: NSColor.systemRed,
                             .font: NSFont.systemFont(ofSize: UI.dotSize),
                             .baselineOffset: UI.dotBaselineOffset])
            attr.append(NSAttributedString(string: "  \(title)",
                                           attributes: [.font: NSFont.menuFont(ofSize: 0)]))
            pendingItem.attributedTitle = attr
            menu.addItem(pendingItem)
        }

        if billingController?.isConfigured == true &&
            (isPurchaseInProgress || isCheckingPurchaseStatus || isRestoringPurchase) {
            let premiumItem = NSMenuItem(title: String(localized: "Characters…"),
                                         action: #selector(showPremiumSettings(_:)),
                                         keyEquivalent: "")
            premiumItem.target = self
            menu.addItem(premiumItem)
            menu.addItem(NSMenuItem.separator())
        }

        let settings = NSMenuItem(title: String(localized: "Settings…"),
                                  action: #selector(showSettingsWindow(_:)),
                                  keyEquivalent: ",")
        settings.keyEquivalentModifierMask = [.command]
        settings.target = self
        menu.addItem(settings)

        let quit = NSMenuItem(title: String(localized: "Quit DiskOUT"),
                              action: #selector(NSApplication.terminate(_:)),
                              keyEquivalent: "q")
        menu.addItem(quit)

        let elapsed = Date().timeIntervalSince(started)
        log.info("menuWillOpen: built in \(String(format: "%.3f", elapsed), privacy: .public)s drives=\(drives.count, privacy: .public) unmounted=\(unmounted.count, privacy: .public) refreshing=\(isRefreshing, privacy: .public)")
    }

    @objc private func showSettingsWindow(_ sender: Any?) {
        dismissCharacterAnnouncement()
        reconcileCharacterTrial()
        if MonthlyArtworkStore.shared.availablePacks.contains(where: { $0.saleWindow?.phase(at: Date()) == .onSale }) {
            billingController?.refresh()
        }
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(onHotkeyChanged: { [weak self] in
                self?.installHotkey()
            }, onClosed: { [weak self] in
                // 창 닫히면 controller 해제 — 다음번 ⌘, 시 fresh state 로 다시 띄움.
                self?.settingsWindowController = nil
            }, onCheckForUpdates: { [weak self] in
                // About 페인의 "업데이트 확인…" — 메뉴 항목과 같은 경로 (userInitiated).
                self?.checkForUpdatesFromMenu(nil)
            }, updater: updaterController.updater, premiumState: { [weak self] in
                guard let self, let billing = self.billingController else {
                    return PremiumSettingsState(isConfigured: false,
                                                hasAccess: false,
                                                isPurchaseInProgress: false,
                                                isOpeningDetails: false,
                                                isCheckingStatus: false,
                                                isRestoring: false,
                                                canOpenDetails: false,
                                                hasRecoveryCode: false)
                }
                return PremiumSettingsState(isConfigured: billing.isConfigured,
                                            hasAccess: billing.hasPremiumAccess,
                                            isPurchaseInProgress: self.isPurchaseInProgress,
                                            isOpeningDetails: self.isOpeningPurchaseDetails,
                                            isCheckingStatus: self.isCheckingPurchaseStatus,
                                            isRestoring: self.isRestoringPurchase,
                                            canOpenDetails: billing.canOpenPurchaseDetails,
                                            hasRecoveryCode: billing.recoveryCode != nil,
                                            ownedPacks: billing.ownedCharacterPacks,
                                            purchasablePacks: Set(CharacterPack.allCases.filter { billing.canPurchase($0) }))
            }, premiumActions: PremiumSettingsActions(
                purchase: { [weak self] in self?.purchasePremiumStatusIcons(nil) },
                purchasePack: { [weak self] in self?.purchaseCharacterPack($0) },
                characterSelection: { [weak self] in self?.characterSelection ?? CharacterSelection() },
                applyCharacterSelection: { [weak self] in self?.saveCharacterSelection($0) },
                effectiveCharacterSelection: { [weak self] in
                    guard let self else { return CharacterSelection() }
                    return self.characterPromotionStore.effectiveSelection(saved: self.characterSelection,
                        owned: self.billingController?.ownedCharacterPacks ?? [])
                },
                characterTrialStatus: { [weak self] pack in
                    guard let self else { return .unavailable }
                    // Trial eligibility consults only this pack. Monthly trials use the local calendar.
                    let canBuy = pack.saleWindow == nil && self.billingController?.canPurchase(pack) == true
                    return self.characterPromotionStore.status(for: pack,
                        owned: self.billingController?.ownedCharacterPacks ?? [], purchasable: canBuy ? [pack] : [])
                },
                startCharacterTrial: { [weak self] in self?.startCharacterTrial($0) },
                endCharacterTrial: { [weak self] in self?.endCharacterTrial() },
                characterAnnouncementsEnabled: { [weak self] in self?.characterPromotionStore.announcementsEnabled ?? true },
                setCharacterAnnouncementsEnabled: { [weak self] in self?.setCharacterAnnouncementsEnabled($0) },
                stopPurchaseCheck: { [weak self] in self?.stopPremiumPurchaseCheck(nil) },
                viewDetails: { [weak self] in self?.viewPremiumPurchaseDetails(nil) },
                copyRecoveryCode: { [weak self] in self?.copyPremiumRecoveryCode(nil) },
                checkStatus: { [weak self] in self?.checkPremiumPurchaseStatus(nil) },
                restore: { [weak self] in self?.restorePremiumPurchase(nil) }
            ))
        }
        settingsWindowController?.show()
    }

    @objc private func showDiskSettings(_ sender: Any?) {
        showSettingsWindow(sender)
        settingsWindowController?.showDiskPane()
    }

    @objc private func showPremiumSettings(_ sender: Any?) {
        showSettingsWindow(sender)
        settingsWindowController?.showPremiumPane()
    }

    /// 환경설정의 언어 드롭다운에서 호출 — 새 언어는 다음 launch 의 main.swift 에서 적용된다.
    /// 새 인스턴스가 applicationDidFinishLaunching 까지 도달했다는 token 응답을 확인한 뒤 종료한다.
    /// open 실패/non-zero/timeout 에서는 현재 앱을 유지하고 사용자가 즉시 재시도할 수 있게 한다.
    func relaunchApplicationForLanguageChange() {
        guard languagePredecessorObserver == nil, !isTerminating else { return }
        let token = UUID().uuidString
        guard languageRelaunchAttempt.begin(token: token) else {
            log.notice("Language relaunch already in progress")
            return
        }
        acceptedLanguageRelaunchToken = nil

        let bundleURL = Bundle.main.bundleURL
        log.notice("Relaunching for language change: \(bundleURL.path, privacy: .public) token=\(token, privacy: .public)")

        languageRelaunchReadyObserver = DistributedNotificationCenter.default().addObserver(
            forName: AppLanguageRelaunch.readyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let readyToken = notification.userInfo?["token"] as? String else { return }
            self?.completeLanguageRelaunchIfCurrent(token: readyToken)
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = false
        configuration.arguments = AppLanguageRelaunch.arguments(token: token)
        NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration) { [weak self] application, error in
            DispatchQueue.main.async {
                self?.handleLanguageRelaunchOpenCompletion(application: application,
                                                           error: error,
                                                           token: token)
            }
        }

        let timeout = DispatchWorkItem { [weak self] in
            self?.failLanguageRelaunchIfCurrent(token: token, reason: "ready timeout")
        }
        languageRelaunchTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + AppLanguageRelaunch.readyTimeout, execute: timeout)
    }

    private func handleLanguageRelaunchOpenCompletion(application: NSRunningApplication?,
                                                       error: Error?,
                                                       token: String) {
        // ready가 open completion보다 먼저 도착해 이미 성공 처리된 경우 새 앱을 보존한다.
        if acceptedLanguageRelaunchToken == token { return }

        // timeout/실패/새 retry 뒤 늦게 뜬 이전 인스턴스는 즉시 정리해 영구 중복을 막는다.
        guard languageRelaunchAttempt.isCurrent(token: token) else {
            terminateLanguageRelaunchCandidate(application)
            return
        }
        languageRelaunchCandidate = application
        guard error == nil, application != nil else {
            failLanguageRelaunchIfCurrent(token: token,
                                          reason: error?.localizedDescription ?? "no running application")
            return
        }
    }

    private func completeLanguageRelaunchIfCurrent(token: String) {
        // A stalled main queue may deliver a stale ready signal before its queued timeout.
        guard languageRelaunchAttempt.canAcceptReady(token: token) else { return }
        guard languageRelaunchAttempt.finishIfCurrent(token: token) else { return }
        log.notice("Language relaunch acknowledged: \(token, privacy: .public)")
        acceptedLanguageRelaunchToken = token
        clearLanguageRelaunchAttempt(terminateCandidate: false)
        NSApp.terminate(nil)
    }

    private func failLanguageRelaunchIfCurrent(token: String, reason: String) {
        guard languageRelaunchAttempt.finishIfCurrent(token: token) else { return }
        log.error("Language relaunch failed; current app remains active: \(reason, privacy: .public)")
        clearLanguageRelaunchAttempt(terminateCandidate: true)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Couldn’t restart DiskOUT")
        alert.informativeText = String(localized: "DiskOUT is still running. Try again, or restart it later.")
        alert.addButton(withTitle: String(localized: "Restart Now"))
        alert.addButton(withTitle: String(localized: "Later"))
        if alert.runModal() == .alertFirstButtonReturn {
            DispatchQueue.main.async { [weak self] in
                self?.relaunchApplicationForLanguageChange()
            }
        }
    }

    private func clearLanguageRelaunchAttempt(terminateCandidate: Bool) {
        languageRelaunchTimeoutWorkItem?.cancel()
        languageRelaunchTimeoutWorkItem = nil
        if terminateCandidate {
            terminateLanguageRelaunchCandidate(languageRelaunchCandidate)
        }
        languageRelaunchCandidate = nil
        if let observer = languageRelaunchReadyObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        languageRelaunchReadyObserver = nil
        languageRelaunchAttempt.clear()
    }

    private func terminateLanguageRelaunchCandidate(_ application: NSRunningApplication?) {
        guard let application, !application.isTerminated else { return }
        if !application.terminate() {
            application.forceTerminate()
        }
    }

    /// 권한 온보딩 창 표시 (첫 실행 시 자동, 메뉴 권한 경고행에서 수동). 비차단.
    private func showOnboardingWindow() {
        log.notice("onboarding: showOnboardingWindow() called")
        if onboardingWindowController == nil {
            onboardingWindowController = OnboardingWindowController(
                onClosed: { [weak self] in self?.onboardingWindowController = nil }
            )
        }
        onboardingWindowController?.show()
    }

    @objc private func openPermissionsFromMenu() {
        showOnboardingWindow()
    }

    /// Time Machine 디스크 처음 등장 시 자동으로 ExcludedVolumes 에 등록 + 1회 알림.
    /// 자동 보호는 제외 목록과 별개로 적용한다.
    private func autoExcludeNewTimeMachineDisk(_ drive: ExternalDrive) {
        guard let uuid = drive.volumeUUID else { return }
        if TimeMachineNotified.wasNotified(uuid) { return }
        ExcludedVolumes.add(uuid)
        TimeMachineNotified.markNotified(uuid)
        log.notice("Auto-excluded Time Machine disk: \(drive.name, privacy: .public) uuid=\(uuid, privacy: .public)")
        notify(title: String(localized: "Time Machine drive protected"),
               body: String(localized: "DiskOUT protects the Time Machine drive “\(drive.name)” from automatic ejection. You can eject it manually from the menu."),
               archived: true)
    }

    // MARK: - Status Icon Feedback (단축키/추출 시각 피드백)

    /// 아이콘 변경 직전 호출 — 0.15s 페이드 전환으로 상태 교체가 덜컥거리지 않게.
    /// 시스템 "동작 줄이기(Reduce Motion)" 설정 시 즉시 전환.
    private func crossfadeIconChange(_ button: NSStatusBarButton) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.15
        button.wantsLayer = true
        button.layer?.add(fade, forKey: "iconFade")
    }

    /// 메뉴바 아이콘 잠시 다른 심볼로 변경 후 원복 (회전화살표 등 임시 표시용).
    /// 지연 reset 이 그 사이 표시된 결과 아이콘 (setPersistentIcon) 을 덮어쓰지 않도록
    /// generation 토큰으로 보호. 빠른 추출에서 결과 ✓ 가 사라지던 race 방지.
    private func flashIcon(symbol: String, duration: TimeInterval = 0.4) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let button = self.statusItem.button else { return }
            guard let newImg = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else {
                log.error("flashIcon: symbol '\(symbol, privacy: .public)' not found")
                return
            }
            newImg.isTemplate = true
            self.isTransientStatusIconVisible = true
            self.crossfadeIconChange(button)
            button.title = ""        // 숫자 title 제거 — 심볼만 표시
            button.image = newImg
            self.iconFlashGeneration += 1
            let myGen = self.iconFlashGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
                guard let self = self else { return }
                // 그 사이 다른 flashIcon / setPersistentIcon / resetIcon 호출되었으면 skip.
                guard self.iconFlashGeneration == myGen else { return }
                self.isTransientStatusIconVisible = false
                self.applyCountTitle()
            }
        }
    }

    /// 메뉴바 아이콘을 결과 심볼로 변경.
    /// 추출 결과 표시용 — sleep 중 추출 후 wake 했을 때 사용자가 결과 확인 가능.
    /// lastResultSymbol 에도 저장 — wake 시 macOS 가 view redraw 하면서 reset 되는 것 복원용.
    /// 성공은 2초 뒤 현재 드라이브 개수로 복귀하고, 실패 계열은 기존처럼 최대 5분 또는
    /// 메뉴를 열 때까지 유지한다.
    private func setPersistentIcon(symbol: String) {
        lastResultSymbol = symbol
        log.info("setPersistentIcon: \(symbol, privacy: .public)")
        DispatchQueue.main.async { [weak self] in
            guard let self = self, let button = self.statusItem.button else { return }
            guard let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) else {
                log.error("setPersistentIcon: symbol '\(symbol, privacy: .public)' not found")
                return
            }
            img.isTemplate = true
            self.isTransientStatusIconVisible = false
            self.crossfadeIconChange(button)
            button.title = ""        // 숫자 title 제거 — 결과 심볼만 표시
            button.image = img
            self.updateStatusButtonAccessibility(
                value: Self.accessibilityValue(forResultSymbol: symbol),
                announceChange: true
            )
            self.iconFlashGeneration += 1   // 진행중인 flashIcon reset 무효화
            let myGen = self.iconFlashGeneration
            let resetDelay = StatusIconFeedbackPolicy.resetDelay(for: symbol)
            DispatchQueue.main.asyncAfter(deadline: .now() + resetDelay) { [weak self] in
                guard let self = self, self.iconFlashGeneration == myGen else { return }
                self.resetIcon()
            }
        }
    }

    /// 메뉴바를 현재 마운트 개수(숫자)로 reset. lastResultSymbol 도 clear.
    private func resetIcon() {
        lastResultSymbol = nil
        isTransientStatusIconVisible = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isTransientStatusIconVisible = false
            self.applyCountTitle()
            self.iconFlashGeneration += 1   // 진행중인 flashIcon reset 무효화
        }
    }

    // MARK: - Mounted Drive Count

    /// 메뉴바 정체성 글리프 — 앱의 "얼굴". 숫자 왼쪽에 항상 표시해 어느 앱의 카운트인지 알 수 있게 한다.
    /// 커스텀 아이콘으로 교체할 일이 생기면 이 함수만 바꾸면 된다 (호출부는 그대로).
    private static func statusGlyph() -> NSImage? {
        let image = NSImage(systemSymbolName: "eject.fill", accessibilityDescription: "DiskOUT")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        image?.isTemplate = true
        return image
    }

    /// 결과 심볼과 VoiceOver 문구의 단일 매핑. wake 후 결과 아이콘 복원도
    /// `setPersistentIcon` 을 다시 통과하므로 시각 상태와 접근성 상태가 함께 복구된다.
    private static func accessibilityValue(forResultSymbol symbol: String) -> String {
        switch symbol {
        case "checkmark.circle.fill":       return String(localized: "Disk operation completed")
        case "xmark.circle.fill":           return String(localized: "Eject failed")
        case "exclamationmark.circle.fill": return String(localized: "Some drives didn't eject")
        case "questionmark.circle.fill":    return String(localized: "No drives to eject")
        default:                             return "DiskOUT"
        }
    }

    /// 메뉴바 버튼의 시각적 상태를 VoiceOver 속성에도 반영한다.
    /// 완료 결과만 즉시 알리고, 자주 바뀌는 I/O 상태는 포커스 시 읽히게만 해 음성 알림 폭주를 막는다.
    private func updateStatusButtonAccessibility(value: String, announceChange: Bool = false) {
        guard let button = statusItem.button else { return }
        let previousValue = button.accessibilityValue() as? String
        button.setAccessibilityLabel("DiskOUT")
        button.setAccessibilityValue(value)
        button.setAccessibilityHelp(String(localized: "Click to open the DiskOUT menu."))
        if announceChange && previousValue != value {
            NSAccessibility.post(element: button, notification: .valueChanged)
        }
    }

    /// 무료 숫자/기본 셋과 보유 팩의 개수 매핑을 적용한다.
    /// `button.image`에 캐릭터, `button.attributedTitle`에 정확한 실제 개수를 표시한다.
    /// 범위를 벗어나거나 자산이 없으면 기존 추출 글리프를 사용한다.
    ///
    /// 색점(●)은 한 번에 하나만 — 읽기/쓰기 활동(systemBlue)이 미설치 업데이트(systemRed)보다
    /// 우선. 업데이트는 메뉴 안 "Update to …" 항목으로도 보이므로 메뉴바에서는 양보한다.
    /// (둘을 같이 붙이면 "2●●" — 점 두 개가 나란히 떠 시각 소음.)
    ///
    /// 반드시 main thread 에서 호출.
    private func applyCountTitle() {
        guard let button = statusItem.button,
              lastResultSymbol == nil,
              !isTransientStatusIconVisible else { return }
        crossfadeIconChange(button)

        let visual = currentCharacterVisual
        statusCharacterAnimator.configure(visual: visual, state: currentCharacterMotion)
        button.image = statusCharacterAnimator.currentImage() ?? Self.statusGlyph()
        button.imagePosition = .imageLeading
        button.imageScaling = .scaleProportionallyDown
        let countFontSize = visual == .numbers ? NSFont.menuBarFont(ofSize: 0).pointSize : UI.statusCountSize
        let countStr = visual == .numbers && mountedDriveCount == 0 ? "" : String(mountedDriveCount)

        let attr = NSMutableAttributedString(
            string: countStr,
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: countFontSize, weight: .regular)]
        )
        if isDiskActive {
            attr.append(activityDot(color: .systemBlue))
        } else if pendingUpdate != nil {
            attr.append(activityDot(color: .systemRed))
        }
        button.attributedTitle = attr
        let activity = activityTooltip(writing: !writingPhysicalBSDs.isEmpty,
                                       reading: !readingPhysicalBSDs.isEmpty)
        button.toolTip = activity

        let driveState = mountedDriveCount > 0
            ? "\(String(localized: "External Drives")): \(mountedDriveCount)"
            : String(localized: "No external drives connected.")
        let accessibleState: String
        if let activity {
            accessibleState = "\(driveState). \(activity)"
        } else if let pendingUpdate {
            accessibleState = "\(driveState). \(String(localized: "Update to \(pendingUpdate.displayVersionString)…"))"
        } else {
            accessibleState = driveState
        }
        updateStatusButtonAccessibility(value: accessibleState)
    }

    /// 마운트된 외장 "디바이스" 개수 — 물리 디스크(whole-disk BSD) 단위 집계.
    /// 한 디스크에 파티션이 여러 개 마운트돼 있어도 1개로 카운트.
    /// RAID/합성(APFS) 볼륨은 합성 컨테이너의 whole-disk 로 잡혀 자연스럽게 1개.
    /// statfs 가 전부 실패하는 비정상 케이스에선 volume 수로 폴백.
    private static func mountedExternalDeviceCount(drives: [ExternalDrive]) -> Int {
        let devices = Set(drives.compactMap { drive in
            if let volume = drive.menuVolume { return BSDName.wholeDisk(from: volume.bsd) }
            return drive.wholeDiskBSDName
        })
        return devices.isEmpty ? drives.count : devices.count
    }

    /// 외장 디바이스 개수를 갱신하고 메뉴바 아이콘에 반영. 반드시 main thread 에서 호출.
    /// 결과 아이콘 (setPersistentIcon) 표시 중이면 count 만 저장 — resetIcon 시점에 최신값 반영.
    private func updateMountedDriveCount(_ count: Int) {
        let changed = count != mountedDriveCount
        mountedDriveCount = count
        // I/O 모니터는 외장이 있을 때만 폴링 (배터리 절약). 0 이면 중단 + 쓰기 표시 clear.
        if count > 0 {
            DiskIOMonitor.shared.start()
        } else {
            DiskIOMonitor.shared.stop()
            writingPhysicalBSDs = []
            readingPhysicalBSDs = []
        }
        guard lastResultSymbol == nil, !isTransientStatusIconVisible else {
            if changed {
                log.info("drive count → \(count, privacy: .public) (deferred — status feedback icon showing)")
            }
            return
        }
        applyCountTitle()
        iconFlashGeneration += 1   // 진행중인 flashIcon 지연 reset 무효화
        if changed {
            log.info("drive count → \(count, privacy: .public), menu bar title updated")
        }
    }

    /// `DiskIOMonitor` 콜백 — 쓰는 중/읽는 중 물리 디스크 집합 변화 시 메뉴바 표시 갱신. main thread.
    /// 결과 심볼(↻/✓/✗) 표시 중에는 title 을 건드리지 않음 — resetIcon 시 최신 상태 반영.
    private func setDiskActivity(writing: Set<String>, reading: Set<String>) {
        guard writingPhysicalBSDs != writing || readingPhysicalBSDs != reading else { return }
        writingPhysicalBSDs = writing
        readingPhysicalBSDs = reading
        for drive in openMenuDrives {
            guard let volume = drive.menuVolume, DAInventory.shared.isCurrentMenuVolume(volume) else { continue }
            updateMenuRow(drive)
        }
        if lastResultSymbol == nil, !isTransientStatusIconVisible {
            applyCountTitle()
        }
        log.debug("disk activity → writing=\(writing.sorted(), privacy: .public) reading=\(reading.sorted(), privacy: .public)")
    }

    /// 백그라운드에서 마운트 개수를 다시 계산해 메뉴바 숫자에 반영.
    /// 데이터 소스: DA 인벤토리(in-process, 항상 최신) 우선 — DA 콜백 직후 호출되므로
    /// 변경분이 이미 반영돼 있다. DA 미준비(cold start)면 캐시(diskutil 폴백)로.
    private func refreshMountedDriveCountIcon(expectedToken: Int) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let drives: [ExternalDrive]
            let inventoryRevision: UInt64?
            if let snap = DAInventory.shared.snapshot(displayOnly: true) {
                drives = snap.drives
                inventoryRevision = snap.revision
            } else {
                drives = DiskMenuSnapshotCache.current().drives
                inventoryRevision = nil
            }
            let count = AppDelegate.mountedExternalDeviceCount(drives: drives)

            // 블루닷은 현재 마운트된 볼륨을 backing 하는 물리 디스크에만 적용한다.
            // APFS synthesized volume과 RAID도 기존 parent-walk 매핑을 재사용한다.
            // 하나라도 매핑이 불확실하면 nil로 전달해 기존 IORegistry 감지 동작을 보존한다.
            let resolutions: [Set<String>?] = drives.map { drive in
                let resolution = drive.menuVolume.map { Self.physicalWholeDiskResolution(bsd: $0.bsd) }
                    ?? self.physicalWholeDiskResolution(forVolumeURL: drive.url)
                return resolution.isComplete ? resolution.disks : nil
            }
            // DA가 아직 ready가 아닌 fallback snapshot은 revision 검증이 불가능하므로
            // restrictive filter를 적용하지 않는다. count 표시는 기존 fallback 결과를 유지한다.
            let mountedPhysicalBSDs = inventoryRevision == nil
                ? nil
                : MountedPhysicalDiskFilterPolicy.aggregate(resolutions)

            DispatchQueue.main.async {
                guard self.countIconRefreshToken == expectedToken else { return }
                if let inventoryRevision,
                   !DAInventory.shared.isCurrentSnapshotRevision(inventoryRevision) {
                    self.scheduleMountedDriveCountRefresh(after: 0)
                    return
                }
                DiskIOMonitor.shared.updateMountedPhysicalDisks(
                    mountedPhysicalBSDs,
                    inventoryRevision: inventoryRevision
                )
                self.updateMountedDriveCount(count)
                // Start monitoring even if a backup drive is still reading markers.
                // Cold-start fallback drives already include the result.
                for drive in drives {
                    if inventoryRevision != nil { self.refreshBackupStatus(drive) }
                    else if drive.isTimeMachine { self.autoExcludeNewTimeMachineDisk(drive) }
                }
            }
        }
    }

    /// 메뉴바 숫자 refresh 를 debounce 후 실행.
    /// 트리거: DA 인벤토리 변경(주 경로), NSWorkspace mount/unmount 노티, launch, wake.
    /// RAID 조립·다중 파티션 등으로 변경 이벤트가 연쇄 발생 → 마지막 이벤트 기준 1회로 합침.
    private func scheduleMountedDriveCountRefresh(after delay: TimeInterval = 0.3) {
        countIconRefreshToken += 1
        let myToken = countIconRefreshToken
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.countIconRefreshToken == myToken else { return }
            self.refreshMountedDriveCountIcon(expectedToken: myToken)
        }
    }

    // MARK: - Eject Actions

    /// 메뉴에서 호출되는 wrapper. caller = "menu".
    @objc func ejectAllAction(_ sender: Any?) {
        ejectAll(caller: "menu")
    }

    /// 추출 완료 후 시스템 sleep 진입. 실패가 있으면 sleep 은 시작하지 않는다.
    @objc func ejectAndSleepAction(_ sender: Any?) {
        ejectAndSleep(caller: "menu")
    }

    /// 쓰는 중 디스크를 **수동** 추출할 때 확인 — force fallback(기본 ON)이 복사를 끊어 파일을
    /// 손상시키는 사고 방지. 사용자가 "그래도 추출"을 택하면 true. main thread 전용.
    ///
    /// **사용자 명시 경로 전용**: 메뉴 추출과 "추출하고 잠자기"는 확인할 사람이 있으므로 사용한다.
    /// 자동 lid-close는 확인 없이 정책상 busy force를 허용하고 idle/display는 force하지 않는다.
    private func confirmEjectWhileWriting(title: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = String(localized: "Ejecting can interrupt a copy. Finish or stop it first, or try a normal eject without forcing.")
        let ejectButton = alert.addButton(withTitle: String(localized: "Try Normal Eject"))
        let cancelButton = alert.addButton(withTitle: String(localized: "Cancel"))
        // 위험 동작이 기본(Return) 버튼이 되지 않게 — Cancel 을 기본/강조로.
        ejectButton.keyEquivalent = ""
        cancelButton.keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func autoEjectPauseItem() -> NSMenuItem {
        let end = AutoEjectPause.deadline()
        let title: String
        if let end {
            let time = DateFormatter.localizedString(from: end, dateStyle: .none, timeStyle: .short)
            title = String(localized: "Auto-Eject Paused Until \(time)")
        } else {
            title = String(localized: "Pause Auto-Eject")
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let options = NSMenu(title: title)
        if end != nil {
            let resume = NSMenuItem(title: String(localized: "Resume Auto-Eject"),
                                    action: #selector(changeAutoEjectPause(_:)), keyEquivalent: "")
            resume.target = self
            options.addItem(resume)
            options.addItem(.separator())
        }
        for duration in AutoEjectPause.Duration.allCases {
            let option = NSMenuItem(title: duration.title, action: #selector(changeAutoEjectPause(_:)), keyEquivalent: "")
            option.target = self
            option.tag = duration.rawValue
            options.addItem(option)
        }
        item.submenu = options
        return item
    }

    @objc private func changeAutoEjectPause(_ sender: NSMenuItem) {
        let duration = AutoEjectPause.Duration(rawValue: sender.tag)
        AutoEjectPause.set(duration)
        if duration != nil { lidReconnectCoordinator.cancelPending() }
    }

    /// A read-only inspection never enters the eject/quit path. Replacing or closing the
    /// window invalidates an outstanding result, including a result for a reused mount path.
    @objc private func inspectDriveApps(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? DriveMenuItemPayload,
              payload.identity != nil else { return }
        inspectionWindow?.close()
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: UI.inspectionSize),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.contentMinSize = UI.inspectionMinimumSize
        window.title = String(localized: "Apps Using Drives") + " — " + sender.title
        let scroll = NSTextView.scrollableTextView()
        guard let text = scroll.documentView as? NSTextView else { return }
        text.isEditable = false
        text.isSelectable = true
        text.font = .systemFont(ofSize: UI.bodySize)
        text.textContainerInset = NSSize(width: UI.spacing, height: UI.spacing)
        let refresh = NSButton(title: String(localized: "Refresh"), target: self,
                               action: #selector(refreshDriveApps(_:)))
        refresh.keyEquivalent = "r"
        refresh.keyEquivalentModifierMask = .command
        let view = NSView()
        window.contentView = view
        for child in [scroll, refresh] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            refresh.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: UI.rowSpacing),
            refresh.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -UI.spacing),
            refresh.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -UI.rowSpacing)
        ])
        window.center()
        inspectionWindow = window
        inspectionTarget = payload
        inspectionText = text
        inspectionRefresh = refresh
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        refreshDriveApps(refresh)
    }

    @objc private func refreshDriveApps(_ sender: NSButton) {
        guard sender === inspectionRefresh, sender.isEnabled, let window = inspectionWindow,
              let payload = inspectionTarget, let expected = payload.identity, let text = inspectionText else { return }
        let path = payload.url.path
        sender.isEnabled = false
        text.string = String(localized: "Checking open files…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak window, weak sender] in
            guard let self else { return }
            let report = expected.matches(self.capturedManualIdentity(at: path))
                ? LsofInspector.report(volumePath: path) : nil
            let stillCurrent = report != nil && expected.matches(self.capturedManualIdentity(at: path))
            DispatchQueue.main.async { [weak window, weak sender] in
                guard let window, window === self.inspectionWindow, window.isVisible,
                      let sender, sender === self.inspectionRefresh else { return }
                if let report, stillCurrent {
                    text.string = report
                    sender.isEnabled = true
                } else {
                    text.string = String(localized: "The original disk is no longer available. Choose the disk from the menu.")
                }
                text.scrollRangeToVisible(NSRange(location: 0, length: 0))
            }
        }
    }

    @objc private func openDriveMenuItem(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? DriveMenuItemPayload else { return }
        performDriveMenuAction(.openInFinder, payload: payload)
    }

    /// Call from a worker, even for URL resolution. Only deliver the result on main.
    private static func openDriveInFinder(_ url: URL, completion: @escaping (Bool) -> Void) {
        NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { app, error in
            let opened = app != nil && error == nil
            DispatchQueue.main.async { completion(opened) }
        }
    }

    private func performDriveMenuAction(_ action: DriveMenuAction, payload: DriveMenuItemPayload) {
        let url = payload.url
        let name = payload.displayName
        let expected = payload.identity
        DriveMenuActionExecutor.perform(
            action: action,
            openInFinder: { [weak self] completion in
                DispatchQueue.global(qos: .userInitiated).async {
                    guard let expected,
                          expected.matches(self?.capturedManualIdentity(at: url.path)) else {
                        DispatchQueue.main.async { completion(false) }
                        return
                    }
                    Self.openDriveInFinder(url) { opened in
                        if opened { log.info("OPENINFINDER done: \(name, privacy: .public) at \(url.path, privacy: .public)") }
                        completion(opened)
                    }
                }
            },
            eject: { [weak self] in
                self?.startManualEject(url: url, name: name, expected: expected)
            },
            notifyOpenFailure: { [weak self] in
                guard let self else { return }
                log.notice("OPENINFINDER failed: \(name, privacy: .public) at \(url.path, privacy: .public)")
                self.notify(title: String(localized: "Couldn't open \(name) in Finder"),
                            body: localizedOperationFailure(),
                            archived: true,
                            kind: .failure)
            }
        )
    }

    private func capturedManualIdentity(at path: String) -> ManualDiskIdentity? {
        guard let identity = DAInventory.shared.sleepIdentity(at: path) else { return nil }
        guard DAInventory.shared.isCurrentPhysicalGeneration(SleepRemountTarget(
            wholeDiskBSD: identity.wholeDiskBSD, physicalGeneration: identity.generation,
            mediaRegistryEntryID: identity.mediaRegistryEntryID)) else { return nil }
        return manualIdentity(identity)
    }

    private func setManualOperationStatus(_ title: String?, detail: String? = nil) {
        manualOperationTitle = title
        manualOperationDetail = detail
        manualOperationMenuItem?.title = title ?? ""
        manualOperationMenuItem?.toolTip = detail
        manualOperationMenuItem?.isHidden = title == nil
    }

    private func presentManualDiskResult(_ summary: ManualDiskResultLedger.Summary) {
        let detail = summary.entries.map { "\($0.name): \($0.outcome.title)" }.joined(separator: "\n")
        setManualOperationStatus(summary.title, detail: detail)
        if summary.entries.allSatisfy({ $0.outcome == .canceled }) { return }
        let symbol = !summary.pending.isEmpty ? "ellipsis.circle.fill"
            : (summary.entries.allSatisfy { $0.outcome.succeeded } ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
        setPersistentIcon(symbol: symbol)
    }

    private func beginManualDiskCommand(title: String, batchScope: ManualBatchScope? = nil,
                                        requestsSleep: Bool = false) -> ManualDiskCommandContext? {
        precondition(Thread.isMainThread)
        automaticRemountCommandGate.lock()
        manualEjectAndSleepLock.lock()
        let manualSleepBusy = manualEjectAndSleepCommandInFlight || armedManualEjectAndSleep != nil
            || manualEjectAndSleepPolicy.hasUnresolvedPendingRequest
        manualEjectAndSleepLock.unlock()
        autoEjectStateLock.lock()
        let automaticBusy = sleepEpisodeCoordinator.systemSleepAwaitingWake
            || sleepEpisodeCoordinator.hasRemountWork
        autoEjectStateLock.unlock()
        let token: UUID? = !manualSleepBusy && !automaticBusy
            && sleepUnmountActivityTracker.activeCount == 0 && currentSleepEjectTask() == nil
            && !DAInventory.shared.hasPendingMounts
            ? manualDiskCommands.reserve() : nil
        automaticRemountCommandGate.unlock()
        guard let token else {
            notify(title: String(localized: "A disk operation is still in progress"),
                   body: String(localized: "Wait for the current operation to finish, then try again."), kind: .info)
            return nil
        }
        lastManualCommandID = token
        lastEjectAllResults = nil
        setManualOperationStatus(title)
        let results = ManualDiskResultLedger(batchScope: batchScope, requestsSleep: requestsSleep) { [weak self] ledger in
            DispatchQueue.main.async {
                guard let self, self.lastManualCommandID == token else { return }
                let summary = ledger.summary
                // Individual disks can finish before the final pre-sleep inventory check.
                if summary.entries.allSatisfy({ $0.outcome.succeeded }) {
                    self.manualEjectAndSleepLock.lock()
                    let checkingSleep = self.manualEjectAndSleepCommandInFlight
                    self.manualEjectAndSleepLock.unlock()
                    if checkingSleep { return }
                }
                self.presentManualDiskResult(summary)
                self.offerManualRecoveryIfReady(for: token, results: ledger)
            }
        }
        recoveryResults = batchScope == nil ? results : nil
        return ManualDiskCommandContext(token: token, results: results)
    }

    private func finishManualDiskCommand(_ context: ManualDiskCommandContext) {
        sleepUnmountActivityTracker.whenIdle { [weak self] in
            guard let self else { return }
            self.manualDiskCommands.release(context.token)
            DispatchQueue.main.async {
                if self.lastManualCommandID == context.token, context.results.snapshot.isEmpty {
                    self.setManualOperationStatus(nil)
                }
                self.offerManualRecoveryIfReady(for: context.token, results: context.results)
                self.requestAutomaticRemount(trigger: "manualCommandFinished")
                self.scheduleLidReconnectDrainIfNeeded()
            }
        }
    }

    private struct ManualRecoveryItem {
        let results: ManualDiskResultLedger
        let targets: [ManualEjectRetryTarget]
        let resumesSleep: Bool
        var names: String { targets.map(\.name).joined(separator: ", ") }
    }

    private struct SleepRetry {
        let targets: [ManualEjectRetryTarget]
        let forceIfBusy: Bool
    }

    private func recoveryItems(for results: ManualDiskResultLedger) -> [ManualRecoveryItem] {
        let busy = results.sleepRecoveryTargets
        if !busy.isEmpty {
            return [ManualRecoveryItem(results: results, targets: busy, resumesSleep: true)]
        }
        return results.recoveryTargets.map {
            ManualRecoveryItem(results: results, targets: [$0], resumesSleep: false)
        }
    }

    @objc private func resolveFailedEjectFromMenu(_ sender: NSMenuItem) {
        guard let item = sender.representedObject as? ManualRecoveryItem else { return }
        resolveFailedEject(item)
    }

    private func offerManualRecoveryIfReady(for token: UUID, results: ManualDiskResultLedger) {
        guard lastManualCommandID == token, offeredRecoveryID != token,
              results === recoveryResults, !manualDiskCommands.isBusy else { return }
        let items = recoveryItems(for: results)
        guard items.count == 1, let item = items.first else { return }
        offeredRecoveryID = token
        resolveFailedEject(item)
    }

    private func canRecover(_ item: ManualRecoveryItem) -> Bool {
        guard recoveryResults === item.results, !manualDiskCommands.isBusy,
              recoveryItems(for: item.results).contains(where: {
                  $0.resumesSleep == item.resumesSleep && $0.targets == item.targets
              }), currentSleepEjectTask() == nil else { return false }
        autoEjectStateLock.lock()
        defer { autoEjectStateLock.unlock() }
        return !sleepEpisodeCoordinator.isLidClosed && !sleepEpisodeCoordinator.systemSleepAwaitingWake
            && !sleepEpisodeCoordinator.hasRemountWork && sleepEpisodeCoordinator.screenSaverGeneration == nil
    }

    private func currentRecoveryPaths(_ target: ManualEjectRetryTarget) -> [String]? {
        guard let snapshot = ejectInventory([target.path]),
              let selected = snapshot.volumes.first(where: { $0.drive.url.path == target.path && $0.isEjectTarget }),
              selected.identity.wholeDiskBSD == target.identity.wholeDiskBSD,
              selected.identity.generation == target.identity.generation,
              selected.identity.mediaRegistryEntryID == target.identity.mediaRegistryEntryID,
              target.matches(capturedManualIdentity(at: target.path), mountedVolumeBSDs: selected.identity.mountedVolumeBSDs)
        else { return nil }
        return snapshot.volumes.filter { $0.identity == selected.identity && $0.isEjectTarget }.map { $0.drive.url.path }
    }

    private func currentRecoveryPaths(_ targets: [ManualEjectRetryTarget]) -> [String]? {
        let groups = targets.compactMap { currentRecoveryPaths($0) }
        guard !targets.isEmpty, groups.count == targets.count else { return nil }
        return groups.flatMap { $0 }
    }

    private func resolveFailedEject(_ item: ManualRecoveryItem) {
        guard canRecover(item), inspectingRecoveryID == nil else { return }
        let lookup = UUID()
        inspectingRecoveryID = lookup
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let paths = self.currentRecoveryPaths(item.targets)
            let apps = self.quittableApps(from: LsofInspector.blockersForRecovery(paths ?? []))
            DispatchQueue.main.async {
                guard self.inspectingRecoveryID == lookup else { return }
                defer { self.inspectingRecoveryID = nil }
                guard self.canRecover(item) else { return }
                guard let target = item.targets.first, let paths,
                      item.targets.allSatisfy({ $0.identity.matches(self.capturedManualIdentity(at: $0.path)) }) else {
                    self.notify(title: String(localized: "Select the disk again"),
                                body: String(localized: "The original disk is no longer available. Choose the disk from the menu."), kind: .info)
                    return
                }
                let choices = ManualEjectRecoveryAction.choices(hasQuittableApps: !apps.isEmpty,
                                                               allowsForce: SettingsStore.manualForceEnabled)
                let names = item.resumesSleep ? item.names :
                    paths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
                let action = self.confirmRecovery(name: names, apps: apps, choices: choices, resumesSleep: item.resumesSleep)
                guard self.canRecover(item) else { return }
                guard action != .cancel else {
                    if item.resumesSleep {
                        let canceled = String(localized: "Sleep canceled")
                        let detail = item.results.summary.details.joined(separator: "\n")
                        self.setManualOperationStatus(canceled, detail: detail)
                        self.notify(title: canceled, body: detail, archived: true, kind: .failure)
                    }
                    return
                }
                let selectedApps = action == .quitAndRetry ? apps.compactMap(\.bundleIdentifier) : []
                if item.resumesSleep {
                    self.ejectAndSleep(caller: "recovery",
                        retry: SleepRetry(targets: item.targets, forceIfBusy: action == .force),
                        appsToQuit: selectedApps)
                    return
                }
                self.startManualEject(url: URL(fileURLWithPath: target.path), name: target.name, expected: target.identity,
                                      appsToQuit: selectedApps, recovery: target, forceRequested: action == .force)
            }
        }
    }

    private func confirmRecovery(name: String, apps: [NSRunningApplication],
                                 choices: [ManualEjectRecoveryAction], resumesSleep: Bool = false) -> ManualEjectRecoveryAction {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Couldn't eject \(name)")
        var lines: [String] = []
        if !apps.isEmpty {
            let appNames = apps.compactMap { $0.localizedName ?? $0.bundleIdentifier }.joined(separator: ", ")
            lines.append(String(localized: "Save your work before quitting \(appNames)."))
        } else {
            lines.append(String(localized: "Close any open files or stop the copy, then try again."))
        }
        if resumesSleep {
            lines.append(String(localized: "Your Mac will sleep only after all drives are ejected."))
        }
        if choices.contains(.force) {
            lines.append(String(localized: "Force eject affects the entire disk. It can interrupt a copy, lose unsaved changes or damage files."))
        }
        alert.informativeText = lines.joined(separator: "\n\n")
        for action in choices {
            switch action {
            case .cancel: alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\r"
            case .quitAndRetry: alert.addButton(withTitle: String(localized: "Quit apps and retry")).keyEquivalent = ""
            case .force:
                let button = alert.addButton(withTitle: resumesSleep
                    ? String(localized: "Force Eject and Sleep") : String(localized: "Force Eject"))
                button.keyEquivalent = ""
                button.hasDestructiveAction = true
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return choices.indices.contains(index) ? choices[index] : .cancel
    }

    /// The reservation starts before any write warning and survives late DA callbacks.
    private func startManualEject(url: URL, name: String, expected: ManualDiskIdentity?,
                                  appsToQuit: [String] = [], recovery: ManualEjectRetryTarget? = nil,
                                  forceRequested: Bool = false) {
        precondition(Thread.isMainThread)
        dismissCharacterAnnouncementForDiskAction()
        guard let context = beginManualDiskCommand(title: String(localized: "Ejecting…")) else { return }
        func notifyMissingTarget() {
            notify(title: String(localized: "Select the disk again"),
                   body: String(localized: "The original disk is no longer available. Choose the disk from the menu."), kind: .info)
        }
        func finishWithoutEject(_ outcome: ManualDiskOutcome) {
            context.results.record(key: url.path, name: name, outcome: outcome)
            if outcome == .absent { notifyMissingTarget() }
            finishManualDiskCommand(context)
        }
        guard let expected else { finishWithoutEject(.absent); return }
        guard !forceRequested || (recovery != nil && appsToQuit.isEmpty && SettingsStore.manualForceEnabled)
        else { finishWithoutEject(.canceled); return }

        // Resolve the selected disk on a worker. Only the most recent write sample
        // and the user's confirmation belong on the main thread.
        let worker = DispatchQueue.global(qos: .userInitiated)
        func validateTarget(checkWrites: Bool, then proceed: @escaping () -> Void) {
            worker.async {
                guard expected.matches(self.capturedManualIdentity(at: url.path)) else {
                    DispatchQueue.main.async { finishWithoutEject(.absent) }
                    return
                }
                guard checkWrites else { proceed(); return }
                let disks = self.physicalWholeDisks(forVolumeURL: url)
                DispatchQueue.main.async {
                    guard !self.isWritingVolume(disks) ||
                        self.confirmEjectWhileWriting(title: String(localized: "\"\(name)\" is being written to"))
                    else { finishWithoutEject(.canceled); return }
                    worker.async { proceed() }
                }
            }
        }
        validateTarget(checkWrites: !forceRequested && appsToQuit.isEmpty) {
            guard expected.matches(self.capturedManualIdentity(at: url.path)) else {
                DispatchQueue.main.async { finishWithoutEject(.absent) }
                return
            }
            let paths = recovery.flatMap { self.currentRecoveryPaths($0) }
            guard recovery == nil || paths != nil else {
                DispatchQueue.main.async { finishWithoutEject(.absent) }
                return
            }
            if !appsToQuit.isEmpty {
                // An old notification can outlive both the open file and the original process.
                let blockers = paths.map { LsofInspector.blockersForRecovery($0) }
                    ?? LsofInspector.inspect(volumePath: url.path).processes
                let apps = self.quittableApps(from: blockers).filter {
                    $0.bundleIdentifier.map(appsToQuit.contains) ?? false
                }
                if !apps.isEmpty, expected.matches(self.capturedManualIdentity(at: url.path)),
                   recovery.map({ self.currentRecoveryPaths($0) != nil }) ?? true {
                    LibraryAppHandler.terminate(apps: apps, timeout: 3)
                }
            }
            // Quitting an app can take seconds. Recheck writes and identity after that wait.
            validateTarget(checkWrites: !appsToQuit.isEmpty) {
                let outcome = self.manualWholeDiskUnmount(volumePath: url.path,
                    expectedIdentity: expected, manualResults: context.results,
                    manualRecovery: recovery.map { .init(target: $0, forceIfBusy: forceRequested) })
                if outcome != .pending {
                    context.results.record(key: url.path, name: name, outcome: outcome)
                }
                DiskMenuSnapshotCache.invalidate()
                DispatchQueue.main.async {
                    let latest = context.results.snapshot.first?.outcome ?? outcome
                    self.setPersistentIcon(symbol: latest.succeeded ? "checkmark.circle.fill" :
                        (latest == .pending ? "ellipsis.circle.fill" : "exclamationmark.circle.fill"))
                    if latest == .absent {
                        notifyMissingTarget()
                    } else {
                        self.notify(title: latest.title, body: name,
                            archived: latest == .failed, kind: latest.succeeded ? .success : (latest == .failed ? .failure : .info))
                    }
                    self.finishManualDiskCommand(context)
                }
            }
        }
    }

    /// 모든 외장 드라이브 추출. caller 는 식별용 문자열.
    /// eject 결과(시도/실패/성공 비어있음 여부) → 영구표시 SF Symbol. ejectAll / ejectAndSleep 공용.
    /// 결과 심볼은 전부 `*.circle.fill` 패밀리로 통일 — 같은 자리에 octagon/triangle 이 섞여
    /// 나오면 매번 다른 어휘처럼 읽힌다 (색·기호로 구분, 형태는 동일).
    private static func ejectResultSymbol(attemptedEmpty: Bool, failureEmpty: Bool, successEmpty: Bool) -> String {
        if attemptedEmpty { return "questionmark.circle.fill" }  // 추출할 외장 없음
        if failureEmpty { return "checkmark.circle.fill" }       // 모두 성공
        if successEmpty { return "xmark.circle.fill" }           // 모두 실패
        return "exclamationmark.circle.fill"                     // 일부 성공/실패
    }

    @objc private func retryFailedEjections(_ sender: NSMenuItem) {
        guard let previous = sender.representedObject as? ManualDiskResultLedger,
              previous === lastEjectAllResults else { return }
        ejectAll(caller: "retryFailed", retrying: previous)
    }

    private func ejectAll(caller: String, scope: ManualBatchScope = .all,
                          retrying previous: ManualDiskResultLedger? = nil) {
        dismissCharacterAnnouncementForDiskAction()
        let retryTargets = previous?.failedEjectTargets
        guard retryTargets?.isEmpty != true else { return }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastEjectAt)
        if previous == nil && elapsed < 1.5 {
            log.info("EJECT(\(caller, privacy: .public)) DEBOUNCED — last fired \(String(format: "%.2f", elapsed), privacy: .public)s ago")
            flashIcon(symbol: "circle.dashed", duration: 0.3)
            return
        }
        guard let context = beginManualDiskCommand(title: String(localized: "Ejecting…"),
                                                   batchScope: previous?.batchScope ?? scope) else { return }
        // Only the original media are eligible. Check use per disk on the worker
        // after capturing the mounted siblings, before any request can be sent.
        let selected = retryTargets?.filter { $0.identity.matches(capturedManualIdentity(at: $0.path)) }
        lastEjectAllResults = context.results
        if let retryTargets, let selected {
            for missing in retryTargets where !selected.contains(missing) {
                context.results.record(key: missing.path, name: missing.name, outcome: .reselect)
            }
        }
        lastEjectAt = now
        log.info("EJECT(\(caller, privacy: .public)) START")

        // 이전 결과 아이콘 지우고 진행 표시 (회전 화살표 1초)
        flashIcon(symbol: "arrow.triangle.2.circlepath", duration: 1.0)

        let promotionActivity = characterPromotionDiskActivity
        promotionActivity.begin()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, promotionActivity] in
            defer { promotionActivity.end() }
            guard let self = self else { return }
            let result = self.ejectAllSilently(manualResults: context.results, retryTargets: selected)
            if context.results.snapshot.isEmpty, !result.failure.isEmpty {
                context.results.record(key: "preflight", name: String(localized: "External drives"), outcome: .failed)
            }
            log.info("EJECT(\(caller, privacy: .public)) DONE — attempted=\(result.attempted.count) success=\(result.success.count) failure=\(result.failure.count)")
            DispatchQueue.main.async { [weak self] in
                let summary = context.results.summary
                self?.notifyResult(summary, isRetry: selected != nil)
                self?.finishManualDiskCommand(context)
                if !summary.kept.isEmpty {
                    self?.presentManualDiskResult(summary)
                    return
                }
                if summary.pending.isEmpty && !summary.reselect.isEmpty {
                    self?.setPersistentIcon(symbol: "exclamationmark.circle.fill")
                    return
                }
                let symbol = summary.pending.isEmpty
                    ? AppDelegate.ejectResultSymbol(attemptedEmpty: summary.entries.isEmpty,
                                                    failureEmpty: summary.failed.isEmpty,
                                                    successEmpty: summary.succeeded.isEmpty)
                    : "ellipsis.circle.fill"
                self?.setPersistentIcon(symbol: symbol)
            }
        }
    }

    private func ejectAndSleep(caller: String, retry: SleepRetry? = nil, appsToQuit: [String] = []) {
        dismissCharacterAnnouncementForDiskAction()
        let now = Date()
        let elapsed = now.timeIntervalSince(lastEjectAt)
        if retry == nil && elapsed < 1.5 {
            log.info("EJECT_AND_SLEEP(\(caller, privacy: .public)) DEBOUNCED — last fired \(String(format: "%.2f", elapsed), privacy: .public)s ago")
            flashIcon(symbol: "circle.dashed", duration: 0.3)
            return
        }
        guard let context = beginManualDiskCommand(title: String(localized: "Ejecting…"), requestsSleep: true) else { return }
        guard reserveManualEjectAndSleepCommand() else {
            finishManualDiskCommand(context)
            log.notice("EJECT_AND_SLEEP(\(caller, privacy: .public)) rejected — prior request active or pending")
            notify(title: String(localized: "Eject and Sleep is still waiting"),
                   body: String(localized: "A previous eject request is still pending. Keep the disk connected and try again after it finishes."),
                   archived: true,
                   kind: .failure)
            flashIcon(symbol: "circle.dashed", duration: 0.3)
            return
        }
        if let retry, !retry.forceIfBusy, !appsToQuit.isEmpty {
            DispatchQueue.global(qos: .userInitiated).async {
                if let paths = self.currentRecoveryPaths(retry.targets) {
                    let apps = self.quittableApps(from: LsofInspector.blockersForRecovery(paths)).filter {
                        $0.bundleIdentifier.map(appsToQuit.contains) ?? false
                    }
                    if !apps.isEmpty, self.currentRecoveryPaths(retry.targets) != nil,
                       self.manualEjectAndSleepSupersedingTriggerSnapshot() == nil {
                        LibraryAppHandler.terminate(apps: apps, timeout: 3)
                    }
                }
                DispatchQueue.main.async {
                    self.continueEjectAndSleep(caller: caller, context: context, retry: retry)
                }
            }
            return
        }
        continueEjectAndSleep(caller: caller, context: context, retry: retry)
    }

    private func continueEjectAndSleep(caller: String, context: ManualDiskCommandContext, retry: SleepRetry?) {
        // The destructive recovery button already warned about the ongoing copy. An ordinary
        // attempt, including one after quitting apps, must still recheck current writes.
        if retry?.forceIfBusy != true, !writingPhysicalBSDs.isEmpty,
           !confirmEjectWhileWriting(
               title: String(localized: "An external disk is being written to")
           ) {
            log.notice("EJECT_AND_SLEEP(\(caller, privacy: .public)) cancelled by user — disk(s) busy (writing)")
            context.results.record(key: "cancel", name: String(localized: "External drives"), outcome: .canceled)
            releaseManualEjectAndSleepCommandReservation()
            finishManualDiskCommand(context)
            return
        }
        lastEjectAt = Date()
        let startedAtNanoseconds = DispatchTime.now().uptimeNanoseconds
        let operationDeadline = Date().addingTimeInterval(10)
        let manualLibraryOwner = LibraryAppRelaunchOwner(
            rawValue: "manual-eject-and-sleep-\(UUID().uuidString)"
        )
        LibraryAppHandler.retainRelaunchOwnership(manualLibraryOwner)
        log.info("EJECT_AND_SLEEP(\(caller, privacy: .public)) START")
        flashIcon(symbol: "moon.zzz.fill", duration: 1.0)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            defer { self.finishManualDiskCommand(context) }
            if self.abortManualEjectAndSleepBeforeUnmountIfNeeded(
                caller: caller,
                libraryOwner: manualLibraryOwner
            ) {
                return
            }
            if retry == nil && LibraryAppManagement.enabled && self.hasLibraryEjectTarget(automatic: false) {
                LibraryAppHandler.quitLibraryApps()
                if self.abortManualEjectAndSleepBeforeUnmountIfNeeded(
                    caller: caller,
                    libraryOwner: manualLibraryOwner
                ) {
                    return
                }
            }
            let operation = self.newOperationID(reason: "ejectAndSleep")
            self.beginAutomaticEject(operationID: operation, reason: "ejectAndSleep")
            let result = self.ejectAllForSleep(operationID: operation,
                                               applyExcludeFilter: false,
                                               context: "ejectAndSleep",
                                               trigger: .ejectAndSleep,
                                               forceClaims: SleepEpisodeForceClaimLedger(),
                                               deadline: operationDeadline,
                                               manualAttemptStartedAtNanoseconds: startedAtNanoseconds,
                                               remountDestination: .nextWake,
                                               sleepRetry: retry,
                                               manualResults: context.results)
            // Evaluate on the worker immediately after the bounded batch returns. Main-queue UI
            // latency must not extend the exact ten-second eligibility window.
            if context.results.snapshot.isEmpty, !result.failure.isEmpty {
                context.results.record(key: "preflight", name: String(localized: "External drives"), outcome: .failed)
            }
            let decision = result.manualAttemptID.map {
                self.evaluateManualEjectAndSleepAttempt($0)
            }
            log.info("EJECT_AND_SLEEP(\(caller, privacy: .public)) eject done — attempted=\(result.attempted.count, privacy: .public) success=\(result.success.count, privacy: .public) failure=\(result.failure.count, privacy: .public)")

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                guard let attemptID = result.manualAttemptID else {
                    self.finishManualEjectAndSleepWithoutSleep(
                        attemptID: nil,
                        libraryOwner: manualLibraryOwner
                    )
                    self.presentManualEjectAndSleepFailure(result, caller: caller)
                    return
                }

                if let supersedingTrigger = self.manualEjectAndSleepSupersedingTriggerSnapshot() {
                    if supersedingTrigger.participatesInEjectFlow {
                        self.transferManualEjectAndSleepTargetsToAutomaticWake(
                            attemptID: attemptID,
                            operationID: operation,
                            reason: "ejectAndSleepSupersededBy\(supersedingTrigger.logLabel)"
                        )
                    }
                    self.finishManualEjectAndSleepWithoutSleep(
                        attemptID: attemptID,
                        libraryOwner: manualLibraryOwner
                    )
                    self.presentManualEjectAndSleepFailure(
                        result,
                        caller: caller,
                        decision: decision,
                        title: String(localized: "Eject and Sleep stopped"),
                        fallbackReason: String(localized: "Another system sleep started before eject finished.")
                    )
                    return
                }

                guard case let .requestSleep(wakeTargets)? = decision else {
                    self.stageManualEjectAndSleepTargetsForNextWake(
                        operationID: operation,
                        reason: "ejectAndSleepDidNotSleep"
                    )
                    self.finishManualEjectAndSleepWithoutSleep(
                        attemptID: attemptID,
                        libraryOwner: manualLibraryOwner
                    )
                    // A complete busy-only refusal opens the recovery dialog. Announce
                    // cancellation only if the user actually cancels that choice.
                    if case .doNotSleep(reason: .terminalFailure, outcomes: _)? = decision,
                       self.recoveryResults === context.results, !context.results.sleepRecoveryTargets.isEmpty {
                        return
                    }
                    let fallbackReason = self.manualEjectAndSleepFallbackReason(
                        for: decision
                    )
                    self.presentManualEjectAndSleepFailure(
                        result,
                        caller: caller,
                        decision: decision,
                        fallbackReason: fallbackReason,
                        fallbackAction: result.failure.isEmpty && fallbackReason != nil
                            ? String(localized: "The drives remain ejected. Try Eject and Sleep again.")
                            : nil
                    )
                    return
                }

                let validWakeTargets = Set(wakeTargets.filter {
                    DAInventory.shared.isCurrentPhysicalGeneration(Self.sleepRemountTarget(for: $0))
                })
                let invalidWakeTargets = wakeTargets.subtracting(validWakeTargets)
                self.invalidateManualEjectAndSleepTargets(invalidWakeTargets)
                guard invalidWakeTargets.isEmpty, let nonce = self.armManualEjectAndSleep(
                    attemptID: attemptID,
                    targets: validWakeTargets,
                    operationID: operation,
                    libraryOwner: manualLibraryOwner
                ) else {
                    self.stageManualEjectAndSleepTargetsForNextWake(
                        operationID: operation,
                        reason: "ejectAndSleepArmFailed"
                    )
                    self.finishManualEjectAndSleepWithoutSleep(
                        attemptID: attemptID,
                        libraryOwner: manualLibraryOwner
                    )
                    self.presentManualEjectAndSleepFailure(
                        result,
                        caller: caller,
                        decision: decision,
                        fallbackReason: String(localized: "The sleep request state changed. Try Eject and Sleep again."),
                        fallbackAction: String(localized: "The drives remain ejected. Try Eject and Sleep again.")
                    )
                    return
                }

                log.info("EJECT_AND_SLEEP(\(caller, privacy: .public)) armed clean targets for real wake only: \(validWakeTargets.sorted(), privacy: .public) nonce=\(nonce, privacy: .public)")

                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self = self else { return }
                    let sleep = self.requestSystemSleep(nonce: nonce)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.lastManualCommandID == context.token else { return }
                        // The command can return after a real sleep and wake. Never send an
                        // old success banner once that wake has consumed the transaction.
                        self.manualEjectAndSleepLock.lock()
                        let stillArmed = self.armedManualEjectAndSleep?.nonce == nonce
                        self.manualEjectAndSleepLock.unlock()
                        guard stillArmed, sleep.launched || sleep.errorMessage != nil else {
                            self.setManualOperationStatus(nil)
                            return
                        }
                        if sleep.success {
                            let summary = context.results.summary
                            if !summary.entries.isEmpty {
                                self.presentManualDiskResult(summary)
                                self.notifyResult(summary)
                            }
                            self.scheduleManualSleepBoundaryTimeout(nonce: nonce, caller: caller)
                        } else if self.cancelArmedManualEjectAndSleep(
                            nonce: nonce,
                            reason: "pmsetFailed"
                        ) {
                            self.setManualOperationStatus(String(localized: "Couldn't start sleep"))
                            self.notify(title: String(localized: "Couldn't start sleep"),
                                        body: sleep.launched
                                            ? String(localized: "The drives remain ejected. Try Eject and Sleep again.")
                                            : String(localized: "Disk state changed. Check the drives and try again."),
                                        archived: true,
                                        kind: .failure)
                            self.setPersistentIcon(symbol: "xmark.circle.fill")
                        } else {
                            self.setManualOperationStatus(nil)
                            log.notice("EJECT_AND_SLEEP(\(caller, privacy: .public)) ignored late pmset failure after the sleep boundary was observed nonce=\(nonce, privacy: .public)")
                        }
                    }
                }
            }
        }
    }

    private func reserveManualEjectAndSleepCommand() -> Bool {
        var reserved = false
        guard sleepUnmountActivityTracker.performIfIdle({
            manualEjectAndSleepLock.lock()
            defer { manualEjectAndSleepLock.unlock() }
            guard !manualEjectAndSleepCommandInFlight,
                  armedManualEjectAndSleep == nil,
                  manualEjectAndSleepPolicy.canBeginAttempt else { return }
            manualEjectAndSleepCommandInFlight = true
            manualEjectAndSleepSupersededBySystemSleep = false
            manualEjectAndSleepSupersedingTrigger = nil
            guard manualEjectAndSleepUnmountGate.reserve() else {
                manualEjectAndSleepCommandInFlight = false
                return
            }
            reserved = true
        }) else {
            return false
        }
        return reserved
    }

    private func releaseManualEjectAndSleepCommandReservation() {
        manualEjectAndSleepLock.lock()
        manualEjectAndSleepCommandInFlight = false
        manualEjectAndSleepSupersededBySystemSleep = false
        manualEjectAndSleepSupersedingTrigger = nil
        manualEjectAndSleepUnmountGate.reset()
        manualEjectAndSleepLock.unlock()
    }

    private func beginManualEjectAndSleepAttempt(
        targets: Set<EjectAndSleepDiskIdentity>,
        startedAtNanoseconds: UInt64
    ) -> EjectAndSleepAttemptID? {
        manualEjectAndSleepLock.lock()
        // A staged identity that is mounted again is no longer safely ejected. Exact matching
        // prevents a replacement that reused diskN from invalidating the prior generation.
        for target in targets where manualEjectAndSleepPolicy.stagedCleanIdentities.contains(target) {
            manualEjectAndSleepPolicy.invalidateStagedIdentity(target)
        }
        let attemptID = manualEjectAndSleepPolicy.beginAttempt(
            targets: targets,
            nowNanoseconds: startedAtNanoseconds
        )
        manualEjectAndSleepLock.unlock()
        return attemptID
    }

    @discardableResult
    private func recordManualEjectAndSleepEvent(
        _ event: EjectAndSleepDiskEvent,
        identity: EjectAndSleepDiskIdentity,
        attemptID: EjectAndSleepAttemptID
    ) -> ManualEjectAndSleepEventRecord {
        manualEjectAndSleepLock.lock()
        let accepted = manualEjectAndSleepPolicy.record(
            event,
            for: identity,
            attemptID: attemptID
        )
        let automaticWakeContext: (operationID: String, reason: String)? = {
            guard accepted,
                  case .clean = event else { return nil }
            return manualEjectAndSleepAutomaticWakeContexts[attemptID]
        }()
        let outcomes = manualEjectAndSleepPolicy.outcomes(for: attemptID).map {
            Array($0.values)
        } ?? []
        let allOutcomesClean = !outcomes.isEmpty && outcomes.allSatisfy(\.isClean)
        let hasPendingOutcome = outcomes.contains(where: \.isPending)
        let hasTerminalFailure = outcomes.contains {
            !$0.isClean && !$0.isPending
        }
        if accepted, !manualEjectAndSleepPolicy.hasPendingOutcome(for: attemptID) {
            manualEjectAndSleepAutomaticWakeContexts.removeValue(forKey: attemptID)
        }
        manualEjectAndSleepLock.unlock()
        log.info("manual Eject and Sleep evidence \(accepted ? "accepted" : "ignored", privacy: .public) identity=\(identity.wholeDiskBSD, privacy: .public) generation=\(identity.physicalGeneration, privacy: .public)")
        if let automaticWakeContext {
            recordAutomaticUnmountTargets(
                [Self.sleepRemountTarget(for: identity)],
                operationID: automaticWakeContext.operationID,
                reason: automaticWakeContext.reason
            )
        }
        return ManualEjectAndSleepEventRecord(
            accepted: accepted,
            transferredToAutomaticWake: automaticWakeContext != nil,
            allOutcomesClean: allOutcomesClean,
            hasPendingOutcome: hasPendingOutcome,
            hasTerminalFailure: hasTerminalFailure
        )
    }

    private func expireManualEjectAndSleepAttempt(_ attemptID: EjectAndSleepAttemptID) {
        manualEjectAndSleepLock.lock()
        manualEjectAndSleepPolicy.expireAttempt(attemptID)
        manualEjectAndSleepLock.unlock()
    }

    private func evaluateManualEjectAndSleepAttempt(
        _ attemptID: EjectAndSleepAttemptID
    ) -> EjectAndSleepDecision {
        manualEjectAndSleepLock.lock()
        let decision = manualEjectAndSleepPolicy.evaluate(
            at: DispatchTime.now().uptimeNanoseconds,
            attemptID: attemptID
        )
        manualEjectAndSleepLock.unlock()
        return decision
    }

    private func invalidateManualEjectAndSleepTargets(
        _ targets: Set<EjectAndSleepDiskIdentity>
    ) {
        guard !targets.isEmpty else { return }
        manualEjectAndSleepLock.lock()
        targets.forEach { manualEjectAndSleepPolicy.invalidateStagedIdentity($0) }
        manualEjectAndSleepLock.unlock()
        log.notice("manual Eject and Sleep dropped stale staged identities: \(targets.sorted(), privacy: .public)")
    }

    /// A command that cleanly unmounted at least one disk but did not enter real sleep still owes
    /// those exact media a remount at the next independent wake/open boundary.
    private func stageManualEjectAndSleepTargetsForNextWake(
        operationID: String,
        reason: String
    ) {
        manualEjectAndSleepLock.lock()
        let identities = manualEjectAndSleepPolicy.stagedCleanIdentities
        manualEjectAndSleepLock.unlock()
        recordNextWakeUnmountTargets(
            Set(identities.map { Self.sleepRemountTarget(for: $0) }),
            operationID: operationID,
            reason: reason
        )
    }

    private func finishManualEjectAndSleepWithoutSleep(
        attemptID: EjectAndSleepAttemptID?,
        libraryOwner: LibraryAppRelaunchOwner
    ) {
        manualEjectAndSleepLock.lock()
        if let attemptID {
            manualEjectAndSleepPolicy.stopAttempt(attemptID)
        }
        manualEjectAndSleepCommandInFlight = false
        manualEjectAndSleepSupersededBySystemSleep = false
        manualEjectAndSleepSupersedingTrigger = nil
        manualEjectAndSleepUnmountGate.reset()
        manualEjectAndSleepLock.unlock()

        // Policy outcomes describe the logical command; the activity tracker describes every real,
        // uncancelable normal/Force request. Keep library apps closed until the latter is truly idle.
        sleepUnmountActivityTracker.whenIdle {
            LibraryAppHandler.finishRelaunchOwnership(libraryOwner)
        }
    }

    private func retainSystemSleepLibraryAppOwner() {
        autoEjectStateLock.lock()
        let owner: LibraryAppRelaunchOwner
        if let existing = currentSystemSleepLibraryAppOwner {
            owner = existing
        } else {
            owner = nextAutomaticLibraryAppOwnerLocked(prefix: "system-sleep")
            currentSystemSleepLibraryAppOwner = owner
        }
        autoEjectStateLock.unlock()
        LibraryAppHandler.retainRelaunchOwnership(owner)
    }

    private func retainDisplaySleepLibraryAppOwner() {
        autoEjectStateLock.lock()
        let owner: LibraryAppRelaunchOwner
        if let existing = currentDisplaySleepLibraryAppOwner {
            owner = existing
        } else {
            owner = nextAutomaticLibraryAppOwnerLocked(prefix: "display-sleep")
            currentDisplaySleepLibraryAppOwner = owner
        }
        autoEjectStateLock.unlock()
        LibraryAppHandler.retainRelaunchOwnership(owner)
    }

    /// Caller owns `autoEjectStateLock`.
    private func nextAutomaticLibraryAppOwnerLocked(prefix: String) -> LibraryAppRelaunchOwner {
        nextAutomaticLibraryOwnerNonce &+= 1
        if nextAutomaticLibraryOwnerNonce == 0 { nextAutomaticLibraryOwnerNonce = 1 }
        return LibraryAppRelaunchOwner(
            rawValue: "automatic-\(prefix)-\(nextAutomaticLibraryOwnerNonce)"
        )
    }

    private static func lidLibraryAppOwner(generation: UInt64) -> LibraryAppRelaunchOwner {
        LibraryAppRelaunchOwner(rawValue: "automatic-lid-\(generation)")
    }

    private func manualEjectAndSleepSupersedingTriggerSnapshot() -> SleepEjectTrigger? {
        manualEjectAndSleepLock.lock()
        defer { manualEjectAndSleepLock.unlock() }
        guard manualEjectAndSleepSupersededBySystemSleep else { return nil }
        return manualEjectAndSleepSupersedingTrigger
    }

    private func transferManualEjectAndSleepTargetsToAutomaticWake(
        attemptID: EjectAndSleepAttemptID,
        operationID: String,
        reason: String
    ) {
        manualEjectAndSleepLock.lock()
        let targets = manualEjectAndSleepPolicy.stagedCleanIdentities
        if manualEjectAndSleepPolicy.hasPendingOutcome(for: attemptID) {
            manualEjectAndSleepAutomaticWakeContexts[attemptID] = (
                operationID: operationID,
                reason: reason
            )
        }
        manualEjectAndSleepLock.unlock()
        let remountTargets = Set(targets.map { Self.sleepRemountTarget(for: $0) })
        if !remountTargets.isEmpty {
            recordAutomaticUnmountTargets(
                remountTargets,
                operationID: operationID,
                reason: reason
            )
        }
    }

    private func authorizeManualEjectAndSleepUnmountSubmission(
        startedAtNanoseconds: UInt64,
        submission: () -> Void
    ) -> SleepDAUnmountSubmissionAuthorization {
        manualEjectAndSleepLock.lock()
        defer { manualEjectAndSleepLock.unlock() }
        guard manualEjectAndSleepCommandInFlight,
              armedManualEjectAndSleep == nil else {
            return .denied("The manual Eject and Sleep transaction is no longer active")
        }
        if EjectAndSleepDeadline(startedAtNanoseconds: startedAtNanoseconds)
            .hasExpired(at: DispatchTime.now().uptimeNanoseconds) {
            return .denied("The 10-second Eject and Sleep deadline expired before the unmount request was submitted")
        }
        guard manualEjectAndSleepUnmountGate.authorizeDestructiveIO() else {
            return .denied("Another system sleep started before unmount was submitted")
        }
        // Keep the manual state lock through this non-blocking DA submission. WillSleep therefore
        // either closes the gate first or observes this exact request as already submitted.
        submission()
        return .submitted
    }

    /// If an outside active sleep boundary won before this worker began destructive I/O, stop the
    /// queued manual operation. Already-submitted DA requests remain non-cancelable and their exact
    /// terminal evidence is retained by the normal superseded path; later submissions stay closed.
    private func abortManualEjectAndSleepBeforeUnmountIfNeeded(
        caller: String,
        libraryOwner: LibraryAppRelaunchOwner
    ) -> Bool {
        manualEjectAndSleepLock.lock()
        let shouldAbort = manualEjectAndSleepCommandInFlight
            && armedManualEjectAndSleep == nil
            && manualEjectAndSleepUnmountGate.shouldAbortBeforeDestructiveIO
        manualEjectAndSleepLock.unlock()
        guard shouldAbort else { return false }

        finishManualEjectAndSleepWithoutSleep(
            attemptID: nil,
            libraryOwner: libraryOwner
        )
        let result = SleepEjectBatchResult(attempted: [],
                                           success: [],
                                           failure: [],
                                           remountTargets: [],
                                           manualAttemptID: nil)
        DispatchQueue.main.async { [weak self] in
            self?.presentManualEjectAndSleepFailure(
                result,
                caller: caller,
                title: String(localized: "Eject and Sleep stopped"),
                fallbackReason: String(localized: "Another system sleep started before eject finished.")
            )
        }
        return true
    }

    private func armManualEjectAndSleep(
        attemptID: EjectAndSleepAttemptID,
        targets: Set<EjectAndSleepDiskIdentity>,
        operationID: String,
        libraryOwner: LibraryAppRelaunchOwner
    ) -> UInt64? {
        manualEjectAndSleepLock.lock()
        guard manualEjectAndSleepCommandInFlight,
              !manualEjectAndSleepSupersededBySystemSleep,
              armedManualEjectAndSleep == nil else {
            manualEjectAndSleepLock.unlock()
            return nil
        }
        nextManualEjectAndSleepNonce &+= 1
        if nextManualEjectAndSleepNonce == 0 { nextManualEjectAndSleepNonce = 1 }
        let nonce = nextManualEjectAndSleepNonce
        guard manualEjectAndSleepBoundaryState.arm(nonce: nonce) else {
            manualEjectAndSleepLock.unlock()
            return nil
        }
        armedManualEjectAndSleep = ManualEjectAndSleepArmed(
            nonce: nonce,
            attemptID: attemptID,
            targets: targets,
            operationID: operationID,
            libraryOwner: libraryOwner
        )
        manualEjectAndSleepLock.unlock()
        return nonce
    }

    /// Associates a real sleep boundary with an already-clean manual transaction. An in-flight
    /// transaction is superseded so it cannot enqueue a second sleep; participating lid/idle paths
    /// continue their normal bounded eject flow, while external active sleep passes through immediately.
    private func observeManualEjectAndSleepBoundary(
        trigger: SleepEjectTrigger
    ) -> ManualEjectAndSleepBoundaryDisposition {
        manualEjectAndSleepLock.lock()
        defer { manualEjectAndSleepLock.unlock() }
        if let armed = armedManualEjectAndSleep,
           manualEjectAndSleepBoundaryState.observeSleepBoundary() {
            return .armed(operationID: armed.operationID)
        }
        if manualEjectAndSleepCommandInFlight {
            manualEjectAndSleepSupersededBySystemSleep = true
            manualEjectAndSleepSupersedingTrigger = trigger
            _ = manualEjectAndSleepUnmountGate.observeOutsideSleepBoundary()
            return .inFlight(operationID: "manual-eject-in-progress")
        }
        return .none
    }

    @discardableResult
    private func cancelArmedManualEjectAndSleep(
        nonce: UInt64? = nil,
        reason: String
    ) -> Bool {
        manualEjectAndSleepLock.lock()
        guard let armed = armedManualEjectAndSleep,
              nonce == nil || armed.nonce == nonce else {
            manualEjectAndSleepLock.unlock()
            return false
        }
        let resolution = manualEjectAndSleepBoundaryState.commandFailed(nonce: armed.nonce)
        guard resolution == .keepUnmounted(nonce: armed.nonce) else {
            manualEjectAndSleepLock.unlock()
            return false
        }
        armedManualEjectAndSleep = nil
        manualEjectAndSleepCommandInFlight = false
        manualEjectAndSleepSupersededBySystemSleep = false
        manualEjectAndSleepSupersedingTrigger = nil
        manualEjectAndSleepUnmountGate.reset()
        _ = manualEjectAndSleepPolicy.finishSleepRequest(
            succeeded: false,
            attemptID: armed.attemptID
        )
        manualEjectAndSleepLock.unlock()

        recordNextWakeUnmountTargets(
            Set(armed.targets.map { Self.sleepRemountTarget(for: $0) }),
            operationID: armed.operationID,
            reason: "ejectAndSleepNoBoundary"
        )

        sleepUnmountActivityTracker.whenIdle {
            LibraryAppHandler.finishRelaunchOwnership(armed.libraryOwner)
        }
        log.notice("manual Eject and Sleep disarmed without remount reason=\(reason, privacy: .public) nonce=\(armed.nonce, privacy: .public) targets=\(armed.targets.sorted(), privacy: .public)")
        return true
    }

    private func scheduleManualSleepBoundaryTimeout(nonce: UInt64, caller: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self,
                  self.cancelArmedManualEjectAndSleep(
                    nonce: nonce,
                    reason: "sleepBoundaryNotObserved"
                  ) else { return }
            log.notice("EJECT_AND_SLEEP(\(caller, privacy: .public)) sleep boundary was not observed nonce=\(nonce, privacy: .public)")
            self.setManualOperationStatus(String(localized: "Couldn't start sleep"))
            self.notify(title: String(localized: "Couldn't start sleep"),
                        body: String(localized: "The drives remain ejected. Try Eject and Sleep again."),
                        archived: true,
                        kind: .failure)
            self.setPersistentIcon(symbol: "xmark.circle.fill")
        }
    }

    /// Moves manual targets into the existing wake ledger only after a real sleep/wake boundary.
    /// External DA and UI work happens after releasing the manual state lock.
    @discardableResult
    private func commitManualEjectAndSleepAfterWake() -> LibraryAppRelaunchOwner? {
        manualEjectAndSleepLock.lock()
        guard let armed = armedManualEjectAndSleep,
              manualEjectAndSleepBoundaryState.systemDidWake()
                == .commitForWake(nonce: armed.nonce) else {
            manualEjectAndSleepLock.unlock()
            return nil
        }
        armedManualEjectAndSleep = nil
        manualEjectAndSleepCommandInFlight = false
        manualEjectAndSleepSupersededBySystemSleep = false
        manualEjectAndSleepSupersedingTrigger = nil
        manualEjectAndSleepUnmountGate.reset()
        let result = manualEjectAndSleepPolicy.finishSleepRequest(
            succeeded: true,
            attemptID: armed.attemptID
        )
        if result == nil {
            manualEjectAndSleepPolicy.stopAttempt(armed.attemptID)
        }
        manualEjectAndSleepLock.unlock()

        guard case let .commitForWake(identities)? = result else {
            LibraryAppHandler.finishRelaunchOwnership(armed.libraryOwner)
            log.error("manual Eject and Sleep wake commit rejected unexpected policy state nonce=\(armed.nonce, privacy: .public); no remount target was invented")
            return nil
        }
        let targets = Set(identities.map { Self.sleepRemountTarget(for: $0) })
        recordAutomaticUnmountTargets(targets,
                                      operationID: armed.operationID,
                                      reason: "ejectAndSleepWake")
        log.notice("manual Eject and Sleep committed after real wake nonce=\(armed.nonce, privacy: .public) targets=\(targets.sorted(), privacy: .public)")
        return armed.libraryOwner
    }

    @discardableResult
    private func recordManualEjectAndSleepResult(
        _ result: SleepUnmountAttemptResult,
        identity: EjectAndSleepDiskIdentity,
        attemptID: EjectAndSleepAttemptID,
        forceWasAllowed: Bool
    ) -> (event: EjectAndSleepDiskEvent, record: ManualEjectAndSleepEventRecord)? {
        if result.requestWasForced {
            recordManualEjectAndSleepEvent(.forceStarted,
                                           identity: identity,
                                           attemptID: attemptID)
        }
        let event: EjectAndSleepDiskEvent?
        switch result.status {
        case .clean:
            event = .clean(result.requestWasForced ? .force : .normal)
        case let .declined(status):
            event = .failed(Self.manualFailure(status: status,
                                               forceWasAllowed: forceWasAllowed,
                                               diagnostic: result.errorMessage))
        case .disconnected:
            event = .disconnected
        case .timedOutPending:
            event = nil
        case .unavailable:
            let code: EjectAndSleepFailure.Code = result.errorMessage?.localizedCaseInsensitiveContains("identity") == true
                || result.errorMessage?.localizedCaseInsensitiveContains("generation") == true
                ? .identityChanged
                : .unavailable
            event = .failed(EjectAndSleepFailure(code, diagnostic: result.errorMessage))
        case .deadlineExpired:
            event = .failed(EjectAndSleepFailure(.unavailable,
                                                 diagnostic: result.errorMessage))
        }
        guard let event else { return nil }
        let record = recordManualEjectAndSleepEvent(event,
                                                    identity: identity,
                                                    attemptID: attemptID)
        return (event, record)
    }

    private static func manualFailure(
        status: SleepUnmountDissenterStatus,
        forceWasAllowed: Bool,
        diagnostic: String?
    ) -> EjectAndSleepFailure {
        if status.isForceEligible {
            return EjectAndSleepFailure(forceWasAllowed ? .busy : .forceDisabled,
                                        diagnostic: diagnostic)
        }
        guard case let .other(rawValue) = status else {
            return EjectAndSleepFailure(.other, diagnostic: diagnostic)
        }
        switch rawValue {
        case 0xF8DA0008, 0xF8DA0009:
            return EjectAndSleepFailure(.permissionDenied, diagnostic: diagnostic)
        case 0xF8DA000C:
            return EjectAndSleepFailure(.unsupported, diagnostic: diagnostic)
        default:
            return EjectAndSleepFailure(.other, diagnostic: diagnostic)
        }
    }

    private static func manualIdentity(
        for request: SleepUnmountRequest
    ) -> EjectAndSleepDiskIdentity? {
        guard let bsd = request.wholeDiskBSD,
              let generation = request.physicalGeneration,
              let entryID = request.mediaRegistryEntryID else { return nil }
        return EjectAndSleepDiskIdentity(wholeDiskBSD: bsd,
                                         physicalGeneration: generation,
                                         mediaRegistryEntryID: entryID)
    }

    private static func sleepRemountTarget(
        for identity: EjectAndSleepDiskIdentity
    ) -> SleepRemountTarget {
        SleepRemountTarget(wholeDiskBSD: identity.wholeDiskBSD,
                           physicalGeneration: identity.physicalGeneration,
                           mediaRegistryEntryID: identity.mediaRegistryEntryID)
    }

    private func presentManualEjectAndSleepFailure(
        _ result: SleepEjectBatchResult,
        caller: String,
        decision: EjectAndSleepDecision? = nil,
        title: String? = nil,
        fallbackReason: String? = nil,
        fallbackAction: String? = nil
    ) {
        let outcomes: [EjectAndSleepDiskOutcome] = {
            guard case let .doNotSleep(reason: _, outcomes: typedOutcomes) = decision else {
                return []
            }
            return Array(typedOutcomes.values)
        }()
        let pending = outcomes.contains(where: \.isPending) || result.failure.contains {
            $0.1.localizedCaseInsensitiveContains("pending")
                || $0.1.localizedCaseInsensitiveContains("timed out")
        }
        var lines: [String] = []
        if !result.success.isEmpty {
            lines.append(String(localized: "Kept ejected: \(result.success.joined(separator: ", "))"))
        }
        if let fallbackReason {
            lines.append(fallbackReason)
        }
        lines.append(contentsOf: result.failure.map { "\($0.0): \($0.1)" })
        if !result.failure.isEmpty {
            let guidance = manualEjectAndSleepFailureGuidance(for: outcomes)
            if pending {
                lines.append(String(localized: "An eject request is still pending. Keep the disk connected and wait for its result."))
            }
            lines.append(contentsOf: guidance)
            if !pending && guidance.isEmpty {
                lines.append(String(localized: "Keep any connected failed disk attached until it is cleanly ejected. Resolve the cause, then choose Eject and Sleep again."))
            }
        } else if let fallbackAction {
            lines.append(fallbackAction)
        }
        log.notice("EJECT_AND_SLEEP(\(caller, privacy: .public)) sleep canceled; successful disks remain unmounted failures=\(result.failure.count, privacy: .public) pending=\(pending, privacy: .public)")
        notify(title: title ?? String(localized: "Sleep canceled"),
               body: lines.joined(separator: "\n"),
               archived: true,
               kind: .failure)
        if !pending && result.failure.isEmpty {
            setManualOperationStatus(title ?? String(localized: "Sleep canceled"))
            setPersistentIcon(symbol: "xmark.circle.fill")
            return
        }
        setPersistentIcon(symbol: AppDelegate.ejectResultSymbol(
            attemptedEmpty: result.attempted.isEmpty,
            failureEmpty: result.failure.isEmpty,
            successEmpty: result.success.isEmpty
        ))
    }

    private func manualEjectAndSleepFailureGuidance(
        for outcomes: [EjectAndSleepDiskOutcome]
    ) -> [String] {
        let failures = outcomes.compactMap { outcome -> EjectAndSleepFailure.Code? in
            guard case let .failed(failure) = outcome else { return nil }
            return failure.code
        }
        var guidance: [String] = []

        if outcomes.contains(where: {
            if case .disconnectedWithoutCleanProof = $0 { return true }
            return false
        }) {
            guidance.append(String(localized: "The disk disconnected before clean eject completed. Reconnect it, then choose Eject and Sleep again."))
        }
        if failures.contains(.forceDisabled) {
            guidance.append(String(localized: "Keep the busy drive connected. Resolve the failed eject in the DiskOUT menu, then choose Eject and Sleep again."))
        }
        if failures.contains(.busy) {
            guidance.append(String(localized: "A disk is still busy, and Eject and Sleep could not complete the allowed Force step. Keep it connected, close the app using it, then choose Eject and Sleep again."))
        }
        if failures.contains(.permissionDenied) {
            guidance.append(String(localized: "macOS denied the eject request. Keep the disk connected, check it in Disk Utility, then try again."))
        }
        if failures.contains(.unsupported) {
            guidance.append(String(localized: "DiskOUT cannot eject this disk. Keep it connected and try ejecting it from Finder or Disk Utility."))
        }
        if failures.contains(.unavailable) {
            guidance.append(String(localized: "DiskOUT could not start or continue the eject request. Keep the disk connected, then try Eject and Sleep again."))
        }
        if failures.contains(.identityChanged) {
            guidance.append(String(localized: "The disk connection changed before eject completed. Keep it connected or reconnect it, then try again."))
        }
        if failures.contains(.other) {
            guidance.append(String(localized: "Keep any connected failed disk attached until it is cleanly ejected. Resolve the cause, then choose Eject and Sleep again."))
        }
        return guidance
    }

    private func manualEjectAndSleepFallbackReason(
        for decision: EjectAndSleepDecision?
    ) -> String? {
        switch decision {
        case .doNotSleep(reason: .deadlineExpired, outcomes: _):
            return String(localized: "The 10-second eject deadline expired.")
        case .wait:
            return String(localized: "An eject request is still pending. Keep the disk connected and wait for its result.")
        case .noAction:
            return String(localized: "The sleep request state changed. Try Eject and Sleep again.")
        case .doNotSleep(reason: .terminalFailure, outcomes: _), .requestSleep, nil:
            return nil
        }
    }

    private func presentLateManualEjectAndSleepEvent(
        _ event: EjectAndSleepDiskEvent,
        names: [String],
        record: ManualEjectAndSleepEventRecord
    ) {
        guard record.accepted else { return }
        if record.transferredToAutomaticWake {
            log.notice("late manual clean result transferred to the active automatic wake ledger names=\(names, privacy: .public)")
            return
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let displayNames = names.joined(separator: ", ")
            switch event {
            case .forceStarted:
                return
            case .clean:
                switch EjectAndSleepLateCleanPresentation(
                    allOutcomesClean: record.allOutcomesClean,
                    hasPending: record.hasPendingOutcome,
                    hasTerminalFailure: record.hasTerminalFailure
                ) {
                case .allOutcomesClean:
                    self.notify(
                        title: String(localized: "Ejected"),
                        body: "\(String(localized: "Kept ejected: \(displayNames)"))\n\(String(localized: "The drives remain ejected. Try Eject and Sleep again."))",
                        kind: .success
                    )
                    self.setPersistentIcon(symbol: "checkmark.circle.fill")
                case let .otherOutcomeStillUnsafe(hasPending, hasTerminalFailure):
                    var lines = [String(localized: "Kept ejected: \(displayNames)")]
                    if hasPending {
                        lines.append(String(localized: "An eject request is still pending. Keep the disk connected and wait for its result."))
                    }
                    if hasTerminalFailure || !hasPending {
                        lines.append(String(localized: "Keep any connected failed disk attached until it is cleanly ejected. Resolve the cause, then choose Eject and Sleep again."))
                    }
                    self.notify(
                        title: String(localized: "Sleep canceled"),
                        body: lines.joined(separator: "\n"),
                        archived: true,
                        kind: .failure
                    )
                    self.setPersistentIcon(symbol: "xmark.circle.fill")
                }
            case let .failed(failure):
                let reason = failure.diagnostic ?? localizedOperationFailure()
                let guidance = self.manualEjectAndSleepFailureGuidance(
                    for: [.failed(failure)]
                ).joined(separator: "\n")
                self.notify(
                    title: String(localized: "Eject failed"),
                    body: "\(displayNames): \(reason)\n\(guidance)",
                    archived: true,
                    kind: .failure
                )
                self.setPersistentIcon(symbol: "xmark.circle.fill")
            case .disconnected:
                self.notify(
                    title: String(localized: "Eject failed"),
                    body: "\(displayNames)\n\(String(localized: "The disk disconnected before clean eject completed. Reconnect it, then choose Eject and Sleep again."))",
                    archived: true,
                    kind: .failure
                )
                self.setPersistentIcon(symbol: "xmark.circle.fill")
            }
        }
    }

    private func notifyResult(_ result: ManualDiskResultLedger.Summary, isRetry: Bool = false) {
        let pending = result.pending
        guard pending.isEmpty else {
            notify(title: ManualDiskOutcome.pending.title, body: pending.joined(separator: ", "))
            return
        }
        guard !result.entries.isEmpty else {
            notify(title: String(localized: "No drives to eject"),
                   body: String(localized: "No external drives connected."))
            return
        }
        let forcedNames = result.forced
        let success = result.succeeded
        let failure = result.failed
        let title: String
        let archived: Bool
        let kind: AppNotificationKind
        if !result.kept.isEmpty {
            notify(title: result.title, body: result.details.joined(separator: "\n"),
                   archived: true, kind: failure.isEmpty ? .info : .failure)
            return
        }
        if !result.reselect.isEmpty && failure.isEmpty {
            title = ManualDiskOutcome.reselect.title
            archived = true
            kind = .info
        } else if failure.isEmpty {
            let completed = isRetry ? ManualDiskOutcome.ejected.title : String(localized: "All drives ejected")
            title = forcedNames.isEmpty ? completed : String(localized: "Ejected with force")
            archived = false   // 성공 — 결과 아이콘 ✓ 으로 즉시 피드백 충분
            kind = .success
        } else if success.isEmpty {
            title = String(localized: "Eject failed")
            archived = true    // 실패 — 어떤 디스크인지 사후 확인 가치
            kind = .failure
        } else {
            title = String(localized: "Some drives didn't eject")
            archived = true
            kind = .failure
        }
        var lines: [String] = []
        if !result.reselect.isEmpty {
            lines.append(ManualDiskOutcome.reselect.title + ": " + result.reselect.joined(separator: ", "))
        }
        if !forcedNames.isEmpty {
            lines.append(String(localized: "Ejected with force") + ": " + forcedNames.joined(separator: ", "))
        }
        if !success.isEmpty {
            lines.append(String(localized: "Succeeded: \(success.joined(separator: ", "))"))
        }
        if !failure.isEmpty {
            lines.append(String(localized: "Failed: \(failure.joined(separator: ", "))"))
            lines.append(localizedOperationFailure())
        }
        notify(title: title, body: lines.joined(separator: "\n"), archived: archived, kind: kind)
    }

    private func newOperationID(reason: String) -> String {
        let suffix = UUID().uuidString.prefix(8)
        return "\(reason)-\(suffix)"
    }

    private func elapsedText(since started: Date) -> String {
        String(format: "%.2f", Date().timeIntervalSince(started))
    }

    private func notificationID(from messageArgument: UnsafeMutableRawPointer?) -> Int {
        Int(bitPattern: messageArgument)
    }

    /// 자동 (sleep / display sleep / power-off) 추출에서 제외할 드라이브를 걸러낸다.
    ///
    /// 추출은 whole-disk(BSD) 단위로 번진다 — sleep 경로가 처음부터
    /// `kDADiskUnmountOptionWhole` 로 물리 디스크 전체를 unmount 한다. 따라서 같은 물리 디스크에
    /// 보호 대상 볼륨(ExcludedVolumes 등록 OR Time Machine)이 하나라도 있으면 그 디스크의 *모든*
    /// 볼륨을 제외해야 보호 볼륨이 sibling 추출에 휩쓸리지 않는다 (예: TM 컨테이너 + Data 컨테이너가
    /// 한 물리 디스크에 공존할 때, Data 추출이 whole-disk 로 번져 TM 볼륨까지 추출되던 사고 차단).
    ///
    /// Time Machine 볼륨은 ExcludedVolumes 등록 여부와 무관하게 isTimeMachine 으로 즉시 보호한다 —
    /// autoExclude/메뉴가 아직 안 돈 첫 마운트 직후 윈도우, diskutil 인벤토리 실패로 volumeUUID 가
    /// nil 인 fallback 경로(둘 다 isTimeMachine 은 파일 마커로 판별 가능)까지 커버한다.
    private struct AutomaticEjectCandidate {
        let drive: ExternalDrive
        let identity: SleepDiskIdentity?
        let isEjectTarget: Bool
    }

    private struct ForcedSleepProtectionProbe: Sendable {
        let volumePath: String
        let volumeUUID: String?
        let isEjectTarget: Bool
    }

    /// The established automatic/manual batch keeps its existing waits and late-remount contract.
    /// IOKit forced sleep captures its fail-closed activity generation only after the protected
    /// authoritative inventory snapshot has been taken inside this batch.
    private enum SleepEjectBatchMode: Sendable {
        case established
        case forcedBestEffort

        var lateSuccessRecordingPolicy: SleepUnmountLateSuccessRecordingPolicy {
            switch self {
            case .established:
                return .preserveAutomaticRemountOwnership
            case .forcedBestEffort:
                return ForcedSleepUnmountBatchPolicy.lateSuccessRecordingPolicy
            }
        }
    }

    private enum CleanUnmountRemountDestination: Sendable {
        case currentAutomaticWake
        case nextWake
    }

    private static func automaticEjectCandidates(_ drives: [ExternalDrive]) -> [AutomaticEjectCandidate] {
        drives.map {
            AutomaticEjectCandidate(drive: $0,
                                    identity: DAInventory.shared.sleepIdentity(at: $0.url.path),
                                    isEjectTarget: true)
        }
    }

    private static func isAutomaticEjectProtected(_ candidate: AutomaticEjectCandidate) -> Bool {
        ExcludedVolumes.isExcluded(candidate.drive.volumeUUID) || candidate.drive.isTimeMachine
    }

    private static func filterAutoEjectExclusions(_ candidates: [AutomaticEjectCandidate]) -> (kept: [AutomaticEjectCandidate], skipped: Int, blocked: [AutomaticEjectCandidate]) {
        let policyInputs = candidates.map { candidate in
            SleepProtectionCandidate(physicalDiskID: candidate.identity?.wholeDiskBSD ?? candidate.drive.wholeDiskBSDName,
                                     isEjectTarget: candidate.isEjectTarget,
                                     isProtected: isAutomaticEjectProtected(candidate))
        }
        let decision = SleepProtectionPolicy.evaluate(policyInputs, backingDisks: protectionStores)
        if !decision.blockedTargetIndices.isEmpty {
            log.error("automatic eject blocked targets with unresolved physical protection")
        }
        let kept = candidates.indices.compactMap {
            decision.allowedTargetIndices.contains($0) ? candidates[$0] : nil
        }
        let blocked = candidates.indices.compactMap {
            decision.blockedTargetIndices.contains($0) ? candidates[$0] : nil
        }
        return (kept, decision.skippedTargetCount, blocked)
    }

    /// No disk command is issued by this phase. A handle on an image filesystem
    /// will not appear in lsof on its backing volume, even when mounted beneath it.
    private func manualBatchHolds(in snapshot: SleepAutomaticInventorySnapshot, scope: ManualBatchScope,
                                  retryWholes: Set<String>?, deadline: Date) -> [String: ManualDiskOutcome] {
        let first = DiskIOMonitor.shared.manualSample()
        // A retry can name only one partition, but every volume on its backing SSD can
        // hold it open. Do not spend the lsof budget on unrelated, already handled drives.
        let mappings = snapshot.volumes.map { physicalWholeDiskResolution(forVolumeURL: $0.drive.url) }
        let inspected: [Int]
        if let retryWholes {
            guard mappings.allSatisfy({ $0.isComplete && !$0.disks.isEmpty }) else {
                return Dictionary(uniqueKeysWithValues: retryWholes.map { ($0, .unchecked) })
            }
            let stores = Set(snapshot.volumes.indices.filter {
                retryWholes.contains(snapshot.volumes[$0].identity.wholeDiskBSD)
            }.flatMap { mappings[$0].disks })
            inspected = snapshot.volumes.indices.filter { !mappings[$0].disks.isDisjoint(with: stores) }
        } else {
            inspected = Array(snapshot.volumes.indices)
        }
        let images = DiskImages.inventory()
        var observations = inspected.map { index -> ManualVolumeUse in
            let volume = snapshot.volumes[index]
            let drive = volume.drive
            let path = drive.url.path
            let mapping = mappings[index]
            let protected = ExcludedVolumes.isExcluded(drive.volumeUUID) || drive.isTimeMachine
            let use: ManualDiskOutcome?
            if scope == .quick && protected {
                use = nil
            } else if let images, mapping.isComplete, deadline.timeIntervalSinceNow > 0 {
                if !images.attached(to: path).isEmpty {
                    use = .attachedImage
                } else if !mapping.disks.isDisjoint(with: first.recent) {
                    use = .inUse
                } else {
                    use = LsofInspector.fileUse(at: path, timeout: min(3, max(0, deadline.timeIntervalSinceNow)))
                }
            } else {
                use = .unchecked
            }
            return ManualVolumeUse(whole: volume.identity.wholeDiskBSD,
                                   backing: mapping.isComplete ? mapping.disks : nil,
                                   protected: protected, use: use)
        }
        // A disk image can attach while another volume's file handles are being checked.
        // Its mount point may live elsewhere and need not change the host's DA siblings.
        if observations.contains(where: { $0.use == nil && !(scope == .quick && $0.protected) }) {
            let currentImages = DiskImages.inventory()
            for (index, source) in inspected.enumerated() where observations[index].use == nil {
                let volume = snapshot.volumes[source]
                if let currentImages {
                    if !currentImages.attached(to: volume.drive.url.path).isEmpty {
                        observations[index].use = .attachedImage
                    }
                } else {
                    observations[index].use = .unchecked
                }
            }
        }
        let latest = DiskIOMonitor.shared.manualSample()
        var held: [String: ManualDiskOutcome] = [:]
        for whole in Set(observations.map(\.whole)) {
            held[whole] = ManualVolumeUse.holdReason(whole: whole, scope: scope, volumes: observations,
                                                    first: first, latest: latest)
        }
        return held
    }

    /// Manual/power-off whole-disk unmount. background thread 에서 호출하라.
    /// - parameter applyExcludeFilter: true 면 자동 추출 제외 규칙 적용 (filterAutoEjectExclusions —
    ///   제외/TM 볼륨이 속한 물리 디스크 전체를 whole-disk 단위로 보호).
    ///   자동 (sleep / display sleep / power-off) path 에서만 true. 사용자 명시 추출은 false (사용자 의도 우선).
    @discardableResult
    private func ejectAllSilently(applyExcludeFilter: Bool = false,
                                  operationID: String? = nil,
                                  manualResults: ManualDiskResultLedger? = nil,
                                  retryTargets: [ManualEjectRetryTarget]? = nil) -> (attempted: [String], success: [String], failure: [(String, String)]) {
        let operation = operationID ?? newOperationID(reason: "manualEject")
        let context = applyExcludeFilter ? "powerOff" : "manualEject"
        let trigger: SleepEjectTrigger = applyExcludeFilter ? .powerOff : .ejectAndSleep
        let result = ejectAllForSleep(
            operationID: operation,
            applyExcludeFilter: applyExcludeFilter,
            context: context,
            trigger: trigger,
            forceClaims: SleepEpisodeForceClaimLedger(),
            deadline: Date().addingTimeInterval(24),
            selectedVolumePaths: retryTargets.map { Set($0.map(\.path)) },
            remountDestination: .nextWake,
            manualResults: manualResults,
            retryTargets: retryTargets
        )
        DiskMenuSnapshotCache.warm()
        return (result.attempted, result.success, result.failure)
    }

    @discardableResult
    private func ejectInventory(_ selectedVolumePaths: Set<String>? = nil,
                                forLid: Bool = false) -> SleepAutomaticInventorySnapshot? {
        DAInventory.shared.automaticSleepVolumeSnapshot(
            selectedVolumePaths: selectedVolumePaths, forLid: forLid
        )
    }

    /// An excluded-only or empty setup must not interrupt Music or Photos. The actual
    /// unmount takes a fresh inventory after any app exits, never this earlier snapshot.
    private func hasLibraryEjectTarget(automatic: Bool) -> Bool {
        guard let snapshot = ejectInventory() else { return false }
        if !automatic { return snapshot.volumes.contains(where: \.isEjectTarget) }
        guard !AutoEjectPause.isPaused else { return false }
        let candidates = snapshot.volumes.map {
            AutomaticEjectCandidate(drive: $0.drive, identity: $0.identity, isEjectTarget: $0.isEjectTarget)
        }
        return !Self.filterAutoEjectExclusions(candidates).kept.isEmpty
    }

    private func ejectAllForSleep(operationID: String,
                                  applyExcludeFilter: Bool = true,
                                  context: String = "sleep",
                                  trigger: SleepEjectTrigger,
                                  forceClaims: SleepEpisodeForceClaimLedger,
                                  deadline: Date? = nil,
                                  manualAttemptStartedAtNanoseconds: UInt64? = nil,
                                  mode: SleepEjectBatchMode = .established,
                                  selectedVolumePaths: Set<String>? = nil,
                                  remountDestination: CleanUnmountRemountDestination =
                                      .currentAutomaticWake,
                                  manualRecovery: ManualEjectRecovery? = nil,
                                  sleepRetry: SleepRetry? = nil,
                                  expectedManualIdentity: ManualDiskIdentity? = nil,
                                  manualResults: ManualDiskResultLedger? = nil,
                                  retryTargets: [ManualEjectRetryTarget]? = nil,
                                  reconnectBatch: LidReconnectBatch? = nil,
                                  lidGeneration: UInt64? = nil,
                                  displayGeneration: UInt64? = nil) -> SleepEjectBatchResult {
        characterPromotionDiskActivity.begin()
        defer { characterPromotionDiskActivity.end() }
        if applyExcludeFilter && AutoEjectPause.isPaused {
            return SleepEjectBatchResult(attempted: [], success: [], failure: [],
                                         remountTargets: [], manualAttemptID: nil)
        }
        let operationDeadline = deadline ?? Date().addingTimeInterval(24)
        let listStarted = Date()
        // Scope the submission below, never the safety inventory for a failed-only batch.
        guard let sleepSnapshot = ejectInventory(retryTargets == nil ? selectedVolumePaths : nil,
                                                 forLid: trigger == .lidClose) else {
            for target in retryTargets ?? [] {
                manualResults?.rememberEjectTarget(target)
                manualResults?.record(key: target.path, name: target.name, outcome: .failed)
            }
            let message = "Disk Arbitration inventory was not ready before the automatic unmount deadline"
            log.error("cycle \(operationID, privacy: .public) \(context, privacy: .public) \(message, privacy: .public)")
            return SleepEjectBatchResult(attempted: ["External drives"],
                                         success: [],
                                         failure: [("External drives", message)],
                                         remountTargets: [],
                                         manualAttemptID: nil)
        }
        if let expected = expectedManualIdentity {
            let selected = sleepSnapshot.volumes.filter { selectedVolumePaths?.contains($0.drive.url.path) == true }
            guard expected.session == diskIdentitySession, !selected.isEmpty,
                  selected.allSatisfy({ $0.identity.wholeDiskBSD == expected.wholeDiskBSD
                    && $0.identity.generation == expected.generation
                    && $0.identity.mediaRegistryEntryID == expected.mediaRegistryEntryID }) else {
                return SleepEjectBatchResult(attempted: [], success: [], failure: [],
                                             remountTargets: [], manualAttemptID: nil)
            }
        }
        let forceWasConfirmed = manualRecovery?.forceIfBusy == true || sleepRetry?.forceIfBusy == true
        if let retry = manualRecovery?.target {
            // Only one previously refused physical disk, with exactly the same mounted siblings,
            // can receive this consent. Never transfer it to a batch or a sleep command.
            guard !applyExcludeFilter, trigger == .ejectAndSleep, manualAttemptStartedAtNanoseconds == nil, sleepRetry == nil,
                  let manualResults, manualResults.batchScope == nil,
                  selectedVolumePaths == [retry.path], let original = expectedManualIdentity,
                  let selected = sleepSnapshot.volumes.first(where: { $0.drive.url.path == retry.path && $0.isEjectTarget }),
                  retry.matches(original, mountedVolumeBSDs: selected.identity.mountedVolumeBSDs),
                  !forceWasConfirmed || SettingsStore.manualForceEnabled else {
                return SleepEjectBatchResult(attempted: [], success: [], failure: [],
                                             remountTargets: [], manualAttemptID: nil)
            }
        }
        var candidates = sleepSnapshot.volumes.map {
            AutomaticEjectCandidate(drive: $0.drive,
                                    identity: $0.identity,
                                    isEjectTarget: $0.isEjectTarget)
        }
        if let selectedVolumePaths {
            candidates = candidates.filter {
                selectedVolumePaths.contains($0.drive.url.path)
            }
        }
        if let retryTargets {
            // Recheck against the authoritative DA snapshot used to construct the requests.
            // This also rejects an added sibling volume before a whole-disk unmount.
            candidates = retryTargets.compactMap { target in
                guard let volume = candidates.first(where: { $0.drive.url.path == target.path && $0.isEjectTarget }),
                      let disk = volume.identity,
                      target.matches(ManualDiskIdentity(session: diskIdentitySession, wholeDiskBSD: disk.wholeDiskBSD,
                                     generation: disk.generation, mediaRegistryEntryID: disk.mediaRegistryEntryID),
                                     mountedVolumeBSDs: disk.mountedVolumeBSDs) else {
                    manualResults?.record(key: target.path, name: target.name, outcome: .reselect)
                    return nil
                }
                return volume
            }
        }
        log.info("cycle \(operationID, privacy: .public) \(context, privacy: .public) eject list complete source=DA-atomic count=\(candidates.count, privacy: .public) elapsed=\(self.elapsedText(since: listStarted), privacy: .public)s")

        var preflightFailures: [(String, String)] = []
        var skippedForSleep: [(name: String, reason: ManualDiskOutcome)] = []
        var forcedInventoryRevision: UInt64?
        var forcedActivitySnapshot: ForcedSleepActivitySnapshot?
        var forcedMountedPhysicalDisks = Set<String>()
        var forcedBackingByVolumePath: [String: Set<String>] = [:]
        var forcedProtectionProbes: [ForcedSleepProtectionProbe] = []
        switch mode {
        case .established where applyExcludeFilter:
            let filterStarted = Date()
            let (kept, skipped, blocked) = AppDelegate.filterAutoEjectExclusions(candidates)
            candidates = kept
            preflightFailures = blocked.map {
                ($0.drive.name, "Protected disk identity was unresolved; automatic whole-disk unmount was blocked")
            }
            if skipped > 0 {
                log.info("cycle \(operationID, privacy: .public) \(context, privacy: .public) eject filtered out \(skipped, privacy: .public) excluded/protected disks elapsed=\(self.elapsedText(since: filterStarted), privacy: .public)s")
            }
        case .established:
            candidates = candidates.filter(\.isEjectTarget)
        case .forcedBestEffort:
            let filterStarted = Date()
            let originalCandidates = candidates
            let backingResolutions: [Set<String>?] = originalCandidates.map { candidate in
                let resolution = self.physicalWholeDiskResolution(
                    forVolumeURL: candidate.drive.url
                )
                return resolution.isComplete && !resolution.disks.isEmpty
                    ? resolution.disks
                    : nil
            }
            forcedProtectionProbes = originalCandidates.indices.map { index in
                ForcedSleepProtectionProbe(
                    volumePath: originalCandidates[index].drive.url.path,
                    volumeUUID: originalCandidates[index].drive.volumeUUID,
                    isEjectTarget: originalCandidates[index].isEjectTarget
                )
            }
            let protectionInputs = originalCandidates.indices.map { index in
                ForcedSleepPhysicalProtectionCandidate(
                    backingPhysicalDisks: backingResolutions[index],
                    isEjectTarget: originalCandidates[index].isEjectTarget,
                    isProtected: applyExcludeFilter
                        && AppDelegate.isAutomaticEjectProtected(originalCandidates[index])
                )
            }
            let decision = ForcedSleepPhysicalProtectionPolicy.evaluate(protectionInputs)
            for index in protectionInputs.indices where protectionInputs[index].isEjectTarget && protectionInputs[index].isProtected {
                skippedForSleep.append((originalCandidates[index].drive.name, .excluded))
            }
            preflightFailures.append(contentsOf: decision.blockedTargetIndices.sorted().map { index in
                (originalCandidates[index].drive.name,
                 "Physical backing identity was unresolved or shared with a protected volume")
            })
            candidates = decision.allowedTargetIndices.sorted().map { index in
                let candidate = originalCandidates[index]
                if let backing = backingResolutions[index] {
                    forcedBackingByVolumePath[candidate.drive.url.path] = backing
                }
                return candidate
            }
            forcedMountedPhysicalDisks = backingResolutions.compactMap { $0 }.reduce(
                into: Set<String>()
            ) { $0.formUnion($1) }
            if decision.skippedTargetCount > 0 {
                log.notice("cycle \(operationID, privacy: .public) forcedSleep filtered out \(decision.skippedTargetCount, privacy: .public) protected/ambiguous targets by true physical backing elapsed=\(self.elapsedText(since: filterStarted), privacy: .public)s")
            }

            if !candidates.isEmpty {
                let revision = sleepSnapshot.revision
                guard operationDeadline.timeIntervalSinceNow > 0,
                      DAInventory.shared.isCurrentSnapshotRevision(revision) else {
                    let message = "Disk Arbitration inventory changed during forced-sleep preflight"
                    log.notice("cycle \(operationID, privacy: .public) forcedSleep skipped all targets: \(message, privacy: .public)")
                    return SleepEjectBatchResult(
                        attempted: preflightFailures.map(\.0) + candidates.map { $0.drive.name },
                        success: [],
                        failure: preflightFailures + candidates.map { ($0.drive.name, message) },
                        remountTargets: [],
                        manualAttemptID: nil,
                        skippedForSleep: skippedForSleep
                    )
                }
                let activitySnapshot = DiskIOMonitor.shared.refreshedForcedSleepActivitySnapshot(
                    mountedPhysicalDisks: forcedMountedPhysicalDisks,
                    inventoryRevision: revision
                )
                guard DAInventory.shared.isCurrentSnapshotRevision(revision),
                      activitySnapshot.inventoryRevision == revision else {
                    let message = "Disk Arbitration inventory changed while forced-sleep activity was sampled"
                    log.notice("cycle \(operationID, privacy: .public) forcedSleep skipped all targets: \(message, privacy: .public)")
                    return SleepEjectBatchResult(
                        attempted: preflightFailures.map(\.0) + candidates.map { $0.drive.name },
                        success: [],
                        failure: preflightFailures + candidates.map { ($0.drive.name, message) },
                        remountTargets: [],
                        manualAttemptID: nil,
                        skippedForSleep: skippedForSleep
                    )
                }
                forcedInventoryRevision = revision
                forcedActivitySnapshot = activitySnapshot
            }
        }

        // Apply full protected-sibling closure first, then restrict the operation to the exact
        // connections that mounted while closed. An unrelated failed disk is never retried here.
        if let reconnectBatch {
            candidates = candidates.filter { candidate in
                guard let identity = candidate.identity else { return false }
                return reconnectBatch.targets.contains(SleepRemountTarget(
                    wholeDiskBSD: identity.wholeDiskBSD,
                    physicalGeneration: identity.generation,
                    mediaRegistryEntryID: identity.mediaRegistryEntryID
                ))
            }
        }
        let targets = candidates.map { candidate in
            SleepUnmountTarget(name: candidate.drive.name,
                               volumePath: candidate.drive.url.path,
                               wholeDiskBSD: candidate.identity?.wholeDiskBSD,
                               physicalGeneration: candidate.identity?.generation,
                               mediaRegistryEntryID: candidate.identity?.mediaRegistryEntryID,
                               mountedVolumeBSDs: candidate.identity?.mountedVolumeBSDs,
                               enforceProtectionClosure: applyExcludeFilter || manualResults?.batchScope == .quick)
        }
        let effectiveForceFallback: Bool
        var requests: [SleepUnmountRequest]
        var forcedBackingByRequestKey: [SleepUnmountGroupKey: Set<String>] = [:]
        switch mode {
        case .established:
            effectiveForceFallback = manualResults?.batchScope == nil && trigger.effectiveForceFallback(
                lidEnabled: SettingsStore.lidForceEnabled,
                confirmedManualRetry: forceWasConfirmed && SettingsStore.manualForceEnabled
            )
            requests = SleepUnmountPolicy.requests(
                for: targets,
                forceFallback: effectiveForceFallback
            )
        case .forcedBestEffort:
            effectiveForceFallback = ForcedSleepUnmountBatchPolicy.allowsForceFallback
            let initialRequests = ForcedSleepUnmountBatchPolicy.requests(for: targets)
            guard let activitySnapshot = forcedActivitySnapshot,
                  let inventoryRevision = forcedInventoryRevision else {
                requests = []
                break
            }
            let requestPlans: [(request: SleepUnmountRequest,
                                backing: Set<String>?,
                                assessment: ForcedSleepActivityAssessment)] = initialRequests.map { request in
                let backingResolutions = request.targets.map {
                    forcedBackingByVolumePath[$0.volumePath]
                }
                let assessment = ForcedSleepPhysicalRequestActivityPolicy.assessment(
                    backingResolutions: backingResolutions,
                    snapshot: activitySnapshot,
                    expectedInventoryRevision: inventoryRevision
                )
                let backing = MountedPhysicalDiskFilterPolicy.aggregate(backingResolutions)
                return (request, backing?.isEmpty == false ? backing : nil, assessment)
            }
            let eligibility = ForcedSleepPhysicalBatchEligibilityPolicy.evaluate(
                backingPhysicalDisksByRequest: requestPlans.map { $0.backing },
                assessments: requestPlans.map { $0.assessment }
            )
            let originalLabels = SleepUnmountBatchPresentationPolicy.labelsByRequest(initialRequests)
            func recordSkipped(_ request: SleepUnmountRequest, _ reason: ManualDiskOutcome) {
                for label in originalLabels[request.key] ?? request.targets.map(\.name) {
                    skippedForSleep.append((label, reason))
                }
            }
            for index in eligibility.ownershipBlockedRequestIndices.sorted() {
                let blocked = requestPlans[index]
                recordSkipped(blocked.request, .unchecked)
                log.notice("cycle \(operationID, privacy: .public) forcedSleep skipped ambiguous/unresolved physical ownership bsd=\(blocked.request.wholeDiskBSD ?? "-", privacy: .public) backing=\(blocked.backing?.sorted() ?? [], privacy: .public)")
            }
            for index in eligibility.activityBlockedRequestIndices.sorted() {
                let blocked = requestPlans[index]
                recordSkipped(blocked.request, blocked.assessment == .active ? .inUse : .unchecked)
                log.notice("cycle \(operationID, privacy: .public) forcedSleep skipped physical request bsd=\(blocked.request.wholeDiskBSD ?? "-", privacy: .public) activity=\(String(describing: blocked.assessment), privacy: .public)")
            }
            requests = eligibility.allowedRequestIndices.sorted().compactMap { index in
                let allowed = requestPlans[index]
                guard let backing = allowed.backing else { return nil }
                forcedBackingByRequestKey[allowed.request.key] = backing
                return allowed.request
            }
        }
        if let retry = sleepRetry {
            // Never carry consent across a replacement, a new sibling, a remount, or a new drive.
            // Exactly one original refusal must match each whole-disk request and vice versa.
            guard !applyExcludeFilter, trigger == .ejectAndSleep, manualAttemptStartedAtNanoseconds != nil,
                  manualResults?.requestsSleep == true, manualResults?.batchScope == nil,
                  manualRecovery == nil, selectedVolumePaths == nil, retryTargets == nil,
                  !retry.forceIfBusy || SettingsStore.manualForceEnabled,
                  !requests.isEmpty, requests.count == retry.targets.count,
                  Set(retry.targets.map(\.path)).count == requests.count,
                  requests.allSatisfy({ request in
                      guard let disk = Self.manualIdentity(for: request),
                            let siblings = request.mountedVolumeBSDs, !siblings.isEmpty else { return false }
                      let identity = ManualDiskIdentity(session: diskIdentitySession, wholeDiskBSD: disk.wholeDiskBSD,
                                                       generation: disk.physicalGeneration, mediaRegistryEntryID: disk.mediaRegistryEntryID)
                      return retry.targets.contains { target in
                          request.targets.contains { $0.volumePath == target.path }
                              && target.matches(identity, mountedVolumeBSDs: siblings)
                      }
                  }) else {
                let message = String(localized: "Disk state changed. Check the drives and try again.")
                return SleepEjectBatchResult(attempted: [], success: [],
                    failure: [(String(localized: "External drives"), message)], remountTargets: [], manualAttemptID: nil)
            }
        }
        let labelsByRequest = SleepUnmountBatchPresentationPolicy.labelsByRequest(requests)
        let safeScope: ManualBatchScope? = {
            if case .screenSaver = trigger { return .quick }
            return manualResults?.batchScope
        }()
        if let scope = safeScope, !requests.isEmpty {
            let retryWholes = retryTargets.map { _ in Set(requests.compactMap(\.wholeDiskBSD)) }
            let holds = manualBatchHolds(in: sleepSnapshot, scope: scope,
                                         retryWholes: retryWholes, deadline: operationDeadline)
            requests.removeAll { request in
                let reason: ManualDiskOutcome?
                if let whole = request.wholeDiskBSD { reason = holds[whole] } else { reason = .unchecked }
                guard let reason else { return false }
                let labels = labelsByRequest[request.key] ?? request.targets.map(\.name)
                for (target, label) in zip(request.targets, labels) {
                    if let manualResults {
                        manualResults.record(key: target.volumePath, name: label, outcome: reason)
                    } else {
                        preflightFailures.append((label, reason.title))
                    }
                }
                log.notice("cycle \(operationID, privacy: .public) batch kept \(request.wholeDiskBSD ?? "-", privacy: .public) reason=\(String(describing: reason), privacy: .public)")
                return true
            }
        }
        if let manualResults, !applyExcludeFilter, expectedManualIdentity == nil, manualAttemptStartedAtNanoseconds == nil {
            for request in requests {
                guard let disk = Self.manualIdentity(for: request), let siblings = request.mountedVolumeBSDs else { continue }
                let identity = ManualDiskIdentity(session: diskIdentitySession, wholeDiskBSD: disk.wholeDiskBSD,
                                                  generation: disk.physicalGeneration, mediaRegistryEntryID: disk.mediaRegistryEntryID)
                let labels = labelsByRequest[request.key] ?? request.targets.map(\.name)
                for (target, label) in zip(request.targets, labels) {
                    manualResults.rememberEjectTarget(.init(path: target.volumePath, name: label,
                                                           identity: identity, mountedVolumeBSDs: siblings))
                }
            }
        }
        let forcedSubmissionBackingByRequestKey = forcedBackingByRequestKey
        let forcedSubmissionInventoryRevision = forcedInventoryRevision
        let forcedSubmissionMountedPhysicalDisks = forcedMountedPhysicalDisks
        let forcedSubmissionProtectionProbes = forcedProtectionProbes
        let forcedSubmissionProbeIndexByPath = forcedProtectionProbes.enumerated().reduce(
            into: [String: Int]()
        ) { result, entry in
            result[entry.element.volumePath] = entry.offset
        }
        let attemptedRequestLabels = requests.flatMap {
            labelsByRequest[$0.key] ?? $0.targets.map(\.name)
        }
        let manualAttemptID: EjectAndSleepAttemptID?
        if let manualAttemptStartedAtNanoseconds {
            let identities = Set(requests.compactMap { Self.manualIdentity(for: $0) })
            guard identities.count == requests.count else {
                let message = "A stable physical disk identity was unavailable"
                return SleepEjectBatchResult(attempted: attemptedRequestLabels,
                                             success: [],
                                             failure: [("External drives", message)],
                                             remountTargets: [],
                                             manualAttemptID: nil)
            }
            manualAttemptID = beginManualEjectAndSleepAttempt(
                targets: identities,
                startedAtNanoseconds: manualAttemptStartedAtNanoseconds
            )
            guard manualAttemptID != nil else {
                let message = "Another Eject and Sleep request is still active or pending"
                return SleepEjectBatchResult(attempted: attemptedRequestLabels,
                                             success: [],
                                             failure: [("External drives", message)],
                                             remountTargets: [],
                                             manualAttemptID: nil)
            }
        } else {
            manualAttemptID = nil
        }
        let eligibleTargetCount = requests.reduce(0) { $0 + $1.targets.count }
        log.info("cycle \(operationID, privacy: .public) \(context, privacy: .public) eject targets count=\(eligibleTargetCount, privacy: .public) physicalRequests=\(requests.count, privacy: .public) trigger=\(trigger.logLabel, privacy: .public) forceAllowed=\(effectiveForceFallback, privacy: .public) names=\(attemptedRequestLabels, privacy: .public) bsds=\(requests.compactMap { $0.wholeDiskBSD }.sorted(), privacy: .public)")
        guard !requests.isEmpty else {
            return SleepEjectBatchResult(attempted: preflightFailures.map(\.0),
                                         success: [],
                                         failure: preflightFailures,
                                         remountTargets: [],
                                         manualAttemptID: manualAttemptID,
                                         skippedForSleep: skippedForSleep)
        }

        func forcedSubmissionAuthorizer(
            for request: SleepUnmountRequest
        ) -> SleepDAUnmountSubmissionAuthorizer? {
            guard case .forcedBestEffort = mode,
                  forcedSubmissionBackingByRequestKey[request.key] != nil,
                  let inventoryRevision = forcedSubmissionInventoryRevision else { return nil }
            return { requestWasForced, submission in
                guard ForcedSleepSubmissionModePolicy.allows(
                    requestWasForced: requestWasForced
                ) else {
                    return .denied("forced-sleep normal-only policy will not join a force request")
                }
                guard ForcedSleepEject.allowsEject else {
                    return .denied("forced-sleep experiment was disabled before request submission")
                }
                guard operationDeadline.timeIntervalSinceNow > 0 else {
                    return .denied("forced-sleep deadline expired before request submission")
                }
                guard DAInventory.shared.isCurrentSnapshotRevision(inventoryRevision) else {
                    return .denied("Disk Arbitration inventory changed before request submission")
                }
                submission()
                return .submitted
            }
        }

        func forcedFinalBatchDenialReasons() -> [String?] {
            func denyAll(_ reason: String) -> [String?] {
                Array(repeating: Optional(reason), count: requests.count)
            }
            guard case .forcedBestEffort = mode,
                  let inventoryRevision = forcedSubmissionInventoryRevision else {
                return denyAll("forced-sleep final inventory identity was unavailable")
            }
            guard ForcedSleepEject.allowsEject else {
                return denyAll("forced-sleep experiment was disabled before request submission")
            }
            guard operationDeadline.timeIntervalSinceNow > 0 else {
                return denyAll("forced-sleep deadline expired before request submission")
            }
            guard DAInventory.shared.isCurrentSnapshotRevision(inventoryRevision) else {
                return denyAll("Disk Arbitration inventory changed before request submission")
            }

            // One latest full physical/protection snapshot is shared by every request. This keeps
            // an active or newly protected sibling from being missed by an earlier per-request poll.
            let currentProtectionBackings: [Set<String>?] =
                forcedSubmissionProtectionProbes.map { probe in
                let resolution = self.physicalWholeDiskResolution(
                    forVolumeURL: URL(fileURLWithPath: probe.volumePath)
                )
                return resolution.isComplete && !resolution.disks.isEmpty
                    ? resolution.disks
                    : nil
            }
            let currentProtectionInputs = forcedSubmissionProtectionProbes.indices.map { index in
                let probe = forcedSubmissionProtectionProbes[index]
                return ForcedSleepPhysicalProtectionCandidate(
                    backingPhysicalDisks: currentProtectionBackings[index],
                    isEjectTarget: probe.isEjectTarget,
                    isProtected: ExcludedVolumes.isExcluded(probe.volumeUUID)
                        || ExternalDrive.isTimeMachineDisk(
                            volumeURL: URL(fileURLWithPath: probe.volumePath)
                        )
                )
            }
            let currentProtection = ForcedSleepPhysicalProtectionPolicy.evaluate(
                currentProtectionInputs
            )
            let currentBackingResolutionsByRequest: [[Set<String>?]] = requests.map { request in
                request.targets.map { target in
                    guard let index = forcedSubmissionProbeIndexByPath[target.volumePath]
                    else { return nil }
                    return currentProtectionBackings[index]
                }
            }
            let currentBackingByRequest: [Set<String>?] =
                currentBackingResolutionsByRequest.map { resolutions in
                guard let backing = MountedPhysicalDiskFilterPolicy.aggregate(resolutions),
                      !backing.isEmpty else { return nil }
                return backing
            }
            let currentOwnership = ForcedSleepPhysicalRequestUniquenessPolicy.evaluate(
                backingPhysicalDisksByRequest: currentBackingByRequest
            )
            let refreshedActivity = DiskIOMonitor.shared
                .refreshedForcedSleepActivitySnapshot(
                    mountedPhysicalDisks: forcedSubmissionMountedPhysicalDisks,
                    inventoryRevision: inventoryRevision
                )

            guard ForcedSleepEject.allowsEject,
                  operationDeadline.timeIntervalSinceNow > 0,
                  DAInventory.shared.isCurrentSnapshotRevision(inventoryRevision),
                  refreshedActivity.inventoryRevision == inventoryRevision else {
                return denyAll(
                    "physical disk activity or inventory certainty changed before request submission"
                )
            }
            return requests.enumerated().map { requestIndex, request -> String? in
                let requestProbeIndices = Set(request.targets.compactMap {
                    forcedSubmissionProbeIndexByPath[$0.volumePath]
                })
                guard requestProbeIndices.count == request.targets.count else {
                    return "forced-sleep protection probe identity was incomplete"
                }
                guard ForcedSleepProtectionRevalidationPolicy.allowsSubmission(
                    requestTargetIndices: requestProbeIndices,
                    currentDecision: currentProtection
                ) else {
                    return "physical protection state changed before request submission"
                }
                guard currentOwnership.allowedRequestIndices.contains(requestIndex) else {
                    return "physical request ownership changed or became ambiguous before submission"
                }
                guard let expectedBacking = forcedSubmissionBackingByRequestKey[request.key],
                      let currentBacking = currentBackingByRequest[requestIndex],
                      currentBacking == expectedBacking else {
                    return "physical backing identity changed before request submission"
                }
                let assessment = ForcedSleepPhysicalRequestActivityPolicy.assessment(
                    backingResolutions: currentBackingResolutionsByRequest[requestIndex],
                    snapshot: refreshedActivity,
                    expectedInventoryRevision: inventoryRevision
                )
                guard assessment == .idle else {
                    return "physical disk activity was active or uncertain before submission"
                }
                return nil
            }
        }

        let preparedForcedRequestsByKey: [SleepUnmountGroupKey: PreparedSleepDAUnmount]
        if case .forcedBestEffort = mode {
            // Own DA callbacks cannot overtake the rest of this batch: tracking starts first, then
            // every final authorizer + normal request is issued in one DA serial-queue turn.
            requests.forEach { _ in sleepUnmountActivityTracker.begin() }
            let preparationTimeout = max(0, operationDeadline.timeIntervalSinceNow)
            let preparations = requests.map { request in
                let authorizer = forcedSubmissionAuthorizer(for: request) ?? { _, _ in
                    .denied("forced-sleep submission authorizer was unavailable")
                }
                return SleepDAUnmountPreparation(
                    requestKey: request.key,
                    isSingleManualEject: false,
                    volumePath: request.representativeVolumePath ?? "-",
                    wholeDiskBSDName: request.wholeDiskBSD,
                    expectedGeneration: request.physicalGeneration,
                    expectedMediaRegistryEntryID: request.mediaRegistryEntryID,
                    expectedMountedVolumeBSDs: request.mountedVolumeBSDs,
                    enforceProtectionClosure: request.enforceProtectionClosure,
                    force: false,
                    forceClaimLedger: nil,
                    timeout: preparationTimeout,
                    submissionDeadline: operationDeadline,
                    operationID: operationID,
                    context: context,
                    submissionAuthorizer: authorizer
                )
            }
            let prepared = DAInventory.shared.prepareForcedSleepUnmountBatch(
                preparations,
                finalDenialReasons: forcedFinalBatchDenialReasons
            )
            preparedForcedRequestsByKey = Dictionary(
                uniqueKeysWithValues: zip(requests.map(\.key), prepared)
            )
        } else {
            preparedForcedRequestsByKey = [:]
        }

        for (index, failure) in preflightFailures.enumerated() {
            manualResults?.record(key: "preflight-\(index)", name: failure.0, outcome: .failed)
        }
        let lock = NSLock()
        var success: [String] = []
        var failure = preflightFailures
        var remountTargets = Set<SleepRemountTarget>()
        var usedForce = false
        var completedRequestKeys = Set<SleepUnmountGroupKey>()
        let batchReturnState = SleepEjectBatchReturnState()
        let group = DispatchGroup()
        let parallelQueue = DispatchQueue(label: "com.yongza.ejectdrives.sleep.parallel",
                                          attributes: .concurrent)
        // A refresh/retry gets its own inventory. Workers still submit and wait independently.
        let lidBatch: DAInventory.LidUnmountBatch? = {
            guard case .established = mode, trigger == .lidClose else { return nil }
            return DAInventory.LidUnmountBatch()
        }()

        for request in requests {
            let names = labelsByRequest[request.key] ?? request.targets.map(\.name)
            let recordOutcome: (ManualDiskOutcome) -> Void = { outcome in
                guard let manualResults else { return }
                for (target, label) in zip(request.targets, names) {
                    manualResults.record(key: target.volumePath, name: label, outcome: outcome)
                }
            }
            recordOutcome(.pending)
            // Retain before dispatch so a scheduler-stalled worker still blocks any overlapping
            // automatic wake relaunch, including a manual request superseded by real sleep.
            if case .established = mode {
                sleepUnmountActivityTracker.begin()
            }
            group.enter()
            parallelQueue.async {
                defer { group.leave() }
                let started = Date()
                let volumePath = request.representativeVolumePath ?? "-"
                log.info("cycle \(operationID, privacy: .public) → \(context, privacy: .public) unmount start names=\(names, privacy: .public) at \(volumePath, privacy: .public) bsd=\(request.wholeDiskBSD ?? "-", privacy: .public) generation=\(request.physicalGeneration.map(String.init) ?? "-", privacy: .public) forceFallback=\(request.allowsForceFallback, privacy: .public)")
                let submissionAuthorizer: SleepDAUnmountSubmissionAuthorizer? = {
                    if let startedAt = manualAttemptStartedAtNanoseconds {
                        return { forced, submission in
                            guard !forced || (sleepRetry?.forceIfBusy == true && request.allowsForceFallback
                                              && SettingsStore.manualForceEnabled) else {
                                return .denied("Eject and Sleep force was not explicitly authorized for this disk")
                            }
                            return self.authorizeManualEjectAndSleepUnmountSubmission(
                                startedAtNanoseconds: startedAt,
                                submission: submission
                            )
                        }
                    }
                    if let generation = reconnectBatch?.lidGeneration ?? lidGeneration {
                        return { forced, submission in
                            self.authorizeLidSubmission(generation, forced: forced, submission: submission)
                        }
                    }
                    if trigger == .lidClose {
                        // A stale lid event without its physical close generation cannot authorize a force.
                        return { _, _ in .denied("missing closed-lid generation") }
                    }
                    if let generation = displayGeneration {
                        return { forced, submission in
                            self.autoEjectStateLock.lock()
                            defer { self.autoEjectStateLock.unlock() }
                            guard !forced, DisplaySleepEject.enabled, !AutoEjectPause.isPaused,
                                  self.sleepEpisodeCoordinator.currentDisplayGeneration == generation else {
                                return .denied("display woke or display-sleep eject disabled")
                            }
                            submission()
                            return .submitted
                        }
                    }
                    if case let .screenSaver(generation) = trigger {
                        return { forced, submission in
                            self.authorizeScreenSaverSubmission(generation, forced: forced, submission: submission)
                        }
                    }
                    if manualResults?.batchScope != nil {
                        return { forced, submission in
                            guard !forced else { return .denied("batch eject cannot join a force request") }
                            submission()
                            return .submitted
                        }
                    }
                    if let forced = forcedSubmissionAuthorizer(for: request) { return forced }
                    if expectedManualIdentity != nil {
                        return { forced, submission in
                            guard !forced || (forceWasConfirmed && SettingsStore.manualForceEnabled) else {
                                return .denied("manual force was not explicitly authorized")
                            }
                            submission()
                            return .submitted
                        }
                    }
                    guard applyExcludeFilter else { return nil }
                    return { _, submission in
                        guard !AutoEjectPause.isPaused else { return .denied("auto-eject paused") }
                        submission()
                        return .submitted
                    }
                }()
                let preparedNormalRequest: PreparedSleepDAUnmount? = {
                    guard case .forcedBestEffort = mode else { return nil }
                    return preparedForcedRequestsByKey[request.key]
                        ?? .unavailable("forced-sleep batch preparation result was missing")
                }()
                let rememberRefusal = {
                    guard let manualResults, manualResults.batchScope == nil, !forceWasConfirmed,
                          let disk = Self.manualIdentity(for: request),
                          let siblings = request.mountedVolumeBSDs, !siblings.isEmpty,
                          let target = request.targets.first(where: { target in
                              sleepSnapshot.volumes.contains { $0.isEjectTarget && $0.drive.url.path == target.volumePath }
                          }) else { return }
                    let identity = ManualDiskIdentity(session: self.diskIdentitySession, wholeDiskBSD: disk.wholeDiskBSD,
                                                      generation: disk.physicalGeneration, mediaRegistryEntryID: disk.mediaRegistryEntryID)
                    manualResults.rememberBusyRefusal(.init(path: target.volumePath, name: names.joined(separator: ", "),
                                                             identity: identity, mountedVolumeBSDs: siblings),
                                                      paths: request.targets.map(\.volumePath))
                }
                let result = self.unmountRequestForSleep(volumePath: volumePath,
                                                         requestKey: request.key,
                                                         isSingleManualEject: expectedManualIdentity != nil,
                                                         wholeDiskBSDName: request.wholeDiskBSD,
                                                         expectedGeneration: request.physicalGeneration,
                                                         expectedMediaRegistryEntryID: request.mediaRegistryEntryID,
                                                         expectedMountedVolumeBSDs: request.mountedVolumeBSDs,
                                                         enforceProtectionClosure: request.enforceProtectionClosure,
                                                         allowForceFallback: request.allowsForceFallback,
                                                         forceClaims: forceClaims,
                                                         operationID: operationID,
                                                         context: context,
                                                         deadline: operationDeadline,
                                                         manualStartedAtNanoseconds: manualAttemptStartedAtNanoseconds,
                                                         preparedNormalRequest: preparedNormalRequest,
                                                         lidBatch: lidBatch,
                                                         submissionAuthorizer: submissionAuthorizer,
                                                         allowTimeoutForce: trigger == .lidClose,
                                                         onNormalBusy: rememberRefusal,
                                                         onManualOutcome: recordOutcome,
                                                         onWaiterTimeout: manualAttemptID.map { attemptID in
                                                             { requestWasForced in
                                                                 if requestWasForced,
                                                                    let identity = Self.manualIdentity(for: request) {
                                                                     self.recordManualEjectAndSleepEvent(
                                                                         .forceStarted,
                                                                         identity: identity,
                                                                         attemptID: attemptID
                                                                     )
                                                                 }
                                                                 self.expireManualEjectAndSleepAttempt(attemptID)
                                                             }
                                                         },
                                                         onLateTerminal: manualAttemptID.flatMap { attemptID in
                                                             Self.manualIdentity(for: request).map { identity in
                                                                 { event in
                                                                     let record = self.recordManualEjectAndSleepEvent(
                                                                         event,
                                                                         identity: identity,
                                                                         attemptID: attemptID
                                                                     )
                                                                     if case .clean = event,
                                                                        record.accepted,
                                                                        !record.transferredToAutomaticWake {
                                                                         let target = Self.sleepRemountTarget(
                                                                             for: identity
                                                                         )
                                                                         switch remountDestination {
                                                                         case .currentAutomaticWake:
                                                                             self.recordAutomaticUnmountTargets(
                                                                                 [target],
                                                                                 operationID: operationID,
                                                                                 reason: "\(context)LateClean"
                                                                             )
                                                                         case .nextWake:
                                                                             self.recordNextWakeUnmountTargets(
                                                                                 [target],
                                                                                 operationID: operationID,
                                                                                 reason: "\(context)LateClean"
                                                                             )
                                                                         }
                                                                     }
                                                                     self.presentLateManualEjectAndSleepEvent(
                                                                         event,
                                                                         names: names,
                                                                         record: record
                                                                     )
                                                                 }
                                                             }
                                                         },
                                                         onLateCleanTarget: { target in
                                                             switch remountDestination {
                                                             case .currentAutomaticWake:
                                                                 self.recordAutomaticUnmountTargets(
                                                                     [target],
                                                                     operationID: operationID,
                                                                     reason: "\(context)LateClean"
                                                                 )
                                                             case .nextWake:
                                                                 self.recordNextWakeUnmountTargets(
                                                                     [target],
                                                                     operationID: operationID,
                                                                     reason: "\(context)LateClean"
                                                                 )
                                                             }
                                                         },
                                                         onPendingRequestTerminal: {
                                                             self.sleepUnmountActivityTracker.finish()
                                                         },
                                                         lateSuccessRecordingPolicy: mode.lateSuccessRecordingPolicy)
                let outcome: ManualDiskOutcome = result.success ? (result.requestWasForced ? .forced : .ejected)
                    : (result.awaitsPendingRequestTerminal ? .pending : .failed)
                recordOutcome(outcome)
                let elapsed = Date().timeIntervalSince(started)
                let manualTerminalRecord = manualAttemptID.flatMap { attemptID in
                    Self.manualIdentity(for: request).flatMap { identity in
                        self.recordManualEjectAndSleepResult(
                            result,
                            identity: identity,
                            attemptID: attemptID,
                            forceWasAllowed: request.allowsForceFallback
                        )
                    }
                }
                let cleanTarget: SleepRemountTarget? = {
                    let timing: SleepUnmountCleanSuccessTiming = Date() <= operationDeadline
                        ? .beforeTimeout
                        : .afterTimeout
                    let shouldRecord: Bool
                    switch mode {
                    case .established:
                        shouldRecord = result.success
                            && mode.lateSuccessRecordingPolicy.shouldRecordCleanSuccess(
                                timing: timing
                            )
                    case .forcedBestEffort:
                        shouldRecord = ForcedSleepCleanSuccessPolicy.shouldRecord(
                            callbackSucceeded: result.success,
                            requestWasForced: result.requestWasForced,
                            timing: timing
                        )
                    }
                    guard shouldRecord,
                          let bsd = request.wholeDiskBSD,
                          let generation = request.physicalGeneration,
                          let entryID = request.mediaRegistryEntryID else { return nil }
                    return SleepRemountTarget(wholeDiskBSD: bsd,
                                              physicalGeneration: generation,
                                              mediaRegistryEntryID: entryID)
                }()
                lock.lock()
                completedRequestKeys.insert(request.key)
                let finishedAfterBatchReturn = batchReturnState.hasReturned
                let acceptedCleanSuccess = result.success && cleanTarget != nil
                if acceptedCleanSuccess {
                    usedForce = usedForce || result.requestWasForced
                    success.append(contentsOf: names)
                    if let cleanTarget {
                        remountTargets.insert(cleanTarget)
                    }
                } else {
                    let message: String
                    if result.success, result.requestWasForced,
                       case .forcedBestEffort = mode {
                        message = "Clean callback belonged to a force request and was not accepted by the normal-only forced-sleep policy"
                    } else if result.success {
                        message = "Clean unmount confirmation arrived after the forced-sleep deadline"
                    } else {
                        message = result.errorMessage ?? String(localized: "Unknown error")
                    }
                    failure.append(contentsOf: names.map { ($0, message) })
                }
                lock.unlock()

                if EjectAndSleepLateTerminalPresentationPolicy.shouldPresent(
                    batchHasReturned: finishedAfterBatchReturn,
                    hasTerminalRecord: manualTerminalRecord != nil
                ), let manualTerminalRecord {
                    self.presentLateManualEjectAndSleepEvent(
                        manualTerminalRecord.event,
                        names: names,
                        record: manualTerminalRecord.record
                    )
                }

                if let cleanTarget {
                    switch (remountDestination, finishedAfterBatchReturn) {
                    case (.nextWake, _):
                        // Record before releasing activity ownership so a simultaneous wake cannot
                        // consume an empty ledger and postpone any manual remount by another cycle.
                        self.recordNextWakeUnmountTargets(
                            [cleanTarget],
                            operationID: operationID,
                            reason: finishedAfterBatchReturn
                                ? "\(context)LateWorker"
                                : context
                        )
                    case (.currentAutomaticWake, true)
                        where manualAttemptID == nil
                        && mode.lateSuccessRecordingPolicy.shouldRecordCleanSuccess(
                            timing: .afterTimeout
                        ):
                        // A scheduler stall may outlive the caller's hard deadline even though the
                        // DA callback itself is clean. Preserve the automatic wake ownership.
                        self.recordAutomaticUnmountTargets([cleanTarget],
                                                           operationID: operationID,
                                                           reason: "\(context)LateWorker")
                    case (.currentAutomaticWake, _):
                        break
                    }
                }

                if !result.awaitsPendingRequestTerminal {
                    self.sleepUnmountActivityTracker.finish()
                }

                if acceptedCleanSuccess {
                    log.info("cycle \(operationID, privacy: .public) ✓ \(context, privacy: .public) clean unmount OK names=\(names, privacy: .public) elapsed=\(String(format: "%.2f", elapsed), privacy: .public)s")
                } else {
                    let diagnostic: String
                    if result.success, result.requestWasForced,
                       case .forcedBestEffort = mode {
                        diagnostic = "clean callback came from a force request"
                    } else if result.success {
                        diagnostic = "clean confirmation crossed forced-sleep deadline"
                    } else {
                        diagnostic = result.errorMessage ?? "unknown"
                    }
                    log.error("cycle \(operationID, privacy: .public) ✗ \(context, privacy: .public) clean unmount UNCONFIRMED names=\(names, privacy: .public) elapsed=\(String(format: "%.2f", elapsed), privacy: .public)s error=\(diagnostic, privacy: .public)")
                }
            }
        }

        let waitStarted = Date()
        let groupWaitBudget = remainingSleepOperationBudget(
            wallDeadline: operationDeadline,
            manualStartedAtNanoseconds: manualAttemptStartedAtNanoseconds
        )
        let groupCompleted = group.wait(timeout: .now() + groupWaitBudget) == .success
        if !groupCompleted, let manualAttemptID {
            expireManualEjectAndSleepAttempt(manualAttemptID)
        }
        lock.lock()
        batchReturnState.hasReturned = true
        let completedSuccess = success
        var completedFailure = failure
        let completedRemountTargets = remountTargets
        let completedWithForce = usedForce
        let unfinishedNames = SleepUnmountBatchPresentationPolicy.unfinishedLabels(
            requests: requests,
            completedRequestKeys: completedRequestKeys,
            labelsByRequest: labelsByRequest
        )
        if !groupCompleted {
            let message = "The unmount deadline expired while a disk request was still pending"
            completedFailure.append(contentsOf: unfinishedNames.sorted().map { ($0, message) })
        }
        lock.unlock()
        log.info("cycle \(operationID, privacy: .public) \(context, privacy: .public) eject wait complete bounded=\(groupCompleted, privacy: .public) elapsed=\(self.elapsedText(since: waitStarted), privacy: .public)s success=\(completedSuccess.count, privacy: .public) failure=\(completedFailure.count, privacy: .public) remountTargets=\(completedRemountTargets.sorted(), privacy: .public)")
        DiskMenuSnapshotCache.invalidate()
        log.info("cycle \(operationID, privacy: .public) \(context, privacy: .public) eject snapshot invalidated; warm skipped")
        return SleepEjectBatchResult(
            attempted: preflightFailures.map(\.0) + attemptedRequestLabels,
            success: completedSuccess,
            failure: completedFailure,
            remountTargets: completedRemountTargets,
            manualAttemptID: manualAttemptID,
            usedForce: completedWithForce,
            skippedForSleep: skippedForSleep
        )
    }

    /// Automatic paths preserve their existing wall deadline. Manual Eject and Sleep uses only the
    /// same monotonic ten-second budget as its policy, so a wall-clock adjustment cannot shorten or
    /// extend the user's deadline.
    private func remainingSleepOperationBudget(
        wallDeadline: Date,
        manualStartedAtNanoseconds: UInt64?
    ) -> TimeInterval {
        let wallRemaining = max(0, wallDeadline.timeIntervalSinceNow)
        guard let manualStartedAtNanoseconds else { return wallRemaining }
        let monotonicRemaining = EjectAndSleepDeadline(
            startedAtNanoseconds: manualStartedAtNanoseconds
        ).remainingNanoseconds(at: DispatchTime.now().uptimeNanoseconds)
        return TimeInterval(monotonicRemaining) / 1_000_000_000
    }

    /// User-commanded individual unmount. It uses the same public Whole-disk DA path as every
    /// sleep trigger and records an exact remount target for the next wake boundary.
    private func manualWholeDiskUnmount(
        volumePath: String,
        expectedIdentity: ManualDiskIdentity,
        manualResults: ManualDiskResultLedger,
        manualRecovery: ManualEjectRecovery? = nil,
        operationID: String? = nil
    ) -> ManualDiskOutcome {
        characterPromotionDiskActivity.begin()
        defer { characterPromotionDiskActivity.end() }
        let operation = operationID ?? newOperationID(reason: "manualEject")
        let result = ejectAllForSleep(
            operationID: operation,
            applyExcludeFilter: false,
            context: "manualEject",
            trigger: .ejectAndSleep,
            forceClaims: SleepEpisodeForceClaimLedger(),
            deadline: Date().addingTimeInterval(24),
            selectedVolumePaths: Set([volumePath]),
            remountDestination: .nextWake,
            manualRecovery: manualRecovery,
            expectedManualIdentity: expectedIdentity,
            manualResults: manualResults
        )
        if !result.success.isEmpty {
            let forced = manualResults.snapshot.contains { $0.outcome == .forced }
            return forced ? .forced : .ejected
        }
        if result.attempted.isEmpty, result.failure.isEmpty {
            log.notice("cycle \(operation, privacy: .public) manual Whole target already unmounted: \(volumePath, privacy: .public)")
            return .absent
        }
        // Only this command's own request can justify a pending result.
        return manualResults.snapshot.first?.outcome ?? .failed
    }

    private func unmountRequestForSleep(volumePath: String,
                                        requestKey: SleepUnmountGroupKey,
                                        isSingleManualEject: Bool = false,
                                        wholeDiskBSDName: String?,
                                        expectedGeneration: UInt64?,
                                        expectedMediaRegistryEntryID: UInt64?,
                                        expectedMountedVolumeBSDs: Set<String>?,
                                        enforceProtectionClosure: Bool,
                                        allowForceFallback: Bool,
                                        forceClaims: SleepEpisodeForceClaimLedger,
                                        operationID: String? = nil,
                                        context: String = "sleep",
                                        deadline: Date,
                                        manualStartedAtNanoseconds: UInt64? = nil,
                                        preparedNormalRequest: PreparedSleepDAUnmount? = nil,
                                        lidBatch: DAInventory.LidUnmountBatch? = nil,
                                        submissionAuthorizer: SleepDAUnmountSubmissionAuthorizer? = nil,
                                        allowTimeoutForce: Bool = true,
                                        onNormalBusy: (() -> Void)? = nil,
                                        onManualOutcome: ((ManualDiskOutcome) -> Void)? = nil,
                                        onWaiterTimeout: ((Bool) -> Void)? = nil,
                                        onLateTerminal: ((EjectAndSleepDiskEvent) -> Void)? = nil,
                                        onLateCleanTarget: ((SleepRemountTarget) -> Void)? = nil,
                                        onPendingRequestTerminal: (() -> Void)? = nil,
                                        lateSuccessRecordingPolicy: SleepUnmountLateSuccessRecordingPolicy =
                                            .preserveAutomaticRemountOwnership)
        -> SleepUnmountAttemptResult {
        let operation = operationID ?? "-"
        let normalBudget = remainingSleepOperationBudget(
            wallDeadline: deadline,
            manualStartedAtNanoseconds: manualStartedAtNanoseconds
        )
        guard PreparedSleepUnmountDeadlinePolicy.shouldEnterWait(
            hasPreparedRequest: preparedNormalRequest != nil,
            remainingBudget: normalBudget
        ) else {
            return SleepUnmountAttemptResult(
                success: false,
                errorMessage: "Automatic unmount deadline expired before the request could start",
                dissenterStatus: nil,
                requestWasForced: false,
                status: .deadlineExpired
            )
        }
        let coordinator = SleepUnmountEscalationCoordinator()
        let pendingRequests = SleepUnmountPendingRequestSet()

        func rawWait(
            force: Bool,
            timeout: TimeInterval,
            preparedRequest: PreparedSleepDAUnmount? = nil
        ) -> SleepDAUnmountWaitResult {
            if let preparedRequest {
                return DAInventory.shared.waitForPreparedSleepUnmount(
                    preparedRequest,
                    timeout: timeout
                )
            }
            let requestAuthorizer: SleepDAUnmountSubmissionAuthorizer?
            if force {
                // The permission fallback continues the same claimed request on the same DA queue.
                var forceClaimed = false
                requestAuthorizer = { requestWasForced, submission in
                    guard requestWasForced else {
                        return .denied("Force authorization received a normal request")
                    }
                    // This closure runs on DAInventory's serial queue at the join/submission
                    // boundary. Any normal callback already ahead of it has therefore updated the
                    // coordinator and invalidates this destructive request before it can start.
                    var didSubmit = false
                    func approved() {
                        guard !didSubmit, coordinator.terminalSnapshot() == nil,
                              forceClaimed || coordinator.claimForceSubmission() else { return }
                        forceClaimed = true
                        didSubmit = true
                        submission()
                    }
                    if let submissionAuthorizer {
                        if case let .denied(reason) = submissionAuthorizer(requestWasForced, approved) {
                            return .denied(reason)
                        }
                    } else {
                        approved()
                    }
                    return didSubmit ? .submitted : .denied("DA normal Whole completed before Force submission")
                }
            } else {
                requestAuthorizer = submissionAuthorizer
            }
            return DAInventory.shared.unmountForSleep(
                volumePath: volumePath,
                isSingleManualEject: isSingleManualEject,
                wholeDiskBSDName: wholeDiskBSDName,
                expectedGeneration: expectedGeneration,
                expectedMediaRegistryEntryID: expectedMediaRegistryEntryID,
                expectedMountedVolumeBSDs: expectedMountedVolumeBSDs,
                enforceProtectionClosure: enforceProtectionClosure,
                force: force,
                requestKey: requestKey,
                forceClaimLedger: force ? forceClaims : nil,
                timeout: timeout,
                submissionDeadline: deadline,
                operationID: operation,
                context: context,
                lidBatch: lidBatch,
                submissionAuthorizer: requestAuthorizer
            )
        }

        func escalationEvent(
            for evidence: SleepDAUnmountEvidence,
            requestWasForced: Bool
        ) -> SleepUnmountEscalationEvent {
            switch (requestWasForced, evidence) {
            case (false, .callbackSuccess):
                return .normalCallbackSuccess
            case let (false, .callbackFailure(status, _)):
                return .normalCallbackFailure(status)
            case (false, .disconnectedBeforeCallback):
                return .normalDisconnected
            case (true, .callbackSuccess):
                return .forceCallbackSuccess
            case let (true, .callbackFailure(status, _)):
                return .forceCallbackFailure(status)
            case (true, .disconnectedBeforeCallback):
                return .forceDisconnected
            }
        }

        func consume(
            _ evidence: SleepDAUnmountEvidence,
            requestWasForced: Bool,
            allowsForce: Bool? = nil
        ) -> SleepUnmountEscalationAction {
            coordinator.consume(
                escalationEvent(for: evidence, requestWasForced: requestWasForced),
                terminal: .evidence(evidence, requestWasForced: requestWasForced),
                allowsForceFallback: allowsForce ?? allowForceFallback
            )
        }

        func remountTarget() -> SleepRemountTarget? {
            guard let wholeDiskBSDName,
                  let expectedGeneration,
                  let expectedMediaRegistryEntryID else { return nil }
            return SleepRemountTarget(
                wholeDiskBSD: wholeDiskBSDName,
                physicalGeneration: expectedGeneration,
                mediaRegistryEntryID: expectedMediaRegistryEntryID
            )
        }

        func terminalIsClean(_ terminal: SleepUnmountEscalationTerminal?) -> Bool {
            guard case .evidence(.callbackSuccess, _) = terminal else { return false }
            return true
        }

        func observe(_ request: PendingSleepDAUnmount) {
            pendingRequests.track(request) { evidence in
                // The waiting worker alone owns escalation. An observer can settle the
                // existing request but cannot carry out a new force action after it returns.
                let action = consume(evidence, requestWasForced: request.force, allowsForce: false)
                if case .callbackSuccess = evidence {
                    onManualOutcome?(request.force ? .forced : .ejected)
                }
                guard case .callbackSuccess = evidence,
                      action == .none,
                      !terminalIsClean(coordinator.terminalSnapshot()),
                      let target = remountTarget() else { return }
                log.notice("cycle \(operation, privacy: .public) \(context, privacy: .public) clean callback arrived after the logical Force result; preserving wake remount target=\(target.wholeDiskBSD, privacy: .public)")
                onLateCleanTarget?(target)
            }
        }

        func attempt(
            from terminal: SleepUnmountEscalationTerminal,
            awaitsPending: Bool
        ) -> SleepUnmountAttemptResult {
            switch terminal {
            case let .evidence(.callbackSuccess, requestWasForced):
                log.notice("cycle \(operation, privacy: .public) \(context, privacy: .public) unmount completion accepted target=\(wholeDiskBSDName ?? volumePath, privacy: .public) actualMode=\(requestWasForced ? "force" : "normal", privacy: .public)")
                return SleepUnmountAttemptResult(
                    success: true,
                    errorMessage: nil,
                    dissenterStatus: nil,
                    requestWasForced: requestWasForced,
                    status: .clean,
                    awaitsPendingRequestTerminal: awaitsPending
                )
            case let .evidence(.callbackFailure(status, reason), requestWasForced):
                if !requestWasForced && status.isForceEligible { onNormalBusy?() }
                log.notice("cycle \(operation, privacy: .public) \(context, privacy: .public) DA unmount declined actualMode=\(requestWasForced ? "force" : "normal", privacy: .public) status=0x\(String(status.rawValue, radix: 16, uppercase: true), privacy: .public) reason=\(reason, privacy: .public)")
                return SleepUnmountAttemptResult(
                    success: false,
                    errorMessage: "DA unmount declined: \(reason)",
                    dissenterStatus: status,
                    requestWasForced: requestWasForced,
                    status: .declined(status),
                    awaitsPendingRequestTerminal: awaitsPending
                )
            case let .evidence(.disconnectedBeforeCallback, requestWasForced):
                ErrorReporter.report(signature: "sleep_media_removed_before_clean_callback")
                return SleepUnmountAttemptResult(
                    success: false,
                    errorMessage: "Media disconnected before clean unmount completed",
                    dissenterStatus: nil,
                    requestWasForced: requestWasForced,
                    status: .disconnected,
                    awaitsPendingRequestTerminal: awaitsPending
                )
            case let .unavailable(reason, requestWasForced):
                ErrorReporter.report(signature: "sleep_da_unmount_unavailable")
                return SleepUnmountAttemptResult(
                    success: false,
                    errorMessage: reason,
                    dissenterStatus: nil,
                    requestWasForced: requestWasForced,
                    status: .unavailable,
                    awaitsPendingRequestTerminal: awaitsPending
                )
            }
        }

        func presentLate(_ terminal: SleepUnmountEscalationTerminal) {
            if case let .evidence(.callbackFailure(status, _), false) = terminal, status.isForceEligible {
                onNormalBusy?()
            }
            if case let .evidence(.callbackSuccess, forced) = terminal {
                onManualOutcome?(forced ? .forced : .ejected)
            } else { onManualOutcome?(.failed) }
            switch terminal {
            case let .evidence(.callbackSuccess, requestWasForced):
                guard let target = remountTarget() else { return }
                log.notice("cycle \(operation, privacy: .public) \(context, privacy: .public) late DA clean callback accepted after waiter timeout target=\(target.wholeDiskBSD, privacy: .public) generation=\(target.physicalGeneration, privacy: .public)")
                if let onLateTerminal {
                    // Manual Eject and Sleep owns both its typed outcome and wake destination. Its
                    // callback closes over that destination so the automatic recorder must not also
                    // write the same target.
                    onLateTerminal(.clean(requestWasForced ? .force : .normal))
                } else if lateSuccessRecordingPolicy.shouldRecordCleanSuccess(timing: .afterTimeout) {
                    if let onLateCleanTarget {
                        onLateCleanTarget(target)
                    } else {
                        recordAutomaticUnmountTargets(
                            [target],
                            operationID: operation,
                            reason: context
                        )
                    }
                }
            case let .evidence(.callbackFailure(status, reason), requestWasForced):
                onLateTerminal?(.failed(Self.manualFailure(
                    status: status,
                    forceWasAllowed: allowForceFallback || requestWasForced,
                    diagnostic: reason
                )))
            case .evidence(.disconnectedBeforeCallback, _):
                onLateTerminal?(.disconnected)
            case let .unavailable(reason, _):
                onLateTerminal?(.failed(EjectAndSleepFailure(
                    .unavailable,
                    diagnostic: reason
                )))
            }
        }

        // Only lid close has a two-second force watchdog. An explicit manual recovery
        // may escalate on a real busy reply within its budget, never on elapsed time alone.
        let normalWait = SleepUnmountForceWatchdogPolicy.normalWaitDuration(
            remainingBudget: normalBudget,
            allowsForceFallback: allowForceFallback && allowTimeoutForce
        )
        let normalResult = rawWait(
            force: false,
            timeout: normalWait,
            preparedRequest: preparedNormalRequest
        )
        var shouldSubmitForce = false
        var forceAlreadyActive = false
        switch normalResult {
        case let .completed(evidence, requestWasForced):
            if requestWasForced {
                return attempt(
                    from: .evidence(evidence, requestWasForced: true),
                    awaitsPending: false
                )
            }
            let forceBudget = remainingSleepOperationBudget(
                wallDeadline: deadline,
                manualStartedAtNanoseconds: manualStartedAtNanoseconds
            )
            let action = consume(
                evidence,
                requestWasForced: requestWasForced,
                allowsForce: allowForceFallback && forceBudget > 0
            )
            if action == .submitForce {
                shouldSubmitForce = true
            } else if let terminal = coordinator.wait(timeout: 0) {
                return attempt(from: terminal, awaitsPending: false)
            }
        case let .timedOutPending(request):
            if request.force {
                // Move to awaitingForce before installing an observer. If the already-active Force
                // callback won this boundary, it must not be discarded as an awaitingNormal event.
                _ = coordinator.consume(
                    .forceRequestAlreadyPending,
                    allowsForceFallback: true
                )
                observe(request)
                forceAlreadyActive = true
                break
            }
            let forceBudget = remainingSleepOperationBudget(
                wallDeadline: deadline,
                manualStartedAtNanoseconds: manualStartedAtNanoseconds
            )
            let action = coordinator.consume(
                .normalCallbackTimedOut,
                allowsForceFallback: allowTimeoutForce && SleepUnmountForceWatchdogPolicy.allowsTimeoutEscalation(
                    initialRemainingBudget: normalBudget,
                    currentRemainingBudget: forceBudget,
                    allowsForceFallback: allowForceFallback
                )
            )
            // Decide whether to escalate before installing the observer.
            // Sticky evidence then replays any callback that arrived in between without losing it.
            observe(request)
            shouldSubmitForce = action == .submitForce
            if !shouldSubmitForce {
                let awaitsPending = pendingRequests.seal {
                    onPendingRequestTerminal?()
                }
                if let terminal = coordinator.wait(timeout: 0) {
                    return attempt(from: terminal, awaitsPending: awaitsPending)
                }
                onWaiterTimeout?(false)
                coordinator.observeTerminal(presentLate)
                ErrorReporter.report(signature: "sleep_da_unmount_timed_out_pending")
                return SleepUnmountAttemptResult(
                    success: false,
                    errorMessage: "DA normal Whole unmount timed out while the request remained pending",
                    dissenterStatus: nil,
                    requestWasForced: false,
                    status: .timedOutPending,
                    awaitsPendingRequestTerminal: awaitsPending
                )
            }
        case let .unavailable(reason):
            return attempt(
                from: .unavailable(reason, requestWasForced: false),
                awaitsPending: false
            )
        }

        guard shouldSubmitForce || forceAlreadyActive else {
            return SleepUnmountAttemptResult(
                success: false,
                errorMessage: "DA normal Whole unmount did not reach a terminal result",
                dissenterStatus: nil,
                requestWasForced: false,
                status: .unavailable
            )
        }

        var forceRequestIsActive = forceAlreadyActive
        if shouldSubmitForce {
            let remaining = remainingSleepOperationBudget(
                wallDeadline: deadline,
                manualStartedAtNanoseconds: manualStartedAtNanoseconds
            )
            guard remaining > 0 else {
                // Resolve the proposed force that can no longer be submitted. A normal
                // request that is still outstanding can still settle with a late success.
                let message = "The unmount deadline expired before Whole|Force could start"
                _ = coordinator.consume(.forceUnavailable,
                                         terminal: .unavailable(message, requestWasForced: false),
                                         allowsForceFallback: false)
                let awaitsPending = pendingRequests.seal {
                    onPendingRequestTerminal?()
                }
                if let terminal = coordinator.wait(timeout: 0) {
                    return attempt(from: terminal, awaitsPending: awaitsPending)
                }
                onWaiterTimeout?(false)
                coordinator.observeTerminal(presentLate)
                return SleepUnmountAttemptResult(
                    success: false,
                    errorMessage: message,
                    dissenterStatus: nil,
                    requestWasForced: false,
                    status: .deadlineExpired,
                    awaitsPendingRequestTerminal: awaitsPending
                )
            }
            log.notice("cycle \(operation, privacy: .public) \(context, privacy: .public) DA normal Whole returned busy or reached the lid timeout. Submitting or joining one Whole|Force request remaining=\(String(format: "%.2f", remaining), privacy: .public)s")
            let forceResult = rawWait(
                force: true,
                timeout: 0
            )
            switch forceResult {
            case let .completed(evidence, requestWasForced):
                forceRequestIsActive = true
                onLateTerminal?(.forceStarted)
                _ = consume(evidence, requestWasForced: requestWasForced)
            case let .timedOutPending(request):
                forceRequestIsActive = true
                onLateTerminal?(.forceStarted)
                observe(request)
            case let .unavailable(reason):
                _ = coordinator.consume(
                    .forceUnavailable,
                    terminal: .unavailable(reason, requestWasForced: true),
                    allowsForceFallback: allowForceFallback
                )
            }
        } else {
            onLateTerminal?(.forceStarted)
            log.notice("cycle \(operation, privacy: .public) \(context, privacy: .public) joined an existing Whole|Force request")
        }

        let remaining = remainingSleepOperationBudget(
            wallDeadline: deadline,
            manualStartedAtNanoseconds: manualStartedAtNanoseconds
        )
        let terminal = coordinator.wait(timeout: remaining)
        let awaitsPending = pendingRequests.seal {
            onPendingRequestTerminal?()
        }
        if let terminal {
            let result = attempt(from: terminal, awaitsPending: awaitsPending)
            if !result.success, result.requestWasForced {
                ErrorReporter.report(signature: "sleep_da_force_unmount_failed")
            }
            return result
        }

        onWaiterTimeout?(forceRequestIsActive)
        coordinator.observeTerminal(presentLate)
        ErrorReporter.report(signature: forceRequestIsActive
            ? "sleep_da_force_unmount_timed_out_pending"
            : "sleep_da_force_unmount_unavailable")
        return SleepUnmountAttemptResult(
            success: false,
            errorMessage: forceRequestIsActive
                ? "DA Whole|Force unmount timed out while the request remained pending"
                : "DA Whole|Force request was unavailable",
            dissenterStatus: nil,
            requestWasForced: forceRequestIsActive,
            status: forceRequestIsActive ? .timedOutPending : .unavailable,
            awaitsPendingRequestTerminal: awaitsPending
        )
    }

    private func requestSystemSleep(
        nonce: UInt64
    ) -> (launched: Bool, success: Bool, errorMessage: String?) {
        let result = ProcessRunner.run(executable: "/usr/bin/pmset",
                                       arguments: ["sleepnow"],
                                       timeout: 5,
                                       launch: { launchProcess in
                                           // Serialize the causal state transition with the actual
                                           // process spawn. WillSleep either wins before this lock,
                                           // or observes a command that has already been submitted.
                                           self.automaticRemountCommandGate.lock()
                                           defer { self.automaticRemountCommandGate.unlock() }
                                           self.manualEjectAndSleepLock.lock()
                                           let armed = self.armedManualEjectAndSleep
                                           self.manualEjectAndSleepLock.unlock()
                                           guard let armed, armed.nonce == nonce else { return false }
                                           let targets = armed.targets
                                           guard DAInventory.shared.confirmedUnmounted(
                                                Set(targets.map { Self.sleepRemountTarget(for: $0) })
                                           ) else {
                                               throw NSError(domain: "DiskOUT.Sleep", code: 1,
                                                   userInfo: [NSLocalizedDescriptionKey: "Disk state changed before sleep"])
                                           }
                                           self.manualEjectAndSleepLock.lock()
                                           defer { self.manualEjectAndSleepLock.unlock() }
                                           guard self.armedManualEjectAndSleep?.nonce == nonce,
                                                 self.manualEjectAndSleepBoundaryState
                                                    .beginSleepCommand(nonce: nonce) else {
                                               return false
                                           }
                                           try launchProcess()
                                           return true
                                       })
        guard result.wasLaunched else {
            return (false, false, result.errorMessage)
        }
        if result.success {
            log.notice("pmset sleepnow requested")
            return (true, true, nil)
        }
        log.error("pmset sleepnow failed: \(result.errorMessage ?? "unknown", privacy: .public)")
        return (true, false, result.errorMessage)
    }

    // MARK: - Mount Actions

    private var isSystemSleepAwaitingFullWake: Bool {
        autoEjectStateLock.lock()
        defer { autoEjectStateLock.unlock() }
        return sleepEpisodeCoordinator.systemSleepAwaitingWake
    }

    /// 메뉴 일괄 마운트 wrapper. caller = "menu".
    @objc func mountAllAction(_ sender: Any?) {
        mountAll(caller: "menu")
    }

    @objc private func mountOne(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? UnmountedMenuItemPayload else { return }
        let openInFinder = NSApp.currentEvent?.modifierFlags.contains(.command) ?? false
        guard let context = beginManualDiskCommand(title: String(localized: "Mounting…")) else { return }
        let candidate = UnmountedExternal(bsdName: payload.bsdName, displayName: sender.title,
                                          kind: .disk, mediaRegistryEntryID: payload.mediaRegistryEntryID)
        startManualMount([candidate], context: context, openInFinder: openInFinder)
    }

    private func mountAll(caller: String) {
        guard let context = beginManualDiskCommand(title: String(localized: "Mounting…")) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            // Same authoritative inventory and cold-start fallback used by the menu.
            let snapshot = DiskMenuSnapshot.load()
            if snapshot.refreshError != nil {
                context.results.record(key: "inventory", name: String(localized: "External drives"), outcome: .failed)
                self.finishManualDiskCommand(context)
                return
            }
            self.startManualMount(snapshot.unmounted, context: context, openInFinder: false)
        }
    }

    private func startManualMount(_ candidates: [UnmountedExternal], context: ManualDiskCommandContext,
                                  openInFinder: Bool) {
        let promotionActivity = characterPromotionDiskActivity
        promotionActivity.begin()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { promotionActivity.end(); return }
            let group = DispatchGroup()
            let nameCounts = Dictionary(grouping: candidates, by: \.displayName).mapValues(\.count)
            for candidate in candidates {
                let key = candidate.bsdName
                let name = nameCounts[candidate.displayName] == 1 ? candidate.displayName : "\(candidate.displayName) (\(key))"
                context.results.record(key: key, name: name, outcome: .pending)
                self.automaticRemountCommandGate.lock()
                let target = DAInventory.shared.mountTarget(bsd: key, expectedEntryID: candidate.mediaRegistryEntryID)
                let submission: SleepDAMountSubmissionResult
                if !self.isSystemSleepAwaitingFullWake, self.sleepUnmountActivityTracker.activeCount == 0,
                   let target {
                    submission = DAInventory.shared.submitMountForWake(target: target, operationID: context.token.uuidString)
                } else { submission = .unavailable("Disk or sleep state changed before mount") }
                self.automaticRemountCommandGate.unlock()
                switch submission {
                case .unavailable:
                    context.results.record(key: key, name: name, outcome: .failed)
                case let .request(request):
                    group.enter()
                    request.observe { evidence in
                        let outcome: ManualDiskOutcome
                        if case .callbackSuccess = evidence, let target {
                            self.autoEjectStateLock.lock()
                            self.sleepEpisodeCoordinator.manualMountDidSucceed(target)
                            self.autoEjectStateLock.unlock()
                            outcome = .mounted
                        } else {
                            outcome = .failed
                        }
                        context.results.record(key: key, name: name, outcome: outcome)
                        DiskMenuSnapshotCache.invalidate()
                        if outcome == .mounted, openInFinder, let target {
                            DispatchQueue.global(qos: .userInitiated).async {
                                let reportFailure = {
                                    self.notify(title: String(localized: "Couldn't open \(name) in Finder"),
                                                body: localizedOperationFailure(), kind: .failure)
                                }
                                let paths = DAInventory.shared.mountedPaths(for: target)
                                guard let path = paths.sorted().first else {
                                    DispatchQueue.main.async { reportFailure() }
                                    return
                                }
                                Self.openDriveInFinder(URL(fileURLWithPath: path, isDirectory: true)) { opened in
                                    if !opened { reportFailure() }
                                }
                            }
                        }
                        group.leave()
                    }
                }
            }
            // A deadline bounds the caller, not the uncancelable DA request. The reservation and
            // callbacks remain alive until each real result/disconnection arrives.
            group.notify(queue: .main) {
                promotionActivity.end()
                let summary = context.results.summary
                if summary.entries.count > 1 {
                    self.notifyMountResult(success: summary.succeeded, failure: summary.failed)
                } else if let entry = summary.entries.first {
                    self.notify(title: summary.title, body: entry.name,
                                kind: entry.outcome == .mounted ? .success : .failure)
                } else {
                    self.notify(title: String(localized: "Nothing to mount"),
                                body: String(localized: "No unmounted external drives connected."))
                }
                self.finishManualDiskCommand(context)
            }
            if group.wait(timeout: .now() + 10) == .timedOut {
                DispatchQueue.main.async {
                    let pending = context.results.snapshot.filter { $0.outcome == .pending }
                    guard !pending.isEmpty else { return }
                    self.notify(title: String(localized: "Waiting for macOS…"),
                                body: pending.map(\.name).joined(separator: ", "), kind: .info)
                }
            }
        }
    }

    private func notifyMountResult(success: [String], failure: [String]) {
        if failure.isEmpty {
            // 모두 성공 — 성공이 본인 trigger 결과이므로 banner 만 (archived 안 함).
            notify(title: String(localized: "All drives mounted"),
                   body: success.joined(separator: ", "),
                   kind: .success)
            return
        }
        let title: String
        if success.isEmpty { title = String(localized: "Mount failed") }
        else { title = String(localized: "Some drives didn't mount") }
        var lines: [String] = []
        if !success.isEmpty {
            lines.append(String(localized: "Succeeded: \(success.joined(separator: ", "))"))
        }
        lines.append(String(localized: "Failed: \(failure.joined(separator: ", "))"))
        notify(title: title, body: lines.joined(separator: "\n"), archived: true, kind: .failure)
    }

    // MARK: - Sleep

    // macOS distributes saver events separately from screen lock and display power.
    // Ignore all payloads. These hints never authorize force, application quits or a selected path.
    private func setupScreenSaverObservers(
        start: Notification.Name = Notification.Name("com.apple.screensaver.didstart"),
        stop: Notification.Name = Notification.Name("com.apple.screensaver.didstop")
    ) {
        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(screenSaverStarted),
                           name: start, object: nil)
        center.addObserver(self, selector: #selector(screenSaverStopped),
                           name: stop, object: nil)
    }

    private func setupSleepObserver() {
        setupScreenSaverObservers()
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(systemWillSleep),
                       name: NSWorkspace.willSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(systemDidWake),
                       name: NSWorkspace.didWakeNotification, object: nil)
        // Display sleep — 화면만 꺼지는 시점. system sleep 과 별개 노티.
        // `pmset sleep = 0` 환경 (데스크탑/항상-켬) 에서 보호 갭을 메우는 용도.
        nc.addObserver(self, selector: #selector(screensDidSleep),
                       name: NSWorkspace.screensDidSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(screensDidWake),
                       name: NSWorkspace.screensDidWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(systemWillPowerOff),
                       name: NSWorkspace.willPowerOffNotification, object: nil)
        nc.addObserver(self, selector: #selector(sessionDidBecomeActive),
                       name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(volumesDidChange(_:)),
                       name: NSWorkspace.didMountNotification, object: nil)
        nc.addObserver(self, selector: #selector(volumesDidChange(_:)),
                       name: NSWorkspace.didUnmountNotification, object: nil)
    }

    private func setupPowerSleepObserver() {
        var notifyPort: IONotificationPortRef?
        var notifier: io_object_t = 0
        let rootPort = IORegisterForSystemPower(Unmanaged.passUnretained(self).toOpaque(),
                                                &notifyPort,
                                                { refcon, _, messageType, messageArgument in
                                                    guard let refcon else { return }
                                                    let app = Unmanaged<AppDelegate>
                                                        .fromOpaque(refcon)
                                                        .takeUnretainedValue()
                                                    app.handlePowerMessage(messageType: messageType,
                                                                           messageArgument: messageArgument)
                                                },
                                                &notifier)

        guard rootPort != 0, let notifyPort else {
            log.error("IORegisterForSystemPower failed; falling back to NSWorkspace willSleep")
            return
        }

        guard let source = IONotificationPortGetRunLoopSource(notifyPort)?.takeUnretainedValue() else {
            IONotificationPortDestroy(notifyPort)
            IOServiceClose(rootPort)
            log.error("IORegisterForSystemPower run loop source missing; falling back to NSWorkspace willSleep")
            return
        }

        powerRootPort = rootPort
        powerNotifyPort = notifyPort
        powerNotifier = notifier
        powerSleepAckCoordinator = PowerSleepAckCoordinator(rootPort: rootPort) { message in
            log.notice("\(message, privacy: .public)")
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        log.notice("IOKit power sleep observer registered rootPort=\(rootPort, privacy: .public) notifier=\(notifier, privacy: .public)")
    }

    private func setupClamshellObserver() {
        guard let notifyPort = powerNotifyPort else {
            log.notice("IOKit clamshell observer skipped — power notify port unavailable")
            return
        }
        guard let matching = IOServiceMatching("IOPMrootDomain") else {
            log.error("IOServiceMatching(IOPMrootDomain) failed")
            return
        }

        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard rootDomain != 0 else {
            log.error("IOPMrootDomain service not found; clamshell pre-eject unavailable")
            return
        }

        var notifier: io_object_t = 0
        let result = IOServiceAddInterestNotification(notifyPort,
                                                      rootDomain,
                                                      kIOGeneralInterest,
                                                      { refcon, _, messageType, messageArgument in
                                                          guard let refcon else { return }
                                                          let app = Unmanaged<AppDelegate>
                                                              .fromOpaque(refcon)
                                                              .takeUnretainedValue()
                                                          app.handleClamshellMessage(messageType: messageType,
                                                                                     messageArgument: messageArgument)
                                                      },
                                                      Unmanaged.passUnretained(self).toOpaque(),
                                                      &notifier)

        guard result == KERN_SUCCESS else {
            IOObjectRelease(rootDomain)
            log.error("IOServiceAddInterestNotification clamshell failed result=0x\(String(result, radix: 16), privacy: .public)")
            return
        }

        clamshellRootDomain = rootDomain
        clamshellNotifier = notifier
        let state = currentClamshellState(rootDomain: rootDomain)
        if let closed = state.closed {
            lidDiskMode = lidDiskMode.updating(closed: closed, causesSleep: state.causesSleep,
                                               external: closed ? Self.externalDisplayStatus() : nil)
            autoEjectStateLock.lock()
            sleepEpisodeCoordinator.setInitialLidState(closed: lidDiskMode == .closedForSleep)
            autoEjectStateLock.unlock()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(clamshellDisplaysChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        log.notice("IOKit clamshell observer registered notifier=\(notifier, privacy: .public) closed=\(self.boolText(state.closed), privacy: .public) causesSleep=\(self.boolText(state.causesSleep), privacy: .public)")
    }

    private func tearDownPowerSleepObserver() {
        // ACK coordinator 가 열린 rootPort 를 마지막으로 사용한 뒤에만 observer/port 를 닫는다.
        // completion/deadline/termination 경쟁에서도 closed port 로 IOAllowPowerChange 하지 않게 한다.
        powerSleepAckCoordinator?.shutdownAndDrain()
        powerSleepAckCoordinator = nil
        if clamshellNotifier != 0 {
            IOObjectRelease(clamshellNotifier)
            clamshellNotifier = 0
        }
        if clamshellRootDomain != 0 {
            NotificationCenter.default.removeObserver(self, name: NSApplication.didChangeScreenParametersNotification, object: nil)
            IOObjectRelease(clamshellRootDomain)
            clamshellRootDomain = 0
        }
        if powerNotifier != 0 {
            var notifier = powerNotifier
            let result = IODeregisterForSystemPower(&notifier)
            log.info("IODeregisterForSystemPower result=0x\(String(result, radix: 16), privacy: .public)")
            powerNotifier = 0
        }
        if let notifyPort = powerNotifyPort {
            IONotificationPortDestroy(notifyPort)
            powerNotifyPort = nil
        }
        if powerRootPort != 0 {
            IOServiceClose(powerRootPort)
            powerRootPort = 0
        }
    }

    private func handlePowerMessage(messageType: UInt32, messageArgument: UnsafeMutableRawPointer?) {
        let notificationID = notificationID(from: messageArgument)
        switch messageType {
        case ioMessageCanSystemSleep:
            powerSleepCycleLock.lock()
            powerSleepCycleDeduplicator.recordCanSystemSleep()
            powerSleepCycleLock.unlock()
            log.notice("IOKit canSystemSleep received notificationID=\(notificationID, privacy: .public); allowing idle sleep")
            powerSleepAckCoordinator?.acknowledgeImmediately(
                messageType: messageType,
                notificationID: notificationID,
                operationID: "-"
            )
        case ioMessageSystemWillSleep:
            handlePowerSystemWillSleep(notificationID: notificationID)
        case ioMessageSystemWillNotSleep:
            // CanSystemSleep attempt가 취소된 경계다. 이 message 자체에는 ACK하지 않지만,
            // 다음 idle-sleep attempt가 notification ID를 재사용할 수 있어 epoch은 갱신한다.
            powerSleepCycleLock.lock()
            powerSleepCycleDeduplicator.advanceEpoch()
            powerSleepCycleLock.unlock()
            powerSleepAckCoordinator?.advanceEpoch()
            // WillNotSleep only terminates a prior idle CanSystemSleep attempt. It has no causal
            // nonce for DiskOUT's explicit pmset request, so it must not cancel a manual transaction.
            log.notice("IOKit systemWillNotSleep received notificationID=\(notificationID, privacy: .public)")
        case ioMessageSystemHasPoweredOn:
            powerSleepCycleLock.lock()
            powerSleepCycleDeduplicator.advanceEpoch()
            powerSleepCycleLock.unlock()
            powerSleepAckCoordinator?.advanceEpoch()
            let manualOwner = commitManualEjectAndSleepAfterWake()
            autoEjectStateLock.lock()
            if let systemOwner = currentSystemSleepLibraryAppOwner {
                automaticLibraryOwnersAwaitingRemount.insert(systemOwner)
                currentSystemSleepLibraryAppOwner = nil
            }
            if let manualOwner {
                automaticLibraryOwnersAwaitingRemount.insert(manualOwner)
            }
            autoEjectStateLock.unlock()
            log.notice("IOKit systemHasPoweredOn received notificationID=\(notificationID, privacy: .public)")
            requestAutomaticRemount(trigger: "IOKitPoweredOn", source: .system)
        default:
            log.debug("IOKit power message ignored type=0x\(String(messageType, radix: 16), privacy: .public) notificationID=\(notificationID, privacy: .public)")
        }
    }

    private func handleClamshellMessage(messageType: UInt32, messageArgument: UnsafeMutableRawPointer?) {
        guard messageType == ioPMMessageClamshellStateChange else {
            log.debug("IOKit clamshell observer ignored message type=0x\(String(messageType, radix: 16), privacy: .public)")
            return
        }

        let bits = Int(bitPattern: messageArgument)
        let closed = (bits & clamshellStateBit) != 0
        let causesSleep = (bits & clamshellSleepBit) != 0
        log.notice("IOKit clamshell state changed closed=\(closed, privacy: .public) causesSleep=\(causesSleep, privacy: .public) bits=0x\(String(bits, radix: 16), privacy: .public)")

        applyLidDiskMode(lidDiskMode.updating(closed: closed, causesSleep: causesSleep,
                                              external: closed ? Self.externalDisplayStatus() : nil), repeatClose: true)
    }

    private static func externalDisplayStatus() -> (online: Bool, active: Bool)? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return nil }
        guard count > 0 else { return (false, false) }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else { return nil }
        return LidDisplay.externalStatus(displays.prefix(Int(count)).map(LidDisplay.read))
    }

    @objc private func clamshellDisplaysChanged() {
        guard lidDiskMode != .open, clamshellRootDomain != 0 else { return }
        let state = currentClamshellState(rootDomain: clamshellRootDomain)
        guard let closed = state.closed else { return }
        applyLidDiskMode(lidDiskMode.updating(closed: closed, causesSleep: state.causesSleep,
                                              external: closed ? Self.externalDisplayStatus() : nil))
    }

    private func applyLidDiskMode(_ mode: LidDiskMode, repeatClose: Bool = false) {
        lidTransitionGate.lock()
        defer { lidTransitionGate.unlock() }
        let previous = lidDiskMode
        guard previous != mode || (repeatClose && mode == .closedForSleep) else { return }
        lidDiskMode = mode
        if mode == .externalDesktop {
            log.notice("external desktop active with lid closed; skipping lid-triggered disk operations")
            // Closing onto an already active desktop is not a wake edge for manual ejects.
            guard previous == .closedForSleep else { return }
        }
        guard mode == .closedForSleep else {
            // 뚜껑 열림 → lid-caused 추적 초기화 (오래된 닫힘 시각이 이후 idle 잠자기를 오인하지 않도록).
            autoEjectStateLock.lock()
            let openingGeneration = sleepEpisodeCoordinator.lidGeneration
            automaticLibraryOwnersAwaitingRemount.insert(
                Self.lidLibraryAppOwner(generation: openingGeneration)
            )
            let remountSchedule = sleepEpisodeCoordinator.lidDidOpen()
            saveClosedLidRecoveryLocked()
            _lastClamshellCloseAtNanoseconds = nil
            autoEjectStateLock.unlock()
            sleepEjectStateLock.lock()
            lidEpisodeGeneration = nil
            lidEpisodeGroup = nil
            lidEpisodeOperationID = nil
            lidEpisodeOutcome = nil
            lidEpisodeTrigger = nil
            lidEpisodeForceClaims = nil
            lidEpisodeInventoryCompletedGeneration = nil
            lidEpisodePowerRetryStarted = false
            lidEpisodeNeedsGenerationRefresh = false
            sleepEjectStateLock.unlock()
            lidReconnectCoordinator.cancelPending()
            if let remountSchedule {
                scheduleAutomaticRemount(remountSchedule, trigger: "clamshellOpen")
            } else {
                requestAutomaticRemount(trigger: "clamshellOpen")
            }
            return
        }
        // 뚜껑 닫힌 시각 기록 — willSleep 핸들러가 '이 잠자기가 뚜껑 때문인지' 판정하는 데 사용.
        automaticRemountCommandGate.lock()
        autoEjectStateLock.lock()
        let lidTransition = sleepEpisodeCoordinator.lidDidClose()
        if lidTransition.isNewEpisode { saveClosedLidRecoveryLocked() }
        _lastClamshellCloseAtNanoseconds = SleepLidAttributionPolicy.updatedCloseTimestamp(
            previousNanoseconds: _lastClamshellCloseAtNanoseconds,
            observedAtNanoseconds: DispatchTime.now().uptimeNanoseconds,
            isNewPhysicalClose: lidTransition.isNewEpisode
        )
        autoEjectStateLock.unlock()
        automaticRemountCommandGate.unlock()
        guard LidCloseEject.allowsEject else {
            log.info("IOKit clamshell pre-eject skipped — LidCloseEject disabled")
            return
        }

        LibraryAppHandler.retainRelaunchOwnership(
            Self.lidLibraryAppOwner(generation: lidTransition.generation)
        )
        autoEjectStateLock.lock()
        sleepEpisodeCoordinator.lidEjectDidStart()
        autoEjectStateLock.unlock()

        let task = startSleepEjectIfNeeded(reason: "clamshell",
                                           trigger: .lidClose,
                                           lidGeneration: lidTransition.generation)
        log.notice("cycle \(task.operationID, privacy: .public) clamshell close pre-eject \((task.started ? "started" : "joined"), privacy: .public) generation=\(lidTransition.generation, privacy: .public) newEpisode=\(lidTransition.isNewEpisode, privacy: .public)")
    }

    private func handlePowerSystemWillSleep(notificationID: Int) {
        powerSleepCycleLock.lock()
        let origin = powerSleepCycleDeduplicator.beginWillSleep(
            notificationID: notificationID
        )
        powerSleepCycleLock.unlock()

        guard let origin else {
            // IOKit이 같은 token을 재전달해도 ACK coordinator와 eject side effect 모두 1회다.
            // 최초 callback의 registration은 main run-loop 순서상 이 registration보다 먼저
            // ACK queue에 들어가므로, coordinator가 같은 key를 안전하게 dedupe한다.
            log.notice("IOKit duplicate systemWillSleep ignored notificationID=\(notificationID, privacy: .public)")
            powerSleepAckCoordinator?.deferAcknowledgment(
                messageType: ioMessageSystemWillSleep,
                notificationID: notificationID,
                operationID: "duplicate-willSleep",
                until: DispatchGroup(),
                deadline: 25
            )
            return
        }

        beginSystemSleepRemountBoundary()
        retainSystemSleepLibraryAppOwner()

        let closedLidGeneration = currentClosedLidGeneration()
        let trigger = attributedSystemSleepTrigger(isIdle: origin == .idle)
        let lidGeneration = trigger == .lidClose ? closedLidGeneration : nil
        let manualBoundary = observeManualEjectAndSleepBoundary(trigger: trigger)
        switch manualBoundary {
        case let .armed(operationID):
            log.notice("IOKit systemWillSleep matched armed Eject and Sleep; no additional eject notificationID=\(notificationID, privacy: .public) operation=\(operationID, privacy: .public)")
            powerSleepAckCoordinator?.acknowledgeImmediately(
                messageType: ioMessageSystemWillSleep,
                notificationID: notificationID,
                operationID: operationID
            )
            return
        case let .inFlight(operationID):
            // Continue into the shared Whole-normal path. Its authoritative snapshot joins any
            // exact DA request the manual worker already started and owns wake remounts.
            log.notice("IOKit systemWillSleep superseded in-flight Eject and Sleep; continuing normal trigger path notificationID=\(notificationID, privacy: .public) operation=\(operationID, privacy: .public) trigger=\(trigger.logLabel, privacy: .public)")
            break
        case .none:
            break
        }

        // Preserve sleep/wake bookkeeping and the manual sleep transaction above the pause.
        if AutoEjectPause.isPaused {
            powerSleepAckCoordinator?.acknowledgeImmediately(
                messageType: ioMessageSystemWillSleep, notificationID: notificationID,
                operationID: "autoEjectPaused"
            )
            return
        }

        if case let .bestEffortNoRetry(maximumWait) = ForcedSleepBoundaryRoutingPolicy.route(
            isIOKitConfirmed: true,
            isForcedSleep: trigger == .systemForced,
            isEnabled: ForcedSleepEject.allowsEject
        ) {
            // Dedicated IOKit-only best-effort path. It intentionally does not enter the existing
            // 24s power-boundary refresh/retry chain and never asks library apps to quit.
            let operationDeadline = Date().addingTimeInterval(maximumWait)
            let task = startSleepEjectIfNeeded(
                reason: "forcedPowerSleep",
                trigger: .systemForced,
                forceClaims: SleepEpisodeForceClaimLedger(),
                deadline: operationDeadline
            )
            if !task.started, task.trigger != .systemForced {
                // Do not reinterpret or duplicate an already-authorized idle/lid/display/manual
                // operation. Its existing policy remains unchanged; this forced boundary simply
                // adds no second request and does not wait beyond the sleep transition.
                log.notice("cycle \(task.operationID, privacy: .public) IOKit forced systemWillSleep skipped because a different eject policy is already active trigger=\(task.trigger.logLabel, privacy: .public)")
                powerSleepAckCoordinator?.acknowledgeImmediately(
                    messageType: ioMessageSystemWillSleep,
                    notificationID: notificationID,
                    operationID: task.operationID
                )
                return
            }
            let acknowledgmentBudget = max(0, operationDeadline.timeIntervalSinceNow)
            log.notice("cycle \(task.operationID, privacy: .public) IOKit forced systemWillSleep best-effort \((task.started ? "started" : "joined"), privacy: .public); no force/retry notificationID=\(notificationID, privacy: .public) ackBudget=\(String(format: "%.2f", acknowledgmentBudget), privacy: .public)s")
            powerSleepAckCoordinator?.deferAcknowledgment(
                messageType: ioMessageSystemWillSleep,
                notificationID: notificationID,
                operationID: task.operationID,
                until: task.group,
                deadline: acknowledgmentBudget
            )
            return
        }

        let boundaryForceClaims = lidGeneration.flatMap {
            currentLidEpisodeForceClaims(generation: $0)
        } ?? SleepEpisodeForceClaimLedger()
        // ACK는 25초에 hard-stop하고, eject/retry는 callback 시점 기준 24초 안에서 끝낸다.
        let operationDeadline = Date().addingTimeInterval(24)
        let task = startSleepEjectIfNeeded(reason: "powerSleep",
                                           trigger: trigger,
                                           lidGeneration: lidGeneration,
                                           forceClaims: boundaryForceClaims,
                                           deadline: operationDeadline)
        let acknowledgmentGroup = DispatchGroup()
        acknowledgmentGroup.enter()
        continuePowerBoundaryEjectChain(task: task,
                                        deadline: operationDeadline,
                                        hasRunFreshBoundaryInventory: isPowerBoundaryReason(task.reason),
                                        retryAlreadyStarted: false,
                                        completion: acknowledgmentGroup,
                                        boundaryTrigger: trigger,
                                        boundaryForceClaims: boundaryForceClaims,
                                        powerNotificationID: notificationID)
        log.notice("cycle \(task.operationID, privacy: .public) IOKit systemWillSleep received; async defer notificationID=\(notificationID, privacy: .public) origin=\(origin == .idle ? "idle" : "forced", privacy: .public) trigger=\(trigger.logLabel, privacy: .public) ejectStarted=\(task.started, privacy: .public)")
        powerSleepAckCoordinator?.deferAcknowledgment(
            messageType: ioMessageSystemWillSleep,
            notificationID: notificationID,
            operationID: task.operationID,
            until: acknowledgmentGroup,
            deadline: 25
        )
    }

    private func continuePowerBoundaryEjectChain(task: SleepEjectTask,
                                                  deadline: Date,
                                                  hasRunFreshBoundaryInventory: Bool,
                                                  retryAlreadyStarted: Bool,
                                                  completion: DispatchGroup,
                                                  boundaryTrigger: SleepEjectTrigger,
                                                  boundaryForceClaims: SleepEpisodeForceClaimLedger,
                                                  powerNotificationID: Int? = nil) {
        // Policy decision을 main queue에 직렬화해 IOKit clamshell callback과 ordering을 공유한다.
        // 이미 전달된 새 close edge가 final ACK 검사 사이에 끼어드는 race를 막는다.
        task.group.notify(queue: .main) { [weak self] in
            guard let self else {
                completion.leave()
                return
            }

            let differentActive = self.currentSleepEjectTask().flatMap {
                $0.operationID == task.operationID ? nil : $0
            }
            let currentLidGeneration = boundaryTrigger == .lidClose
                ? self.currentClosedLidGeneration()
                : nil
            let lidBoundaryState: (refreshPending: Bool, latestOutcome: Bool?) = {
                guard currentLidGeneration != nil else { return (false, nil) }
                self.sleepEjectStateLock.lock()
                defer { self.sleepEjectStateLock.unlock() }
                let refreshPending = SleepLidInventoryPolicy.needsBoundaryRefresh(
                    currentClosedGeneration: currentLidGeneration,
                    completedInventoryGeneration: self.lidEpisodeInventoryCompletedGeneration,
                    generationRefreshPending: self.lidEpisodeNeedsGenerationRefresh
                )
                let latestOutcome: Bool?
                if self.lidEpisodeInventoryCompletedGeneration == currentLidGeneration {
                    latestOutcome = self.lidEpisodeOutcome?.succeeded
                } else {
                    latestOutcome = nil
                }
                return (refreshPending, latestOutcome)
            }()
            // A newer close generation can start and finish between recursive chain callbacks.
            // Use that generation's retained outcome, not the older task's success, for retry policy.
            let succeeded = lidBoundaryState.latestOutcome
                ?? task.outcome.succeeded
                ?? false
            let action = PowerBoundaryEjectPolicy.nextAction(
                deadlineRemaining: deadline.timeIntervalSinceNow > 0,
                hasDifferentActiveOperation: differentActive != nil,
                inventoryRefreshPending: lidBoundaryState.refreshPending,
                hasRunFreshBoundaryInventory: hasRunFreshBoundaryInventory,
                lastAttemptSucceeded: succeeded,
                retryAlreadyStarted: retryAlreadyStarted,
                lidBoundaryExpired: boundaryTrigger == .lidClose &&
                    (currentLidGeneration == nil || !LidCloseEject.allowsEject)
            )

            switch action {
            case .waitForActive:
                guard let differentActive else {
                    self.finishPowerBoundaryEjectChain(
                        completion: completion,
                        notificationID: powerNotificationID,
                        operationID: task.operationID
                    )
                    return
                }
                self.continuePowerBoundaryEjectChain(
                    task: differentActive,
                    deadline: deadline,
                    hasRunFreshBoundaryInventory: hasRunFreshBoundaryInventory
                        || self.isPowerBoundaryReason(differentActive.reason),
                    retryAlreadyStarted: retryAlreadyStarted,
                    completion: completion,
                    boundaryTrigger: boundaryTrigger,
                    boundaryForceClaims: boundaryForceClaims,
                    powerNotificationID: powerNotificationID
                )

            case .refreshInventory:
                let next: SleepEjectTask?
                if let currentLidGeneration {
                    next = self.startLidGenerationRefreshIfNeeded(
                        generation: currentLidGeneration,
                        forceRefresh: true,
                        reason: "powerSleepRefresh",
                        forceClaims: boundaryForceClaims,
                        deadline: deadline
                    )
                } else {
                    next = self.startSleepEjectIfNeeded(reason: "powerSleepRefresh",
                                                        trigger: boundaryTrigger,
                                                        forceClaims: boundaryForceClaims,
                                                        deadline: deadline)
                }
                guard let next, next.operationID != task.operationID else {
                    self.finishPowerBoundaryEjectChain(
                        completion: completion,
                        notificationID: powerNotificationID,
                        operationID: task.operationID
                    )
                    return
                }
                self.continuePowerBoundaryEjectChain(
                    task: next,
                    deadline: deadline,
                    hasRunFreshBoundaryInventory: hasRunFreshBoundaryInventory
                        || self.isPowerBoundaryReason(next.reason),
                    retryAlreadyStarted: retryAlreadyStarted
                        || (!succeeded && !hasRunFreshBoundaryInventory),
                    completion: completion,
                    boundaryTrigger: boundaryTrigger,
                    boundaryForceClaims: boundaryForceClaims,
                    powerNotificationID: powerNotificationID
                )

            case .retry:
                let next: SleepEjectTask?
                if let currentLidGeneration {
                    next = self.startSleepEjectIfCurrentLidMatches(
                        reason: "powerSleepRetry",
                        generation: currentLidGeneration,
                        trigger: boundaryTrigger,
                        forceClaims: boundaryForceClaims,
                        deadline: deadline
                    )
                } else {
                    next = self.startSleepEjectIfNeeded(reason: "powerSleepRetry",
                                                        trigger: boundaryTrigger,
                                                        forceClaims: boundaryForceClaims,
                                                        deadline: deadline)
                }
                guard let next, next.operationID != task.operationID else {
                    self.finishPowerBoundaryEjectChain(
                        completion: completion,
                        notificationID: powerNotificationID,
                        operationID: task.operationID
                    )
                    return
                }
                self.continuePowerBoundaryEjectChain(
                    task: next,
                    deadline: deadline,
                    hasRunFreshBoundaryInventory: true,
                    retryAlreadyStarted: true,
                    completion: completion,
                    boundaryTrigger: boundaryTrigger,
                    boundaryForceClaims: boundaryForceClaims,
                    powerNotificationID: powerNotificationID
                )

            case .finish:
                self.finishPowerBoundaryEjectChain(
                    completion: completion,
                    notificationID: powerNotificationID,
                    operationID: task.operationID
                )
            }
        }
    }

    /// Called on main by the boundary chain. `leave()` makes the DispatchGroup eligible, then the
    /// synchronous coordinator commit drains that notification on its ACK queue before main can
    /// process a newer clamshell edge. Group notify/deadline races still converge in finishOnce.
    private func finishPowerBoundaryEjectChain(completion: DispatchGroup,
                                               notificationID: Int?,
                                               operationID: String) {
        completion.leave()
        guard let notificationID else { return }
        powerSleepAckCoordinator?.finishDeferredNow(
            messageType: ioMessageSystemWillSleep,
            notificationID: notificationID,
            operationID: operationID
        )
    }

    private func isPowerBoundaryReason(_ reason: String) -> Bool {
        reason == "powerSleep"
            || reason == "powerSleepRefresh"
            || reason == "powerSleepRetry"
            || reason == "lidGenerationRefresh"
            || reason == "workspaceSleep"
    }

    private func startSleepEjectIfCurrentLidMatches(reason: String,
                                                    generation: UInt64,
                                                    trigger: SleepEjectTrigger,
                                                    forceClaims: SleepEpisodeForceClaimLedger,
                                                    deadline: Date) -> SleepEjectTask? {
        lidTransitionGate.lock()
        defer { lidTransitionGate.unlock() }
        guard LidCloseEject.allowsEject, currentClosedLidGeneration() == generation else { return nil }
        return startSleepEjectIfNeeded(reason: reason,
                                       trigger: trigger,
                                       lidGeneration: generation,
                                       forceClaims: forceClaims,
                                       deadline: deadline)
    }

    private func currentSleepEjectTask() -> SleepEjectTask? {
        sleepEjectStateLock.lock()
        defer { sleepEjectStateLock.unlock() }
        guard let operationID = activeSleepEjectOperationID,
              let group = activeSleepEjectGroup,
              let outcome = activeSleepEjectOutcome,
              let trigger = activeSleepEjectTrigger,
              let forceClaims = activeSleepEjectForceClaims
        else { return nil }
        return (operationID,
                group,
                outcome,
                false,
                activeSleepEjectReason ?? "-",
                trigger,
                forceClaims)
    }

    private static func currentBootSession() -> UUID? {
        var buffer = [CChar](repeating: 0, count: 64)
        var size = buffer.count
        let status = buffer.withUnsafeMutableBytes {
            sysctlbyname("kern.bootsessionuuid", $0.baseAddress, &size, nil, 0)
        }
        guard status == 0, size == 37, buffer[36] == 0 else { return nil }
        return UUID(uuidString: String(cString: buffer))
    }

    /// Snapshot while holding autoEjectStateLock. The serial writer preserves open/close
    /// ordering without blocking Disk Arbitration approval or a sleep acknowledgement.
    private func saveClosedLidRecoveryLocked() {
        guard let boot = lidRecoveryBootSession else { return }
        let record = ClosedLidRemountRecord(bootSession: boot, lidClosed: sleepEpisodeCoordinator.isLidClosed,
                                           pending: sleepEpisodeCoordinator.pendingTargets)
        lidRecoveryWrites.async { ClosedLidRemountRecord.save(record, in: .standard) }
    }

    private func startClosedLidRecovery() {
        let boot = Self.currentBootSession()
        autoEjectStateLock.lock()
        lidRecoveryBootSession = boot
        let generation = sleepEpisodeCoordinator.lidGeneration
        let closed = sleepEpisodeCoordinator.isLidClosed
        autoEjectStateLock.unlock()
        guard let record = ClosedLidRemountRecord.read(from: .standard, bootSession: boot, lidClosed: closed) else {
            if UserDefaults.standard.object(forKey: ClosedLidRemountRecord.key) != nil {
                autoEjectStateLock.lock()
                if boot == nil {
                    lidRecoveryWrites.async { ClosedLidRemountRecord.save(nil, in: .standard) }
                } else {
                    saveClosedLidRecoveryLocked()
                }
                autoEjectStateLock.unlock()
            }
            return
        }
        DAInventory.shared.recoverClosedLidTargets(record) { [weak self] targets in
            guard let self else { return }
            self.autoEjectStateLock.lock()
            guard self.sleepEpisodeCoordinator.lidGeneration == generation else {
                self.autoEjectStateLock.unlock()
                return
            }
            // An opening during DA enumeration may already have requested a remount.
            // Use the same coordinator and final media checks as a late unmount callback.
            let schedule = targets.isEmpty ? nil : self.sleepEpisodeCoordinator.recordCleanUnmountTargets(
                targets, operationID: "closedLidRestart", reason: "restoredAfterRestart")
            self.saveClosedLidRecoveryLocked()
            self.autoEjectStateLock.unlock()
            log.notice("closed-lid restart restored=\(targets.count, privacy: .public) saved=\(record.connections.count, privacy: .public) targets=\(targets.sorted(), privacy: .public)")
            if let schedule { self.scheduleAutomaticRemount(schedule, trigger: "openedDuringRestart") }
        }
    }

    private func configureSSDMountDeferral() {
        DAInventory.shared.closedLidEpisode = { [weak self] in self?.currentClosedLidGeneration() }
        DAInventory.shared.deferReconnectMount = { [weak self] target, episode in
            guard let self else { return false }
            self.autoEjectStateLock.lock()
            defer { self.autoEjectStateLock.unlock() }
            let accepted = self.sleepEpisodeCoordinator.deferReconnectMount(target, connectedDuring: episode,
                                                                            enabled: LidCloseEject.allowsEject)
            if accepted { self.saveClosedLidRecoveryLocked() }
            return accepted
        }
    }

    private func currentClosedLidGeneration() -> UInt64? {
        autoEjectStateLock.lock()
        defer { autoEjectStateLock.unlock() }
        guard sleepEpisodeCoordinator.isLidClosed else { return nil }
        return sleepEpisodeCoordinator.lidGeneration
    }

    private func configureLidReconnectObservation() {
        DAInventory.shared.onExternalMediaObserved = { [weak self] volumeBSD, target, episode in
            // A changed description must never move a connection to a later lid episode.
            let enabled = episode != nil && episode == self?.currentClosedLidGeneration()
                && LidCloseEject.allowsEject
            DispatchQueue.main.async { [weak self] in
                self?.externalMediaObserved(volumeBSD, target: target,
                                            observedLidGeneration: episode, enabled: enabled)
            }
        }
    }

    private func externalMediaObserved(_ volumeBSD: String?,
                                       target: SleepRemountTarget,
                                       observedLidGeneration: UInt64?,
                                       enabled: Bool) {
        // Remember the connection and its mounted volumes even when ejection is paused.
        let enabled = enabled && LidCloseEject.allowsEject
            && observedLidGeneration == currentClosedLidGeneration()
        lidReconnectCoordinator.observeConnection(target, closedLidGeneration: observedLidGeneration,
                                                    enabled: enabled)
        guard let volumeBSD, lidReconnectCoordinator.observeMountedVolume(
            volumeBSD, target: target, closedLidGeneration: observedLidGeneration,
            enabled: enabled
        ) else { return }
        scheduleLidReconnectDrainIfNeeded()
    }

    private func scheduleLidReconnectDrainIfNeeded() {
        guard lidReconnectCoordinator.hasPending, !lidReconnectDrainScheduled else { return }
        lidReconnectDrainScheduled = true
        // Coalesce the initial partition/APFS mount burst without waiting for another sleep event.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.drainLidReconnects()
        }
    }

    private func drainLidReconnects() {
        lidTransitionGate.lock()
        defer { lidTransitionGate.unlock() }
        guard LidCloseEject.allowsEject, let generation = currentClosedLidGeneration() else {
            lidReconnectCoordinator.cancelPending()
            lidReconnectDrainScheduled = false
            return
        }
        sleepEjectStartGate.lock()
        defer { sleepEjectStartGate.unlock() }
        if let active = currentSleepEjectTask() {
            // Keep one waiter and the pending identities until the existing worker is done.
            active.group.notify(queue: .main) { [weak self] in self?.drainLidReconnects() }
            return
        }
        lidReconnectDrainScheduled = false
        // The manual command completion schedules another drain, including after a modal dialog.
        guard !manualDiskCommands.isBusy else { return }
        guard let batch = lidReconnectCoordinator.takeBatch(
            closedLidGeneration: generation, enabled: LidCloseEject.allowsEject
        ) else { return }
        LibraryAppHandler.retainRelaunchOwnership(Self.lidLibraryAppOwner(generation: generation))
        autoEjectStateLock.lock()
        sleepEpisodeCoordinator.lidEjectDidStart()
        autoEjectStateLock.unlock()
        sleepEjectStateLock.lock()
        let forceClaims = lidEpisodeForceClaims ?? SleepEpisodeForceClaimLedger()
        lidEpisodeGeneration = generation
        lidEpisodeForceClaims = forceClaims
        sleepEjectStateLock.unlock()
        let task = startSleepEjectWithStartGateHeld(
            reason: "closedLidReconnect", trigger: .lidClose,
            forceClaims: forceClaims,
            reconnectBatch: batch
        )
        log.notice("cycle \(task.operationID, privacy: .public) closed-lid reconnect eject started generation=\(generation, privacy: .public) targets=\(batch.targets.sorted(), privacy: .public)")
    }

    /// Runs on the serial DA queue immediately before normal/Force submission (or joining).
    /// The coordinator lock serializes submission with both lid-open and external-desktop activation.
    private func authorizeLidSubmission(_ generation: UInt64, forced: Bool,
                                        submission: () -> Void) -> SleepDAUnmountSubmissionAuthorization {
        autoEjectStateLock.lock()
        defer { autoEjectStateLock.unlock() }
        guard sleepEpisodeCoordinator.isLidClosed, sleepEpisodeCoordinator.lidGeneration == generation,
              LidCloseEject.allowsEject,
              !forced || SettingsStore.lidForceEnabled else {
            return .denied("lid authorization changed before submission")
        }
        submission()
        return .submitted
    }

    private func currentLidEpisodeForceClaims(
        generation: UInt64
    ) -> SleepEpisodeForceClaimLedger? {
        sleepEjectStateLock.lock()
        defer { sleepEjectStateLock.unlock() }
        guard lidEpisodeGeneration == generation else { return nil }
        return lidEpisodeForceClaims
    }

    /// Power and clamshell notifications can cross on the main run loop. Only a recent physical
    /// close edge receives lid ownership. Apple-menu, shortcut, command, and unclassified sleep use
    /// the normal-only system-sleep policy instead of inheriting lid Force authorization.
    private func attributedSystemSleepTrigger(isIdle: Bool?) -> SleepEjectTrigger {
        let lidAttributed = SleepLidAttributionPolicy.isRecentClose(
            closedAtNanoseconds: lastClamshellCloseAtNanoseconds,
            nowNanoseconds: DispatchTime.now().uptimeNanoseconds,
            windowNanoseconds: clamshellSleepAttributionWindowNanoseconds
        )
        return SleepEjectTrigger.systemSleep(isIdle: isIdle,
                                             lidAttributed: lidAttributed)
    }

    /// A genuinely new physical close generation that joined older work still receives one fresh
    /// snapshot. Connections arriving later use the separately scoped reconnect batch.
    private func scheduleLidGenerationRefresh(generation: UInt64) {
        guard let task = startLidGenerationRefreshIfNeeded(generation: generation) else { return }
        if !task.started {
            task.group.notify(queue: .global(qos: .userInitiated)) { [weak self] in
                self?.scheduleLidGenerationRefresh(generation: generation)
            }
        }
    }

    @discardableResult
    private func startLidGenerationRefreshIfNeeded(generation: UInt64,
                                                   forceRefresh: Bool = false,
                                                   reason: String = "lidGenerationRefresh",
                                                   forceClaims: SleepEpisodeForceClaimLedger? = nil,
                                                   deadline: Date? = nil) -> SleepEjectTask? {
        lidTransitionGate.lock()
        defer { lidTransitionGate.unlock() }
        guard LidCloseEject.allowsEject,
              currentClosedLidGeneration() == generation else { return nil }

        sleepEjectStartGate.lock()
        defer { sleepEjectStartGate.unlock() }
        sleepEjectStateLock.lock()
        guard forceRefresh || lidEpisodeNeedsGenerationRefresh else {
            sleepEjectStateLock.unlock()
            return nil
        }
        if let operationID = activeSleepEjectOperationID,
           let activeGroup = activeSleepEjectGroup,
           let outcome = activeSleepEjectOutcome,
           let activeTrigger = activeSleepEjectTrigger,
           let activeForceClaims = activeSleepEjectForceClaims {
            let activeReason = activeSleepEjectReason ?? "-"
            sleepEjectStateLock.unlock()
            return (operationID,
                    activeGroup,
                    outcome,
                    false,
                    activeReason,
                    activeTrigger,
                    activeForceClaims)
        }
        let episodeForceClaims: SleepEpisodeForceClaimLedger
        if SleepLidInventoryPolicy.shouldPreferExistingForceClaimLedger(
            episodeGeneration: lidEpisodeGeneration,
            requestedGeneration: generation,
            hasExistingLedger: lidEpisodeForceClaims != nil
        ), let existing = lidEpisodeForceClaims {
            episodeForceClaims = existing
        } else {
            episodeForceClaims = forceClaims ?? SleepEpisodeForceClaimLedger()
        }
        lidEpisodeNeedsGenerationRefresh = false
        lidEpisodeGeneration = generation
        lidEpisodeGroup = nil
        lidEpisodeOperationID = nil
        lidEpisodeOutcome = nil
        lidEpisodeTrigger = nil
        lidEpisodeForceClaims = episodeForceClaims
        sleepEjectStateLock.unlock()

        let task = startSleepEjectWithStartGateHeld(reason: reason,
                                                    trigger: .lidClose,
                                                    lidGeneration: generation,
                                                    forceClaims: episodeForceClaims,
                                                    deadline: deadline)
        log.notice("cycle \(task.operationID, privacy: .public) lid generation refresh \((task.started ? "started" : "joined"), privacy: .public) generation=\(generation, privacy: .public)")
        return task
    }

    private func recordAutomaticUnmountTargets(_ disks: Set<SleepRemountTarget>,
                                               operationID: String,
                                               reason: String) {
        autoEjectStateLock.lock()
        let remountSchedule = sleepEpisodeCoordinator.recordCleanUnmountTargets(
            disks,
            operationID: operationID,
            reason: reason
        )
        let storedTargets = sleepEpisodeCoordinator.pendingTargets
        if !disks.isEmpty && sleepEpisodeCoordinator.isLidClosed { saveClosedLidRecoveryLocked() }
        autoEjectStateLock.unlock()
        log.info("cycle \(operationID, privacy: .public) automatic clean targets unioned reason=\(reason, privacy: .public) added=\(disks.sorted(), privacy: .public) stored=\(storedTargets.sorted(), privacy: .public)")
        if let remountSchedule {
            scheduleAutomaticRemount(remountSchedule, trigger: "lateCleanCallback")
        }
    }

    /// Ordinary app ejects must not mutate an automatic remount that is already scheduled for the
    /// current wake. They are promoted only by the next wake/open boundary.
    private func recordNextWakeUnmountTargets(_ disks: Set<SleepRemountTarget>,
                                              operationID: String,
                                              reason: String) {
        guard !disks.isEmpty else { return }
        autoEjectStateLock.lock()
        sleepEpisodeCoordinator.stageCleanUnmountTargetsForNextWake(
            disks,
            operationID: operationID,
            reason: reason
        )
        let stagedTargets = sleepEpisodeCoordinator.nextWakeTargets
        autoEjectStateLock.unlock()
        log.info("cycle \(operationID, privacy: .public) clean targets staged for next wake reason=\(reason, privacy: .public) added=\(disks.sorted(), privacy: .public) staged=\(stagedTargets.sorted(), privacy: .public)")
    }

    private func beginAutomaticEject(operationID: String, reason: String) {
        automaticRemountCommandGate.lock()
        autoEjectStateLock.lock()
        sleepEpisodeCoordinator.automaticEjectDidStart(operationID: operationID,
                                                       reason: reason)
        autoEjectStateLock.unlock()
        automaticRemountCommandGate.unlock()
    }

    private func startSleepEjectIfNeeded(reason: String,
                                         trigger: SleepEjectTrigger,
                                         lidGeneration: UInt64? = nil,
                                         forceClaims: SleepEpisodeForceClaimLedger? = nil,
                                         deadline: Date? = nil) -> SleepEjectTask {
        sleepEjectStartGate.lock()
        defer { sleepEjectStartGate.unlock() }
        return startSleepEjectWithStartGateHeld(reason: reason,
                                                trigger: trigger,
                                                lidGeneration: lidGeneration,
                                                forceClaims: forceClaims,
                                                deadline: deadline)
    }

    /// Caller owns `sleepEjectStartGate`.
    private func startSleepEjectWithStartGateHeld(reason: String,
                                                  trigger: SleepEjectTrigger,
                                                  lidGeneration: UInt64? = nil,
                                                  forceClaims: SleepEpisodeForceClaimLedger? = nil,
                                                  deadline: Date? = nil,
                                                  reconnectBatch: LidReconnectBatch? = nil) -> SleepEjectTask {
        let requestedAt = Date()
        let operationDeadline = deadline ?? requestedAt.addingTimeInterval(24)
        let isPowerRetryTrigger = reason == "powerSleep"
            || reason == "powerSleepRetry"
            || reason == "workspaceSleep"
        sleepEjectStateLock.lock()
        if let operationID = activeSleepEjectOperationID,
           let group = activeSleepEjectGroup,
           let outcome = activeSleepEjectOutcome,
           let activeTrigger = activeSleepEjectTrigger,
           let activeForceClaims = activeSleepEjectForceClaims {
            let activeReason = activeSleepEjectReason ?? "-"
            var refreshGeneration: UInt64?
            if let lidGeneration {
                let previousEpisodeGeneration = self.lidEpisodeGeneration
                let existingEpisodeForceClaims = previousEpisodeGeneration == lidGeneration
                    ? lidEpisodeForceClaims
                    : nil
                let needsNewGenerationRefresh = SleepLidInventoryPolicy.needsRefreshAfterJoiningActive(
                    previousGeneration: previousEpisodeGeneration,
                    requestedGeneration: lidGeneration
                )
                if needsNewGenerationRefresh {
                    lidEpisodePowerRetryStarted = false
                    // A new physical close edge must not be fully consumed by an older worker
                    // that may already have taken its inventory snapshot. Join it for ordering,
                    // then run one fresh inventory cycle for this lid generation.
                    lidEpisodeNeedsGenerationRefresh = true
                    refreshGeneration = lidGeneration
                }
                self.lidEpisodeGeneration = lidGeneration
                lidEpisodeOperationID = operationID
                lidEpisodeGroup = group
                lidEpisodeOutcome = outcome
                // A new close edge is a new destructive-I/O episode even when it must first wait
                // for an older active task. Give its later fresh inventory an independent claim.
                lidEpisodeTrigger = .lidClose
                lidEpisodeForceClaims = SleepLidInventoryPolicy.shouldReplaceForceClaimLedger(
                    previousGeneration: previousEpisodeGeneration,
                    requestedGeneration: lidGeneration,
                    hasExistingLedger: existingEpisodeForceClaims != nil
                )
                    ? (forceClaims ?? SleepEpisodeForceClaimLedger())
                    : existingEpisodeForceClaims
            }
            sleepEjectStateLock.unlock()
            if let refreshGeneration {
                group.notify(queue: .global(qos: .userInitiated)) { [weak self] in
                    self?.scheduleLidGenerationRefresh(generation: refreshGeneration)
                }
            }
            log.notice("cycle \(operationID, privacy: .public) sleep eject already active; join reason=\(reason, privacy: .public) activeReason=\(activeReason, privacy: .public)")
            return (operationID,
                    group,
                    outcome,
                    false,
                    activeReason,
                    activeTrigger,
                    activeForceClaims)
        }

        if let lidGeneration,
           self.lidEpisodeGeneration == lidGeneration,
           let operationID = lidEpisodeOperationID,
           let group = lidEpisodeGroup,
           let outcome = lidEpisodeOutcome,
           let episodeTrigger = lidEpisodeTrigger,
           let episodeForceClaims = lidEpisodeForceClaims {
            let canStartPowerRetry = SleepLidRetryPolicy.shouldStartPowerRetry(
                priorSucceeded: outcome.succeeded,
                isSleepBoundaryTrigger: isPowerRetryTrigger,
                retryAlreadyStarted: lidEpisodePowerRetryStarted,
                hasActiveOperation: false
            )
            if canStartPowerRetry {
                lidEpisodePowerRetryStarted = true
                log.notice("cycle \(operationID, privacy: .public) failed lid episode will use one bounded power-sleep retry generation=\(lidGeneration, privacy: .public)")
            } else {
                sleepEjectStateLock.unlock()
                log.notice("cycle \(operationID, privacy: .public) lid episode eject already started/completed; join reason=\(reason, privacy: .public) generation=\(lidGeneration, privacy: .public)")
                return (operationID,
                        group,
                        outcome,
                        false,
                        "lidEpisode",
                        episodeTrigger,
                        episodeForceClaims)
            }
        }

        let selectedForceClaims: SleepEpisodeForceClaimLedger = {
            if let lidGeneration,
               self.lidEpisodeGeneration == lidGeneration,
               let episodeForceClaims = self.lidEpisodeForceClaims {
                return episodeForceClaims
            }
            return forceClaims ?? SleepEpisodeForceClaimLedger()
        }()
        let operation = newOperationID(reason: "sleep")
        let group = DispatchGroup()
        let outcome = SleepEjectOutcomeBox()
        group.enter()
        activeSleepEjectGroup = group
        activeSleepEjectOperationID = operation
        activeSleepEjectReason = reason
        activeSleepEjectTrigger = trigger
        activeSleepEjectForceClaims = selectedForceClaims
        activeSleepEjectOutcome = outcome
        if let lidGeneration {
            if self.lidEpisodeGeneration != lidGeneration {
                lidEpisodePowerRetryStarted = false
                lidEpisodeInventoryCompletedGeneration = nil
                lidEpisodeForceClaims = nil
            }
            self.lidEpisodeGeneration = lidGeneration
            lidEpisodeOperationID = operation
            lidEpisodeGroup = group
            lidEpisodeOutcome = outcome
            lidEpisodeTrigger = trigger
            lidEpisodeForceClaims = selectedForceClaims
        }
        sleepEjectStateLock.unlock()

        let displayGeneration: UInt64? = trigger.isDisplaySleep ? currentDisplaySleepGeneration() : nil
        beginAutomaticEject(operationID: operation, reason: reason)

        sleepEjectQueue.async { [weak self] in
            guard let self else {
                outcome.finish(false)
                group.leave()
                return
            }
            log.info("cycle \(operation, privacy: .public) automatic eject worker started reason=\(reason, privacy: .public) trigger=\(trigger.logLabel, privacy: .public) forceAllowed=\(trigger.effectiveForceFallback(lidEnabled: SettingsStore.lidForceEnabled, confirmedManualRetry: false), privacy: .public) dispatchLatency=\(self.elapsedText(since: requestedAt), privacy: .public)s")
            let attemptSucceeded: Bool
            if reason == "forcedPowerSleep" {
                attemptSucceeded = self.performForcedSleepEject(
                    operation: operation,
                    totalStarted: requestedAt,
                    forceClaims: selectedForceClaims,
                    deadline: operationDeadline
                )
            } else if case let .screenSaver(generation) = trigger {
                attemptSucceeded = self.performScreenSaverEject(operation: operation, generation: generation,
                                                                forceClaims: selectedForceClaims, deadline: operationDeadline)
            } else if trigger.isDisplaySleep {
                attemptSucceeded = self.performDisplaySleepEject(operation: operation,
                                                                 displayGeneration: displayGeneration,
                                                                 totalStarted: requestedAt,
                                                                 forceClaims: selectedForceClaims,
                                                                 deadline: operationDeadline)
            } else {
                attemptSucceeded = self.performSystemSleepEject(operation: operation,
                                                                totalStarted: requestedAt,
                                                                reason: reason,
                                                                trigger: trigger,
                                                                forceClaims: selectedForceClaims,
                                                                deadline: operationDeadline,
                                                                reconnectBatch: reconnectBatch,
                                                                lidGeneration: lidGeneration)
            }
            self.sleepEjectStateLock.lock()
            outcome.finish(attemptSucceeded)
            if let lidGeneration,
               self.lidEpisodeGeneration == lidGeneration {
                self.lidEpisodeInventoryCompletedGeneration = lidGeneration
            }
            if self.activeSleepEjectOperationID == operation {
                self.activeSleepEjectGroup = nil
                self.activeSleepEjectOperationID = nil
                self.activeSleepEjectReason = nil
                self.activeSleepEjectTrigger = nil
                self.activeSleepEjectForceClaims = nil
                self.activeSleepEjectOutcome = nil
            }
            self.sleepEjectStateLock.unlock()
            group.leave()
        }

        return (operation,
                group,
                outcome,
                true,
                reason,
                trigger,
                selectedForceClaims)
    }

    private func currentClamshellState(rootDomain: io_registry_entry_t) -> (closed: Bool?, causesSleep: Bool?) {
        (boolProperty("AppleClamshellState", rootDomain: rootDomain),
         boolProperty("AppleClamshellCausesSleep", rootDomain: rootDomain))
    }

    private func boolProperty(_ key: String, rootDomain: io_registry_entry_t) -> Bool? {
        guard let value = IORegistryEntryCreateCFProperty(rootDomain,
                                                         key as CFString,
                                                         kCFAllocatorDefault,
                                                         0)?.takeRetainedValue()
        else { return nil }
        return value as? Bool
    }

    private func boolText(_ value: Bool?) -> String {
        guard let value else { return "unknown" }
        return value ? "true" : "false"
    }

    @objc private func volumesDidChange(_ notification: Notification) {
        log.info("volume changed: \(notification.name.rawValue, privacy: .public)")
        DiskMenuSnapshotCache.invalidate()
        DiskMenuSnapshotCache.warm()
        scheduleMountedDriveCountRefresh()
    }

    /// wake 직후:
    /// 1. macOS 가 status bar view 를 redraw 하면서 button.image 가 reset 되는 케이스 보호 —
    ///    마지막 결과 symbol 다시 set.
    /// 2. 자동(lid-close) 추출된 디스크들 자동 재마운트 시도 — 사용자 무감각 UX.
    @objc private func systemDidWake() {
        let ownsWakeBoundary = SystemWakeBoundarySourcePolicy.workspaceOwnsBoundary(
            powerObserverIsActive: powerRootPort != 0
        )
        if ownsWakeBoundary {
            let manualOwner = commitManualEjectAndSleepAfterWake()
            autoEjectStateLock.lock()
            if let systemOwner = currentSystemSleepLibraryAppOwner {
                automaticLibraryOwnersAwaitingRemount.insert(systemOwner)
                currentSystemSleepLibraryAppOwner = nil
            }
            if let manualOwner {
                automaticLibraryOwnersAwaitingRemount.insert(manualOwner)
            }
            autoEjectStateLock.unlock()
        } else {
            // IOKit owns ordered power boundaries. A late NSWorkspace wake from the previous cycle
            // must not consume a newly armed manual transaction or a new system-sleep owner.
            log.info("NSWorkspace didWake treated as supplemental — IOKit power observer active")
        }
        let operation = autoEjectOperationID ?? "-"
        let reason = autoEjectOperationReason ?? "-"
        log.info("cycle \(operation, privacy: .public) didWake notification received reason=\(reason, privacy: .public) storedTargets=\(self.autoEjectedDisks.sorted(), privacy: .public)")

        // 1) 아이콘 복원
        if lastResultSymbol != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, let symbol = self.lastResultSymbol else { return }
                log.info("cycle \(operation, privacy: .public) didWake → restore icon: \(symbol, privacy: .public)")
                self.setPersistentIcon(symbol: symbol)
            }
        }
        // sleep 중 디바이스가 빠지거나 wake 시 재마운트될 수 있음 → count 아이콘 재반영.
        // 결과 아이콘 표시 중이면 updateMountedDriveCount 가 알아서 defer (count 만 저장).
        scheduleMountedDriveCountRefresh(after: 1.0)

        // 2) DiskOUT이 clean 추출한 동일 물리 디스크 재마운트. 실제 target claim 은 2초 뒤
        // token 을 다시 검증해 그 사이 lid가 재차 닫힌 경우 stale timer가 mount하지 못하게 한다.
        if ownsWakeBoundary {
            requestAutomaticRemount(trigger: "systemDidWake", source: .system)
        }
    }

    @objc private func systemWillSleep() {
        guard powerRootPort == 0 else {
            log.info("NSWorkspace willSleep skipped — IOKit power observer active")
            return
        }

        beginSystemSleepRemountBoundary()
        retainSystemSleepLibraryAppOwner()

        let closedLidGeneration = currentClosedLidGeneration()
        let trigger = attributedSystemSleepTrigger(isIdle: nil)
        let lidGeneration = trigger == .lidClose ? closedLidGeneration : nil
        let manualBoundary = observeManualEjectAndSleepBoundary(trigger: trigger)
        switch manualBoundary {
        case let .armed(operationID):
            log.notice("NSWorkspace willSleep matched armed Eject and Sleep; no additional eject operation=\(operationID, privacy: .public)")
            return
        case let .inFlight(operationID):
            log.notice("NSWorkspace willSleep superseded in-flight Eject and Sleep; continuing normal trigger path operation=\(operationID, privacy: .public) trigger=\(trigger.logLabel, privacy: .public)")
            break
        case .none:
            break
        }
        guard !AutoEjectPause.isPaused else { return }
        // NSWorkspace notification 에는 async completion handshake 가 없다. Main thread 를
        // 기다리게 하면 DA approver callback 과 자기 교착하므로 작업만 시작하고 즉시 반환한다.
        let boundaryForceClaims = lidGeneration.flatMap {
            currentLidEpisodeForceClaims(generation: $0)
        } ?? SleepEpisodeForceClaimLedger()
        let operationDeadline = Date().addingTimeInterval(24)
        let task = startSleepEjectIfNeeded(reason: "workspaceSleep",
                                           trigger: trigger,
                                           lidGeneration: lidGeneration,
                                           forceClaims: boundaryForceClaims,
                                           deadline: operationDeadline)
        let completion = DispatchGroup()
        completion.enter()
        continuePowerBoundaryEjectChain(
            task: task,
            deadline: operationDeadline,
            hasRunFreshBoundaryInventory: isPowerBoundaryReason(task.reason),
            retryAlreadyStarted: false,
            completion: completion,
            boundaryTrigger: trigger,
            boundaryForceClaims: boundaryForceClaims
        )
        log.notice("cycle \(task.operationID, privacy: .public) NSWorkspace willSleep fallback received; trigger=\(trigger.logLabel, privacy: .public) async eject \((task.started ? "started" : "joined"), privacy: .public)")
    }

    private func reportLidResult(_ result: SleepEjectBatchResult, generation: UInt64,
                                 claims: SleepEpisodeForceClaimLedger) {
        guard SettingsStore.lidSoundsEnabled, LidCloseEject.allowsEject,
              currentClosedLidGeneration() == generation else { return }
        let targets = result.remountTargets
        let check = DAInventory.shared.verifyUnmounted(targets, forLidCue: true)
        let forceUsed = result.usedForce || claims.hasForceClaim
        guard let initial = LidEjectCue.result(attempted: result.attempted.count, successful: result.success.count,
                                         failed: !result.failure.isEmpty || sleepUnmountActivityTracker.activeCount > 0,
                                         confirmedPhysicalTargets: targets.count, forceUsed: forceUsed,
                                         verification: check.status) else { return }
        let completed = Date()
        DispatchQueue.main.async { [weak self] in
            guard let self, SettingsStore.lidSoundsEnabled, LidCloseEject.allowsEject,
                  self.currentClosedLidGeneration() == generation,
                  (0...1).contains(Date().timeIntervalSince(completed)) else { return }
            let cue = initial.rechecked(
                inventoryUnchanged: DAInventory.shared.isCurrentSnapshotRevision(check.revision),
                unmountActive: self.sleepUnmountActivityTracker.activeCount > 0,
                forceClaimed: claims.hasForceClaim
            )
            if let previous = self.lastLidCue, previous.generation == generation,
               previous.cue == cue, previous.targets == targets { return }
            self.lastLidCue = (generation, cue, targets)
            cue.play()
        }
    }

    private func performSystemSleepEject(operation: String,
                                         totalStarted: Date,
                                         reason: String,
                                         trigger: SleepEjectTrigger,
                                         forceClaims: SleepEpisodeForceClaimLedger,
                                         deadline: Date,
                                         reconnectBatch: LidReconnectBatch? = nil,
                                         lidGeneration: UInt64? = nil) -> Bool {
        let generation = reconnectBatch?.lidGeneration ?? lidGeneration
        if trigger == .lidClose && generation == nil { return true }
        if let generation, currentClosedLidGeneration() != generation {
            return true
        }
        log.notice("cycle \(operation, privacy: .public) willSleep handler settings source=\(reason, privacy: .public) trigger=\(trigger.logLabel, privacy: .public) sleepEject=\(SleepEject.enabled, privacy: .public) displaySleepEject=\(DisplaySleepEject.enabled, privacy: .public) lidForceEnabled=\(SettingsStore.lidForceEnabled, privacy: .public) effectiveForce=\(trigger.effectiveForceFallback(lidEnabled: SettingsStore.lidForceEnabled, confirmedManualRetry: false), privacy: .public) libraryMgmt=\(LibraryAppManagement.enabled, privacy: .public)")
        // Lid close keeps its dedicated opt-in. Every other system-sleep classification uses the
        // shared SleepEject switch and remains normal-only; the IOKit-confirmed forced-sleep
        // experiment may supersede this route at its earlier boundary.
        let lidCaused = trigger == .lidClose
        guard !AutoEjectPause.isPaused, (lidCaused ? LidCloseEject.enabled : SleepEject.enabled) else {
            log.info("cycle \(operation, privacy: .public) EJECT(sleep) SKIPPED — \(lidCaused ? "LidCloseEject" : "SleepEject", privacy: .public) disabled lidCaused=\(lidCaused, privacy: .public)")
            return true
        }
        log.info("cycle \(operation, privacy: .public) EJECT(sleep) START")

        // 외장 라이브러리 앱 자동 종료 (Music / Photos) — 옵션 ON 시 추출 직전.
        if LibraryAppManagement.enabled && (!lidCaused || LibraryAppHandler.hasRunningLibraryApp)
            && hasLibraryEjectTarget(automatic: true) {
            let quitStarted = Date()
            LibraryAppHandler.quitLibraryApps()
            log.info("cycle \(operation, privacy: .public) EJECT(sleep) library apps quit complete elapsed=\(self.elapsedText(since: quitStarted), privacy: .public)s")
        }

        let ejectStarted = Date()
        let r = ejectAllForSleep(operationID: operation,
                                 trigger: trigger,
                                 forceClaims: forceClaims,
                                 deadline: deadline,
                                 reconnectBatch: reconnectBatch,
                                 lidGeneration: generation)
        recordAutomaticUnmountTargets(r.remountTargets,
                                      operationID: operation,
                                      reason: reason)
        log.info("cycle \(operation, privacy: .public) EJECT(sleep) recorded successful BSDs: \(self.autoEjectedDisks.sorted(), privacy: .public)")
        log.notice("cycle \(operation, privacy: .public) EJECT(sleep) DONE — success=\(r.success.count, privacy: .public) failure=\(r.failure.count, privacy: .public) remountTargets=\(r.remountTargets.sorted(), privacy: .public) ejectElapsed=\(self.elapsedText(since: ejectStarted), privacy: .public)s totalElapsed=\(self.elapsedText(since: totalStarted), privacy: .public)s")

        // Sleep 추출 실패는 부재 중 발생한 negative event → 알림 센터에 보관.
        // unmount 안 된 채 sleep 진입했으니 dock 분리 시 file system 손상 위험.
        // sleep 진입 직전이지만 UNUserNotificationCenter 는 OS-level 이라 등록만 되면 OS 가 처리.
        if lidCaused, let generation {
            reportLidResult(r, generation: generation, claims: forceClaims)
        }
        if !r.failure.isEmpty,
           generation.map({ $0 == currentClosedLidGeneration() && LidCloseEject.allowsEject }) ?? true {
            let failedNames = r.failure.map { $0.0 }.joined(separator: ", ")
            notify(title: String(localized: "\(r.failure.count) drive(s) didn't eject before sleep"),
                   body: String(localized: "\(failedNames)\nDisks went to sleep still mounted. Disconnect risk. Eject manually after wake."),
                   archived: true,
                   kind: .failure)
        }
        return r.failure.isEmpty
    }

    /// IOKit classified this boundary as forced after lid attribution. This opt-in path is
    /// best-effort only: the protected batch captures authoritative inventory + activity, selects
    /// confirmed-idle physical requests, submits normal DA unmount once, and returns at the short
    /// deadline regardless of outcome.
    /// Capture the pre-sleep result once. A later callback or wake may change what is mounted.
    /// Do not wait for notification delivery while IOKit is waiting for its acknowledgement.
    private func archiveSleepRemainder(_ result: SleepEjectBatchResult) {
        guard !result.skippedForSleep.isEmpty || !result.failure.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            let unconfirmed = String(localized: "Eject not confirmed")
            let failed = result.failure.map { name, _ in
                let label = name == "External drives" ? String(localized: "External drives") : name
                return "\(label) — \(unconfirmed)"
            }
            let kept = result.skippedForSleep.map { "\($0.name) — \($0.reason.title)" }
            self?.notify(title: String(localized: "Drives not confirmed ejected before sleep"),
                         body: (failed.sorted() + kept).joined(separator: "\n"),
                         archived: true, kind: .sleepRemainder)
        }
    }

    private func performForcedSleepEject(operation: String,
                                         totalStarted: Date,
                                         forceClaims: SleepEpisodeForceClaimLedger,
                                         deadline: Date) -> Bool {
        guard ForcedSleepEject.allowsEject else {
            log.notice("cycle \(operation, privacy: .public) forcedSleep skipped because setting turned off before worker start")
            return true
        }
        guard deadline.timeIntervalSinceNow > 0 else {
            log.notice("cycle \(operation, privacy: .public) forcedSleep skipped because short deadline expired before worker start")
            return true
        }

        let ejectStarted = Date()
        let result = ejectAllForSleep(
            operationID: operation,
            context: "forcedSleep",
            trigger: .systemForced,
            forceClaims: forceClaims,
            deadline: deadline,
            mode: .forcedBestEffort
        )
        recordAutomaticUnmountTargets(
            result.remountTargets,
            operationID: operation,
            reason: "forcedPowerSleep"
        )
        archiveSleepRemainder(result)
        log.notice("cycle \(operation, privacy: .public) forcedSleep DONE — attempted=\(result.attempted.count, privacy: .public) skipped=\(result.skippedForSleep.count, privacy: .public) clean=\(result.success.count, privacy: .public) unconfirmed=\(result.failure.count, privacy: .public) recordedTargets=\(result.remountTargets.sorted(), privacy: .public) ejectElapsed=\(self.elapsedText(since: ejectStarted), privacy: .public)s totalElapsed=\(self.elapsedText(since: totalStarted), privacy: .public)s; sleep continues")
        // Forced sleep is non-cancelable here. Failure changes neither ACK nor any other policy.
        return true
    }

    @objc private func systemWillPowerOff() {
        log.notice("willPowerOff notification received")
        guard powerOffAutoEjectEnabled else {
            log.info("EJECT(poweroff) SKIPPED — power-off auto eject disabled")
            return
        }
        shouldEjectBeforeTerminate = true
        startPowerOffEjectIfNeeded()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard powerOffAutoEjectEnabled else {
            return .terminateNow
        }
        guard shouldEjectBeforeTerminate || powerOffEjectInProgress else {
            return .terminateNow
        }

        if powerOffEjectCompleted {
            return .terminateNow
        }

        pendingTerminateReplyApp = sender
        startPowerOffEjectIfNeeded()
        return .terminateLater
    }

    private func startPowerOffEjectIfNeeded() {
        guard !powerOffEjectCompleted, !powerOffEjectInProgress else { return }
        powerOffEjectInProgress = true
        log.notice("EJECT(poweroff) START")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            if LibraryAppManagement.enabled && self.hasLibraryEjectTarget(automatic: true) {
                LibraryAppHandler.quitLibraryApps()
            }

            let r = self.ejectAllSilently(applyExcludeFilter: true)
            log.notice("EJECT(poweroff) DONE — success=\(r.success.count, privacy: .public) failure=\(r.failure.count, privacy: .public)")

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.powerOffEjectCompleted = true
                self.powerOffEjectInProgress = false

                if !r.failure.isEmpty {
                    let failedNames = r.failure.map { $0.0 }.joined(separator: ", ")
                    self.notify(title: String(localized: "\(r.failure.count) drive(s) didn't eject before power off"),
                                body: String(localized: "\(failedNames)\nLogout, restart, or shutdown is continuing. Eject manually if you stay logged in."),
                                archived: true,
                                kind: .failure)
                }

                if let app = self.pendingTerminateReplyApp {
                    self.pendingTerminateReplyApp = nil
                    app.reply(toApplicationShouldTerminate: true)
                }

                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                    self?.resetPowerOffEjectStateIfStillRunning()
                }
            }
        }
    }

    @objc private func sessionDidBecomeActive() {
        log.info("sessionDidBecomeActive notification received")
        resetPowerOffEjectStateIfStillRunning()
    }

    private func resetPowerOffEjectStateIfStillRunning() {
        guard pendingTerminateReplyApp == nil else { return }
        if shouldEjectBeforeTerminate || powerOffEjectInProgress || powerOffEjectCompleted {
            log.info("reset power-off eject state")
        }
        shouldEjectBeforeTerminate = false
        powerOffEjectInProgress = false
        powerOffEjectCompleted = false
    }

    // MARK: - Display Sleep (`pmset sleep = 0` 환경 보호용)

    @objc private func screenSaverStarted(_ notification: Notification) {
        guard ScreenSaverEject.allowsEject, !manualDiskCommands.isBusy else { return }
        autoEjectStateLock.lock()
        let generation = sleepEpisodeCoordinator.screenSaverDidStart()
        autoEjectStateLock.unlock()
        guard let generation else { return }
        let deadline = Date().addingTimeInterval(5)
        let task = startSleepEjectIfNeeded(reason: "screenSaver", trigger: .screenSaver(generation),
                                           deadline: deadline)
        guard !task.started, case let .screenSaver(previous) = task.trigger, previous != generation else { return }
        // A rapid stop/start revoked the older worker's permission. Re-read the inventory
        // once for this start, only while its original time window is still open.
        task.group.notify(queue: .main) { [weak self] in
            guard let self, deadline.timeIntervalSinceNow > 0, ScreenSaverEject.allowsEject,
                  !self.manualDiskCommands.isBusy else { return }
            self.autoEjectStateLock.lock()
            let current = self.sleepEpisodeCoordinator.canSubmitScreenSaverEject(generation)
            self.autoEjectStateLock.unlock()
            guard current, self.currentSleepEjectTask() == nil else { return }
            _ = self.startSleepEjectIfNeeded(reason: "screenSaver", trigger: .screenSaver(generation),
                                             deadline: deadline)
        }
    }

    @objc private func screenSaverStopped(_ notification: Notification) {
        // Always finish an observed start, even if the setting changed in the meantime.
        autoEjectStateLock.lock()
        let resume = sleepEpisodeCoordinator.screenSaverDidStop()
        autoEjectStateLock.unlock()
        if resume { requestAutomaticRemount(trigger: "screenSaverStopped", source: .screenSaverStopped) }
    }

    private func authorizeScreenSaverSubmission(_ generation: UInt64, forced: Bool,
                                               submission: () -> Void) -> SleepDAUnmountSubmissionAuthorization {
        autoEjectStateLock.lock()
        defer { autoEjectStateLock.unlock() }
        guard !forced, ScreenSaverEject.allowsEject,
              sleepEpisodeCoordinator.canSubmitScreenSaverEject(generation) else {
            return .denied("screen saver ended or automatic eject is no longer enabled")
        }
        submission()
        return .submitted
    }

    private func performScreenSaverEject(operation: String, generation: UInt64,
                                         forceClaims: SleepEpisodeForceClaimLedger, deadline: Date) -> Bool {
        autoEjectStateLock.lock()
        let current = sleepEpisodeCoordinator.canSubmitScreenSaverEject(generation)
        autoEjectStateLock.unlock()
        guard current, ScreenSaverEject.allowsEject else { return true }
        let result = ejectAllForSleep(operationID: operation, context: "screenSaver",
                                      trigger: .screenSaver(generation), forceClaims: forceClaims, deadline: deadline)
        recordAutomaticUnmountTargets(result.remountTargets, operationID: operation, reason: "screenSaver")
        if !result.failure.isEmpty {
            let names = result.failure.map { $0.0 }.joined(separator: ", ")
            notify(title: String(localized: "Some drives didn't eject"),
                   body: String(localized: "Keep \(names) connected until you confirm the eject."),
                   archived: true, kind: .failure)
        }
        return result.failure.isEmpty
    }

    /// 화면이 꺼질 때 자동 추출. system sleep 과 독립.
    ///
    /// **왜?** `pmset sleep = 0` (데스크탑/항상-켬) 사용자는 화면이 꺼져도 system 은 awake 상태.
    /// 그 상태에서 도킹/외장 분리 시 ungraceful disconnect (`danglingVolumeList` 등록).
    /// system sleep 만 처리하던 v0.2.x 의 갭. Jettison 1.9.1 도 동일 시나리오 대응.
    ///
    /// **트레이드오프**: 자리 잠깐 비우면 (디스플레이 sleep) 추출 → 돌아와서 (디스플레이 wake)
    /// 재마운트 사이클 빈번 발생 가능. 그래서 default = false, 명시적 opt-in.
    @objc private func screensDidSleep() {
        autoEjectStateLock.lock()
        let displayGeneration = sleepEpisodeCoordinator.displayDidSleep()
        autoEjectStateLock.unlock()
        log.notice("screensDidSleep notification received settings sleepEject=\(SleepEject.enabled, privacy: .public) displaySleepEject=\(DisplaySleepEject.enabled, privacy: .public) lidForceEnabled=\(SettingsStore.lidForceEnabled, privacy: .public) libraryMgmt=\(LibraryAppManagement.enabled, privacy: .public) existingTargets=\(self.autoEjectedDisks.sorted(), privacy: .public)")
        guard DisplaySleepEject.enabled, !AutoEjectPause.isPaused else {
            log.info("EJECT(displaysleep) SKIPPED — DisplaySleepEject disabled")
            return
        }
        // The built-in display can go dark before the IOKit lid notification arrives.
        if Self.externalDisplayStatus()?.active == true {
            log.info("EJECT(displaysleep) skipped while an external display is active")
            return
        }
        retainDisplaySleepLibraryAppOwner()
        autoEjectStateLock.lock()
        let repeated = sleepEpisodeCoordinator.displayEjectEpisodeActive
            && !sleepEpisodeCoordinator.pendingTargets.isEmpty && !sleepEpisodeCoordinator.hasRemountWork
        sleepEpisodeCoordinator.displayEjectDidStart()
        autoEjectStateLock.unlock()
        guard !repeated else { return }
        let task = startSleepEjectIfNeeded(reason: "displaySleep",
                                           trigger: .displaySleep)
        log.notice("cycle \(task.operationID, privacy: .public) screensDidSleep async eject \((task.started ? "started" : "joined"), privacy: .public)")
        guard !task.started, case .screenSaver = task.trigger else { return }
        // A stopped saver can no longer submit, and its idle-only inventory may have skipped
        // a drive. Give an independently enabled display-off event its own fresh inventory.
        autoEjectStateLock.lock()
        let reserved = sleepEpisodeCoordinator.reserveDisplayRefresh(displayGeneration)
        autoEjectStateLock.unlock()
        guard reserved else { return }
        task.group.notify(queue: .main) { [weak self] in
            guard let self else { return }
            self.autoEjectStateLock.lock()
            let current = self.sleepEpisodeCoordinator.consumeDisplayRefresh(displayGeneration)
            self.autoEjectStateLock.unlock()
            guard current, DisplaySleepEject.enabled, !AutoEjectPause.isPaused,
                  !self.manualDiskCommands.isBusy, self.currentSleepEjectTask() == nil,
                  Self.externalDisplayStatus()?.active != true else { return }
            _ = self.startSleepEjectIfNeeded(reason: "displaySleep", trigger: .displaySleep)
        }
    }

    private func currentDisplaySleepGeneration() -> UInt64? {
        autoEjectStateLock.lock()
        defer { autoEjectStateLock.unlock() }
        return sleepEpisodeCoordinator.currentDisplayGeneration
    }

    private func performDisplaySleepEject(operation: String,
                                          displayGeneration: UInt64?,
                                          totalStarted: Date,
                                          forceClaims: SleepEpisodeForceClaimLedger,
                                          deadline: Date) -> Bool {
        guard DisplaySleepEject.enabled, !AutoEjectPause.isPaused else {
            log.info("cycle \(operation, privacy: .public) EJECT(displaysleep) SKIPPED — DisplaySleepEject disabled before execution")
            return true
        }
        guard let displayGeneration, displayGeneration == currentDisplaySleepGeneration() else { return true }
        if Self.externalDisplayStatus()?.active == true { return true }
        // A pending remount covers only that disk. A second screen sleep may still have
        // mounted drives, even if it canceled the first wake's two-second remount timer.
        autoEjectStateLock.lock()
        let hasPendingTargets = !sleepEpisodeCoordinator.pendingTargets.isEmpty
        let otherSleepActive = sleepEpisodeCoordinator.systemSleepAwaitingWake
            || sleepEpisodeCoordinator.lidEjectEpisodeActive
        autoEjectStateLock.unlock()
        if hasPendingTargets && otherSleepActive { return true }
        log.info("cycle \(operation, privacy: .public) EJECT(displaysleep) START")

        // Pending targets still own the previous app relaunch. Do not quit those apps twice.
        if LibraryAppManagement.enabled && !hasPendingTargets && hasLibraryEjectTarget(automatic: true) {
            let quitStarted = Date()
            LibraryAppHandler.quitLibraryApps()
            log.info("cycle \(operation, privacy: .public) EJECT(displaysleep) library apps quit complete elapsed=\(self.elapsedText(since: quitStarted), privacy: .public)s")
        }

        let ejectStarted = Date()
        let r = ejectAllForSleep(operationID: operation,
                                 applyExcludeFilter: true,
                                 context: "displaySleep",
                                 trigger: .displaySleep,
                                 forceClaims: forceClaims,
                                 deadline: deadline,
                                 displayGeneration: displayGeneration)
        recordAutomaticUnmountTargets(r.remountTargets,
                                      operationID: operation,
                                      reason: "displaySleep")
        log.info("cycle \(operation, privacy: .public) EJECT(displaysleep) recorded successful BSDs: \(self.autoEjectedDisks.sorted(), privacy: .public)")
        log.notice("cycle \(operation, privacy: .public) EJECT(displaysleep) DONE — success=\(r.success.count, privacy: .public) failure=\(r.failure.count, privacy: .public) remountTargets=\(r.remountTargets.sorted(), privacy: .public) ejectElapsed=\(self.elapsedText(since: ejectStarted), privacy: .public)s totalElapsed=\(self.elapsedText(since: totalStarted), privacy: .public)s")

        if !r.failure.isEmpty {
            let failedNames = r.failure.map { $0.0 }.joined(separator: ", ")
            DispatchQueue.main.async { [weak self] in
                self?.notify(title: String(localized: "\(r.failure.count) drive(s) didn't eject at display sleep"),
                             body: String(localized: "\(failedNames)\nDisks still mounted. Disconnect risk. Wake screen and eject manually."),
                             archived: true,
                             kind: .failure)
            }
        }
        return r.failure.isEmpty
    }

    /// 화면 다시 켜질 때 재마운트. systemDidWake 와 같은 coordinator 를 사용하므로 두
    /// notification 이 함께 와도 disk당 하나의 generation token만 예약된다.
    @objc private func screensDidWake() {
        autoEjectStateLock.lock()
        sleepEpisodeCoordinator.displayDidWake()
        if let displayOwner = currentDisplaySleepLibraryAppOwner {
            automaticLibraryOwnersAwaitingRemount.insert(displayOwner)
            currentDisplaySleepLibraryAppOwner = nil
        }
        autoEjectStateLock.unlock()
        let operation = autoEjectOperationID ?? "-"
        let reason = autoEjectOperationReason ?? "-"
        log.info("cycle \(operation, privacy: .public) screensDidWake notification received reason=\(reason, privacy: .public) storedTargets=\(self.autoEjectedDisks.sorted(), privacy: .public)")
        requestAutomaticRemount(trigger: "screensDidWake", source: .screen)
    }

    private func requestAutomaticRemount(trigger: String,
                                         source: RemountWakeBoundarySource? = nil) {
        if source != nil { clamshellDisplaysChanged() }
        // Consume a real wake edge exactly once, before waiting for any still-terminalizing
        // unmount request. Deferred callbacks below only ask the already-open boundary for work;
        // they must not clear a newer system-sleep gate.
        autoEjectStateLock.lock()
        let schedule: SleepEpisodeCoordinator.RemountSchedule?
        if let source {
            schedule = sleepEpisodeCoordinator.wakeDidOccur(source: source)
        } else {
            schedule = sleepEpisodeCoordinator.scheduleAfterObservedWake()
        }
        let lidClosed = sleepEpisodeCoordinator.isLidClosed
        let systemSleepAwaitingWake = sleepEpisodeCoordinator.systemSleepAwaitingWake
        let targets = sleepEpisodeCoordinator.pendingTargets
        let operation = sleepEpisodeCoordinator.operationID ?? "-"
        autoEjectStateLock.unlock()

        if let schedule {
            scheduleAutomaticRemount(schedule, trigger: trigger)
            return
        }
        if systemSleepAwaitingWake {
            log.info("cycle \(operation, privacy: .public) \(trigger, privacy: .public) remount suppressed — waiting for ordered full system wake targets=\(targets.sorted(), privacy: .public)")
            return
        }

        let activeUnmountCount = sleepUnmountActivityTracker.activeCount
        if activeUnmountCount > 0 {
            log.info("\(trigger, privacy: .public) remount deferred until every overlapping normal/Force request is terminal count=\(activeUnmountCount, privacy: .public)")
            sleepUnmountActivityTracker.whenIdle { [weak self] in
                DispatchQueue.main.async {
                    self?.requestAutomaticRemount(trigger: "\(trigger)AfterPendingUnmount")
                }
            }
            return
        }
        if lidClosed {
            log.info("cycle \(operation, privacy: .public) \(trigger, privacy: .public) remount suppressed — lid is closed targets=\(targets.sorted(), privacy: .public)")
        } else if targets.isEmpty {
            if let task = currentSleepEjectTask() {
                log.info("cycle \(task.operationID, privacy: .public) \(trigger, privacy: .public) no target yet; defer wake handling until active eject completes")
                task.group.notify(queue: .main) { [weak self] in
                    self?.requestAutomaticRemount(trigger: "\(trigger)AfterEject")
                }
                return
            }
            let racedUnmountCount = sleepUnmountActivityTracker.activeCount
            if racedUnmountCount > 0 {
                log.info("cycle \(operation, privacy: .public) \(trigger, privacy: .public) remount deferred after a racing unmount began count=\(racedUnmountCount, privacy: .public)")
                sleepUnmountActivityTracker.whenIdle { [weak self] in
                    DispatchQueue.main.async {
                        self?.requestAutomaticRemount(trigger: "\(trigger)AfterPendingUnmount")
                    }
                }
                return
            }
            log.info("cycle \(operation, privacy: .public) \(trigger, privacy: .public) → no remount target")
            finishQueuedAutomaticLibraryAppOwnersIfSafe(trigger: trigger)
        } else {
            log.info("cycle \(operation, privacy: .public) \(trigger, privacy: .public) remount already scheduled/active targets=\(targets.sorted(), privacy: .public)")
        }
    }

    /// Linearizes a new system-sleep boundary with the short submit-only portion of wake mount.
    /// The uncancelable DA callback wait stays outside this gate, so sleep itself is not held while
    /// the operating system finishes a request already accepted before the boundary.
    private func beginSystemSleepRemountBoundary() {
        automaticRemountCommandGate.lock()
        autoEjectStateLock.lock()
        sleepEpisodeCoordinator.systemSleepDidStart()
        autoEjectStateLock.unlock()
        automaticRemountCommandGate.unlock()
    }

    private func finishQueuedAutomaticLibraryAppOwnersIfSafe(trigger: String) {
        autoEjectStateLock.lock()
        guard !sleepEpisodeCoordinator.hasAutomaticLibraryAppRelaunchOwner else {
            autoEjectStateLock.unlock()
            return
        }
        let owners = automaticLibraryOwnersAwaitingRemount
        automaticLibraryOwnersAwaitingRemount.removeAll()
        autoEjectStateLock.unlock()

        owners.forEach(LibraryAppHandler.finishRelaunchOwnership)
        log.info("\(trigger, privacy: .public) finished \(owners.count, privacy: .public) automatic library-app relaunch owners")
    }

    private func scheduleAutomaticRemount(_ schedule: SleepEpisodeCoordinator.RemountSchedule,
                                          trigger: String) {
        log.notice("automatic remount scheduled after 2.0s trigger=\(trigger, privacy: .public) generation=\(schedule.token.lidGeneration, privacy: .public) nonce=\(schedule.token.nonce, privacy: .public)")
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            var work: SleepEpisodeCoordinator.RemountWork?
            let claimedWhileIdle = self.sleepUnmountActivityTracker.performIfIdle {
                self.autoEjectStateLock.lock()
                work = self.sleepEpisodeCoordinator.claimRemount(schedule.token)
                self.autoEjectStateLock.unlock()
            }
            guard claimedWhileIdle else {
                let activeCount = self.sleepUnmountActivityTracker.activeCount
                log.info("automatic remount claim deferred until every normal/Force request is terminal trigger=\(trigger, privacy: .public) count=\(activeCount, privacy: .public)")
                self.sleepUnmountActivityTracker.whenIdle { [weak self] in
                    self?.scheduleAutomaticRemount(
                        schedule,
                        trigger: "\(trigger)AfterPendingUnmount"
                    )
                }
                return
            }
            guard let work else {
                log.info("automatic remount stale schedule ignored trigger=\(trigger, privacy: .public) generation=\(schedule.token.lidGeneration, privacy: .public) nonce=\(schedule.token.nonce, privacy: .public)")
                return
            }

            let canceled = self.remountWithBackoff(
                work: work,
                shouldContinue: { [weak self] in
                    guard let self else { return false }
                    self.autoEjectStateLock.lock()
                    defer { self.autoEjectStateLock.unlock() }
                    return self.sleepEpisodeCoordinator.isRemountAllowed(work.token)
                }
            )

            self.autoEjectStateLock.lock()
            let mayRelaunchLibraryApps = self.sleepEpisodeCoordinator.isRemountAllowed(work.token)
            let nextSchedule = self.sleepEpisodeCoordinator.finishRemount(
                work.token,
                canceledDisks: canceled
            )
            if !canceled.isEmpty && self.sleepEpisodeCoordinator.isLidClosed { self.saveClosedLidRecoveryLocked() }
            self.autoEjectStateLock.unlock()

            if let nextSchedule {
                self.scheduleAutomaticRemount(nextSchedule, trigger: "remountRetryAfterReopen")
            } else if mayRelaunchLibraryApps {
                DispatchQueue.main.async { [weak self] in
                    self?.requestAutomaticRemount(trigger: "\(trigger)AfterRemount")
                }
            }
        }
    }

    // MARK: - Remount (wake 후 자동 재마운트)

    /// 재마운트 결과.
    /// - success: 정상 재마운트
    /// - userDisconnected: 디스크가 끝까지 USB enumerate 안 됨 — 사용자가 케이블 분리한 것으로 간주, 알림 X
    /// - mountFailed: 디스크는 인식되는데 mount 실패 — file system 문제 가능, 알림 O
    private enum RemountOutcome {
        case success
        case userDisconnected
        case mountFailed(String)
        case canceled
    }

    /// 여러 디스크를 병렬로 backoff 재시도. mount 실패 디스크만 알림.
    /// 사용자 분리 (USB 케이블 뽑힌 케이스) 는 silent.
    private func remountWithBackoff(work: SleepEpisodeCoordinator.RemountWork,
                                    shouldContinue: @escaping () -> Bool = { true }) -> Set<SleepRemountTarget> {
        let batch = work.token.nonce
        let totalStarted = Date()
        log.notice("batch \(batch, privacy: .public) remount START targets=\(work.disks.sorted(), privacy: .public)")
        let lock = NSLock()
        var mountFailed: [String] = []
        var canceled = Set<SleepRemountTarget>()
        let group = DispatchGroup()
        let parallel = DispatchQueue(label: "com.yongza.ejectdrives.remount", attributes: .concurrent)

        for (target, origin) in work.origins {
            let operation = origin.operationID
            group.enter()
            parallel.async { [weak self] in
                defer { group.leave() }
                guard let self = self else { return }
                let bsd = target.wholeDiskBSD
                let diskStarted = Date()
                log.info("cycle \(operation, privacy: .public) remount disk=\(bsd, privacy: .public) reason=\(origin.reason, privacy: .public)")
                switch self.tryRemount(target: target,
                                       delays: [0, 1, 3, 7],
                                       operationID: operation,
                                       shouldContinue: shouldContinue) {
                case .success:
                    log.info("cycle \(operation, privacy: .public) remount disk handled: \(bsd, privacy: .public) outcome=success elapsed=\(self.elapsedText(since: diskStarted), privacy: .public)s")
                    break
                case .userDisconnected:
                    log.info("cycle \(operation, privacy: .public) remount disk handled: \(bsd, privacy: .public) outcome=userDisconnected elapsed=\(self.elapsedText(since: diskStarted), privacy: .public)s")
                case .mountFailed:
                    log.notice("cycle \(operation, privacy: .public) remount disk handled: \(bsd, privacy: .public) outcome=mountFailed elapsed=\(self.elapsedText(since: diskStarted), privacy: .public)s")
                    lock.lock(); mountFailed.append(bsd); lock.unlock()
                case .canceled:
                    log.info("cycle \(operation, privacy: .public) remount disk handled: \(bsd, privacy: .public) outcome=canceledByLid elapsed=\(self.elapsedText(since: diskStarted), privacy: .public)s")
                    lock.lock(); canceled.insert(target); lock.unlock()
                }
            }
        }
        group.wait()

        guard !mountFailed.isEmpty else {
            log.notice("batch \(batch, privacy: .public) remount DONE all disks handled canceled=\(canceled.sorted(), privacy: .public) elapsed=\(self.elapsedText(since: totalStarted), privacy: .public)s")
            return canceled
        }
        let list = mountFailed.sorted().joined(separator: ", ")
        log.error("batch \(batch, privacy: .public) remount DONE mount FAILED = \(list, privacy: .public) elapsed=\(self.elapsedText(since: totalStarted), privacy: .public)s")
        DispatchQueue.main.async { [weak self] in
            self?.notify(title: String(localized: "Remount failed"),
                         body: String(localized: "\(list)\nDisks detected but won't mount. Try Disk Utility."),
                         archived: true,
                         kind: .failure)
        }
        return canceled
    }

    /// 한 BSD 디스크에 대해 지정된 delays(초) 간격으로 mountDisk 재시도.
    /// 각 시도마다 IORegistry 직접 enumerate 검사 — 분리 의도 감지 + `diskutil info` 호출 회피
    /// (info 호출당 수백 ms 소요 → wake 직후 사용자 체감 지연 누적).
    /// 첫 시도 delay=0 즉시. 이후 1, 3, 7s 백오프 (USB 재인식 시간 확보).
    /// 이미 마운트된 디스크에 호출되면 idempotent (no-op success).
    private func tryRemount(target: SleepRemountTarget,
                            delays: [Int],
                            operationID: String? = nil,
                            shouldContinue: () -> Bool = { true }) -> RemountOutcome {
        let operation = operationID ?? "-"
        let bsd = target.wholeDiskBSD
        var everEnumerated = false
        var lastMountError: String?

        for (i, delay) in delays.enumerated() {
            guard shouldContinue() else { return .canceled }
            if delay > 0 {
                log.info("cycle \(operation, privacy: .public) remount attempt \(i + 1, privacy: .public)/\(delays.count, privacy: .public): \(bsd, privacy: .public) waiting \(delay, privacy: .public)s before retry")
                let deadline = Date().addingTimeInterval(TimeInterval(delay))
                while Date() < deadline {
                    guard shouldContinue() else { return .canceled }
                    Thread.sleep(forTimeInterval: max(0, min(0.1, deadline.timeIntervalSinceNow)))
                }
            }

            guard shouldContinue() else { return .canceled }

            guard DAInventory.shared.isCurrentPhysicalGeneration(target) else {
                log.notice("cycle \(operation, privacy: .public) remount stopped: \(bsd, privacy: .public) physical generation \(target.physicalGeneration, privacy: .public) is no longer present")
                return .userDisconnected
            }

            // 1) 디스크가 시스템에 보이나? — IORegistry 직접 검사 (process spawn 없음).
            guard ioRegistryHasBSDDisk(bsd) else {
                log.notice("cycle \(operation, privacy: .public) remount attempt \(i + 1, privacy: .public)/\(delays.count, privacy: .public): \(bsd, privacy: .public) not enumerated — wait for re-detection")
                continue
            }
            everEnumerated = true

            // 2) token 확인→실제 DADiskMount 제출만 lid close/new system sleep invalidation과
            // 같은 gate로 직렬화한다. callback 대기는 gate 밖이므로 잠자기를 붙잡지 않는다.
            automaticRemountCommandGate.lock()
            guard shouldContinue(), !manualDiskCommands.isBusy else {
                automaticRemountCommandGate.unlock()
                return .canceled
            }
            let submission = DAInventory.shared.submitMountForWake(
                target: target,
                operationID: operation
            )
            automaticRemountCommandGate.unlock()

            let request: PendingSleepDAMount
            switch submission {
            case let .request(value):
                request = value
            case let .unavailable(error):
                lastMountError = error
                log.notice("cycle \(operation, privacy: .public) remount attempt \(i + 1, privacy: .public) request unavailable: \(bsd, privacy: .public) — \(error, privacy: .public)")
                continue
            }

            // Four seconds is only the point where we log that DA is still processing. It is not
            // terminal evidence. Keep this target and the library-app owner until a real callback
            // or physical disappearance arrives, while checking every 100ms for a new sleep/lid.
            let pendingLogDeadline = Date().addingTimeInterval(4)
            var didLogPending = false
            var mount: SleepDAMountWaitResult
            while true {
                guard shouldContinue() else { return .canceled }
                mount = request.wait(timeout: 0.1)
                if case .timedOutPending = mount {
                    guard WakeMountWaitPolicy.action(for: .timedOutPending)
                            == .awaitTerminalSilently else {
                        preconditionFailure("wake mount waiter timeout must remain non-terminal")
                    }
                    if !didLogPending, Date() >= pendingLogDeadline {
                        didLogPending = true
                        log.notice("cycle \(operation, privacy: .public) remount wait passed 4 seconds; DA request remains pending without failure alert or overlapping retry: \(bsd, privacy: .public)")
                    }
                    continue
                }
                break
            }

            // command 실행 중 lid가 닫힌 경우 success로 소비하지 않는다. 새 close worker가 방금
            // mount된 디스크까지 다시 inventory/unmount하고, 이 target은 다음 open용으로 requeue한다.
            guard shouldContinue() else { return .canceled }
            let event: WakeMountWaitEvent
            switch mount {
            case .completed(.callbackSuccess):
                event = .callbackSuccess
            case let .completed(.callbackFailure(error)):
                lastMountError = error
                event = .callbackFailure
            case .completed(.identityChangedBeforeCallback):
                event = .identityChangedBeforeCallback
            case .timedOutPending:
                // Consumed by the wait loop above; retained for exhaustive enum handling.
                continue
            }

            switch WakeMountWaitPolicy.action(for: event) {
            case .success:
                log.info("cycle \(operation, privacy: .public) ✓ remount OK: \(bsd, privacy: .public) (attempt \(i + 1, privacy: .public)/\(delays.count, privacy: .public))")
                return .success
            case .userDisconnected:
                log.info("cycle \(operation, privacy: .public) remount stopped: \(bsd, privacy: .public) exact physical media changed during mount")
                return .userDisconnected
            case .awaitTerminalSilently:
                continue
            case .retryFailure:
                break
            }
            log.notice("cycle \(operation, privacy: .public) remount attempt \(i + 1, privacy: .public) mount failed: \(bsd, privacy: .public) — \(lastMountError ?? "?", privacy: .public)")
        }

        guard DAInventory.shared.isCurrentPhysicalGeneration(target) else {
            log.info("cycle \(operation, privacy: .public) remount stopped after final failed attempt: \(bsd, privacy: .public) exact physical media is no longer present")
            return .userDisconnected
        }
        if !everEnumerated {
            log.info("cycle \(operation, privacy: .public) ✗ \(bsd, privacy: .public) never enumerated across \(delays.count, privacy: .public) attempts — user disconnect")
            return .userDisconnected
        }
        log.error("cycle \(operation, privacy: .public) ✗ remount FAIL: \(bsd, privacy: .public) — enumerate OK but mount failed all \(delays.count, privacy: .public) attempts")
        return .mountFailed(lastMountError ?? "unknown")
    }

    /// IORegistry 에 주어진 BSD name 의 IOMedia 가 enumerate 되어 있는지. `diskutil info`
    /// process spawn 보다 1~2 자릿수 빠르다.
    private func ioRegistryHasBSDDisk(_ bsd: String,
                                      expectedRegistryEntryID: UInt64? = nil) -> Bool {
        guard let matching = IOServiceMatching("IOMedia") else { return false }
        let dict = matching as NSMutableDictionary
        dict["BSD Name"] = bsd
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iter) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iter) }
        let svc = IOIteratorNext(iter)
        guard svc != 0 else { return false }
        defer { IOObjectRelease(svc) }
        var actualRegistryEntryID: UInt64 = 0
        let hasRegistryEntryID = IORegistryEntryGetRegistryEntryID(
            svc,
            &actualRegistryEntryID
        ) == KERN_SUCCESS
        return WakeMenuPresentationPolicy.physicalMediaMatches(
            expectedRegistryEntryID: expectedRegistryEntryID,
            actualRegistryEntryID: hasRegistryEntryID ? actualRegistryEntryID : nil
        )
    }

    // MARK: - Notifications

    /// 알림 권한을 맥락 기반으로 1회 요청 — 첫 알림을 보낼 때. launch 시 무조건 요청하는 안티패턴 대체.
    /// `requestAuthorization` 은 최초 1회만 실제 프롬프트, 이후엔 결정값만 반환 (재호출 안전).
    private func ensureNotificationAuthorizationRequested() {
        guard claimNotificationAuthorizationRequest() else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { [weak self] granted, error in
            log.notice("contextual notification auth: granted=\(granted, privacy: .public) error=\(error?.localizedDescription ?? "nil", privacy: .public)")
            self?.refreshNotificationAuthorizationStatus()
        }
    }

    private func refreshNotificationAuthorizationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async { self?.lastKnownNotificationStatus = settings.authorizationStatus }
        }
    }

    private func claimNotificationAuthorizationRequest() -> Bool {
        notificationAuthorizationLock.lock()
        defer { notificationAuthorizationLock.unlock() }
        guard !didRequestNotificationAuthorization else { return false }
        didRequestNotificationAuthorization = true
        return true
    }

    /// archived=true 면 알림 센터에 보관 (사후 확인 가치 있는 negative event 등),
    /// false 면 banner 만 잠깐 표시되고 사라짐 (즉시 인지 가능한 positive event 등).
    /// userInfo 에 flag 를 박아 willPresent 콜백에서 옵션 분기.
    private func notify(title: String, body: String, archived: Bool = false, kind: AppNotificationKind = .info,
                        categoryIdentifier: String? = nil, userInfo extraUserInfo: [String: Any] = [:]) {
        guard SettingsStore.notificationsEnabled else {
            log.info("notification skipped: notifications disabled")
            return
        }
        switch kind {
        case .info:
            break
        case .success:
            guard SettingsStore.successNotificationsEnabled else {
                log.info("notification skipped: success notifications disabled")
                return
            }
        case .failure, .sleepRemainder:
            guard SettingsStore.failureNotificationsEnabled else {
                log.info("notification skipped: failure notifications disabled")
                return
            }
        }
        // 첫 알림을 보내는 시점에 권한을 맥락 기반으로 요청 (launch 시 무조건 요청 대체).
        ensureNotificationAuthorizationRequested()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        var userInfo: [String: Any] = ["archived": archived]
        if case .sleepRemainder = kind {
            content.interruptionLevel = .passive
            userInfo["listOnly"] = true
        }
        userInfo.merge(extraUserInfo) { _, new in new }
        content.userInfo = userInfo
        if let categoryIdentifier { content.categoryIdentifier = categoryIdentifier }
        // sound 의도적으로 설정 안 함 — 도서관 등 조용한 환경 고려
        let request = UNNotificationRequest(identifier: UUID().uuidString,
                                            content: content,
                                            trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler:
                                @escaping (UNNotificationPresentationOptions) -> Void) {
        if notification.request.content.userInfo["listOnly"] as? Bool == true {
            completionHandler([.list])
            return
        }
        let archived = (notification.request.content.userInfo["archived"] as? Bool) ?? false
        // archived 만 .list (알림 센터 보관). sound 는 항상 제외 — 무음 정책.
        completionHandler(archived ? [.banner, .list] : [.banner])
    }

    /// 알림 액션 응답 — "끄고 재시도" 버튼. main thread 에서 호출되므로 completionHandler 는 즉시
    /// 호출하고(수신 확인), 실제 종료+재시도는 background 로 (terminate polling 이 blocking).
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        defer { completionHandler() }
        guard response.actionIdentifier == EjectNotification.retryAction else { return }
        let userInfo = response.notification.request.content.userInfo
        guard let volumePath = userInfo[EjectNotification.volumePathKey] as? String else { return }
        let bundleIDs = userInfo[EjectNotification.appBundleIDsKey] as? [String] ?? []
        log.notice("eject retry action: volume=\(volumePath, privacy: .public) apps=\(bundleIDs, privacy: .public)")
        let expected = (userInfo[EjectNotification.identityKey] as? String)
            .flatMap { Data(base64Encoded: $0) }
            .flatMap { try? JSONDecoder().decode(ManualDiskIdentity.self, from: $0) }
        DispatchQueue.main.async { [weak self] in
            self?.startManualEject(url: URL(fileURLWithPath: volumePath),
                name: (volumePath as NSString).lastPathComponent, expected: expected, appsToQuit: bundleIDs)
        }
    }

    /// 점유 프로세스 중 "사용자가 끌 수 있는 일반 GUI 앱"만 추려 반환.
    /// 시스템 데몬(mds/backupd 등, .regular 아님) + Finder · Dock 등 시스템 GUI + 자기 자신 제외.
    /// background/main 어디서든 호출 가능 (NSRunningApplication 읽기는 thread-safe).
    private func quittableApps(from blockers: [BlockingProcess]) -> [NSRunningApplication] {
        let denylist: Set<String> = [
            Bundle.main.bundleIdentifier ?? "com.yongza.ejectdrives",
            "com.apple.finder",
            "com.apple.dock",
            "com.apple.loginwindow",
            "com.apple.systemuiserver",
        ]
        var seen = Set<String>()
        var apps: [NSRunningApplication] = []
        for blocker in blockers {
            guard let app = NSRunningApplication(processIdentifier: blocker.pid),
                  app.activationPolicy == .regular,
                  let bid = app.bundleIdentifier,
                  !denylist.contains(bid),
                  seen.insert(bid).inserted
            else { continue }
            apps.append(app)
        }
        return apps
    }

    // MARK: - Exclusive global shortcuts

    private func installHotkey() {
        guard !isTerminating, lifecycleTelemetryController != nil else { return }
        // Repair all three assignments together. Eject keeps startup priority, then Mount, then
        // the optional Eject and Sleep shortcut; no action can become unreachable.
        let normalized = SettingsShortcutConflictPolicy.normalized(
            SettingsStore.shortcutAssignments,
            available: SettingsHotkeyPreset.allCases
        )
        if !normalized.displacedRoles.isEmpty {
            SettingsStore.shortcutAssignments = normalized.assignments
            log.notice("hotkey conflicts repaired at startup: displaced=\(String(describing: normalized.displacedRoles), privacy: .public)")
        }

        globalHotkeys.onPress = { [weak self] identifier in
            guard let self else { return }
            switch identifier {
            case 1: self.ejectAll(caller: "hotkey")
            case 2: self.mountAll(caller: "hotkey")
            case 3: self.ejectAndSleep(caller: "hotkey")
            default: break
            }
        }
        let presets: [(UInt32, SettingsHotkeyPreset?)] = [
            (1, SettingsStore.ejectHotkey), (2, SettingsStore.mountHotkey), (3, SettingsStore.ejectAndSleepHotkey)
        ]
        unavailableHotkeys = globalHotkeys.register(presets.compactMap { id, preset in
            preset.map { GlobalHotkeyController.Shortcut(id: id, keyCode: UInt32($0.keyCode),
                                                          modifiers: $0.flags, title: $0.title) }
        })
        if !unavailableHotkeys.isEmpty {
            let names = unavailableHotkeys.joined(separator: ", ")
            notify(title: String(localized: "Shortcut unavailable"),
                   body: String(localized: "Choose another shortcut in Settings: \(names)"), kind: .failure)
        }
    }

}

private struct ManualDiskCommandContext {
    let token: UUID
    let results: ManualDiskResultLedger
}

private enum AppNotificationKind {
    case info
    case success
    case failure
    case sleepRemainder
}

/// 추출 실패 알림의 "끄고 재시도" 액션 관련 식별자 + userInfo 키.
/// 카테고리는 launch 시 1회 등록 (지연 등록 시 첫 알림에 버튼이 안 뜸).
private enum EjectNotification {
    static let retryCategory = "diskout.eject.retry"
    static let retryAction = "diskout.eject.retry.action"
    static let volumePathKey = "diskout.volumePath"
    static let identityKey = "diskout.physicalIdentity.v1"
    /// 끌 대상 앱 bundle ID 목록 — 탭 시점에 pid 는 stale 일 수 있어 bundle ID 로 재해석.
    static let appBundleIDsKey = "diskout.appBundleIDs"
}

private struct SleepDAPhysicalToken: Hashable {
    let wholeDiskBSD: String
    let generation: UInt64
    let mediaRegistryEntryID: UInt64
}

private struct SleepDiskIdentity: Equatable {
    let wholeDiskBSD: String
    let generation: UInt64
    let mediaRegistryEntryID: UInt64
    let mountedVolumeBSDs: Set<String>

    init(wholeDiskBSD: String,
         generation: UInt64,
         mediaRegistryEntryID: UInt64,
         mountedVolumeBSDs: Set<String> = []) {
        self.wholeDiskBSD = wholeDiskBSD
        self.generation = generation
        self.mediaRegistryEntryID = mediaRegistryEntryID
        self.mountedVolumeBSDs = mountedVolumeBSDs
    }
}

private struct SleepAutomaticVolumeSnapshot {
    let drive: ExternalDrive
    let identity: SleepDiskIdentity
    /// Hidden/system helper volumes participate in protected-sibling closure but are not targets.
    let isEjectTarget: Bool
}

private struct SleepAutomaticInventorySnapshot {
    let volumes: [SleepAutomaticVolumeSnapshot]
    /// Authoritative DA inventory generation captured with `volumes` after mount reconciliation.
    let revision: UInt64
}

private enum SleepUnmountAttemptStatus {
    case clean
    case declined(SleepUnmountDissenterStatus)
    case disconnected
    case timedOutPending
    case unavailable
    case deadlineExpired
}

private struct SleepUnmountAttemptResult {
    let success: Bool
    let errorMessage: String?
    /// Present only when Disk Arbitration supplied an explicit dissenter callback.
    let dissenterStatus: SleepUnmountDissenterStatus?
    /// A normal caller can join an already-pending force request. Preserve the actual mode so its
    /// failure can never be interpreted as permission to submit another force operation.
    let requestWasForced: Bool
    let status: SleepUnmountAttemptStatus
    /// True when another uncancelable DA request from this same escalation is still active.
    /// The batch must keep its activity ownership until `onPendingRequestTerminal` fires.
    let awaitsPendingRequestTerminal: Bool

    init(success: Bool,
         errorMessage: String?,
         dissenterStatus: SleepUnmountDissenterStatus?,
         requestWasForced: Bool,
         status: SleepUnmountAttemptStatus,
         awaitsPendingRequestTerminal: Bool = false) {
        self.success = success
        self.errorMessage = errorMessage
        self.dissenterStatus = dissenterStatus
        self.requestWasForced = requestWasForced
        self.status = status
        self.awaitsPendingRequestTerminal = awaitsPendingRequestTerminal
    }
}

private struct SleepEjectBatchResult {
    let attempted: [String]
    let success: [String]
    let failure: [(String, String)]
    let remountTargets: Set<SleepRemountTarget>
    let manualAttemptID: EjectAndSleepAttemptID?
    var usedForce = false
    var skippedForSleep: [(name: String, reason: ManualDiskOutcome)] = []
}

/// Mutated only while the enclosing batch lock is held. A reference box avoids capturing and
/// mutating a local variable across concurrent workers under Swift's Sendable diagnostics.
private final class SleepEjectBatchReturnState: @unchecked Sendable {
    var hasReturned = false
}

private struct ManualEjectAndSleepArmed {
    let nonce: UInt64
    let attemptID: EjectAndSleepAttemptID
    let targets: Set<EjectAndSleepDiskIdentity>
    let operationID: String
    let libraryOwner: LibraryAppRelaunchOwner
}

private struct ManualEjectAndSleepEventRecord {
    let accepted: Bool
    let transferredToAutomaticWake: Bool
    let allOutcomesClean: Bool
    let hasPendingOutcome: Bool
    let hasTerminalFailure: Bool
}

private enum ManualEjectAndSleepBoundaryDisposition {
    case none
    case armed(operationID: String)
    case inFlight(operationID: String)
}

private final class SleepEjectOutcomeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?

    func finish(_ succeeded: Bool) {
        lock.lock()
        value = succeeded
        lock.unlock()
    }

    var succeeded: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private enum SleepDAUnmountEvidence {
    case callbackSuccess
    case callbackFailure(SleepUnmountDissenterStatus, String)
    case disconnectedBeforeCallback
}

private enum SleepDAUnmountWaitResult {
    case completed(SleepDAUnmountEvidence, requestWasForced: Bool)
    /// 호출자의 wait deadline 만 끝난 상태다. 실제 DA 요청은 계속 진행 중이므로
    /// 이 결과 뒤에 다른 unmount/eject fallback 을 시작하면 안 된다.
    case timedOutPending(PendingSleepDAUnmount)
    case unavailable(String)
}

private enum SleepDAUnmountSubmissionAuthorization {
    case submitted
    case denied(String)
}

private typealias SleepDAUnmountSubmissionAuthorizer =
    (_ requestWasForced: Bool,
     _ submission: () -> Void) -> SleepDAUnmountSubmissionAuthorization

private struct SleepDAUnmountPreparation {
    let requestKey: SleepUnmountGroupKey
    let isSingleManualEject: Bool
    let volumePath: String
    let wholeDiskBSDName: String?
    let expectedGeneration: UInt64?
    let expectedMediaRegistryEntryID: UInt64?
    let expectedMountedVolumeBSDs: Set<String>?
    let enforceProtectionClosure: Bool
    let force: Bool
    let forceClaimLedger: SleepEpisodeForceClaimLedger?
    let timeout: TimeInterval
    let submissionDeadline: Date?
    let operationID: String
    let context: String
    let submissionAuthorizer: SleepDAUnmountSubmissionAuthorizer?

    /// Runs on the DA queue inside the caller's approval boundary. Joining and the
    /// permission fallback reuse the original claim and never enter this path.
    func authorizeNewRequest(_ submit: () -> Void) -> SleepDAUnmountSubmissionAuthorization {
        var submitted = false
        var denial = "DA unmount authorizer did not submit the request"
        func approved() {
            guard !submitted else { return }
            if force {
                guard let forceClaimLedger, forceClaimLedger.claimForce(for: requestKey) else {
                    denial = "Missing or already consumed Whole|Force claim"
                    return
                }
            }
            submitted = true
            submit()
        }
        if let submissionAuthorizer {
            if case let .denied(reason) = submissionAuthorizer(force, approved), !submitted {
                return .denied(reason)
            }
        } else {
            approved()
        }
        return submitted ? .submitted : .denied(denial)
    }
}

// Value identities only. No DA object or mutable inventory state leaves the queue for open().
private struct SleepMountPin: Hashable {
    let bsd: String
    let path: String
    let volumeUUID: String?
    let mediaID: UInt64?
}

private struct SleepPinnedMounts {
    let identities: Set<SleepMountPin>
    let handles: [FileHandle]
}

private enum PreparedSleepDAUnmount {
    case needsPins([SleepMountPin])
    case request(PendingSleepDAUnmount)
    /// Final checks passed, but the public DA request is held until every item in the forced batch
    /// has completed the same checks on the serial DA queue.
    case deferred(PendingSleepDAUnmount, submit: () -> Void, abandon: () -> Void)
    case unavailable(String)
}

private enum SleepDAMountEvidence {
    case callbackSuccess
    case callbackFailure(String)
    case identityChangedBeforeCallback
}

private enum SleepDAMountWaitResult {
    case completed(SleepDAMountEvidence)
    /// Waiter deadline only. The underlying public DA request has no cancellation API and remains
    /// tracked by DAInventory until its real callback/disconnect terminal.
    case timedOutPending
}

private enum SleepDAMountSubmissionResult {
    case request(PendingSleepDAMount)
    case unavailable(String)
}

private final class PendingSleepDAMount {
    let session: DASession
    let disk: DADisk
    let token: SleepDAPhysicalToken
    weak var inventory: DAInventory?

    private let evidenceLatch = StickyAsyncEvidence<SleepDAMountEvidence>()

    init(session: DASession,
         disk: DADisk,
         token: SleepDAPhysicalToken,
         inventory: DAInventory) {
        self.session = session
        self.disk = disk
        self.token = token
        self.inventory = inventory
    }

    @discardableResult
    func finishOnce(_ evidence: SleepDAMountEvidence) -> Bool {
        evidenceLatch.finishOnce(evidence)
    }

    func observe(_ callback: @escaping (SleepDAMountEvidence) -> Void) {
        evidenceLatch.observe(callback)
    }

    func wait(timeout: TimeInterval) -> SleepDAMountWaitResult {
        guard let evidence = evidenceLatch.wait(timeout: timeout) else {
            return .timedOutPending
        }
        return .completed(evidence)
    }

}

/// Persistent DA session(지속 Disk Arbitration 세션)의 whole-disk 요청 한 건.
/// 여러 sleep trigger 는 같은 request 를 join 하고, callback/disappear 중 먼저 도착한
/// terminal evidence(종료 증거)만 보존한다.
private final class PendingSleepDAUnmount {
    let session: DASession
    let disk: DADisk
    let token: SleepDAPhysicalToken
    let target: String
    let force: Bool
    let modeLabel: String
    weak var inventory: DAInventory?

    private let evidenceLatch = StickyAsyncEvidence<SleepDAUnmountEvidence>()

    init(session: DASession,
         disk: DADisk,
         token: SleepDAPhysicalToken,
         target: String,
         force: Bool,
         modeLabel: String,
         inventory: DAInventory) {
        self.session = session
        self.disk = disk
        self.token = token
        self.target = target
        self.force = force
        self.modeLabel = modeLabel
        self.inventory = inventory
    }

    @discardableResult
    func finishOnce(_ newEvidence: SleepDAUnmountEvidence) -> Bool {
        evidenceLatch.finishOnce(newEvidence)
    }

    func snapshot() -> SleepDAUnmountEvidence? {
        evidenceLatch.snapshot()
    }

    func wait(timeout: TimeInterval) -> SleepDAUnmountWaitResult {
        if let evidence = evidenceLatch.wait(timeout: timeout) {
            return .completed(evidence, requestWasForced: force)
        }
        return .timedOutPending(self)
    }

    /// Waiter timeout 직후 callback 과의 경계를 lock 하나로 직렬화한다. Manual Eject and
    /// Sleep은 clean뿐 아니라 decline/disconnect도 받아야 pending retry gate를 정확히 푼다.
    func onLateTerminal(_ handler: @escaping (SleepDAUnmountEvidence) -> Void) {
        evidenceLatch.observe(handler)
    }
}

private enum SleepUnmountEscalationTerminal {
    case evidence(SleepDAUnmountEvidence, requestWasForced: Bool)
    case unavailable(String, requestWasForced: Bool)
}

/// Serializes the normal watchdog, busy callback, late normal callback, and force callback for one
/// physical request. The pure reducer decides the transition; this box supplies atomic ownership.
private final class SleepUnmountEscalationCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var runtime = SleepUnmountEscalationRuntime()
    private var acceptedTerminal: SleepUnmountEscalationTerminal?
    private var deferredForceFailure: SleepUnmountEscalationTerminal?
    private let terminal = StickyAsyncEvidence<SleepUnmountEscalationTerminal>()

    @discardableResult
    func consume(
        _ event: SleepUnmountEscalationEvent,
        terminal terminalValue: SleepUnmountEscalationTerminal? = nil,
        allowsForceFallback: Bool
    ) -> SleepUnmountEscalationAction {
        lock.lock()
        let action = runtime.consume(
            event,
            allowsForceFallback: allowsForceFallback
        )
        // If Force failed first, the reducer still gives normal a chance to succeed.
        // On two failures, publish the Force evidence selected by the reducer.
        let completed: SleepUnmountEscalationTerminal?
        switch action {
        case .finishClean:
            completed = terminalValue
        case .finishFailure:
            completed = deferredForceFailure ?? terminalValue
        case .none, .submitForce:
            if case .awaitingNormalAfterForceFailure = runtime.state, deferredForceFailure == nil {
                deferredForceFailure = terminalValue
            }
            completed = nil
        }
        if let completed {
            acceptedTerminal = completed
            deferredForceFailure = nil
        }
        lock.unlock()

        if let completed {
            _ = terminal.finishOnce(completed)
        }
        return action
    }

    /// Claims the one local Force submission only while the serialized reducer still needs it.
    /// A normal clean callback replayed after the watchdog changes the state to `finished` first,
    /// making this return false and preventing a stale destructive submission.
    func claimForceSubmission() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard acceptedTerminal == nil else { return false }
        return runtime.claimForceSubmission()
    }

    func terminalSnapshot() -> SleepUnmountEscalationTerminal? {
        lock.lock()
        defer { lock.unlock() }
        return acceptedTerminal
    }

    func wait(timeout: TimeInterval) -> SleepUnmountEscalationTerminal? {
        terminal.wait(timeout: timeout)
    }

    func observeTerminal(_ handler: @escaping (SleepUnmountEscalationTerminal) -> Void) {
        terminal.observe(handler)
    }
}

/// Tracks every real DA request spawned by one logical normal-to-force escalation. A clean late
/// normal callback may complete the logical operation before the force callback, but wake/remount
/// must still wait until both uncancelable requests are terminal.
private final class SleepUnmountPendingRequestSet: @unchecked Sendable {
    private let lock = NSLock()
    private var active = Set<ObjectIdentifier>()
    private var sealed = false
    private var onAllTerminal: (() -> Void)?

    func track(
        _ request: PendingSleepDAUnmount,
        onTerminal: @escaping (SleepDAUnmountEvidence) -> Void
    ) {
        let identifier = ObjectIdentifier(request)
        lock.lock()
        let inserted = active.insert(identifier).inserted
        lock.unlock()
        guard inserted else { return }
        // Strong ownership is intentional until the uncancelable DA request terminates. Process
        // evidence before releasing aggregate activity so remount/library work cannot overtake it.
        request.onLateTerminal { [self] evidence in
            onTerminal(evidence)
            finish(identifier)
        }
    }

    /// Seals the set after every request has been registered. Returns true only when the caller
    /// must defer its activity release to `onAllTerminal`.
    func seal(onAllTerminal: @escaping () -> Void) -> Bool {
        lock.lock()
        sealed = true
        guard !active.isEmpty else {
            lock.unlock()
            return false
        }
        self.onAllTerminal = onAllTerminal
        lock.unlock()
        return true
    }

    private func finish(_ identifier: ObjectIdentifier) {
        lock.lock()
        active.remove(identifier)
        guard sealed, active.isEmpty, let callback = onAllTerminal else {
            lock.unlock()
            return
        }
        onAllTerminal = nil
        lock.unlock()
        callback()
    }
}

private func daDissenterStatusText(_ status: DAReturn) -> String {
    switch UInt32(bitPattern: status) {
    case 0xF8DA0001: return "internal error"
    case 0xF8DA0002: return "disk is busy"
    case 0xF8DA0003: return "bad argument"
    case 0xF8DA0004: return "exclusive access"
    case 0xF8DA0005: return "no resources"
    case 0xF8DA0006: return "not found"
    case 0xF8DA0007: return "not mounted"
    case 0xF8DA0008: return "not permitted"
    case 0xF8DA0009: return "not privileged"
    case 0xF8DA000A: return "not ready"
    case 0xF8DA000B: return "not writable"
    case 0xF8DA000C: return "unsupported"
    default: return "DA status 0x\(String(UInt32(bitPattern: status), radix: 16, uppercase: true))"
    }
}

private enum SettingsHotkeyPreset: String, CaseIterable {
    case optionCommandE
    case optionShiftCommandE
    case controlCommandE
    case controlOptionE

    var title: String {
        switch self {
        case .optionCommandE: return "⌥⌘E"
        case .optionShiftCommandE: return "⌥⇧⌘E"
        case .controlCommandE: return "⌃⌘E"
        case .controlOptionE: return "⌃⌥E"
        }
    }

    var flags: NSEvent.ModifierFlags {
        switch self {
        case .optionCommandE: return [.option, .command]
        case .optionShiftCommandE: return [.option, .shift, .command]
        case .controlCommandE: return [.control, .command]
        case .controlOptionE: return [.control, .option]
        }
    }

    var keyCode: UInt16 { UInt16(kVK_ANSI_E) }
}

private extension LidEjectCue {
    var label: String {
        switch self {
        case .normal: return String(localized: "Normal eject")
        case .forced: return String(localized: "Force attempted")
        case .remaining: return String(localized: "Still mounted")
        case .failed: return String(localized: "Not confirmed")
        }
    }

    var soundName: NSSound.Name {
        switch self {
        case .normal: return NSSound.Name("Tink")
        case .forced: return NSSound.Name("Frog")
        case .remaining: return NSSound.Name("Bottle")
        case .failed: return NSSound.Name("Basso")
        }
    }

    func play() {
        // Use the current output and volume. Never change mute state or hold sleep for playback.
        guard NSSound(named: soundName)?.play() == true else {
            log.notice("Lid sound unavailable for result \(self.rawValue, privacy: .public)")
            return
        }
    }
}

private enum SettingsStore {
    private enum Key {
        static let notificationsEnabled = "settings.notifications.enabled"
        static let lidSounds = "settings.eject.lidSounds.enabled"
        static let successNotificationsEnabled = "settings.notifications.success.enabled"
        static let failureNotificationsEnabled = "settings.notifications.failure.enabled"
        static let ejectHotkey = "settings.hotkey.eject"
        static let mountHotkey = "settings.hotkey.mount"
        static let ejectAndSleepHotkey = "settings.hotkey.ejectAndSleep"
        static let rightClickEjectEnabled = "settings.statusItem.rightClickEject.enabled"
        static let onboardingCompletedVersion = "settings.onboarding.completedVersion"
        static let crashReportingEnabled = "settings.crashReporting.enabled"
    }

    private static func bool(for key: String, default defaultValue: Bool) -> Bool {
        if let value = UserDefaults.standard.object(forKey: key) as? Bool { return value }
        return defaultValue
    }

    private static func int(for key: String, default defaultValue: Int) -> Int {
        if let value = UserDefaults.standard.object(forKey: key) as? Int { return value }
        return defaultValue
    }

    /// 사용자가 마지막으로 완료(또는 닫은) 권한 온보딩 콘텐츠 버전. 0 = 한 번도 안 봄.
    /// `OnboardingWindowController.version` 보다 작으면 launch 시 1회 표시.
    static var onboardingCompletedVersion: Int {
        get { int(for: Key.onboardingCompletedVersion, default: 0) }
        set { UserDefaults.standard.set(newValue, forKey: Key.onboardingCompletedVersion) }
    }

    static var notificationsEnabled: Bool {
        get { bool(for: Key.notificationsEnabled, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: Key.notificationsEnabled) }
    }

    static var successNotificationsEnabled: Bool {
        get { bool(for: Key.successNotificationsEnabled, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: Key.successNotificationsEnabled) }
    }

    static var failureNotificationsEnabled: Bool {
        get { bool(for: Key.failureNotificationsEnabled, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: Key.failureNotificationsEnabled) }
    }

    static var lidSoundsEnabled: Bool {
        get { bool(for: Key.lidSounds, default: false) }
        set { UserDefaults.standard.set(newValue, forKey: Key.lidSounds) }
    }

    static var lidForceEnabled: Bool {
        get { SleepEjectSettingsMigration.allowsLidForce(in: .standard) }
        set { UserDefaults.standard.set(newValue, forKey: SleepEjectSettingsMigration.lidForceKey) }
    }

    /// Only controls the visibility and authorization of the explicit recovery action.
    static var manualForceEnabled: Bool {
        get { bool(for: SleepEjectSettingsMigration.manualForceKey, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: SleepEjectSettingsMigration.manualForceKey) }
    }

    /// 메뉴바 아이콘 우클릭(또는 ctrl+좌클릭) 시 자동 제외·사용 중인 디스크를 건너뛴다. 기본값은 ON.
    /// OFF 면 우클릭도 메뉴를 띄움 — 실수로 작업 중인 외장이 빠지는 사고 방지용 opt-out.
    static var rightClickEjectEnabled: Bool {
        get { bool(for: Key.rightClickEjectEnabled, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: Key.rightClickEjectEnabled) }
    }

    /// 익명 크래시/에러 리포트 전송. default ON (기존 익명 텔레메트리 철학과 일관).
    /// OFF 면 `.ips` 수확·전송과 핸들드 에러 카테고리 전송이 모두 중단된다.
    /// 전송 내용은 예외 타입 + 백트레이스 프레임(스크럽됨) / 에러 카테고리뿐 —
    /// 디스크명·볼륨명·경로·유저명·원본 IP 는 절대 나가지 않는다.
    static var crashReportingEnabled: Bool {
        get { bool(for: Key.crashReportingEnabled, default: true) }
        set { UserDefaults.standard.set(newValue, forKey: Key.crashReportingEnabled) }
    }

    /// popup 선택값. "system" 은 저장하지 않으며 key 없음 자체가 시스템 추종을 뜻한다.
    /// 명시 언어만 저장하므로 popup 표시와 실제 상태가 어긋나지 않고 손상값도 자동 정리된다.
    ///
    /// 적용 시점: main.swift 에서 NSApplication 생성 *전에* AppleLanguages 키를 set/remove.
    /// 변경 후에는 반드시 앱 재시작 필요 (NSBundle 의 localized resource 가 launch 시점에 캐시).
    static var appLanguage: String {
        get { AppLanguagePolicy.settingsSelection(in: .standard) }
        set { AppLanguagePolicy.setSettingsSelection(newValue, in: .standard) }
    }

    static var ejectHotkey: SettingsHotkeyPreset {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Key.ejectHotkey),
                  let value = SettingsHotkeyPreset(rawValue: raw) else {
                return .optionCommandE
            }
            return value
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Key.ejectHotkey) }
    }

    static var mountHotkey: SettingsHotkeyPreset {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Key.mountHotkey),
                  let value = SettingsHotkeyPreset(rawValue: raw) else {
                return .controlCommandE
            }
            return value
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: Key.mountHotkey) }
    }

    /// "추출하고 잠자기" 전역 단축키. nil 이면 단축키 없음 (메뉴에서만 호출).
    /// 충돌 위험 + 사용 빈도 미상이라 default = nil.
    static var ejectAndSleepHotkey: SettingsHotkeyPreset? {
        get {
            guard let raw = UserDefaults.standard.string(forKey: Key.ejectAndSleepHotkey) else {
                return nil
            }
            return SettingsHotkeyPreset(rawValue: raw)
        }
        set {
            if let preset = newValue {
                UserDefaults.standard.set(preset.rawValue, forKey: Key.ejectAndSleepHotkey)
            } else {
                UserDefaults.standard.removeObject(forKey: Key.ejectAndSleepHotkey)
            }
        }
    }

    static var shortcutAssignments: SettingsShortcutAssignments<SettingsHotkeyPreset> {
        get {
            SettingsShortcutAssignments(eject: ejectHotkey,
                                        mount: mountHotkey,
                                        ejectAndSleep: ejectAndSleepHotkey)
        }
        set {
            ejectHotkey = newValue.eject
            mountHotkey = newValue.mount
            ejectAndSleepHotkey = newValue.ejectAndSleep
        }
    }
}

private struct PremiumSettingsState {
    let isConfigured: Bool
    let hasAccess: Bool
    let isPurchaseInProgress: Bool
    let isOpeningDetails: Bool
    let isCheckingStatus: Bool
    let isRestoring: Bool
    let canOpenDetails: Bool
    let hasRecoveryCode: Bool
    var ownedPacks = Set<CharacterPack>()
    var purchasablePacks = Set<CharacterPack>()
}

private struct PremiumSettingsActions {
    let purchase: () -> Void
    var purchasePack: (CharacterPack) -> Void = { _ in }
    var characterSelection: () -> CharacterSelection = { CharacterSelection() }
    var applyCharacterSelection: (CharacterSelection) -> Void = { _ in }
    var effectiveCharacterSelection: () -> CharacterSelection = { CharacterSelection() }
    var characterTrialStatus: (CharacterPack) -> CharacterTrialStatus = { _ in .unavailable }
    var startCharacterTrial: (CharacterPack) -> Void = { _ in }
    var endCharacterTrial: () -> Void = {}
    var characterAnnouncementsEnabled: () -> Bool = { true }
    var setCharacterAnnouncementsEnabled: (Bool) -> Void = { _ in }
    let stopPurchaseCheck: () -> Void
    let viewDetails: () -> Void
    let copyRecoveryCode: () -> Void
    let checkStatus: () -> Void
    let restore: () -> Void
}

private final class SettingsWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private let onHotkeyChanged: () -> Void
    private let onClosed: () -> Void
    private let onCheckForUpdates: () -> Void
    private let updater: SPUUpdater
    private let premiumState: () -> PremiumSettingsState
    private let premiumActions: PremiumSettingsActions

    private var loginToggle: NSButton!
    private var sleepToggle: NSButton!
    private var lidCloseToggle: NSButton!
    private var lidForceToggle: NSButton!
    private var lidSoundsToggle: NSButton!
    private let lidSoundPreviews = NSStackView()
    private var screenSaverToggle: NSButton!
    private var forcedSleepToggle: NSButton!
    private var displaySleepToggle: NSButton!
    private var libraryAppToggle: NSButton!
    private var announcementToggle: NSButton!
    private let excludedDiskRows = NSStackView()
    private var exclusionTargets: [NSButton: ExternalDrive] = [:]
    private let advancedDiskOptions = NSStackView()
    private let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: UI.settingsPaneWidth, height: 1))
    private var notificationsToggle: NSButton!
    private var successNotificationsToggle: NSButton!
    private var failureNotificationsToggle: NSButton!
    private var notificationPermissionHint: NSTextField!
    private var notificationSettingsButton: NSButton!
    private var manualForceToggle: NSButton!
    private var rightClickEjectToggle: NSButton!
    private var crashReportingToggle: NSButton!
    private var automaticUpdatesToggle: NSButton!
    private var ejectHotkeyPopup: NSPopUpButton!
    private var mountHotkeyPopup: NSPopUpButton!
    private var ejectAndSleepHotkeyPopup: NSPopUpButton!
    private var languagePopup: NSPopUpButton!
    private var characterPicker: CharacterSettingsView!
    private var premiumManageButton: NSPopUpButton!
    private var premiumStatusLabel: NSTextField!
    private var premiumStopButton: NSButton!
    private var premiumDetailsItem: NSMenuItem!
    private var premiumRecoveryItem: NSMenuItem!
    private var premiumCheckItem: NSMenuItem!
    private var premiumRestoreItem: NSMenuItem!

    /// 설정 페인 — 시스템 설정과 같은 툴바 스타일 (아이콘+라벨 탭, 페인별 높이, 창 제목 = 페인 이름).
    private enum Pane: String, CaseIterable {
        case general, disks, premium, about

        var identifier: NSToolbarItem.Identifier { NSToolbarItem.Identifier(rawValue) }

        var label: String {
            switch self {
            case .general: return String(localized: "General")
            case .disks: return String(localized: "Disks")
            case .premium: return String(localized: "Characters")
            case .about: return String(localized: "About")
            }
        }

        var symbolName: String {
            switch self {
            case .general: return "gearshape"
            case .disks: return "externaldrive"
            case .premium: return "star.circle"
            case .about: return "info.circle"
            }
        }
    }

    /// 페인 콘텐츠 고정폭 — 설명 라벨 줄바꿈 기준이자 창 폭.
    private static let paneWidth = UI.settingsPaneWidth
    /// 체크박스 글리프+간격 폭 — 설명 줄을 체크박스 *텍스트* 시작선에 맞추는 들여쓰기.
    private static let checkboxTextIndent: CGFloat = 18

    private var paneViews: [Pane: NSView] = [:]

    init(onHotkeyChanged: @escaping () -> Void,
         onClosed: @escaping () -> Void,
         onCheckForUpdates: @escaping () -> Void,
         updater: SPUUpdater,
         premiumState: @escaping () -> PremiumSettingsState,
         premiumActions: PremiumSettingsActions) {
        self.onHotkeyChanged = onHotkeyChanged
        self.onClosed = onClosed
        self.onCheckForUpdates = onCheckForUpdates
        self.updater = updater
        self.premiumState = premiumState
        self.premiumActions = premiumActions
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: Self.paneWidth, height: 320),
                              styleMask: [.titled, .closable],
                              backing: .buffered,
                              defer: false)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        let toolbar = NSToolbar(identifier: "SettingsToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbar = toolbar
        window.toolbarStyle = .preference

        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        paneViews = [
            .general: makeGeneralPane(),
            .disks: makeDiskPane(),
            .premium: makePremiumPane(),
            .about: makeAboutPane(),
        ]
        showPane(.general, animated: false)
        window.center()
        refreshControls()
    }

    func windowWillClose(_ notification: Notification) {
        automaticUpdatesToggle.unbind(.value)
        automaticUpdatesToggle.unbind(.enabled)
        characterPicker?.setPreviewVisible(false)
        onClosed()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func show() {
        refreshControls()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func refreshExternalState() {
        guard isWindowLoaded else { return }
        refreshControls()
    }

    func showDiskPane() {
        showPane(.disks, animated: window?.isVisible == true)
    }

    func showPremiumPane() {
        refreshControls()
        showPane(.premium, animated: window?.isVisible == true)
    }

    func previewCharacterCollection(_ collection: CharacterCollection) {
        characterPicker.preview(collection: collection)
        resizeCharacterPane()
    }

    // MARK: Toolbar (페인 전환)

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Pane.allCases.map(\.identifier)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Pane.allCases.map(\.identifier)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Pane.allCases.map(\.identifier)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let pane = Pane(rawValue: itemIdentifier.rawValue) else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = pane.label
        item.image = NSImage(systemSymbolName: pane.symbolName, accessibilityDescription: pane.label)
        item.target = self
        item.action = #selector(paneToolbarItemClicked(_:))
        item.autovalidates = false   // 항상 활성 — validate 경유로 비활성화되는 것 방지
        return item
    }

    @objc private func paneToolbarItemClicked(_ sender: NSToolbarItem) {
        guard let pane = Pane(rawValue: sender.itemIdentifier.rawValue) else { return }
        showPane(pane, animated: true)
    }

    /// 페인 전환 — 창 제목 갱신 + 페인 fittingSize 에 맞춰 높이 전환 (상단 모서리 고정).
    /// 페인 컨테이너의 bottom 제약이 priority 999 라 전환 애니메이션 중 프레임 불일치를
    /// 조용히 흡수한다 (required 면 일시적 unsatisfiable 로그).
    private func showPane(_ pane: Pane, animated: Bool) {
        guard let window, let view = paneViews[pane] else { return }
        window.toolbar?.selectedItemIdentifier = pane.identifier
        window.title = pane.label

        fitPane(view, animated: animated)
        characterPicker?.setPreviewVisible(pane == .premium)
        if pane == .disks { refreshExcludedDisks() }
    }

    /// Keep the top edge in reach when a disclosure or a permission warning adds rows.
    private func fitPane(_ view: NSView, animated: Bool = false) {
        guard let window else { return }
        view.layoutSubtreeIfNeeded()
        let size = NSSize(width: Self.paneWidth, height: ceil(view.fittingSize.height))
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        let available = (window.screen ?? NSScreen.main)?.visibleFrame
        let needsScroll = available.map { frame.height > $0.height } ?? false
        let enteringScrollView = needsScroll && scrollView.documentView !== view
        let previousTop = window.frame.maxY
        if needsScroll, let available {
            frame.size.height = available.height
            if enteringScrollView { scrollView.documentView = view }
            view.setFrameSize(size)
            if window.contentView !== scrollView { window.contentView = scrollView }
        } else if window.contentView !== view {
            scrollView.documentView = nil
            window.contentView = view
        }
        frame.origin = NSPoint(x: window.frame.minX, y: previousTop - frame.height)
        if let available {
            frame.origin.y = max(available.minY, min(frame.minY, available.maxY - frame.height))
        }
        if window.frame != frame {
            window.setFrame(frame, display: true, animate: animated && window.isVisible)
        }
        if enteringScrollView {
            scrollView.tile()
            scrollView.layoutSubtreeIfNeeded()
            let top = view.isFlipped ? view.bounds.minY : view.bounds.maxY - 1
            view.scrollToVisible(NSRect(x: 0, y: top, width: 1, height: 1))
        }
    }

    private func resizeIfSelected(_ pane: Pane) {
        guard window?.toolbar?.selectedItemIdentifier == pane.identifier, let view = paneViews[pane] else { return }
        fitPane(view)
    }

    // MARK: Pane builders

    private func makeGeneralPane() -> NSView {
        loginToggle = checkbox(title: String(localized: "Launch at login"), action: #selector(toggleLoginItem(_:)))

        // 언어 셀렉터 — "system" / "en" / "ko" / "ja" / "zh-Hans". 변경 시 재시작 다이얼로그.
        // System default 다음 구분선, 그 아래 명시 언어는 native name 사전순 (macOS Settings convention).
        // 정렬은 사용자 OS locale 따라가도록 localizedStandardCompare 사용.
        languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        languagePopup.addItem(withTitle: String(localized: "System default"))
        languagePopup.lastItem?.representedObject = "system"
        languagePopup.menu?.addItem(NSMenuItem.separator())
        let supportedLangs: [(code: String, native: String)] = [
            ("en", "English"),
            ("ko", "한국어"),
            ("ja", "日本語"),
            ("zh-Hans", "中文 (简体)"),
        ]
        let sortedLangs = supportedLangs.sorted {
            $0.native.localizedStandardCompare($1.native) == .orderedAscending
        }
        for (code, native) in sortedLangs {
            languagePopup.addItem(withTitle: native)
            languagePopup.lastItem?.representedObject = code
        }
        languagePopup.target = self
        languagePopup.action = #selector(languageChanged(_:))
        languagePopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true

        crashReportingToggle = checkbox(title: String(localized: "Send anonymous crash & error reports"),
                                        action: #selector(toggleCrashReporting(_:)))

        return pane([
            sectionTitle(String(localized: "App Settings")),
            loginToggle,
            pickerRows([(String(localized: "Language"), languagePopup)]),
            sectionTitle(String(localized: "Notifications")),
            makeNotificationSettings(),
            sectionTitle(String(localized: "Diagnostics")),
            settingRow(crashReportingToggle,
                       description: String(localized: "Sends only crash type, anonymized stack traces, and error categories. Never disk names, file paths, or your identity.")),
        ])
    }

    private func makeDiskPane() -> NSView {
        sleepToggle = checkbox(title: String(localized: "Eject on system sleep"), action: #selector(toggleSleepEject(_:)))
        lidCloseToggle = checkbox(title: String(localized: "Eject on lid close"), action: #selector(toggleLidCloseEject(_:)))
        lidSoundsToggle = checkbox(title: String(localized: "Play eject sounds on lid close"), action: #selector(toggleLidSounds(_:)))
        lidSoundPreviews.orientation = .horizontal
        lidSoundPreviews.spacing = UI.compactSpacing
        for cue in LidEjectCue.allCases {
            let button = NSButton(title: cue.label, target: self, action: #selector(previewLidSound(_:)))
            button.tag = cue.rawValue
            button.controlSize = .small
            button.imagePosition = .imageLeading
            button.image = NSImage(systemSymbolName: "speaker.wave.1", accessibilityDescription: nil)
            button.toolTip = String(localized: "Preview the sound for \(cue.label)")
            button.setAccessibilityLabel(button.toolTip)
            lidSoundPreviews.addArrangedSubview(button)
        }
        lidForceToggle = checkbox(title: String(localized: "Allow force eject on lid close"), action: #selector(toggleLidForce(_:)))
        screenSaverToggle = checkbox(title: String(localized: "Eject when the screen saver starts"), action: #selector(toggleScreenSaverEject(_:)))
        forcedSleepToggle = checkbox(title: String(localized: "Eject on forced sleep (experimental)"), action: #selector(toggleForcedSleepEject(_:)))
        displaySleepToggle = checkbox(title: String(localized: "Eject on display sleep (experimental)"), action: #selector(toggleDisplaySleepEject(_:)))
        libraryAppToggle = checkbox(title: String(localized: "Quit Music/Photos before sleep"), action: #selector(toggleLibraryAppManagement(_:)))
        manualForceToggle = checkbox(title: String(localized: "Offer force eject after a failed manual eject"), action: #selector(toggleManualForce(_:)))
        rightClickEjectToggle = checkbox(title: String(localized: "Right-click the menu bar icon to eject idle drives"),
                                         action: #selector(toggleRightClickEject(_:)))

        sleepToggle.toolTip = String(localized: "This option tries a whole-disk normal eject whenever macOS enters system sleep. Lid close and the forced-sleep experiment are controlled separately.")
        lidCloseToggle.toolTip = String(localized: "Try to eject eligible drives on lid close. Keep them mounted while using an external display.")
        configureSection(advancedDiskOptions, views: [
            settingRow(forcedSleepToggle, description: String(localized: "When enabled, this best-effort option applies to every forced sleep confirmed by IOKit. DiskOUT briefly holds sleep and requests one normal eject only for physical disks confirmed idle. Active or uncertain disks are left untouched. It never force-unmounts or retries; sleep continues when the short limit is reached.")),
            settingRow(libraryAppToggle, description: String(localized: "Auto-quit Music and Photos before sleep, relaunch on wake. Useful when libraries are on external drives.")),
            settingRow(manualForceToggle, description: String(localized: "If a drive is busy, you can choose to force eject it during individual eject or Eject and Sleep. Eject All and right-click never force eject.")),
            settingRow(rightClickEjectToggle, description: String(localized: "Right-click skips drives in use and those excluded from auto-eject. Turn this off to open the menu on right-click.")),
        ])
        advancedDiskOptions.isHidden = true
        let advanced = NSButton(title: String(localized: "More Eject Options"), target: self,
                                action: #selector(toggleAdvancedDiskOptions(_:)))
        advanced.bezelStyle = .inline
        advanced.imagePosition = .imageLeading
        advanced.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        configureSection(excludedDiskRows, views: [])
        return pane([
            sectionTitle(String(localized: "Automatic Ejection")), sleepToggle, lidCloseToggle,
            indented(settingRow(lidForceToggle, description: String(localized: "Try a normal eject first. If the disk is busy or does not respond in 2 seconds, try force once. This can interrupt a copy and damage files."), nested: true)),
            indented(lidSoundsToggle), lidSoundPreviews,
            settingRow(screenSaverToggle, description: String(localized: "Only idle drives are ejected. Screen lock alone does not trigger an eject.")),
            settingRow(displaySleepToggle, description: String(localized: "Also eject when only the display goes to sleep — for Macs set to never sleep.")),
            sectionTitle(String(localized: "Auto-Eject Excluded Disks")), excludedDiskRows,
            sectionTitle(String(localized: "Hotkeys")), makeHotkeyGrid(),
            advanced, advancedDiskOptions,
        ])
    }

    @objc private func toggleAdvancedDiskOptions(_ sender: NSButton) {
        advancedDiskOptions.isHidden.toggle()
        sender.image = NSImage(systemSymbolName: advancedDiskOptions.isHidden ? "chevron.right" : "chevron.down",
                               accessibilityDescription: nil)
        sender.setAccessibilityExpanded(!advancedDiskOptions.isHidden)
        resizeIfSelected(.disks)
    }

    func refreshExcludedDisks() {
        guard window?.toolbar?.selectedItemIdentifier == Pane.disks.identifier else { return }
        let result = DiskMenuSnapshotCache.currentForMenu { [weak self] in self?.showExcludedDisks($0) }
        showExcludedDisks(result.snapshot, refreshing: result.isRefreshing)
    }

    private func showExcludedDisks(_ snapshot: DiskMenuSnapshot, refreshing: Bool = false) {
        exclusionTargets.removeAll()
        for row in excludedDiskRows.arrangedSubviews { row.removeFromSuperview() }
        for drive in snapshot.drives {
            guard let uuid = drive.volumeUUID else { continue }
            let name = drive.isTimeMachine ? "\(drive.name) · Time Machine" : drive.name
            let button = checkbox(title: name, action: #selector(changeExcludedDisk(_:)))
            button.identifier = NSUserInterfaceItemIdentifier(uuid)
            button.toolTip = drive.url.path
            button.cell?.lineBreakMode = .byTruncatingMiddle
            button.widthAnchor.constraint(lessThanOrEqualToConstant: UI.settingsContentWidth).isActive = true
            button.state = drive.isTimeMachine || ExcludedVolumes.isExcluded(uuid) ? .on : .off
            button.isEnabled = !drive.isTimeMachine && !refreshing && snapshot.refreshError == nil
                && DAInventory.shared.isCurrentExclusionTarget(drive)
            exclusionTargets[button] = drive
            excludedDiskRows.addArrangedSubview(button)
        }
        if refreshing || snapshot.refreshError != nil || excludedDiskRows.arrangedSubviews.isEmpty {
            let message: String
            if refreshing {
                message = String(localized: "Updating Disk Status…")
            } else if snapshot.refreshError != nil {
                message = String(localized: "Disk status update failed")
            } else {
                message = String(localized: "No eligible drives")
            }
            let label = NSTextField(labelWithString: message)
            label.textColor = .secondaryLabelColor
            excludedDiskRows.addArrangedSubview(label)
        }
        resizeIfSelected(.disks)
    }

    @objc private func changeExcludedDisk(_ sender: NSButton) {
        guard sender.isEnabled, let drive = exclusionTargets[sender], let uuid = drive.volumeUUID else { return }
        // DA may already have replaced the device while its UI notification is queued.
        guard DAInventory.shared.isCurrentExclusionTarget(drive) else {
            DiskMenuSnapshotCache.invalidate()
            refreshExcludedDisks()
            return
        }
        ExcludedVolumes.setExcluded(sender.state == .on, for: uuid)
        for case let button as NSButton in excludedDiskRows.arrangedSubviews
            where button.isEnabled && button.identifier == sender.identifier {
            button.state = sender.state
        }
    }

    private func makeNotificationSettings() -> NSView {
        notificationsToggle = checkbox(title: String(localized: "Disk operation notifications"), action: #selector(toggleNotifications(_:)))
        successNotificationsToggle = checkbox(title: String(localized: "Success notifications"), action: #selector(toggleSuccessNotifications(_:)))
        failureNotificationsToggle = checkbox(title: String(localized: "Failure notifications"), action: #selector(toggleFailureNotifications(_:)))

        notificationPermissionHint = NSTextField(wrappingLabelWithString:
            String(localized: "Notifications are blocked in System Settings."))
        notificationPermissionHint.font = .systemFont(ofSize: UI.captionSize)
        notificationPermissionHint.textColor = .systemOrange
        notificationPermissionHint.preferredMaxLayoutWidth = Self.paneWidth - UI.windowPadding * 2
        notificationSettingsButton = NSButton(title: String(localized: "Open Notification Settings…"),
                                              target: self,
                                              action: #selector(openNotificationSettings))
        notificationSettingsButton.bezelStyle = .rounded

        let hint = String(localized: "Notifications are silent. You can turn on lid-close sounds in Disks.")
        notificationsToggle.toolTip = hint
        notificationsToggle.setAccessibilityHelp(hint)
        notificationPermissionHint.isHidden = true
        notificationSettingsButton.isHidden = true
        announcementToggle = checkbox(title: String(localized: "Show new character announcements"),
                                      action: #selector(toggleAnnouncements(_:)))
        let stack = NSStackView()
        configureSection(stack, views: [
            notificationsToggle,
            indented(successNotificationsToggle),
            indented(failureNotificationsToggle),
            notificationPermissionHint,
            notificationSettingsButton,
            announcementToggle,
        ])
        return stack
    }

    @objc private func toggleAnnouncements(_ sender: NSButton) {
        premiumActions.setCharacterAnnouncementsEnabled(sender.state == .on)
    }

    private func makeHotkeyGrid() -> NSView {
        ejectHotkeyPopup = hotkeyPopup(action: #selector(ejectHotkeyChanged(_:)))
        mountHotkeyPopup = hotkeyPopup(action: #selector(mountHotkeyChanged(_:)))
        ejectAndSleepHotkeyPopup = optionalHotkeyPopup(action: #selector(ejectAndSleepHotkeyChanged(_:)))
        return pickerRows([
            (String(localized: "Eject all"), ejectHotkeyPopup),
            (String(localized: "Mount all"), mountHotkeyPopup),
            (String(localized: "Eject and Sleep"), ejectAndSleepHotkeyPopup),
        ])
    }

    private func makePremiumPane() -> NSView {
        characterPicker = CharacterSettingsView(
            selection: premiumActions.characterSelection,
            owned: { [weak self] in self?.premiumState().ownedPacks ?? [] },
            purchasable: { [weak self] in self?.premiumState().purchasablePacks.contains($0) == true },
            busy: { [weak self] in
                guard let state = self?.premiumState() else { return true }
                return state.isPurchaseInProgress || state.isRestoring || state.isCheckingStatus
            }, apply: premiumActions.applyCharacterSelection, purchase: premiumActions.purchasePack,
            effectiveSelection: premiumActions.effectiveCharacterSelection,
            trialStatus: premiumActions.characterTrialStatus,
            startTrial: premiumActions.startCharacterTrial, endTrial: premiumActions.endCharacterTrial,
            layoutChanged: { [weak self] in self?.resizeCharacterPane() })
        premiumStatusLabel = NSTextField(wrappingLabelWithString: "")
        premiumStatusLabel.font = .systemFont(ofSize: UI.captionSize)
        premiumStatusLabel.textColor = .secondaryLabelColor
        premiumStopButton = actionButton(String(localized: "Stop Checking Purchase…"),
                                         #selector(premiumStopClicked))
        premiumManageButton = NSPopUpButton(frame: .zero, pullsDown: true)
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(withTitle: String(localized: "Manage Purchases"), action: nil, keyEquivalent: "")
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let value = NSMenuItem(title: title, action: action, keyEquivalent: "")
            value.target = self; menu.addItem(value)
            return value
        }
        premiumDetailsItem = item(String(localized: "View Purchase Details…"), #selector(premiumDetailsClicked))
        premiumRecoveryItem = item(String(localized: "Copy Recovery Code…"), #selector(premiumRecoveryClicked))
        premiumCheckItem = item(String(localized: "Check Purchase Status…"), #selector(premiumCheckClicked))
        premiumRestoreItem = item(String(localized: "Restore Purchase…"), #selector(premiumRestoreClicked))
        premiumManageButton.menu = menu
        let divider = NSBox(); divider.boxType = .separator
        divider.widthAnchor.constraint(equalToConstant: UI.settingsContentWidth).isActive = true
        let footer = NSStackView(views: [premiumManageButton, NSView(), characterPicker.appliedStatusLabel])
        footer.orientation = .horizontal; footer.alignment = .centerY; footer.spacing = UI.rowSpacing
        footer.widthAnchor.constraint(equalToConstant: UI.settingsContentWidth).isActive = true
        return pane([characterPicker, divider, footer, premiumStatusLabel, premiumStopButton])
    }

    private func resizeCharacterPane() {
        resizeIfSelected(.premium)
    }

    private func makeAboutPane() -> NSView {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "?"
        let build = (info?["CFBundleVersion"] as? String) ?? "?"
        let copyright = (info?["NSHumanReadableCopyright"] as? String) ?? "DiskOUT by LIMOD"

        let icon = NSImageView()
        icon.image = NSApp.applicationIconImage
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 64).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 64).isActive = true

        let name = NSTextField(labelWithString: "DiskOUT")
        name.font = .systemFont(ofSize: UI.titleSize, weight: .semibold)

        let versionLabel = NSTextField(labelWithString: String(localized: "Version \(version) (build \(build))"))
        versionLabel.font = .systemFont(ofSize: UI.captionSize)
        versionLabel.textColor = .secondaryLabelColor

        let copyrightLabel = NSTextField(labelWithString: copyright)
        copyrightLabel.font = .systemFont(ofSize: UI.captionSize)
        copyrightLabel.textColor = .secondaryLabelColor

        let updateButton = NSButton(title: String(localized: "Check for Updates…"),
                                    target: self, action: #selector(checkForUpdatesClicked))
        updateButton.bezelStyle = .rounded

        automaticUpdatesToggle = NSButton(checkboxWithTitle:
            String(localized: "Install Updates Automatically (New characters are continually added.)"),
            target: self, action: #selector(automaticUpdatesChanged(_:)))
        automaticUpdatesToggle.bind(.value, to: updater,
                                    withKeyPath: #keyPath(SPUUpdater.automaticallyDownloadsUpdates), options: nil)
        automaticUpdatesToggle.bind(.enabled, to: updater,
                                    withKeyPath: #keyPath(SPUUpdater.allowsAutomaticUpdates), options: nil)

        let links = NSStackView(views: [
            linkButton(title: "GitHub", urlString: "https://github.com/yooongZa/DiskOUT"),
            linkButton(title: String(localized: "Release Notes"),
                       urlString: "https://github.com/yooongZa/DiskOUT/releases"),
        ])
        links.orientation = .horizontal
        links.spacing = UI.spacing

        let stack = NSStackView(views: [icon, name, versionLabel, copyrightLabel,
                                      automaticUpdatesToggle, updateButton, links])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 4
        stack.setCustomSpacing(UI.rowSpacing, after: icon)
        stack.setCustomSpacing(UI.spacing, after: copyrightLabel)
        stack.setCustomSpacing(UI.rowSpacing, after: updateButton)
        stack.translatesAutoresizingMaskIntoConstraints = false

        // About 는 중앙 정렬 — pane() 의 leading 정렬 대신 자체 컨테이너.
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        let bottom = stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -UI.windowPadding)
        bottom.priority = NSLayoutConstraint.Priority(999)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: Self.paneWidth),
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: UI.windowPadding),
            bottom,
        ])
        return container
    }

    // MARK: Pane layout helpers

    private func sectionTitle(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: UI.captionSize, weight: .semibold)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func configureSection(_ stack: NSStackView, views: [NSView]) {
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = UI.rowSpacing
        views.forEach(stack.addArrangedSubview)
    }

    /// 페인 공통 컨테이너 — 고정폭, 24pt 여백, leading 정렬 세로 stack.
    /// bottom 제약 priority 999: showPane 높이 전환 애니메이션 중 일시 프레임 불일치 흡수.
    private func pane(_ views: [NSView]) -> NSView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = UI.spacing
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        let bottom = stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -UI.windowPadding)
        bottom.priority = NSLayoutConstraint.Priority(999)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: Self.paneWidth),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: UI.windowPadding),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -UI.windowPadding),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: UI.windowPadding),
            bottom,
        ])
        return container
    }

    /// 체크박스 + 아래 보조 설명(11pt secondary) 한 묶음.
    /// 설명은 체크박스 *텍스트* 시작선에 맞춰 들여쓰기 — 시스템 설정과 같은 문법.
    private func settingRow(_ checkbox: NSButton, description: String, nested: Bool = false) -> NSView {
        let desc = NSTextField(wrappingLabelWithString: description)
        desc.font = .systemFont(ofSize: UI.captionSize)
        desc.textColor = .secondaryLabelColor
        desc.preferredMaxLayoutWidth = Self.paneWidth - UI.windowPadding * 2 - Self.checkboxTextIndent * (nested ? 2 : 1)

        let stack = NSStackView(views: [checkbox, indented(desc)])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        return stack
    }

    /// 체크박스 텍스트 시작선만큼 들여쓴 행 — 종속 토글/설명 줄 공용.
    private func indented(_ view: NSView) -> NSView {
        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.widthAnchor.constraint(equalToConstant: Self.checkboxTextIndent).isActive = true
        let row = NSStackView(views: [spacer, view])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 0
        return row
    }

    private func pickerRows(_ rows: [(String, NSPopUpButton)]) -> NSView {
        let column = NSStackView()
        configureSection(column, views: rows.map { title, picker in
            picker.setAccessibilityLabel(title)
            let row = NSStackView(views: [NSTextField(labelWithString: title), NSView(), picker])
            row.alignment = .centerY
            row.widthAnchor.constraint(equalToConstant: UI.settingsContentWidth).isActive = true
            return row
        })
        return column
    }

    private func linkButton(title: String, urlString: String) -> NSButton {
        let button = NSButton(title: title, target: self, action: #selector(linkClicked(_:)))
        button.isBordered = false
        button.setButtonType(.momentaryChange)
        button.attributedTitle = NSAttributedString(
            string: title,
            attributes: [.foregroundColor: NSColor.linkColor,
                         .font: NSFont.systemFont(ofSize: UI.captionSize + 1)])
        button.identifier = NSUserInterfaceItemIdentifier(urlString)
        return button
    }

    @objc private func linkClicked(_ sender: NSButton) {
        guard let raw = sender.identifier?.rawValue, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func checkForUpdatesClicked() {
        onCheckForUpdates()
    }

    @objc private func automaticUpdatesChanged(_ sender: NSButton) {
        let enabled = sender.state == .on
        if updater.automaticallyDownloadsUpdates != enabled {
            updater.automaticallyDownloadsUpdates = enabled
        }
    }

    private func checkbox(title: String, action: Selector) -> NSButton {
        NSButton(checkboxWithTitle: title, target: self, action: action)
    }

    private func actionButton(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        return button
    }

    private func hotkeyPopup(action: Selector) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        for preset in SettingsHotkeyPreset.allCases {
            popup.addItem(withTitle: preset.title)
        }
        popup.target = self
        popup.action = action
        popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        return popup
    }

    /// "Off" 옵션이 첫 번째 항목으로 들어간 popup. index 0 = nil (단축키 없음),
    /// index 1+ = SettingsHotkeyPreset.allCases[i-1].
    private func optionalHotkeyPopup(action: Selector) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItem(withTitle: String(localized: "Off"))
        for preset in SettingsHotkeyPreset.allCases {
            popup.addItem(withTitle: preset.title)
        }
        popup.target = self
        popup.action = action
        popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        return popup
    }

    private func refreshControls() {
        let loginStatus = LoginItem.status
        loginToggle.title = loginStatus == .requiresApproval
            ? String(localized: "Launch at login (needs approval)")
            : String(localized: "Launch at login")
        loginToggle.allowsMixedState = loginStatus == .requiresApproval
        loginToggle.state = loginStatus == .requiresApproval
            ? .mixed
            : (loginStatus == .enabled ? .on : .off)
        sleepToggle.state = SleepEject.enabled ? .on : .off
        lidCloseToggle.state = LidCloseEject.enabled ? .on : .off
        lidForceToggle.state = SettingsStore.lidForceEnabled ? .on : .off
        lidSoundsToggle.state = SettingsStore.lidSoundsEnabled ? .on : .off
        refreshLidSoundControls()
        lidForceToggle.isEnabled = LidCloseEject.enabled
        screenSaverToggle.state = ScreenSaverEject.enabled ? .on : .off
        forcedSleepToggle.state = ForcedSleepEject.enabled ? .on : .off
        displaySleepToggle.state = DisplaySleepEject.enabled ? .on : .off
        libraryAppToggle.state = LibraryAppManagement.enabled ? .on : .off
        announcementToggle.state = premiumActions.characterAnnouncementsEnabled() ? .on : .off
        notificationsToggle.state = SettingsStore.notificationsEnabled ? .on : .off
        successNotificationsToggle.state = SettingsStore.successNotificationsEnabled ? .on : .off
        failureNotificationsToggle.state = SettingsStore.failureNotificationsEnabled ? .on : .off
        manualForceToggle.state = SettingsStore.manualForceEnabled ? .on : .off
        rightClickEjectToggle.state = SettingsStore.rightClickEjectEnabled ? .on : .off
        crashReportingToggle.state = SettingsStore.crashReportingEnabled ? .on : .off
        selectHotkey(SettingsStore.ejectHotkey, in: ejectHotkeyPopup)
        selectHotkey(SettingsStore.mountHotkey, in: mountHotkeyPopup)
        selectOptionalHotkey(SettingsStore.ejectAndSleepHotkey, in: ejectAndSleepHotkeyPopup)
        selectLanguage(SettingsStore.appLanguage, in: languagePopup)
        refreshNotificationControlState()
        refreshNotificationPermissionState()
        refreshPremiumControls()
    }

    private func refreshPremiumControls() {
        let state = premiumState()
        characterPicker?.refresh()
        let busy = state.isPurchaseInProgress || state.isCheckingStatus || state.isRestoring
        premiumStatusLabel.stringValue = String(localized: "Checking Purchase…")
        premiumStatusLabel.isHidden = !busy
        premiumStopButton.isHidden = !state.isPurchaseInProgress
        premiumDetailsItem.isEnabled = state.hasAccess && state.canOpenDetails && !state.isOpeningDetails
        premiumRecoveryItem.isEnabled = state.hasAccess && state.hasRecoveryCode
        premiumCheckItem.isEnabled = state.isConfigured && !busy
        premiumRestoreItem.isEnabled = state.isConfigured && !busy
        premiumManageButton.isHidden = !state.isConfigured && !state.hasAccess
        resizeCharacterPane()
    }

    @objc private func premiumPurchaseClicked() { premiumActions.purchase(); refreshPremiumControls() }
    @objc private func premiumStopClicked() { premiumActions.stopPurchaseCheck(); refreshPremiumControls() }
    @objc private func premiumDetailsClicked() { premiumActions.viewDetails(); refreshPremiumControls() }
    @objc private func premiumRecoveryClicked() { premiumActions.copyRecoveryCode(); refreshPremiumControls() }
    @objc private func premiumCheckClicked() { premiumActions.checkStatus(); refreshPremiumControls() }
    @objc private func premiumRestoreClicked() { premiumActions.restore(); refreshPremiumControls() }

    /// representedObject 가 lang 코드 ("system" / "en" / "ko" / "ja" / "zh-Hans") 인 항목을 popup 에서 선택.
    private func selectLanguage(_ lang: String, in popup: NSPopUpButton) {
        for (i, item) in popup.itemArray.enumerated() {
            if (item.representedObject as? String) == lang {
                popup.selectItem(at: i)
                return
            }
        }
        // 매칭 항목 없으면 "system" 으로 fallback (첫 번째 항목)
        popup.selectItem(at: 0)
    }

    private func refreshNotificationControlState() {
        let enabled = SettingsStore.notificationsEnabled
        successNotificationsToggle.isEnabled = enabled
        failureNotificationsToggle.isEnabled = enabled
    }

    private func refreshNotificationPermissionState() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                let denied = settings.authorizationStatus == .denied
                guard self.notificationPermissionHint.isHidden == denied else { return }
                self.notificationPermissionHint.isHidden = !denied
                self.notificationSettingsButton.isHidden = !denied
                self.resizeIfSelected(.general)
            }
        }
    }

    private func selectHotkey(_ preset: SettingsHotkeyPreset, in popup: NSPopUpButton) {
        if let index = SettingsHotkeyPreset.allCases.firstIndex(of: preset) {
            popup.selectItem(at: index)
        }
    }

    private func selectOptionalHotkey(_ preset: SettingsHotkeyPreset?, in popup: NSPopUpButton) {
        guard let preset, let index = SettingsHotkeyPreset.allCases.firstIndex(of: preset) else {
            popup.selectItem(at: 0)   // "Off"
            return
        }
        popup.selectItem(at: index + 1)
    }

    @objc private func toggleLoginItem(_ sender: NSButton) {
        let before = LoginItem.status
        if before == .requiresApproval {
            LoginItem.openSystemSettings()
            refreshControls()
            return
        }

        do {
            if before == .enabled {
                try LoginItem.unregister()
            } else {
                try LoginItem.register()
                if LoginItem.status == .requiresApproval {
                    LoginItem.openSystemSettings()
                }
            }
        } catch {
            log.error("Settings login item update failed: \(error.localizedDescription, privacy: .public)")
            showError(localizedLoginItemUpdateFailure())
        }
        refreshControls()
    }

    @objc private func toggleSleepEject(_ sender: NSButton) {
        SleepEject.enabled = sender.state == .on
    }

    @objc private func toggleLidCloseEject(_ sender: NSButton) {
        LidCloseEject.enabled = sender.state == .on
        lidForceToggle.isEnabled = LidCloseEject.enabled
        refreshLidSoundControls()
        resizeIfSelected(.disks)
    }

    private func refreshLidSoundControls() {
        lidSoundsToggle.isEnabled = LidCloseEject.enabled
        lidSoundPreviews.isHidden = !LidCloseEject.enabled || !SettingsStore.lidSoundsEnabled
    }

    @objc private func toggleLidSounds(_ sender: NSButton) {
        SettingsStore.lidSoundsEnabled = sender.state == .on
        refreshLidSoundControls()
        resizeIfSelected(.disks)
    }

    @objc private func previewLidSound(_ sender: NSButton) {
        LidEjectCue(rawValue: sender.tag)?.play()
    }

    @objc private func toggleLidForce(_ sender: NSButton) {
        SettingsStore.lidForceEnabled = sender.state == .on
    }

    @objc private func toggleScreenSaverEject(_ sender: NSButton) {
        ScreenSaverEject.enabled = sender.state == .on
    }

    @objc private func toggleForcedSleepEject(_ sender: NSButton) {
        ForcedSleepEject.enabled = sender.state == .on
    }

    @objc private func toggleDisplaySleepEject(_ sender: NSButton) {
        DisplaySleepEject.enabled = sender.state == .on
    }

    @objc private func toggleLibraryAppManagement(_ sender: NSButton) {
        LibraryAppManagement.enabled = sender.state == .on
    }

    @objc private func toggleNotifications(_ sender: NSButton) {
        SettingsStore.notificationsEnabled = sender.state == .on
        if SettingsStore.notificationsEnabled {
            requestNotificationAuthorization()
        }
        refreshNotificationControlState()
        refreshNotificationPermissionState()
    }

    @objc private func toggleSuccessNotifications(_ sender: NSButton) {
        SettingsStore.successNotificationsEnabled = sender.state == .on
    }

    @objc private func toggleFailureNotifications(_ sender: NSButton) {
        SettingsStore.failureNotificationsEnabled = sender.state == .on
    }

    @objc private func toggleManualForce(_ sender: NSButton) {
        SettingsStore.manualForceEnabled = sender.state == .on
    }

    @objc private func toggleRightClickEject(_ sender: NSButton) {
        SettingsStore.rightClickEjectEnabled = sender.state == .on
    }

    @objc private func toggleCrashReporting(_ sender: NSButton) {
        SettingsStore.crashReportingEnabled = sender.state == .on
        ReportEndpoint.setReportingEnabled(SettingsStore.crashReportingEnabled)
        if SettingsStore.crashReportingEnabled {
            CrashReporter.harvestIfEnabled()
        }
    }

    /// 환경설정의 언어 popup 변경. 새 값이 기존과 다르면 SettingsStore 갱신 + 재시작 다이얼로그.
    /// 사용자가 "지금 재시작" 누르면 AppDelegate 가 helper 로 새 인스턴스 띄우고 종료.
    /// "나중에" 누르면 다음 자연 launch 부터 새 언어 적용.
    @objc private func languageChanged(_ sender: NSPopUpButton) {
        guard let newLang = sender.selectedItem?.representedObject as? String else { return }
        let prevLang = SettingsStore.appLanguage
        guard newLang != prevLang else { return }
        SettingsStore.appLanguage = newLang
        log.notice("Language changed: \(prevLang, privacy: .public) → \(newLang, privacy: .public)")

        let alert = NSAlert()
        alert.messageText = String(localized: "Language changed")
        alert.informativeText = String(localized: "DiskOUT needs to restart to apply the new language.")
        alert.addButton(withTitle: String(localized: "Restart Now"))
        alert.addButton(withTitle: String(localized: "Later"))
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            (NSApp.delegate as? AppDelegate)?.relaunchApplicationForLanguageChange()
        }
    }

    @objc private func ejectHotkeyChanged(_ sender: NSPopUpButton) {
        let chosen = SettingsHotkeyPreset.allCases[sender.indexOfSelectedItem]
        applyHotkeyChoice(chosen, to: .eject)
    }

    @objc private func mountHotkeyChanged(_ sender: NSPopUpButton) {
        let chosen = SettingsHotkeyPreset.allCases[sender.indexOfSelectedItem]
        applyHotkeyChoice(chosen, to: .mount)
    }

    @objc private func ejectAndSleepHotkeyChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        if index == 0 {
            SettingsStore.ejectAndSleepHotkey = nil
            onHotkeyChanged()
            return
        }
        let chosen = SettingsHotkeyPreset.allCases[index - 1]
        applyHotkeyChoice(chosen, to: .ejectAndSleep)
    }

    private func applyHotkeyChoice(_ chosen: SettingsHotkeyPreset, to role: SettingsShortcutRole) {
        let resolution = SettingsShortcutConflictPolicy.assigning(
            chosen,
            to: role,
            current: SettingsStore.shortcutAssignments,
            available: SettingsHotkeyPreset.allCases
        )
        SettingsStore.shortcutAssignments = resolution.assignments
        selectHotkey(resolution.assignments.eject, in: ejectHotkeyPopup)
        selectHotkey(resolution.assignments.mount, in: mountHotkeyPopup)
        selectOptionalHotkey(resolution.assignments.ejectAndSleep, in: ejectAndSleepHotkeyPopup)
        onHotkeyChanged()
        guard !resolution.displacedRoles.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Hotkey conflict")
        alert.informativeText = String(localized: "The shortcut you chose is now assigned to this action. Conflicting actions were moved to unused shortcuts.")
        alert.alertStyle = .informational
        alert.runModal()
    }

    private func requestNotificationAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { [weak self] granted, error in
            log.notice("settings requestAuthorization: granted=\(granted, privacy: .public) error=\(error?.localizedDescription ?? "nil", privacy: .public)")
            DispatchQueue.main.async { self?.refreshNotificationPermissionState() }
        }
    }

    @objc private func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.notifications") else { return }
        NSWorkspace.shared.open(url)
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Settings update failed")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.runModal()
    }
}

// MARK: - First-Run Permission Onboarding

/// 첫 실행 시 1회 표시하는 권한 온보딩 창. 메뉴 권한 경고행에서도 다시 열 수 있다.
///
/// **비차단 설계**: DiskOUT 핵심 기능(sleep 자동 추출)은 권한 0개로 동작 → 이 창은 앱을 막지 않는다.
/// 닫거나 무시해도 앱은 정상. 권한은 *부가 기능*을 켜는 것:
/// - 손쉬운 사용 → 전역 단축키 (macOS 자동 프롬프트 없음 → 여기서 1회 유도)
/// - 알림 → 추출 결과 피드백
/// - 로그인 항목 → 자동 실행 (순수 선택 → 체크박스, 자동 요청 안 함)
///
/// 창이 열린 동안 0.5s 타이머로 권한 상태를 폴링해 카드 상태점을 실시간 갱신
/// 닫히면 타이머 중지 +
/// `SettingsStore.onboardingCompletedVersion` 기록 → 재노출 안 함.
/// `SettingsWindowController` 와 같은 패턴 (순수 AppKit, 프로그래밍 방식 NSWindow).
private final class OnboardingWindowController: NSWindowController, NSWindowDelegate {

    /// 온보딩 콘텐츠 버전. 권한이 추가되면 올려서 기존 사용자에게 1회 재노출.
    static let version = 1
    private static let minimumContentSize = NSSize(width: 460, height: 456)

    private let onClosed: () -> Void

    private var notificationsDot: NSImageView!
    private var notificationsButton: NSButton!
    private var loginToggle: NSButton!
    private var loginHint: NSTextField!

    private var pollTimer: Timer?
    private var notificationStatus: UNAuthorizationStatus = .notDetermined
    /// 사용자가 직접 닫았는지 (Done 버튼 / X 버튼). 앱 종료로 인한 닫힘과 구분.
    private var userDismissed = false

    init(onClosed: @escaping () -> Void) {
        self.onClosed = onClosed
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.minimumContentSize),
                              styleMask: [.titled, .closable, .resizable],
                              backing: .buffered,
                              defer: false)
        window.title = String(localized: "DiskOUT Permissions")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        let content = makeContentView()
        window.contentView = content.view
        window.contentMinSize = Self.minimumContentSize
        window.setContentSize(NSSize(width: Self.minimumContentSize.width,
                                     height: max(Self.minimumContentSize.height, content.preferredHeight)))
        window.center()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit { log.notice("onboarding: deinit") }

    /// 창 표시 + 폴링 시작. `.accessory` 앱이지만 SettingsWindowController 와 동일하게
    /// makeKeyAndOrderFront + NSApp.activate 로 포커스 확보 (이미 검증된 경로).
    func show() {
        refreshAll()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        startPolling()
        log.notice("onboarding: window shown")
    }

    /// X 버튼 닫기 — 사용자가 직접 닫은 것으로 표시.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        userDismissed = true
        return true
    }

    func windowWillClose(_ notification: Notification) {
        log.notice("onboarding: windowWillClose userDismissed=\(self.userDismissed, privacy: .public)")
        stopPolling()
        // 사용자가 직접 닫았을 때만 완료로 기록 — 앱 종료 등으로 창이 닫히는 건 "봤음" 으로 안 침.
        if userDismissed {
            SettingsStore.onboardingCompletedVersion = OnboardingWindowController.version
        }
        onClosed()
    }

    // MARK: Layout

    private func makeContentView() -> (view: NSView, preferredHeight: CGFloat) {
        let appIcon = NSImageView()
        appIcon.image = NSApp.applicationIconImage
        appIcon.imageScaling = .scaleProportionallyUpOrDown
        appIcon.setAccessibilityElement(false)
        appIcon.translatesAutoresizingMaskIntoConstraints = false
        appIcon.widthAnchor.constraint(equalToConstant: 52).isActive = true
        appIcon.heightAnchor.constraint(equalToConstant: 52).isActive = true

        let headerTitle = NSTextField(wrappingLabelWithString: String(localized: "DiskOUT Permissions"))
        headerTitle.font = .boldSystemFont(ofSize: 16)
        headerTitle.maximumNumberOfLines = 0
        headerTitle.lineBreakMode = .byWordWrapping
        let headerSubtitle = NSTextField(wrappingLabelWithString:
            String(localized: "DiskOUT's core features work without any permissions. The ones below are optional — turn on what you want."))
        headerSubtitle.font = .systemFont(ofSize: 11)
        headerSubtitle.textColor = .secondaryLabelColor
        headerSubtitle.maximumNumberOfLines = 0
        headerSubtitle.lineBreakMode = .byWordWrapping
        headerSubtitle.preferredMaxLayoutWidth = 336
        let headerText = NSStackView(views: [headerTitle, headerSubtitle])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 3
        headerText.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [appIcon, headerText])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 14

        let shortcutCard = makeShortcutCard()
        let notificationsCard = makeNotificationsCard()
        let loginCard = makeLoginCard()

        let hint = NSTextField(wrappingLabelWithString:
            String(localized: "You can reopen this anytime from the menu bar icon's menu."))
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        hint.maximumNumberOfLines = 0
        hint.lineBreakMode = .byWordWrapping
        hint.preferredMaxLayoutWidth = 320
        hint.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        let doneButton = NSButton(title: String(localized: "Done"), target: self, action: #selector(closeWindow))
        doneButton.bezelStyle = .rounded
        doneButton.keyEquivalent = "\r"
        let footer = NSStackView(views: [hint, doneButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 12

        let children: [NSView] = [header, makeSeparator(),
                                  shortcutCard, makeSeparator(),
                                  notificationsCard, makeSeparator(),
                                  loginCard, makeSeparator(),
                                  footer]
        let stack = NSStackView(views: children)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(stack)
        var constraints: [NSLayoutConstraint] = [
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -22)
        ]
        for child in children {
            constraints.append(child.widthAnchor.constraint(equalTo: stack.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)
        // 460pt 폭에서 먼저 실제 줄바꿈 높이를 계산한다. 기본 번역은 기존 456pt 높이를
        // 유지하고, 긴 번역/큰 글자는 필요한 만큼 창을 늘려 하단 버튼이 잘리지 않게 한다.
        container.frame = NSRect(origin: .zero, size: Self.minimumContentSize)
        container.layoutSubtreeIfNeeded()
        return (container, stack.fittingSize.height + 44)
    }

    private func makeShortcutCard() -> NSView {
        let shortcut = SettingsStore.ejectHotkey.title
        return makeRow(symbol: "keyboard", title: String(localized: "Global hotkey"),
                       detail: String(localized: "Eject all drives with \(shortcut). Change shortcuts in Settings."),
                       trailing: [])
    }

    private func makeNotificationsCard() -> NSView {
        notificationsDot = makeStatusDot(accessibilityLabel: String(localized: "Notifications"))
        notificationsButton = NSButton(title: String(localized: "Allow"),
                                       target: self, action: #selector(notificationsButtonClicked))
        notificationsButton.bezelStyle = .rounded
        return makeRow(symbol: "bell",
                       title: String(localized: "Notifications"),
                       detail: String(localized: "See eject results at a glance"),
                       trailing: [notificationsButton, notificationsDot])
    }

    private func makeLoginCard() -> NSView {
        loginToggle = NSButton(checkboxWithTitle: "", target: self, action: #selector(loginToggleClicked(_:)))
        loginHint = NSTextField(wrappingLabelWithString: String(localized: "Needs approval in System Settings"))
        loginHint.font = .systemFont(ofSize: UI.captionSize)
        loginHint.textColor = .systemOrange
        loginHint.maximumNumberOfLines = 0
        loginHint.lineBreakMode = .byWordWrapping
        // isHidden 대신 alphaValue — 각주가 나타나고 사라질 때 카드 높이가 출렁이지 않게
        // 자리는 항상 유지한다 (레이아웃 점프 방지).
        loginHint.alphaValue = 0
        return makeRow(symbol: "power",
                       title: String(localized: "Launch at login"),
                       detail: String(localized: "Auto-start DiskOUT when you log in"),
                       footnote: loginHint,
                       trailing: [loginToggle])
    }

    /// 권한 행 한 줄: [아이콘  제목/설명(+각주)  ⟨여백⟩  trailing…].
    private func makeRow(symbol: String, title: String, detail: String,
                         footnote: NSTextField? = nil, trailing: [NSView]) -> NSView {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 17, weight: .regular)
        icon.contentTintColor = .secondaryLabelColor
        icon.setAccessibilityElement(false)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 26).isActive = true

        let titleLabel = NSTextField(wrappingLabelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.maximumNumberOfLines = 0
        titleLabel.lineBreakMode = .byWordWrapping
        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 0
        detailLabel.lineBreakMode = .byWordWrapping
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var textViews: [NSView] = [titleLabel, detailLabel]
        if let footnote { textViews.append(footnote) }
        let textStack = NSStackView(views: textViews)
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)

        let row = NSStackView(views: [icon, textStack, spacer] + trailing)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 10
        return row
    }

    private func makeStatusDot(accessibilityLabel: String) -> NSImageView {
        let dot = NSImageView()
        dot.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)
        dot.symbolConfiguration = .init(pointSize: 9, weight: .bold)
        dot.contentTintColor = .tertiaryLabelColor
        dot.setAccessibilityElement(true)
        dot.setAccessibilityRole(.staticText)
        dot.setAccessibilityLabel(accessibilityLabel)
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.widthAnchor.constraint(equalToConstant: 13).isActive = true
        return dot
    }

    private func makeSeparator() -> NSBox {
        let sep = NSBox()
        sep.boxType = .separator
        return sep
    }

    // MARK: Actions

    @objc private func notificationsButtonClicked() {
        if notificationStatus == .denied {
            // 거부 후엔 앱이 다시 프롬프트 못 띄움 → 시스템 설정으로 안내.
            openSystemSettings("x-apple.systempreferences:com.apple.preference.notifications")
        } else {
            SettingsStore.notificationsEnabled = true
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { granted, error in
                log.notice("onboarding notification auth: granted=\(granted, privacy: .public) error=\(error?.localizedDescription ?? "nil", privacy: .public)")
            }
        }
    }

    @objc private func loginToggleClicked(_ sender: NSButton) {
        let before = LoginItem.status
        if before == .requiresApproval {
            LoginItem.openSystemSettings()
            refreshAll()
            return
        }
        do {
            if before == .enabled {
                try LoginItem.unregister()
            } else {
                try LoginItem.register()
                if LoginItem.status == .requiresApproval {
                    LoginItem.openSystemSettings()
                }
            }
        } catch {
            log.error("Onboarding login item update failed: \(error.localizedDescription, privacy: .public)")
            let alert = NSAlert()
            alert.messageText = String(localized: "Couldn't update login item")
            alert.informativeText = localizedLoginItemUpdateFailure()
            alert.alertStyle = .warning
            alert.runModal()
        }
        refreshAll()
    }

    @objc private func closeWindow() {
        log.notice("onboarding: Done clicked")
        userDismissed = true
        window?.close()
    }

    private func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Live status (polling)

    private func startPolling() {
        pollTimer?.invalidate()
        // 창이 열린 동안만 0.5s 폴링. 닫히면 stopPolling — 타이머 누수 방지.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshAll()
        }
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func refreshAll() {
        let loginStatus = LoginItem.status
        loginToggle.state = (loginStatus == .enabled || loginStatus == .requiresApproval) ? .on : .off
        loginHint.alphaValue = (loginStatus == .requiresApproval) ? 1 : 0
        loginHint.setAccessibilityElement(loginStatus == .requiresApproval)

        // 알림 — getNotificationSettings 는 비동기.
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                self.notificationStatus = settings.authorizationStatus
                self.refreshNotificationCard()
            }
        }
    }

    private func refreshNotificationCard() {
        switch notificationStatus {
        case .authorized, .provisional, .ephemeral:
            notificationsDot.contentTintColor = .systemGreen
            notificationsDot.setAccessibilityValue(String(localized: "See eject results at a glance"))
            notificationsDot.setAccessibilityHelp(nil)
            notificationsButton.isHidden = true
        case .denied:
            notificationsDot.contentTintColor = .systemRed
            notificationsDot.setAccessibilityValue(String(localized: "Open System Settings"))
            notificationsDot.setAccessibilityHelp(String(localized: "Allow notifications to see eject results"))
            notificationsButton.isHidden = false
            notificationsButton.title = String(localized: "Open System Settings")
        case .notDetermined:
            notificationsDot.contentTintColor = .tertiaryLabelColor
            notificationsDot.setAccessibilityValue(String(localized: "Allow notifications to see eject results"))
            notificationsDot.setAccessibilityHelp(String(localized: "Allow"))
            notificationsButton.isHidden = false
            notificationsButton.title = String(localized: "Allow")
        @unknown default:
            notificationsDot.contentTintColor = .tertiaryLabelColor
            notificationsDot.setAccessibilityValue(String(localized: "Allow notifications to see eject results"))
            notificationsDot.setAccessibilityHelp(String(localized: "Allow"))
            notificationsButton.isHidden = false
            notificationsButton.title = String(localized: "Allow")
        }
    }
}

private func menuSymbol(_ name: String, fallback: String) -> NSImage? {
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
        ?? NSImage(systemSymbolName: fallback, accessibilityDescription: nil)
    image?.isTemplate = true
    return image
}

/// External tools and Disk Arbitration return diagnostic text in the system language.
/// Keep that detail in unified logging, and expose only this app-localized summary in UI.
private func localizedOperationFailure() -> String {
    String(localized: "The operation couldn't be completed. Please try again.")
}

/// Login item framework errors are diagnostic text outside DiskOUT's localization policy.
/// Keep the original detail in unified logging and show one actionable app-localized message.
private func localizedLoginItemUpdateFailure() -> String {
    String(localized: "DiskOUT couldn’t update the login item. Check System Settings → General → Login Items, then try again.")
}

// MARK: - Process / Disk Utilities

private struct ProcessResult {
    let success: Bool
    let stdout: Data
    let errorMessage: String?
    let timedOut: Bool
    let terminationStatus: Int32?
    let wasLaunched: Bool

    init(success: Bool,
         stdout: Data,
         errorMessage: String?,
         timedOut: Bool = false,
         terminationStatus: Int32? = nil,
         wasLaunched: Bool = true) {
        self.success = success
        self.stdout = stdout
        self.errorMessage = errorMessage
        self.timedOut = timedOut
        self.terminationStatus = terminationStatus
        self.wasLaunched = wasLaunched
    }
}

/// One stream reader per pipe preserves byte order. Canceling a pending read does not wait for EOF.
private final class ProcessPipeCapture {
    private let queue = DispatchQueue(label: "com.yongza.ejectdrives.process-output")
    private let channel: DispatchIO
    private var data = Data()
    private var readError: Int32 = 0

    init(pipe: Pipe, completion: DispatchGroup) {
        let handle = pipe.fileHandleForReading
        channel = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: queue) { _ in
            withExtendedLifetime(handle) {}
        }
        channel.setLimit(lowWater: 1)
        completion.enter()
        channel.read(offset: 0, length: Int.max, queue: queue) { done, chunk, error in
            if let chunk { self.data.append(contentsOf: chunk) }
            if done {
                self.readError = error
                completion.leave()
            }
        }
    }

    func stop() {
        channel.close(flags: .stop)
    }

    func snapshot() -> (data: Data, error: Int32) {
        queue.sync { (data, readError) }
    }
}

private enum ProcessRunner {
    static func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval? = nil,
        launch: ((() throws -> Void) throws -> Bool)? = nil
    ) -> ProcessResult {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = errPipe

        let drained = DispatchGroup()
        let stdout = ProcessPipeCapture(pipe: outPipe, completion: drained)
        let stderr = ProcessPipeCapture(pipe: errPipe, completion: drained)
        defer {
            stdout.stop()
            stderr.stop()
        }

        var launchAttempted = false
        do {
            let launchProcess = {
                launchAttempted = true
                try task.run()
            }
            let wasLaunched: Bool
            if let launch {
                wasLaunched = try launch(launchProcess)
            } else {
                try launchProcess()
                wasLaunched = true
            }
            guard wasLaunched else {
                return ProcessResult(success: false,
                                     stdout: Data(),
                                     errorMessage: nil,
                                     wasLaunched: false)
            }

            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .utility).async {
                task.waitUntilExit()
                finished.signal()
            }

            let deadline = timeout.map { DispatchTime.now() + $0 } ?? .distantFuture
            let processTimedOut = finished.wait(timeout: deadline) == .timedOut
            if processTimedOut, task.isRunning {
                task.terminate()
                if finished.wait(timeout: .now() + 0.5) == .timedOut, task.isRunning {
                    kill(task.processIdentifier, SIGKILL)
                    _ = finished.wait(timeout: .now() + 1.0)
                }
            }
            let didTimeout = processTimedOut || drained.wait(timeout: deadline) == .timedOut
            if didTimeout {
                stdout.stop()
                stderr.stop()
            }
            let output = stdout.snapshot()
            let errors = stderr.snapshot()
            let finalStdout = output.data
            let finalStderr = errors.data

            let executableName = URL(fileURLWithPath: executable).lastPathComponent
            if didTimeout {
                // SIGKILL 후에도 child 가 살아 있을 수 있다 (디스크 I/O 행 — uninterruptible sleep).
                // 그 상태에서 terminationStatus 를 읽으면 NSInvalidArgumentException 크래시.
                let status: Int32? = task.isRunning ? nil : task.terminationStatus
                return ProcessResult(success: false,
                                     stdout: finalStdout,
                                     errorMessage: "\(executableName) timed out",
                                     timedOut: true,
                                     terminationStatus: status)
            }

            let pipeError = output.error != 0 ? output.error : errors.error
            if pipeError != 0 {
                return ProcessResult(success: false, stdout: finalStdout,
                                     errorMessage: String(cString: strerror(pipeError)),
                                     terminationStatus: task.terminationStatus)
            }
            let stderrText = String(data: finalStderr, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if task.terminationStatus == 0 {
                return ProcessResult(success: true,
                                     stdout: finalStdout,
                                     errorMessage: nil,
                                     terminationStatus: task.terminationStatus)
            }

            let message = stderrText.isEmpty ? "\(executableName) exit code \(task.terminationStatus)" : stderrText
            return ProcessResult(success: false,
                                 stdout: finalStdout,
                                 errorMessage: message,
                                 terminationStatus: task.terminationStatus)
        } catch {
            return ProcessResult(success: false,
                                 stdout: Data(),
                                 errorMessage: error.localizedDescription,
                                 wasLaunched: launchAttempted)
        }
    }
}

private struct BlockingProcess {
    let pid: pid_t
    let command: String
    let openFiles: [String]
    let access: Set<Character>

    var displayName: String {
        NSRunningApplication(processIdentifier: pid)?.localizedName ?? command
    }

    var processSummary: String {
        "\(displayName)(\(pid))"
    }

    var openMode: String? {
        switch (access.contains("r"), access.contains("w")) {
        case (true, true): return String(localized: "Read and write access")
        case (true, false): return String(localized: "Read access")
        case (false, true): return String(localized: "Write access")
        case (false, false): return nil
        }
    }
}

private enum LsofInspector {
    private static let maxProcesses = 5
    private static let maxFiles = 5

    // Display-only. Never expand quit-and-retry to apps using a different mounted filesystem.
    static func report(volumePath: String) -> String {
        let images = DiskImages.inventory()?.attached(to: volumePath)
        let roots = Set((images ?? []).flatMap { $0.mounts.keys }).subtracting([volumePath]).sorted()
        let direct = inspectFiles(volumePath: volumePath, timeout: 3)
        var sections: [String] = []
        if !direct.processes.isEmpty {
            sections.append(report(for: direct.processes, volumePath: volumePath))
        } else if images?.isEmpty != false || direct.unknown {
            sections.append(direct.diagnostic)
        }
        let deadline = Date().addingTimeInterval(5)
        for root in roots {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                sections.append(String(localized: "Checking open files took too long. Please try again."))
                break
            }
            let files = inspectFiles(volumePath: root, timeout: min(3, remaining))
            let label = URL(fileURLWithPath: root).lastPathComponent
            let heading = String(localized: "Disk image • \(label)")
            let details = files.processes.isEmpty ? files.diagnostic : report(for: files.processes, volumePath: root)
            sections.append(heading + "\n" + details)
        }
        if let images {
            if images.contains(where: { $0.mounts.isEmpty }) {
                sections.append(String(localized: "A disk image is attached without a mounted volume."))
            }
            if DiskImages.inventory()?.attached(to: volumePath) != images {
                return String(localized: "The disk images changed. Refresh to check again.")
            }
        } else {
            sections.append(String(localized: "Couldn’t check attached disk images."))
        }
        log.info("drive inspection: direct=\(direct.processes.count, privacy: .public) imageVolumes=\(roots.count, privacy: .public)")
        return sections.joined(separator: "\n\n")
    }

    static func fileUse(at path: String, timeout: TimeInterval) -> ManualDiskOutcome? {
        let files = inspectFiles(volumePath: path, timeout: timeout)
        if !files.processes.isEmpty { return .inUse }
        return files.unknown ? .unchecked : nil
    }

    static func report(for processes: [BlockingProcess], volumePath: String) -> String {
        let heading = String(localized: "Open files by app and access mode")
        // A foreground app such as Photos should be visible above lengthy helper file lists.
        let apps = Set(processes.compactMap { process in
            NSRunningApplication(processIdentifier: process.pid)?.activationPolicy == .regular ? process.pid : nil
        })
        let ordered = processes.filter { apps.contains($0.pid) } + processes.filter { !apps.contains($0.pid) }
        let groups = ordered.map { process in
            let title = [process.processSummary, process.openMode].compactMap { $0 }.joined(separator: "  ·  ")
            let paths = process.openFiles.map { "    " + displayPath($0, volumePath: volumePath) }
            return ([title] + paths).joined(separator: "\n")
        }
        return ([heading] + groups).joined(separator: "\n\n")
    }

    /// An external drive can host a mounted Photos image outside its own directory.
    /// Limit the whole lookup, including sibling volumes, before offering manual recovery.
    static func blockersForRecovery(_ paths: [String]) -> [BlockingProcess] {
        guard !paths.isEmpty else { return [] }
        let deadline = Date().addingTimeInterval(3)
        let images = DiskImages.inventory()
        let nested = paths.flatMap { path in (images?.attached(to: path) ?? []).flatMap { $0.mounts.keys } }
        var result: [BlockingProcess] = []
        var visited = Set<String>()
        for path in paths + nested where visited.insert(path).inserted {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            result.append(contentsOf: inspectFiles(volumePath: path, timeout: remaining).processes)
        }
        return result
    }

    static func inspect(volumePath: String) -> (processes: [BlockingProcess], diagnostic: String) {
        let files = inspectFiles(volumePath: volumePath, timeout: 3)
        return (files.processes, files.diagnostic)
    }

    private static func inspectFiles(volumePath: String, timeout: TimeInterval)
        -> (processes: [BlockingProcess], diagnostic: String, unknown: Bool) {
        let result = ProcessRunner.run(executable: "/usr/sbin/lsof",
                                       arguments: ["-nP", "-Fpcfan", "--", volumePath],
                                       timeout: timeout)
        if result.timedOut {
            return ([], String(localized: "Checking open files took too long. Please try again."), true)
        }

        let processes = parse(result.stdout, volumePath: volumePath)
        if !processes.isEmpty {
            let processText = processes
                .prefix(maxProcesses)
                .map { $0.processSummary }
                .joined(separator: ", ")
            var lines = [String(localized: "Blocking processes: \(processText)")]

            let files = uniqueFiles(from: processes, volumePath: volumePath)
                .prefix(maxFiles)
                .joined(separator: ", ")
            if !files.isEmpty {
                lines.append(String(localized: "Open files: \(files)"))
            }
            return (processes, lines.joined(separator: "\n"), false)
        }

        if isNoMatchResult(result) {
            return ([], String(localized: "No open files found on this drive."), false)
        }

        return ([], "\(String(localized: "Couldn’t check which apps are using this drive."))\n\(String(localized: "Full Disk Access may be needed"))", true)
    }

    private static func parse(_ data: Data, volumePath: String) -> [BlockingProcess] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        var currentPID: pid_t?
        var currentAccess: Character?
        var accessByPID: [pid_t: Set<Character>] = [:]
        var commands: [pid_t: String] = [:]
        var pathsByPID: [pid_t: [String]] = [:]
        var seenPaths: [pid_t: Set<String>] = [:]

        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let key = line.first else { continue }
            let value = String(line.dropFirst())

            switch key {
            case "p":
                currentPID = pid_t(value).flatMap { $0 > 0 ? $0 : nil }
                currentAccess = nil
            case "c":
                guard let pid = currentPID else { continue }
                commands[pid] = value
            case "f":
                currentAccess = nil
            case "a":
                currentAccess = value.first
            case "n":
                guard let pid = currentPID, isRelevant(path: value, volumePath: volumePath) else { continue }
                if let mode = currentAccess {
                    if mode == "r" || mode == "u" { accessByPID[pid, default: []].insert("r") }
                    if mode == "w" || mode == "u" { accessByPID[pid, default: []].insert("w") }
                }
                if seenPaths[pid, default: []].insert(value).inserted {
                    pathsByPID[pid, default: []].append(value)
                }
            default:
                continue
            }
        }

        return pathsByPID
            .map { pid, paths in
                BlockingProcess(pid: pid,
                                command: commands[pid].flatMap { $0.isEmpty ? nil : $0 } ?? "pid \(pid)",
                                openFiles: paths, access: accessByPID[pid] ?? [])
            }
            .sorted { lhs, rhs in
                lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    private static func isRelevant(path: String, volumePath: String) -> Bool {
        path == volumePath || path.hasPrefix(volumePath + "/")
    }

    private static func uniqueFiles(from processes: [BlockingProcess], volumePath: String) -> [String] {
        var seen = Set<String>()
        var files: [String] = []

        for process in processes {
            for path in process.openFiles {
                let display = displayPath(path, volumePath: volumePath)
                guard !seen.contains(display) else { continue }
                seen.insert(display)
                files.append(display)
            }
        }
        return files
    }

    private static func displayPath(_ path: String, volumePath: String) -> String {
        if path == volumePath { return "/" }
        if path.hasPrefix(volumePath + "/") {
            return String(path.dropFirst(volumePath.count + 1))
        }
        return path
    }

    private static func isNoMatchResult(_ result: ProcessResult) -> Bool {
        result.stdout.isEmpty && result.terminationStatus == 1 && result.errorMessage == "lsof exit code 1"
    }
}

private enum DiskUtilInfo {
    static func plist(for argument: String, timeout: TimeInterval? = 3.0) -> [String: Any]? {
        let result = ProcessRunner.run(executable: "/usr/sbin/diskutil",
                                       arguments: ["info", "-plist", argument],
                                       timeout: timeout)
        guard result.success else {
            log.debug("diskutil info failed for \(argument, privacy: .public): \(result.errorMessage ?? "?", privacy: .public)")
            return nil
        }
        return try? PropertyListSerialization
            .propertyList(from: result.stdout, format: nil) as? [String: Any]
    }

    static func busProtocol(in info: [String: Any]?) -> String? {
        info?["BusProtocol"] as? String
    }

    static func shouldIncludeAsExternalMedia(_ info: [String: Any]?, isInternal: Bool) -> Bool {
        let removable = (info?["RemovableMedia"] as? Bool) ?? (info?["Removable"] as? Bool)
        return ExternalMediaPolicy.shouldInclude(
            isInternal: isInternal,
            busProtocol: busProtocol(in: info),
            isRemovable: removable,
            isEjectable: info?["Ejectable"] as? Bool
        )
    }
}

/// 마운트된 DMG/sparseimage/CoreSimulator 같은 disk image 는 외장 디스크처럼 보일 수 있음.
/// 잘못 처리 시 "Chrome 설치 중인데 DMG 가 빠짐" 같은 사고 발생.
private enum DiskImages {
    static func inventory() -> DriveImageIndex? {
        guard let data = imageData(timeout: 2) else { return nil }
        return DriveImageIndex(plist: data)
    }

    private static func imageData(timeout: TimeInterval?) -> Data? {
        let result = ProcessRunner.run(executable: "/usr/bin/hdiutil",
                                       arguments: ["info", "-plist"],
                                       timeout: timeout)
        guard result.success else {
            log.error("hdiutil info failed: \(result.errorMessage ?? "?", privacy: .public)")
            return nil
        }
        return result.stdout
    }

    static func mountedPathsOrNil(timeout: TimeInterval? = 1.0) -> Set<String>? {
        guard let data = imageData(timeout: timeout) else { return nil }
        guard let plist = try? PropertyListSerialization
                .propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]]
        else { return [] }

        var paths: Set<String> = []
        for image in images {
            guard let entities = image["system-entities"] as? [[String: Any]] else { continue }
            for entity in entities {
                if let mountPoint = entity["mount-point"] as? String, !mountPoint.isEmpty {
                    paths.insert(mountPoint)
                }
            }
        }
        return paths
    }

    static func isKnownDiskImageMountPath(_ path: String) -> Bool {
        path.hasPrefix("/Library/Developer/CoreSimulator/Volumes/")
    }
}

private struct DiskUtilExternalVolume {
    let name: String
    let mountPoint: String?
    let volumeUUID: String?
}

/// 시스템/비-사용자 볼륨 판별용 공유 denylist. DiskUtilExternalList 와 DAInventory 공용.
private enum SystemVolumeFilter {
    static let contents: Set<String> = [
        "EFI", "Microsoft Reserved", "Apple_Boot",
        "Apple_KernelCoreDump", "Recovery",
        "Apple_RAID", "Apple_RAID_Offline"
    ]
    static let names: Set<String> = ["EFI", "Boot OS X", "Recovery", "Recovery HD"]
}

/// BSD 디바이스명 유틸.
private enum BSDName {
    /// 파티션 BSD("disk2s1") → whole-disk BSD("disk2"). 매칭 실패 시 nil.
    static func wholeDisk(from bsd: String) -> String? {
        guard let match = bsd.range(of: #"^disk\d+"#, options: .regularExpression) else { return nil }
        return String(bsd[match])
    }
}

private struct DiskUtilExternalList {
    let entries: [[String: Any]]

    static func load(timeout: TimeInterval? = 5.0) -> DiskUtilExternalList? {
        let result = ProcessRunner.run(executable: "/usr/sbin/diskutil",
                                       arguments: ["list", "-plist", "external"],
                                       timeout: timeout)
        guard result.success else {
            log.error("diskutil list -plist external failed: \(result.errorMessage ?? "?", privacy: .public)")
            return nil
        }
        guard let plist = try? PropertyListSerialization
                .propertyList(from: result.stdout, format: nil) as? [String: Any],
              let entries = plist["AllDisksAndPartitions"] as? [[String: Any]]
        else { return nil }
        return DiskUtilExternalList(entries: entries)
    }

    static func userVolumes(in entry: [String: Any]) -> [DiskUtilExternalVolume] {
        var volumes: [DiskUtilExternalVolume] = []
        appendVolume(from: entry, to: &volumes)

        if let parts = entry["Partitions"] as? [[String: Any]] {
            for part in parts {
                appendVolume(from: part, to: &volumes)
            }
        }

        if let apfsVolumes = entry["APFSVolumes"] as? [[String: Any]] {
            for volume in apfsVolumes {
                appendVolume(from: volume, to: &volumes)
            }
        }

        return volumes
    }

    static func info(for bsd: String,
                     cache: inout [String: [String: Any]],
                     timeout: TimeInterval? = 3.0) -> [String: Any]? {
        if let cached = cache[bsd] { return cached }
        guard let info = DiskUtilInfo.plist(for: bsd, timeout: timeout) else { return nil }
        cache[bsd] = info
        return info
    }

    static func isDiskImage(entry: [String: Any],
                            cache: inout [String: [String: Any]],
                            timeout: TimeInterval? = 1.0) -> Bool {
        guard let bsd = entry["DeviceIdentifier"] as? String,
              let info = info(for: bsd, cache: &cache, timeout: timeout)
        else { return false }
        return DiskUtilInfo.busProtocol(in: info) == "Disk Image"
    }

    private static func appendVolume(from dict: [String: Any], to volumes: inout [DiskUtilExternalVolume]) {
        if let content = dict["Content"] as? String, SystemVolumeFilter.contents.contains(content) { return }
        guard let name = dict["VolumeName"] as? String,
              !name.isEmpty,
              !SystemVolumeFilter.names.contains(name)
        else { return }

        volumes.append(DiskUtilExternalVolume(name: name,
                                              mountPoint: dict["MountPoint"] as? String,
                                              volumeUUID: dict["VolumeUUID"] as? String))
    }
}

private struct DiskMenuSnapshot {
    let drives: [ExternalDrive]
    let unmounted: [UnmountedExternal]
    let createdAt: Date
    let refreshError: String?

    static func loadFromDA(displayOnly: Bool = false) -> DiskMenuSnapshot? {
        guard let inv = DAInventory.shared.snapshot(displayOnly: displayOnly) else { return nil }
        log.info("DiskMenuSnapshot.load: DA drives=\(inv.drives.map { $0.name }, privacy: .public) unmounted=\(inv.unmounted.map { $0.displayName }, privacy: .public)")
        return DiskMenuSnapshot(drives: sortedForMenu(inv.drives),
                                unmounted: sortedForMenu(inv.unmounted),
                                createdAt: Date(),
                                refreshError: nil)
    }

    static func load() -> DiskMenuSnapshot {
        let started = Date()

        // 1) 가장 빠르고 안정적: DA 이벤트 기반 인벤토리 (in-process, 외부 daemon 비의존).
        //    SD 카드 삽입 등으로 storagekitd 가 막혀도 영향 없음.
        if let snapshot = loadFromDA() {
            return snapshot
        }

        // 2) DA 인벤토리 미준비 (cold start) → 기존 diskutil 경로로 fallback.
        let diskList = DiskUtilExternalList.load()
        let drives: [ExternalDrive]
        let unmounted: [UnmountedExternal]
        let refreshError: String?

        if let diskList {
            let mounted = ExternalDrive.list(fromExternalDiskList: diskList)
            drives = mounted.drives
            unmounted = UnmountedExternal.list(fromExternalDiskList: diskList,
                                               knownMountedBSDs: mounted.mountedWholeDiskBSDs)
            refreshError = nil
        } else {
            // 3) diskutil 도 timeout → mountedVolumeURLs 만으로 최선 표시.
            drives = ExternalDrive.listFromMountedVolumes()
            unmounted = []
            refreshError = drives.isEmpty ? "diskutil list -plist external failed or timed out" : nil
            if !drives.isEmpty {
                log.notice("DiskMenuSnapshot.load: diskutil external list failed; using mounted volume fallback drives=\(drives.map { $0.name }, privacy: .public)")
            }
        }

        let elapsed = Date().timeIntervalSince(started)
        log.info("DiskMenuSnapshot.load: diskutil \(String(format: "%.3f", elapsed), privacy: .public)s drives=\(drives.map { $0.name }, privacy: .public) unmounted=\(unmounted.map { $0.displayName }, privacy: .public) refreshError=\(refreshError ?? "-", privacy: .public)")
        // This cold-start fallback runs on a worker. Bind each row before publishing it,
        // even if Disk Arbitration has not finished the initial enumeration.
        let bound = drives.map { drive -> ExternalDrive in
            var row = drive
            row.menuVolume = DAInventory.shared.resolveMenuVolume(for: drive)
            return row
        }
        return DiskMenuSnapshot(drives: sortedForMenu(bound),
                                unmounted: sortedForMenu(unmounted),
                                createdAt: Date(),
                                refreshError: refreshError)
    }

    /// 메뉴 표시 순서 — 이름 기준 정렬로 통일. DA 인벤토리는 Dictionary 기반이라 순서가
    /// 비결정적이어서 메뉴를 열 때마다 항목이 뒤섞일 수 있고, cold start 의 diskutil 경로와도
    /// 순서가 어긋난다 (DA ready 전환 시 항목 점프). 양쪽 모두 여기서 정렬.
    private static func sortedForMenu(_ drives: [ExternalDrive]) -> [ExternalDrive] {
        drives.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.url.path < $1.url.path : order == .orderedAscending
        }
    }

    private static func sortedForMenu(_ unmounted: [UnmountedExternal]) -> [UnmountedExternal] {
        unmounted.sorted {
            let order = $0.displayName.localizedStandardCompare($1.displayName)
            return order == .orderedSame ? $0.bsdName < $1.bsdName : order == .orderedAscending
        }
    }
}

private struct DiskMenuSnapshotCacheState {
    let snapshot: DiskMenuSnapshot
    let isRefreshing: Bool
}

private enum DiskMenuSnapshotCache {
    private static let lock = NSLock()
    private static var cached: DiskMenuSnapshot?
    private static var refreshing = false
    private struct Read {
        let sequence: UInt64
        let inventoryGeneration: UInt64
    }

    private static var sequence: UInt64 = 0
    private static var inventoryGeneration: UInt64 = 0
    private static var published: Read?
    private static var refreshCompletions: [(DiskMenuSnapshot) -> Void] = []
    private static let maxAge: TimeInterval = 5.0

    // Called with lock held. A read covers only invalidations observed at its start.
    private static func beginRead() -> Read {
        sequence += 1
        return Read(sequence: sequence, inventoryGeneration: inventoryGeneration)
    }

    private static var freshSnapshot: DiskMenuSnapshot? {
        guard let cached, published?.inventoryGeneration == inventoryGeneration,
              Date().timeIntervalSince(cached.createdAt) <= maxAge else { return nil }
        return cached
    }

    static func currentForMenu(onRefresh: @escaping (DiskMenuSnapshot) -> Void) -> DiskMenuSnapshotCacheState {
        lock.lock()
        if let fresh = freshSnapshot {
            lock.unlock()
            return DiskMenuSnapshotCacheState(snapshot: fresh, isRefreshing: false)
        }
        refreshCompletions.append(onRefresh)
        let snapshot = cached ?? DiskMenuSnapshot(drives: [], unmounted: [], createdAt: Date(), refreshError: nil)
        let read = refreshing ? nil : beginRead()
        refreshing = true
        lock.unlock()

        if let read { refreshAsync(read) }
        return DiskMenuSnapshotCacheState(snapshot: snapshot, isRefreshing: true)
    }

    static func currentIfInstant() -> DiskMenuSnapshot? {
        lock.lock()
        if let snapshot = freshSnapshot {
            lock.unlock()
            return snapshot
        }
        let read = beginRead()
        lock.unlock()
        guard let snapshot = DiskMenuSnapshot.loadFromDA() else { return nil }
        return publish(snapshot, read: read, ownsRefresh: false)
    }

    static func current() -> DiskMenuSnapshot {
        lock.lock()
        if let snapshot = freshSnapshot {
            lock.unlock()
            return snapshot
        }
        let ownsRefresh = !refreshing
        refreshing = true
        let read = beginRead()
        lock.unlock()
        return publish(DiskMenuSnapshot.load(), read: read, ownsRefresh: ownsRefresh)
    }

    static func warm() {
        lock.lock()
        guard !refreshing else {
            lock.unlock()
            return
        }
        refreshing = true
        let read = beginRead()
        lock.unlock()
        refreshAsync(read)
    }

    static func invalidate() {
        lock.lock()
        inventoryGeneration += 1
        lock.unlock()
    }

    private static func refreshAsync(_ read: Read) {
        DispatchQueue.global(qos: .utility).async {
            _ = publish(DiskMenuSnapshot.load(), read: read, ownsRefresh: true)
        }
    }

    private static func publish(_ loaded: DiskMenuSnapshot, read: Read, ownsRefresh: Bool) -> DiskMenuSnapshot {
        lock.lock()
        if read.sequence > (published?.sequence ?? 0) {
            if let error = loaded.refreshError, let previous = cached {
                cached = DiskMenuSnapshot(drives: previous.drives, unmounted: previous.unmounted,
                                          createdAt: loaded.createdAt, refreshError: error)
            } else {
                cached = loaded
            }
            published = read
        }
        let snapshot = cached ?? loaded
        let completions = ownsRefresh ? refreshCompletions : []
        if ownsRefresh {
            refreshing = false
            refreshCompletions.removeAll()
        }
        lock.unlock()
        if !completions.isEmpty {
            DispatchQueue.main.async {
                // Invalidation can happen during the read or while this delivery
                // waits on main. Never enable a previous device's checkboxes.
                lock.lock()
                guard published?.inventoryGeneration == inventoryGeneration else {
                    refreshCompletions.append(contentsOf: completions)
                    let retry = refreshing ? nil : beginRead()
                    refreshing = true
                    lock.unlock()
                    if let retry { refreshAsync(retry) }
                    return
                }
                let latest = cached ?? snapshot
                lock.unlock()
                for completion in completions { completion(latest) }
            }
        }
        return snapshot
    }
}

// MARK: - External Drive Detection

enum ExternalDeviceKind {
    case disk, sdCard

    var symbolName: String {
        self == .sdCard ? "sdcard" : "externaldrive"
    }

    var unmountedSymbolName: String {
        "externaldrive.badge.plus"
    }
}

private struct MountedExternalDrives {
    let drives: [ExternalDrive]
    let mountedWholeDiskBSDs: Set<String>
}

struct ExternalDrive {
    let name: String
    let url: URL
    let kind: ExternalDeviceKind
    /// Volume UUID — Per-disk 설정 (ExcludedVolumes 등) 의 안정적 식별자.
    /// BSD/이름은 케이블/슬롯 변경에 따라 변하지만 UUID 는 디스크 파일시스템에 박혀있음.
    let volumeUUID: String?
    /// Time Machine 백업 디스크인지 여부. 자동 추출 default 제외 대상.
    let isTimeMachine: Bool
    fileprivate var menuVolume: MenuVolume? = nil

    fileprivate static func list(fromExternalDiskList diskList: DiskUtilExternalList) -> MountedExternalDrives {
        let fm = FileManager.default
        let diskImageMountPaths = DiskImages.mountedPathsOrNil()
        var infoCache: [String: [String: Any]] = [:]
        var drives: [ExternalDrive] = []
        var mountedWholeDiskBSDs = Set<String>()

        for entry in diskList.entries {
            guard let bsd = entry["DeviceIdentifier"] as? String else { continue }
            let isInternal = entry["OSInternal"] as? Bool ?? false
            if isInternal {
                let info = DiskUtilExternalList.info(for: bsd, cache: &infoCache)
                guard DiskUtilInfo.shouldIncludeAsExternalMedia(info, isInternal: true) else { continue }
            }
            if diskImageMountPaths == nil,
               DiskUtilExternalList.isDiskImage(entry: entry, cache: &infoCache) {
                log.debug("filter: disk image entry excluded bsd=\(bsd, privacy: .public)")
                continue
            }

            for volume in DiskUtilExternalList.userVolumes(in: entry) {
                guard let mountPoint = volume.mountPoint, !mountPoint.isEmpty else { continue }
                guard !(diskImageMountPaths?.contains(mountPoint) ?? false),
                      !DiskImages.isKnownDiskImageMountPath(mountPoint)
                else {
                    log.debug("filter: disk image mount excluded \(mountPoint, privacy: .public)")
                    continue
                }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: mountPoint, isDirectory: &isDir), isDir.boolValue else { continue }

                let url = URL(fileURLWithPath: mountPoint)
                drives.append(ExternalDrive(name: volume.name,
                                            url: url,
                                            kind: isInternal ? .sdCard : .disk,
                                            volumeUUID: volume.volumeUUID,
                                            isTimeMachine: isTimeMachineDisk(volumeURL: url)))
                mountedWholeDiskBSDs.insert(bsd)
            }
        }

        // `diskutil list -plist external` 은 built-in SDXC reader(내장 SDXC 리더)를
        // Internal 로 분류해 결과에서 제외한다. mountedVolumeURLs 에서 Secure Digital 이며
        // removable/ejectable 인 볼륨만 보충해 내장 SSD 제외 동작은 그대로 보존한다.
        var knownPaths = Set(drives.map { $0.url.standardizedFileURL.path })
        for drive in listInternalSecureDigitalFromMountedVolumes() {
            let path = drive.url.standardizedFileURL.path
            guard knownPaths.insert(path).inserted else { continue }
            drives.append(drive)
            if let bsd = drive.wholeDiskBSDName {
                mountedWholeDiskBSDs.insert(bsd)
            }
        }

        return MountedExternalDrives(drives: drives, mountedWholeDiskBSDs: mountedWholeDiskBSDs)
    }

    static func list() -> [ExternalDrive] {
        if let diskList = DiskUtilExternalList.load() {
            return list(fromExternalDiskList: diskList).drives
        }

        return listFromMountedVolumes()
    }

    fileprivate static func listFromMountedVolumes() -> [ExternalDrive] {
        let dmgPaths = DiskImages.mountedPathsOrNil()
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeUUIDStringKey,
            .volumeIsInternalKey,
            .volumeIsBrowsableKey,
            .volumeIsLocalKey
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else { return [] }

        var drives: [ExternalDrive] = []
        for url in urls {
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let isInternal  = v.volumeIsInternal  ?? false
            let isBrowsable = v.volumeIsBrowsable ?? false
            let isLocal     = v.volumeIsLocal     ?? false
            guard isBrowsable, isLocal else { continue }
            if isInternal, !isSupportedInternalSecureDigitalVolume(at: url) { continue }
            // DMG / sparseimage 제외 — Chrome.dmg 같은 마운트된 디스크 이미지가 같이 빠지면 사고
            guard !(dmgPaths?.contains(url.path) ?? false),
                  !DiskImages.isKnownDiskImageMountPath(url.path)
            else {
                log.debug("filter: DMG excluded \(url.path, privacy: .public)")
                continue
            }
            if dmgPaths == nil,
               DiskUtilInfo.busProtocol(in: DiskUtilInfo.plist(for: url.path, timeout: 1.0)) == "Disk Image" {
                log.debug("filter: disk image fallback excluded \(url.path, privacy: .public)")
                continue
            }
            let name = v.volumeName ?? url.lastPathComponent
            let isTM = isTimeMachineDisk(volumeURL: url)
            // diskutil 인벤토리 실패 fallback 에서도 Volume UUID 를 채워 ExcludedVolumes 매칭 /
            // autoExclude 영속화가 동작하게 한다 (예전엔 nil → 제외 무효화로 TM 오추출 위험).
            drives.append(ExternalDrive(name: name, url: url,
                                        kind: isInternal ? .sdCard : .disk,
                                        volumeUUID: v.volumeUUIDString,
                                        isTimeMachine: isTM))
        }
        return drives
    }

    /// `diskutil list -plist external` 에 나오지 않는 내장 SDXC reader 매체만 보충한다.
    /// Secure Digital + removable/ejectable 조건을 모두 통과해야 하므로 내장 SSD/시스템 볼륨은 제외된다.
    private static func listInternalSecureDigitalFromMountedVolumes() -> [ExternalDrive] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeUUIDStringKey,
            .volumeIsInternalKey,
            .volumeIsBrowsableKey,
            .volumeIsLocalKey
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else { return [] }

        var drives: [ExternalDrive] = []
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsInternal == true,
                  values.volumeIsBrowsable == true,
                  values.volumeIsLocal == true
            else { continue }
            guard isSupportedInternalSecureDigitalVolume(at: url) else { continue }

            drives.append(ExternalDrive(
                name: values.volumeName ?? url.lastPathComponent,
                url: url,
                kind: .sdCard,
                volumeUUID: values.volumeUUIDString,
                isTimeMachine: isTimeMachineDisk(volumeURL: url)
            ))
        }
        return drives
    }

    /// DA inventory(인벤토리)가 준비됐으면 외부 daemon 호출 없이 판정한다.
    /// 아직 준비 전이거나 삽입 race(경쟁 상태)로 경로가 없을 때만 diskutil fallback 을 쓴다.
    private static func isSupportedInternalSecureDigitalVolume(at url: URL) -> Bool {
        if let decision = DAInventory.shared.shouldIncludeMountedInternalMedia(at: url.path) {
            return decision
        }
        let info = DiskUtilInfo.plist(for: url.path, timeout: 1.0)
        return DiskUtilInfo.shouldIncludeAsExternalMedia(info, isInternal: true)
    }

    /// Time Machine 백업 디스크 식별 — file 존재 검사만.
    /// - APFS Time Machine: 루트의 `.com.apple.timemachine.donotpresent` 파일
    /// - Legacy HFS+: `Backups.backupdb/` 디렉토리
    fileprivate static func isTimeMachineDisk(volumeURL: URL) -> Bool {
        let fm = FileManager.default
        let marker1 = volumeURL.appendingPathComponent(".com.apple.timemachine.donotpresent")
        if fm.fileExists(atPath: marker1.path) { return true }

        let marker2 = volumeURL.appendingPathComponent("Backups.backupdb")
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: marker2.path, isDirectory: &isDir), isDir.boolValue {
            return true
        }
        return false
    }

    /// volume URL → whole disk BSD name. 예: /Volumes/SYSJO → "disk2"
    ///
    /// 재마운트용 식별자. statfs 의 `f_mntfromname` (예: "/dev/disk2s1") 에서
    /// partition suffix 제거해 whole disk 만 추출. `diskutil mountDisk <bsd>` 로
    /// 해당 디스크의 모든 마운트 가능한 partition 을 한 번에 mount 가능.
    var wholeDiskBSDName: String? {
        var stat = statfs()
        guard statfs(url.path, &stat) == 0 else { return nil }
        let dev = withUnsafeBytes(of: &stat.f_mntfromname) { raw -> String in
            String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
        }
        // "/dev/disk2s1" → "disk2"
        guard dev.hasPrefix("/dev/") else { return nil }
        let bsd = String(dev.dropFirst("/dev/".count))
        return BSDName.wholeDisk(from: bsd)
    }
}

// MARK: - Unmounted External Detection

/// 꽂혀있는데 마운트 안 된 외장 디스크.
/// 사용자가 추출 후 케이블 그대로 두거나, macOS 가 wake 후 자동 mount 못 한 경우.
struct UnmountedExternal {
    /// whole disk BSD name. 예: "disk2"
    let bsdName: String
    /// 표시용 이름. VolumeName 이 있으면 그것, 없으면 BSD.
    let displayName: String
    let kind: ExternalDeviceKind
    /// Present on the DA inventory path. The diskutil cold-start fallback leaves this nil and uses
    /// a live BSD existence check; cached DA rows require the exact IOMedia identity as well.
    let mediaRegistryEntryID: UInt64?

    init(bsdName: String,
         displayName: String,
         kind: ExternalDeviceKind,
         mediaRegistryEntryID: UInt64? = nil) {
        self.bsdName = bsdName
        self.displayName = displayName
        self.kind = kind
        self.mediaRegistryEntryID = mediaRegistryEntryID
    }

    /// `diskutil list -plist external` + `ExternalDrive.list()` 비교로 unmounted 외장 검출.
    ///
    /// **로직**:
    /// 1. 현재 마운트된 외장의 whole disk BSD set 수집 (`ExternalDrive.list()` 의 wholeDiskBSDName)
    /// 2. `diskutil list -plist external` 의 모든 OSInternal=false whole disk entry 검사
    /// 3. mountedBSDs 에 없는 entry 중 mountable sub-volume(VolumeName 있는 partition/APFSVolume) 가
    ///    하나라도 있는 것만 후보. RAID 멤버 디스크 같은 건 자동 제외.
    static func list(knownMountedBSDs: Set<String>? = nil) -> [UnmountedExternal] {
        let mountedBSDs: Set<String>
        if let knownMountedBSDs {
            mountedBSDs = knownMountedBSDs
        } else {
            mountedBSDs = Set(ExternalDrive.list().compactMap { $0.wholeDiskBSDName })
        }

        guard let diskList = DiskUtilExternalList.load() else { return [] }
        return list(fromExternalDiskList: diskList, knownMountedBSDs: mountedBSDs)
    }

    fileprivate static func list(fromExternalDiskList diskList: DiskUtilExternalList,
                                 knownMountedBSDs mountedBSDs: Set<String>) -> [UnmountedExternal] {
        var unmounted: [UnmountedExternal] = []
        for entry in diskList.entries {
            guard let bsd = entry["DeviceIdentifier"] as? String else { continue }
            if let internalFlag = entry["OSInternal"] as? Bool, internalFlag { continue }
            if mountedBSDs.contains(bsd) { continue }

            let volumes = DiskUtilExternalList.userVolumes(in: entry)
            guard !volumes.contains(where: { ($0.mountPoint ?? "").isEmpty == false }),
                  let volume = volumes.first
            else { continue }

            // An unmounted Simulator APFS volume has no mount path to identify it by.
            // Its bus is "Disk Image", while an APFS container on a USB SSD reports "USB".
            let info = DiskUtilInfo.plist(for: bsd, timeout: 1.0)
            guard let bus = DiskUtilInfo.busProtocol(in: info), !bus.isEmpty,
                  bus != "Disk Image", bus != "Virtual Interface" else { continue }
            unmounted.append(UnmountedExternal(bsdName: bsd, displayName: volume.name, kind: .disk))
        }
        log.info("UnmountedExternal.list: found \(unmounted.count, privacy: .public) candidates = \(unmounted.map { "\($0.displayName)(\($0.bsdName))" }, privacy: .public)")
        return unmounted
    }

}

// MARK: - DA-Event-Driven Disk Inventory

/// 외장 디스크 인벤토리 — DiskArbitration 콜백으로 실시간 갱신하는 in-process 캐시.
///
/// **목적**: `diskutil list -plist external` shellout 제거. SD 카드 등 새 디스크 삽입 직후
/// macOS 의 `storagekitd` 가 프로빙으로 바빠 `diskutil` 호출이 3초 timeout 나는 문제 회피.
/// DA 콜백은 외부 daemon 의존성 없이 in-process 로 도착해 SD 인덱싱과 무관하게 즉시 반영.
///
/// 사용:
/// - 앱 launch 시 `start()` 1회 호출 (DA 세션 등록 + 기존 디스크 enumeration).
/// - `snapshot()` — mounted/unmounted 외장 목록. ready 전엔 nil → 호출자가 diskutil fallback.
/// - `isVolumePresent(at:)` — legacy manual eject 의 중복 volume 결과 보정용 조회.
private enum DAInventoryChange {
    case mountedExternal
    case other
}

private final class DAInventory {
    static let shared = DAInventory()

    fileprivate struct DiskInfo {
        let bsd: String
        let wholeDiskBSD: String
        let mediaRegistryEntryID: UInt64?
        let isWholeDisk: Bool
        let isInternal: Bool
        let isRemovable: Bool?
        let isEjectable: Bool?
        let busProtocol: String?
        let mountPath: String?
        let volumeName: String?
        let volumeUUID: String?
        let mediaContent: String?
        var menuVolume: MenuVolume? = nil

        var mountedVolume: (url: URL, name: String, isEjectTarget: Bool)? {
            guard let path = mountPath, !path.isEmpty else { return nil }
            let url = URL(fileURLWithPath: path)
            let name = volumeName.flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent
            let helper = SystemVolumeFilter.names.contains(name)
                || mediaContent.map(SystemVolumeFilter.contents.contains) == true
                || DiskImages.isKnownDiskImageMountPath(path)
            return (url, name, !helper)
        }

        var isTimeMachine: Bool {
            guard let mountPath else { return false }
            if ExternalDrive.isTimeMachineDisk(volumeURL: URL(fileURLWithPath: mountPath)) { return true }
            guard let mediaRegistryEntryID, let match = IORegistryEntryIDMatching(mediaRegistryEntryID) else { return false }
            let media = IOServiceGetMatchingService(kIOMainPortDefault, match)
            guard media != 0 else { return false }
            defer { IOObjectRelease(media) }
            let roles = IORegistryEntryCreateCFProperty(media, "Role" as CFString, nil, 0)?.takeRetainedValue() as? [String]
            return roles?.contains("Backup") == true
        }
    }

    private let lock = NSLock()
    private var disks: [String: DiskInfo] = [:]
    private var ready = false
    /// mount/disappear callback 경계의 세대. snapshot 계산 중 새 이벤트가 들어오면 오래된
    /// mounted activity filter/count 결과를 main에 적용하지 않도록 기존 lock으로 보호한다.
    private var inventoryRevision: UInt64 = 0
    private var session: DASession?
    private let queue = DispatchQueue(label: "com.yongza.ejectdrives.da-inventory", qos: .utility)
    /// DA queue 전용 상태. BSD 이름은 재연결 시 재사용될 수 있으므로 appearance generation 과
    /// 함께 식별하고, 같은 physical generation 에는 unmount 요청을 하나만 둔다.
    private var nextPhysicalGeneration: UInt64 = 0
    private var physicalGenerations: [String: UInt64] = [:]
    private var physicalRegistryEntryIDs: [String: UInt64] = [:]
    /// A force request may be submitted while its normal Whole request is still pending after the
    /// two-second watchdog. Keep both exact requests until their real callback/disconnect terminal.
    private var pendingSleepUnmounts: [SleepDAPhysicalToken: [PendingSleepDAUnmount]] = [:]

    /// One lid batch, read and written only on the serial DA queue. Never share a protection
    /// verdict, a force preparation, or an inventory from a previous eject attempt.
    final class LidUnmountBatch {
        fileprivate var entries: [MountedDiskScope.Entry] = []
        fileprivate var revision: UInt64?
        fileprivate var mounted: [String: DiskInfo]?
        fileprivate var wholeIDs: [String: UInt64] = [:]
        fileprivate var backing: [String: (store: String, id: UInt64)] = [:]
    }
    // The command gate serializes new submissions. Reading the pending flag on
    // main must not drain the whole DA queue while another disk is responding.
    private var mountPending = false
    private var pendingWakeMounts: [SleepDAPhysicalToken: PendingSleepDAMount] = [:] {
        didSet {
            lock.lock()
            mountPending = !pendingWakeMounts.isEmpty
            lock.unlock()
        }
    }
    /// mounted activity/count에 영향을 주는 인벤토리가 바뀔 때마다 호출.
    /// **DA 큐에서 호출됨** — consumer 가 main hop + debounce 처리할 것.
    /// unmounted entry의 count와 무관한 description 변경에는 호출하지 않는다.
    var onInventoryChanged: ((DAInventoryChange) -> Void)?
    /// Reports connection identity even before mounting, independently of the cache delta. This
    /// distinguishes hotplug from manually mounting a disk that was already connected while open.
    /// The episode belongs to the connection, not to the latest description of its volume.
    var onExternalMediaObserved: ((String?, SleepRemountTarget, UInt64?) -> Void)?

    // DA queue only. Learn layouts from mounted volumes so the approval callback never needs
    // to mount a disk to discover Time Machine markers. Unknown layouts take the existing path.
    private struct MountedSSDLeaf: Equatable {
        let bsd: String
        let wholeBSD: String
        let generation: UInt64
        let wholeID: UInt64
        let mediaID: UInt64
        let path: String
    }
    private struct SSDLayout {
        var media = Set<String>()
        var volumes = Set<String>()
        // Connection-specific evidence is used only to avoid relearning a mounted layout.
        // On reconnect, approval always walks the live tree and compares its UUIDs.
        var learned: [String: MountedSSDLeaf] = [:]
    }
    private var knownSSDLayouts: [String: SSDLayout] = [:]
    private var startupMediaIDs: Set<UInt64>?
    private var connectionLidEpisodes: [String: UInt64] = [:]
    var closedLidEpisode: (() -> UInt64?)?
    var deferReconnectMount: ((SleepRemountTarget, UInt64) -> Bool)?

    /// mounted activity/count에 영향을 주는 cache 변경을 revision과 같은 lock 경계에서 기록한다.
    /// unmounted entry의 단순 description 변경은 UI filter와 무관하므로 revision을 소비하지 않는다.
    private func cacheDiskInfo(_ info: DiskInfo) -> (previous: DiskInfo?, changed: Bool) {
        lock.lock()
        let previous = disks[info.bsd]
        let changed = previous?.mountPath != info.mountPath
            || (info.mountPath != nil && (
                previous?.wholeDiskBSD != info.wholeDiskBSD
                    || previous?.mediaRegistryEntryID != info.mediaRegistryEntryID
                    || previous?.volumeUUID != info.volumeUUID
                    || previous?.volumeName != info.volumeName
                    || previous?.isInternal != info.isInternal
                    || previous?.isRemovable != info.isRemovable
                    || previous?.isEjectable != info.isEjectable
                    || previous?.busProtocol != info.busProtocol
            ))
        var stored = info
        if info.mountPath != nil {
            let identity = physicalGenerations[info.wholeDiskBSD].flatMap { generation in
                physicalRegistryEntryIDs[info.wholeDiskBSD].map {
                    SleepDiskIdentity(wholeDiskBSD: info.wholeDiskBSD, generation: generation, mediaRegistryEntryID: $0)
                }
            }
            if !changed, let existing = previous?.menuVolume,
               existing.identity == identity || (existing.identity == nil && info.mediaRegistryEntryID != nil) {
                if let identity { existing.identification.finishOnce(identity) }
                stored.menuVolume = existing
            } else {
                stored.menuVolume = MenuVolume(identity: identity, bsd: info.bsd) { info.isTimeMachine }
            }
        }
        disks[info.bsd] = stored
        if changed {
            inventoryRevision &+= 1
        }
        lock.unlock()
        return (previous, changed)
    }

    func start() {
        queue.async { [weak self] in self?.startOnQueue() }
    }

    private func startOnQueue() {
        guard session == nil else { return }
        // DA reports existing and newly attached disks through the same appeared callback.
        // Take the baseline before registering, independently of the menu's ready flag.
        startupMediaIDs = Self.currentMediaIDs()
        guard let s = DASessionCreate(kCFAllocatorDefault) else {
            log.error("DAInventory: DASessionCreate failed")
            return
        }
        session = s

        let ctx = Unmanaged.passUnretained(self).toOpaque()

        DARegisterDiskMountApprovalCallback(s, nil, { disk, context in
            guard let context else { return nil }
            let inventory = Unmanaged<DAInventory>.fromOpaque(context).takeUnretainedValue()
            return inventory.approveMount(disk)
        }, ctx)

        DARegisterDiskAppearedCallback(s, nil, { (disk, ctx) in
            guard let ctx else { return }
            let inv = Unmanaged<DAInventory>.fromOpaque(ctx).takeUnretainedValue()
            inv.handleAppearedOrChanged(disk: disk, kind: "appeared")
        }, ctx)

        DARegisterDiskDisappearedCallback(s, nil, { (disk, ctx) in
            guard let ctx else { return }
            let inv = Unmanaged<DAInventory>.fromOpaque(ctx).takeUnretainedValue()
            inv.handleDisappeared(disk: disk)
        }, ctx)

        DARegisterDiskDescriptionChangedCallback(s, nil, nil, { (disk, _, ctx) in
            guard let ctx else { return }
            let inv = Unmanaged<DAInventory>.fromOpaque(ctx).takeUnretainedValue()
            inv.handleAppearedOrChanged(disk: disk, kind: "changed")
        }, ctx)

        DASessionSetDispatchQueue(s, queue)

        // DA 는 등록 직후 모든 기존 disk 에 대해 appeared 이벤트를 즉시 보낸다.
        // 0.5s 후 ready 마킹 — 그 전엔 snapshot() 이 nil 반환해 호출자가 diskutil fallback 으로.
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.markReady()
        }
        log.notice("DAInventory: started")
    }

    // Accessed only on the DA queue. Early mounted-only queries may set ready before
    // the appeared callbacks for unmounted disks have completed.
    private var initialScanComplete = false
    private var afterInitialScan: (() -> Void)?

    func recoverClosedLidTargets(_ record: ClosedLidRemountRecord,
                                 completion: @escaping (Set<SleepRemountTarget>) -> Void) {
        queue.async { [weak self] in
            guard let self, self.session != nil else { completion([]); return }
            let scan = { [weak self] in
                guard let self, let mounted = self.currentMountedDiskInfosOnQueue(), !mounted.isEmpty else {
                    completion([])
                    return
                }
                let mountedDisks = Set(mounted.values.map(\.wholeDiskBSD))
                self.lock.lock()
                let snapshot = self.disks
                self.lock.unlock()
                let external = Self.externalGroups(in: snapshot)
                var result = Set<SleepRemountTarget>()
                for saved in record.connections {
                    let bsd = saved.wholeDiskBSD
                    guard let group = external[bsd], group.allSatisfy({ $0.mountPath == nil }),
                          let generation = self.physicalGenerations[bsd],
                          self.physicalRegistryEntryIDs[bsd] == saved.mediaRegistryEntryID,
                          self.currentIOMediaRegistryEntryID(bsd: bsd) == saved.mediaRegistryEntryID else { continue }
                    let target = SleepRemountTarget(wholeDiskBSD: bsd, physicalGeneration: generation,
                                                    mediaRegistryEntryID: saved.mediaRegistryEntryID)
                    if record.matches(target, mountedWholeDisks: mountedDisks) { result.insert(target) }
                }
                completion(result)
            }
            if self.initialScanComplete { scan() } else { self.afterInitialScan = scan }
        }
    }

    private func markReady() {
        if startupMediaIDs == nil { startupMediaIDs = Self.currentMediaIDs() }
        lock.lock()
        let count = disks.count
        let mounted = disks.values.filter { $0.mountPath != nil }.count
        ready = true
        lock.unlock()
        log.notice("DAInventory: ready disks=\(count, privacy: .public) mounted=\(mounted, privacy: .public)")
        initialScanComplete = true
        let pending = afterInitialScan
        afterInitialScan = nil
        pending?()
    }

    private func handleAppearedOrChanged(disk: DADisk, kind: String) {
        guard let info = parseDescription(disk: disk) else { return }
        let identity = bindCurrentPhysicalIdentityOnQueue(info.wholeDiskBSD)
        let cached = cacheDiskInfo(info)
        if identity != nil { bindUnresolvedMenuVolumes(on: info.wholeDiskBSD) }
        let prevMount = cached.previous?.mountPath
        if ExternalMediaPolicy.shouldInclude(isInternal: info.isInternal,
                                             busProtocol: info.busProtocol,
                                             isRemovable: info.isRemovable,
                                             isEjectable: info.isEjectable),
           info.busProtocol != "Disk Image", info.busProtocol != "Virtual Interface",
           let identity {
            onExternalMediaObserved?(info.mountPath == nil ? nil : info.bsd, SleepRemountTarget(
                wholeDiskBSD: identity.wholeDiskBSD,
                physicalGeneration: identity.generation,
                mediaRegistryEntryID: identity.mediaRegistryEntryID
            ), connectionLidEpisodes[info.wholeDiskBSD])
        }
        if (kind == "appeared" || prevMount != info.mountPath), info.mountPath != nil, isExternalDrive(info) {
            rememberMountedSSDLayout(info)
        }
        if prevMount != info.mountPath {
            log.info("DAInventory: \(kind, privacy: .public) bsd=\(info.bsd, privacy: .public) name=\(info.volumeName ?? "-", privacy: .public) mount=\(info.mountPath ?? "-", privacy: .public) was=\(prevMount ?? "-", privacy: .public) protocol=\(info.busProtocol ?? "-", privacy: .public) internal=\(info.isInternal, privacy: .public)")
            let mountedExternal = prevMount == nil
                && info.mountPath != nil
                && ExternalMediaPolicy.shouldInclude(
                    isInternal: info.isInternal,
                    busProtocol: info.busProtocol,
                    isRemovable: info.isRemovable,
                    isEjectable: info.isEjectable
                )
                && info.busProtocol != "Disk Image"
                && info.busProtocol != "Virtual Interface"
            onInventoryChanged?(mountedExternal ? .mountedExternal : .other)
        } else if cached.changed {
            onInventoryChanged?(.other)
        } else {
            log.debug("DAInventory: \(kind, privacy: .public) bsd=\(info.bsd, privacy: .public) name=\(info.volumeName ?? "-", privacy: .public) mount=\(info.mountPath ?? "-", privacy: .public)")
        }
    }

    // A mounted child can appear before its whole medium. Only enable an open
    // row when the child's original registry entry is still present.
    private func bindUnresolvedMenuVolumes(on wholeBSD: String) {
        lock.lock()
        let pending = disks.values.filter {
            $0.wholeDiskBSD == wholeBSD && $0.mountPath != nil && $0.menuVolume?.identity == nil
        }
        lock.unlock()
        for var child in pending {
            guard let entry = child.mediaRegistryEntryID,
                  currentIOMediaRegistryEntryID(bsd: child.bsd) == entry else { continue }
            child.menuVolume = nil
            _ = cacheDiskInfo(child)
        }
    }

    private func isExternalDrive(_ info: DiskInfo) -> Bool {
        !info.isInternal && info.busProtocol != nil &&
            !["Disk Image", "Virtual Interface", "Secure Digital"].contains(info.busProtocol)
    }

    private func mountedSSDLeaf(_ info: DiskInfo) -> MountedSSDLeaf? {
        guard let id = info.mediaRegistryEntryID, let path = info.mountPath,
              let generation = physicalGenerations[info.wholeDiskBSD],
              let wholeID = physicalRegistryEntryIDs[info.wholeDiskBSD] else { return nil }
        return MountedSSDLeaf(bsd: info.bsd, wholeBSD: info.wholeDiskBSD,
                              generation: generation, wholeID: wholeID, mediaID: id, path: path)
    }

    // A permission error or an unreadable marker is not evidence of ordinary storage.
    private static func hasNoBackupMarkers(at path: String) -> Bool {
        for marker in [".com.apple.timemachine.donotpresent", "Backups.backupdb"] {
            var st = stat()
            guard lstat((path as NSString).appendingPathComponent(marker), &st) != 0,
                  errno == ENOENT else { return false }
        }
        return true
    }

    /// Read the physical device tree, including other APFS containers and unmounted partitions.
    /// Reconnecting through a different port may change every BSD name; UUIDs survive it.
    private func ssdLayout(for info: DiskInfo, checkMountedMarkers: Bool) -> SSDLayout? {
        let stores = AppDelegate.physicalWholeDiskResolution(bsd: info.bsd)
        guard stores.isComplete, stores.disks.count == 1, let bsd = stores.disks.first,
              let match = IOBSDNameMatching(kIOMainPortDefault, 0, bsd), let session else { return nil }
        let root = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        func parentDictionary(_ key: String) -> [String: Any]? {
            IORegistryEntrySearchCFProperty(root, kIOServicePlane, key as CFString, nil,
                IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively)) as? [String: Any]
        }
        guard let physicalDisk = DADiskCreateFromIOMedia(nil, session, root),
              let description = DADiskCopyDescription(physicalDisk) as NSDictionary? else { return nil }
        let location = parentDictionary("Protocol Characteristics")?["Physical Interconnect Location"] as? String
        let external = (description[kDADiskDescriptionDeviceInternalKey] as? Bool).map { !$0 } ?? (location == "External")
        guard external else { return nil }
        let characteristics = parentDictionary("Device Characteristics")
        let medium = characteristics?["Medium Type"] as? String
        let model = characteristics?["Product Name"] as? String ?? ""
        guard medium == "Solid State" || (medium == nil && model.uppercased().contains("SSD")) else { return nil }

        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(root, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively),
                                            &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        var layout = SSDLayout()
        func include(_ service: io_service_t) -> Bool {
            func property(_ key: String) -> Any? {
                IORegistryEntryCreateCFProperty(service, key as CFString, nil, 0)?.takeRetainedValue()
            }
            guard let leaf = property("Leaf") as? Bool, let content = property("Content") as? String else { return false }
            if service != root {
                guard let uuid = property("UUID") as? String else { return false }
                layout.media.insert(content + "/" + uuid)
            }
            guard leaf else { return true }
            guard let disk = DADiskCreateFromIOMedia(nil, session, service),
                  let volume = parseDescription(disk: disk) else { return false }
            if ExcludedVolumes.isExcluded(volume.volumeUUID) { return false }
            if content == "EFI" || content == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B" { return true }
            // Only ordinary APFS data volumes (role 0) are eligible. Backup, helper and
            // unknown roles, including unmounted siblings, keep the entire device on the old path.
            if IOObjectConformsTo(service, "AppleAPFSVolume") != 0 {
                guard (property("RoleValue") as? NSNumber)?.intValue == 0 else { return false }
            } else {
                // HFS backup markers and unknown filesystems need the existing post-mount check.
                guard let desc = DADiskCopyDescription(disk) as NSDictionary?,
                      let kind = desc[kDADiskDescriptionVolumeKindKey] as? String,
                      ["exfat", "msdos"].contains(kind.lowercased()) else { return false }
            }
            guard let uuid = volume.volumeUUID, layout.volumes.insert(uuid).inserted else { return false }
            if checkMountedMarkers {
                guard let path = volume.mountPath, Self.hasNoBackupMarkers(at: path) else { return false }
                layout.learned[uuid] = mountedSSDLeaf(volume)
            }
            return true
        }
        // DA description lookups can attach a transient IOUserClient under this very tree.
        // Finish the registry walk before doing those lookups; retry an invalidated walk once.
        var media: [io_service_t] = []
        defer { media.forEach { IOObjectRelease($0) } }
        for attempt in 0...1 {
            while case let service = IOIteratorNext(iterator), service != 0 {
                if IOObjectConformsTo(service, "IOMedia") != 0 { media.append(service) }
                else { IOObjectRelease(service) }
            }
            if IOIteratorIsValid(iterator) != 0 { break }
            guard attempt == 0 else { return nil }
            media.forEach { IOObjectRelease($0) }
            media.removeAll()
            IOIteratorReset(iterator)
        }
        guard include(root), media.allSatisfy(include), !layout.volumes.isEmpty else { return nil }
        return layout
    }

    private func forgetSSDLayout(_ layout: SSDLayout) {
        for sibling in layout.volumes { knownSSDLayouts.removeValue(forKey: sibling) }
    }

    private func rememberMountedSSDLayout(_ info: DiskInfo) {
        guard let uuid = info.volumeUUID else { return }
        if let old = knownSSDLayouts[uuid] { forgetSSDLayout(old) }
        guard let layout = ssdLayout(for: info, checkMountedMarkers: true),
              layout.volumes.contains(uuid) else { return }
        for sibling in layout.volumes { knownSSDLayouts[sibling] = layout }
    }

    private func stillMounted(_ layout: SSDLayout, group: [DiskInfo]) -> Bool {
        guard group.count == layout.volumes.count,
              Set(group.compactMap(\.volumeUUID)) == layout.volumes else { return false }
        return group.allSatisfy { info in
            guard let uuid = info.volumeUUID, let leaf = layout.learned[uuid],
                  mountedSSDLeaf(info) == leaf else { return false }
            return currentIOMediaRegistryEntryID(bsd: leaf.bsd) == leaf.mediaID
                && currentIOMediaRegistryEntryID(bsd: leaf.wholeBSD) == leaf.wholeID
        }
    }

    private static func stillOrdinaryStorage(_ leaf: MountedSSDLeaf) -> Bool {
        guard let match = IORegistryEntryIDMatching(leaf.mediaID) else { return false }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard media != 0 else { return false }
        defer { IOObjectRelease(media) }
        if IOObjectConformsTo(media, "AppleAPFSVolume") != 0 {
            let role = IORegistryEntryCreateCFProperty(media, "RoleValue" as CFString, nil, 0)?.takeRetainedValue()
            guard (role as? NSNumber)?.intValue == 0 else { return false }
        }
        return hasNoBackupMarkers(at: leaf.path)
    }

    // Only for a complete lid snapshot. Recheck every sibling before unmount, even if DA
    // delivered no changes since mount. Never reuse the result of a backup/exclusion check.
    private func refreshLidSSDLayouts(in mounted: [String: DiskInfo]) {
        let wholes = Dictionary(grouping: mounted.values.filter(isExternalDrive), by: \.wholeDiskBSD)
        var groups: [String: [DiskInfo]] = [:]
        for (whole, volumes) in wholes {
            // A newly mounted sibling can be in a different synthesized APFS container.
            // Never decide which previous layout to evict from an arbitrary first volume.
            if wholes.count == 1 {
                groups[whole] = volumes
            } else if let stores = AppDelegate.protectionStores(for: whole), stores.count == 1,
                      let store = stores.first {
                groups[store, default: []] += volumes
            } else {
                // Unknown or multi-store devices cannot take the learned SSD shortcut.
                forgetLayouts(in: volumes)
            }
        }
        for group in groups.values {
            guard let info = group.first(where: { $0.volumeUUID != nil }),
                  let uuid = info.volumeUUID else { continue }
            if let layout = knownSSDLayouts[uuid], stillMounted(layout, group: group) {
                if layout.learned.contains(where: { key, leaf in
                    ExcludedVolumes.isExcluded(key) || !Self.stillOrdinaryStorage(leaf)
                }) {
                    forgetSSDLayout(layout)
                }
            } else {
                // Cold start, changed membership (including a UUID-less sibling), or BSD reuse.
                forgetLayouts(in: group)
                rememberMountedSSDLayout(info)
            }
        }
    }

    private func forgetLayouts(in group: [DiskInfo]) {
        for uuid in group.compactMap(\.volumeUUID) {
            if let old = knownSSDLayouts[uuid] { forgetSSDLayout(old) }
        }
    }

    private func approveMount(_ disk: DADisk) -> Unmanaged<DADissenter>? {
        guard LidCloseEject.allowsEject, closedLidEpisode?() != nil,
              let info = parseDescription(disk: disk), isExternalDrive(info),
              let uuid = info.volumeUUID, let known = knownSSDLayouts[uuid],
              let identity = bindCurrentPhysicalIdentityOnQueue(info.wholeDiskBSD),
              let episode = connectionLidEpisodes[info.wholeDiskBSD],
              let current = ssdLayout(for: info, checkMountedMarkers: false),
              current.media == known.media, current.volumes == known.volumes else { return nil }
        let target = SleepRemountTarget(wholeDiskBSD: identity.wholeDiskBSD, physicalGeneration: identity.generation,
                                       mediaRegistryEntryID: identity.mediaRegistryEntryID)
        guard deferReconnectMount?(target, episode) == true else { return nil }
        log.notice("DAInventory: deferred SSD mount until lid open target=\(target.wholeDiskBSD, privacy: .public) generation=\(identity.generation, privacy: .public)")
        return .passRetained(DADissenterCreate(nil, DAReturn(kDAReturnNotPermitted), nil))
    }

    private func handleDisappeared(disk: DADisk) {
        guard let bsdC = DADiskGetBSDName(disk) else { return }
        let bsd = String(cString: bsdC)
        lock.lock()
        let removed = disks.removeValue(forKey: bsd)
        if removed != nil {
            inventoryRevision &+= 1
        }
        let wholeBSD = removed?.wholeDiskBSD ?? BSDName.wholeDisk(from: bsd) ?? bsd
        lock.unlock()
        // A child can disappear even when it was never cached (for example an APFS
        // snapshot). Conversely, cached children may outlive a cable disconnect.
        if physicalRegistryEntryIDs[wholeBSD] == nil &&
            (bsd == wholeBSD || currentIOMediaRegistryEntryID(bsd: wholeBSD) == nil) {
            // An unresolved generation cannot own a DA request, but its connection may end.
            connectionLidEpisodes.removeValue(forKey: wholeBSD)
            physicalGenerations.removeValue(forKey: wholeBSD)
        } else if let generation = physicalGenerations[wholeBSD],
           let entryID = physicalRegistryEntryIDs[wholeBSD],
           SleepMediaDeparturePolicy.invalidatesConnection(
            disappeared: bsd, whole: wholeBSD, expectedEntry: entryID,
            currentEntry: currentIOMediaRegistryEntryID(bsd: wholeBSD)) {
            let token = SleepDAPhysicalToken(wholeDiskBSD: wholeBSD,
                                             generation: generation,
                                             mediaRegistryEntryID: entryID)
            for request in pendingSleepUnmounts.removeValue(forKey: token) ?? []
            where request.finishOnce(.disconnectedBeforeCallback) {
                log.error("DAInventory: sleep unmount physical media disappeared before callback target=\(request.target, privacy: .public) generation=\(generation, privacy: .public) mode=\(request.modeLabel, privacy: .public)")
            }
            if let mountRequest = pendingWakeMounts.removeValue(forKey: token),
               mountRequest.finishOnce(.identityChangedBeforeCallback) {
                log.error("DAInventory: wake mount physical media disappeared before callback whole=\(wholeBSD, privacy: .public) generation=\(generation, privacy: .public)")
            }
            connectionLidEpisodes.removeValue(forKey: wholeBSD)
            physicalGenerations.removeValue(forKey: wholeBSD)
            physicalRegistryEntryIDs.removeValue(forKey: wholeBSD)
        }
        if let removed {
            log.info("DAInventory: disappeared bsd=\(bsd, privacy: .public) name=\(removed.volumeName ?? "-", privacy: .public)")
            onInventoryChanged?(.other)   // 디스크 사라짐 → consumer 가 count 재계산
        } else {
            log.debug("DAInventory: disappeared untracked bsd=\(bsd, privacy: .public) whole=\(wholeBSD, privacy: .public)")
        }
    }

    /// Sleep/lid 자동 보호 전용 unmount. Persistent serial DA session 을 사용해 callback 과
    /// disappeared 사건의 순서를 한 큐에서 판정한다. timeout 은 DA 요청 취소가 아니므로
    /// 요청은 pending 으로 남고, 같은 physical generation 의 다음 caller 는 이를 join 한다.
    func unmountForSleep(volumePath: String,
                         isSingleManualEject: Bool,
                         wholeDiskBSDName: String?,
                         expectedGeneration: UInt64?,
                         expectedMediaRegistryEntryID: UInt64?,
                         expectedMountedVolumeBSDs: Set<String>?,
                         enforceProtectionClosure: Bool,
                         force: Bool,
                         requestKey: SleepUnmountGroupKey,
                         forceClaimLedger: SleepEpisodeForceClaimLedger?,
                         timeout: TimeInterval,
                         submissionDeadline: Date?,
                         operationID: String,
                         context: String,
                         lidBatch: LidUnmountBatch? = nil,
                         submissionAuthorizer: SleepDAUnmountSubmissionAuthorizer? = nil)
        -> SleepDAUnmountWaitResult {
        let preparation = SleepDAUnmountPreparation(
            requestKey: requestKey,
            isSingleManualEject: isSingleManualEject,
            volumePath: volumePath,
            wholeDiskBSDName: wholeDiskBSDName,
            expectedGeneration: expectedGeneration,
            expectedMediaRegistryEntryID: expectedMediaRegistryEntryID,
            expectedMountedVolumeBSDs: expectedMountedVolumeBSDs,
            enforceProtectionClosure: enforceProtectionClosure,
            force: force,
            forceClaimLedger: forceClaimLedger,
            timeout: timeout,
            submissionDeadline: submissionDeadline,
            operationID: operationID,
            context: context,
            submissionAuthorizer: submissionAuthorizer
        )
        var prepared = queue.sync {
            prepareSleepUnmountOnQueue(preparation, lidBatch: lidBatch)
        }
        if case let .needsPins(identities) = prepared {
            // Already on this disk's worker. Leave DA free to deliver normal completions,
            // disconnects and other drives' submissions while the filesystem responds.
            dispatchPrecondition(condition: .notOnQueue(queue))
            guard let mounts = pinMounts(identities, for: preparation) else {
                return .unavailable("mount identity changed or deadline expired during force preparation")
            }
            prepared = queue.sync {
                prepareSleepUnmountOnQueue(preparation, lidBatch: lidBatch, pinnedInput: mounts)
            }
        }
        return waitForPreparedSleepUnmount(prepared, timeout: timeout)
    }

    /// Forced sleep validates and submits every independent normal request in one DA-queue turn.
    /// Because DA callbacks and description changes use this same serial queue, an early clean
    /// unmount cannot mutate the captured inventory generation before the remaining submissions.
    func prepareForcedSleepUnmountBatch(
        _ preparations: [SleepDAUnmountPreparation],
        finalDenialReasons: () -> [String?]
    ) -> [PreparedSleepDAUnmount] {
        queue.sync {
            ForcedSleepSubmissionWavePolicy.prepareAuthorizeThenSubmit(
                count: preparations.count,
                prepare: { index in
                    // Phase 1 prepares identities/barriers without starting an OS unmount.
                    self.prepareSleepUnmountOnQueue(
                        preparations[index],
                        deferRequestSubmission: true
                    )
                },
                authorize: { staged in
                    // Phase 2 takes one latest global protection/backing/activity snapshot and
                    // decides every request before the first destructive call.
                    let reasons = finalDenialReasons()
                    guard reasons.count == staged.count else {
                        return staged.map { item in
                            if case let .deferred(_, _, abandon) = item { abandon() }
                            return .unavailable(
                                "forced-sleep final batch authorization was incomplete"
                            )
                        }
                    }
                    return staged.enumerated().map { index, item in
                        let submissionGateReason: String?
                        if !ForcedSleepEject.allowsEject {
                            submissionGateReason =
                                "forced-sleep experiment was disabled before the request wave"
                        } else if let deadline = preparations[index].submissionDeadline,
                                  !ForcedSleepDestructiveSubmissionPolicy.allows(
                                    isEnabled: true,
                                    remainingBudget: deadline.timeIntervalSinceNow
                                  ) {
                            submissionGateReason =
                                "forced-sleep deadline expired before the prepared request wave"
                        } else {
                            submissionGateReason = nil
                        }
                        let reason = reasons[index] ?? submissionGateReason
                        guard let reason else { return item }
                        if case let .deferred(_, _, abandon) = item { abandon() }
                        return .unavailable(reason)
                    }
                },
                submit: { index, item in
                    // Phase 3 starts every still-authorized normal request. DA callbacks and
                    // description events cannot run until this serial queue turn returns.
                    guard case let .deferred(request, submit, abandon) = item else { return item }
                    let isEnabled = ForcedSleepEject.allowsEject
                    if let deadline = preparations[index].submissionDeadline,
                       !ForcedSleepDestructiveSubmissionPolicy.allows(
                           isEnabled: isEnabled,
                           remainingBudget: deadline.timeIntervalSinceNow
                       ) {
                        abandon()
                        return .unavailable(
                            isEnabled
                                ? "forced-sleep deadline expired at destructive submission"
                                : "forced-sleep experiment was disabled at destructive submission"
                        )
                    }
                    submit()
                    return .request(request)
                }
            )
        }
    }

    func waitForPreparedSleepUnmount(
        _ prepared: PreparedSleepDAUnmount,
        timeout: TimeInterval
    ) -> SleepDAUnmountWaitResult {
        guard case let .request(request) = prepared else {
            if case let .unavailable(reason) = prepared { return .unavailable(reason) }
            return .unavailable("DA unmount request unavailable")
        }
        return request.wait(timeout: timeout)
    }

    // Uses only immutable input and live IOMedia lookups. ARC closes partially opened,
    // rejected and redundant (joined) handles before the caller waits for a callback.
    private func pinMounts(_ identities: [SleepMountPin],
                           for preparation: SleepDAUnmountPreparation) -> SleepPinnedMounts? {
        guard let wholeBSD = preparation.wholeDiskBSDName,
              let wholeID = preparation.expectedMediaRegistryEntryID else { return nil }
        func isCurrent() -> Bool {
            (preparation.submissionDeadline.map { $0 > Date() } ?? true)
                && currentIOMediaRegistryEntryID(bsd: wholeBSD) == wholeID
        }
        var handles: [FileHandle] = []
        for identity in identities {
            guard isCurrent() else { return nil }
            let path = identity.path
            let fd = open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                // No kernel unmount was attempted. DA retains its own privileges.
                handles.removeAll()
                break
            }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var fs = statfs()
            guard fstatfs(fd, &fs) == 0,
                  withUnsafeBytes(of: &fs.f_mntfromname, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == "/dev/" + identity.bsd,
                  let entry = identity.mediaID,
                  currentIOMediaRegistryEntryID(bsd: identity.bsd) == entry else { return nil }
            handles.append(handle)
        }
        guard isCurrent() else { return nil }
        return SleepPinnedMounts(identities: Set(identities), handles: handles)
    }

    /// Must run on `queue`. This contains the complete identity/protection/submission boundary but
    /// never waits, allowing a caller to prepare several requests atomically before callbacks run.
    private func prepareSleepUnmountOnQueue(
        _ preparation: SleepDAUnmountPreparation,
        lidBatch: LidUnmountBatch? = nil,
        pinnedInput: SleepPinnedMounts? = nil,
        deferRequestSubmission: Bool = false
    ) -> PreparedSleepDAUnmount {
        if session == nil {
            startOnQueue()
        }
        guard let session else { return .unavailable("DASession unavailable") }
        guard let wholeBSD = preparation.wholeDiskBSDName,
              !wholeBSD.isEmpty,
              let expectedGeneration = preparation.expectedGeneration,
              let expectedMediaRegistryEntryID = preparation.expectedMediaRegistryEntryID,
              let expectedMountedVolumeBSDs = preparation.expectedMountedVolumeBSDs else {
            return .unavailable("stable whole-disk identity unavailable")
        }
        guard physicalGenerations[wholeBSD] == expectedGeneration,
              currentIOMediaRegistryEntryID(bsd: wholeBSD)
                == expectedMediaRegistryEntryID else {
            return .unavailable("physical media identity changed before unmount")
        }
        let token = SleepDAPhysicalToken(
            wholeDiskBSD: wholeBSD,
            generation: expectedGeneration,
            mediaRegistryEntryID: expectedMediaRegistryEntryID
        )

        let activeRequests = pendingSleepUnmounts[token] ?? []
        let existing: PendingSleepDAUnmount? = preparation.force
            ? activeRequests.first(where: \.force)
            : (activeRequests.first(where: \.force)
                ?? activeRequests.first(where: { !$0.force }))
        if let existing {
            var didJoin = false
            let joinExistingRequest = {
                didJoin = true
                log.notice("cycle \(preparation.operationID, privacy: .public) \(preparation.context, privacy: .public) DA unmount joined pending target=\(wholeBSD, privacy: .public) generation=\(expectedGeneration, privacy: .public) requestedMode=\(preparation.force ? "force" : "normal", privacy: .public) activeMode=\(existing.modeLabel, privacy: .public)")
            }
            if let authorizer = preparation.submissionAuthorizer {
                switch authorizer(existing.force, joinExistingRequest) {
                case .submitted:
                    break
                case let .denied(reason):
                    return .unavailable(reason)
                }
            } else {
                joinExistingRequest()
            }
            return didJoin
                ? .request(existing)
                : .unavailable("DA unmount authorizer did not join the pending request")
        }
        if let submissionDeadline = preparation.submissionDeadline,
           submissionDeadline.timeIntervalSinceNow <= 0 {
            return .unavailable("The unmount deadline expired before destructive submission")
        }

        func validatedMountedGroup() -> [DiskInfo]? {
            let scope: MountedDiskScope? = preparation.isSingleManualEject ? .wholeDisk(wholeBSD) : nil
            let batch = preparation.force ? nil : lidBatch
            guard self.physicalGenerations[wholeBSD] == expectedGeneration,
                  self.currentIOMediaRegistryEntryID(bsd: wholeBSD) == expectedMediaRegistryEntryID,
                  let mounted = self.currentMountedDiskInfosOnQueue(scope: scope, lidBatch: batch) else { return nil }
            let group = mounted.values.filter { $0.wholeDiskBSD == wholeBSD && $0.mountPath != nil }
            // The experimental wave rechecks the entire inventory together before submission.
            let protected = preparation.enforceProtectionClosure && (
                group.contains { ExcludedVolumes.isExcluded($0.volumeUUID) || $0.isTimeMachine } ||
                (!deferRequestSubmission && Self.hasProtectedBackingSibling(
                    of: wholeBSD, in: mounted, lidBatch: batch, mediaID: self.currentIOMediaRegistryEntryID
                ))
            )
            guard SleepMountedSiblingPolicy.isSnapshotStillSafe(
                expectedMountedVolumeBSDs: expectedMountedVolumeBSDs, currentMountedVolumeBSDs: Set(group.map(\.bsd)),
                allowMissingExpectedSiblings: preparation.force, enforceProtectionClosure: preparation.enforceProtectionClosure,
                hasProtectedCurrentSibling: protected
            ) else { return nil }
            return group
        }
        guard let currentGroup = validatedMountedGroup() else {
            return .unavailable("mounted siblings, media identity or protection changed before unmount")
        }

        let pinned: [FileHandle]
        if preparation.force, #available(macOS 26.0, *) {
            let identities = currentGroup.compactMap { info in
                info.mountPath.map { SleepMountPin(bsd: info.bsd, path: $0,
                                                  volumeUUID: info.volumeUUID, mediaID: info.mediaRegistryEntryID) }
            }
            guard identities.count == currentGroup.count else {
                return .unavailable("missing mount path before force")
            }
            if let pinnedInput {
                // Normal unmount may already have removed siblings before Force began.
                // Once pinning starts even a removal requires a new decision.
                guard identities.count == pinnedInput.identities.count,
                      Set(identities) == pinnedInput.identities,
                      identities.allSatisfy({ pin in
                          guard let id = pin.mediaID else { return false }
                          return currentIOMediaRegistryEntryID(bsd: pin.bsd) == id
                      }) else { return .unavailable("mounted group changed during force preparation") }
                pinned = pinnedInput.handles
            } else if lidBatch != nil {
                guard !identities.isEmpty else {
                    return .unavailable("no mounted volumes remain for lid force")
                }
                return .needsPins(identities)
            } else {
                guard let mounts = pinMounts(identities, for: preparation) else {
                    return .unavailable("mount identity changed or deadline expired before kernel force")
                }
                pinned = mounts.handles
            }
        } else {
            pinned = []
        }

        if !preparation.force {
            guard let volumeDisk = DADiskCreateFromVolumePath(
                kCFAllocatorDefault,
                session,
                URL(fileURLWithPath: preparation.volumePath) as CFURL
            ),
            let currentVolume = parseDescription(disk: volumeDisk),
            currentVolume.mountPath == preparation.volumePath,
            currentVolume.wholeDiskBSD == wholeBSD else {
                return .unavailable("volume path no longer matches the captured whole disk")
            }
        }
        guard physicalGenerations[wholeBSD] == expectedGeneration else {
            return .unavailable("physical disk generation changed before unmount")
        }
        guard currentIOMediaRegistryEntryID(bsd: wholeBSD)
                == expectedMediaRegistryEntryID else {
            return .unavailable("physical media identity changed before unmount")
        }
        guard let matching = IORegistryEntryIDMatching(expectedMediaRegistryEntryID) else {
            return .unavailable("IOMedia identity lookup unavailable for \(wholeBSD)")
        }
        let mediaService = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard mediaService != 0 else {
            return .unavailable("captured physical media is no longer present")
        }
        defer { IOObjectRelease(mediaService) }
        guard let disk = DADiskCreateFromIOMedia(kCFAllocatorDefault, session, mediaService),
              let diskBSDPointer = DADiskGetBSDName(disk),
              String(cString: diskBSDPointer) == wholeBSD,
              mediaRegistryEntryID(for: disk) == expectedMediaRegistryEntryID else {
            return .unavailable("captured physical media no longer matches \(wholeBSD)")
        }

        guard !deferRequestSubmission || !preparation.force else {
            return .unavailable("Only normal unmounts can be staged for a deferred batch")
        }

        let modeLabel = preparation.force ? "force" : "normal"
        let pending = PendingSleepDAUnmount(
            session: session,
            disk: disk,
            token: token,
            target: wholeBSD,
            force: preparation.force,
            modeLabel: modeLabel,
            inventory: self
        )
        let base = preparation.force
            ? kDADiskUnmountOptionForce
            : kDADiskUnmountOptionDefault
        let options = DADiskUnmountOptions(base | kDADiskUnmountOptionWhole)
        let submitDA = {
            let contextPointer = Unmanaged.passRetained(pending).toOpaque()
            log.notice("cycle \(preparation.operationID, privacy: .public) \(preparation.context, privacy: .public) DA \(modeLabel, privacy: .public) unmount start target=\(wholeBSD, privacy: .public) generation=\(expectedGeneration, privacy: .public) timeout=\(String(format: "%.1f", preparation.timeout), privacy: .public)s")
            DADiskUnmount(disk, options, { (_, dissenter, contextPointer) in
                guard let contextPointer else { return }
                let pending = Unmanaged<PendingSleepDAUnmount>
                    .fromOpaque(contextPointer)
                    .takeRetainedValue()
                guard let inventory = pending.inventory else {
                    _ = pending.finishOnce(.callbackFailure(
                        .other(0),
                        "DA inventory unavailable"
                    ))
                    return
                }
                inventory.finishSleepUnmountOnQueue(pending, dissenter: dissenter)
            }, contextPointer)
        }
        if lidBatch != nil, let deadline = preparation.submissionDeadline, deadline <= Date() {
            return .unavailable("lid unmount deadline expired before submission")
        }
        let commitRequest = {
            self.pendingSleepUnmounts[token, default: []].append(pending)
            guard #available(macOS 26.0, *), !pinned.isEmpty else {
                submitDA()
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                var failure: Int32 = 0
                for handle in pinned {
                    if funmount(handle.fileDescriptor, MNT_FORCE) != 0 {
                        failure = errno
                        break
                    }
                }
                for handle in pinned { try? handle.close() }
                let code = failure
                self.queue.async {
                    if let terminal = pending.snapshot() {
                        self.completeUnmount(pending, evidence: terminal)
                        return
                    }
                    guard let remaining = validatedMountedGroup() else {
                        self.completeUnmount(pending, evidence: .callbackFailure(.other(0), "disk changed during kernel force"))
                        return
                    }
                    if code == EPERM || code == EACCES {
                        log.notice("kernel force permission denied; using DA for \(wholeBSD, privacy: .public)")
                        if let deadline = preparation.submissionDeadline, deadline <= Date() {
                            self.completeUnmount(pending, evidence: .callbackFailure(.other(0), "force fallback deadline expired"))
                        } else if let authorize = preparation.submissionAuthorizer {
                            if case let .denied(reason) = authorize(true, submitDA) {
                                self.completeUnmount(pending, evidence: .callbackFailure(.other(0), reason))
                            }
                        } else {
                            submitDA()
                        }
                    } else if code == 0 && remaining.isEmpty {
                        log.notice("kernel force unmounted all volumes target=\(wholeBSD, privacy: .public) generation=\(expectedGeneration, privacy: .public)")
                        self.completeUnmount(pending, evidence: .callbackSuccess)
                    } else {
                        self.completeUnmount(pending, evidence: .callbackFailure(.other(UInt32(code)),
                            code == 0 ? "a volume is still mounted" : String(cString: strerror(code))))
                    }
                }
            }
        }
        let authorization = preparation.authorizeNewRequest {
            if !deferRequestSubmission {
                commitRequest()
            }
        }
        if case let .denied(reason) = authorization { return .unavailable(reason) }
        guard deferRequestSubmission else { return .request(pending) }
        let abandonRequest = {}
        return .deferred(pending, submit: commitRequest, abandon: abandonRequest)
    }

    /// DADiskUnmount callback 은 inventory 와 같은 serial DA queue 에서 실행된다.
    private func finishSleepUnmountOnQueue(_ request: PendingSleepDAUnmount,
                                           dissenter: DADissenter?) {
        let evidence: SleepDAUnmountEvidence
        if let dissenter {
            let status = DADissenterGetStatus(dissenter)
            let typedStatus = SleepUnmountDissenterStatus(
                rawValue: UInt32(bitPattern: status)
            )
            let reason = (DADissenterGetStatusString(dissenter) as String?)
                ?? daDissenterStatusText(status)
            evidence = .callbackFailure(typedStatus, reason)
        } else if physicalGenerations[request.token.wholeDiskBSD] == request.token.generation,
                  currentIOMediaRegistryEntryID(bsd: request.token.wholeDiskBSD)
                    == request.token.mediaRegistryEntryID {
            // A nil dissenter is positive clean proof only while the exact captured media is
            // still present. A cable pull can make Disk Arbitration report a late nil callback;
            // IORegistry lets us reject that callback even if DA's disappeared event is queued later.
            evidence = .callbackSuccess
        } else {
            evidence = .disconnectedBeforeCallback
        }

        completeUnmount(request, evidence: evidence)
    }

    private func completeUnmount(_ request: PendingSleepDAUnmount, evidence: SleepDAUnmountEvidence) {
        let accepted = request.finishOnce(evidence)
        if var activeRequests = pendingSleepUnmounts[request.token] {
            activeRequests.removeAll { $0 === request }
            if activeRequests.isEmpty {
                pendingSleepUnmounts.removeValue(forKey: request.token)
            } else {
                pendingSleepUnmounts[request.token] = activeRequests
            }
        }
        if accepted {
            let clean: Bool
            if case .callbackSuccess = evidence { clean = true } else { clean = false }
            log.notice("DAInventory: sleep unmount callback accepted target=\(request.target, privacy: .public) generation=\(request.token.generation, privacy: .public) mode=\(request.modeLabel, privacy: .public) clean=\(clean, privacy: .public)")
        } else {
            log.error("DAInventory: sleep unmount late callback ignored target=\(request.target, privacy: .public) generation=\(request.token.generation, privacy: .public) mode=\(request.modeLabel, privacy: .public)")
        }
    }

    var hasPendingMounts: Bool {
        lock.lock(); defer { lock.unlock() }
        return mountPending
    }

    func mountTarget(bsd: String, expectedEntryID: UInt64?) -> SleepRemountTarget? {
        queue.sync {
            guard let expectedEntryID,
                  let generation = physicalGenerations[bsd],
                  physicalRegistryEntryIDs[bsd] == expectedEntryID,
                  currentIOMediaRegistryEntryID(bsd: bsd) == expectedEntryID else { return nil }
            return SleepRemountTarget(wholeDiskBSD: bsd, physicalGeneration: generation,
                                      mediaRegistryEntryID: expectedEntryID)
        }
    }

    func mountedPaths(for target: SleepRemountTarget) -> [String] {
        queue.sync {
            guard physicalGenerations[target.wholeDiskBSD] == target.physicalGeneration,
                  currentIOMediaRegistryEntryID(bsd: target.wholeDiskBSD) == target.mediaRegistryEntryID,
                  let current = currentMountedDiskInfosOnQueue(scope: .wholeDisk(target.wholeDiskBSD)),
                  physicalGenerations[target.wholeDiskBSD] == target.physicalGeneration,
                  physicalRegistryEntryIDs[target.wholeDiskBSD] == target.mediaRegistryEntryID,
                  currentIOMediaRegistryEntryID(bsd: target.wholeDiskBSD) == target.mediaRegistryEntryID
            else { return [] }
            return current.values.filter { $0.wholeDiskBSD == target.wholeDiskBSD }.compactMap(\.mountPath)
        }
    }

    // A separately synthesized group may have appeared since the initial filter.
    // Avoid reading backup markers on known unrelated drives on the serial DA queue.
    private static func hasProtectedBackingSibling(of wholeBSD: String, in mounted: [String: DiskInfo],
                                                   lidBatch: LidUnmountBatch? = nil,
                                                   mediaID: (String) -> UInt64? = { _ in nil }) -> Bool {
        func stores(for bsd: String) -> Set<String>? {
            if let cached = lidBatch?.backing[bsd], mediaID(cached.store) == cached.id {
                return [cached.store]
            }
            let result = AppDelegate.protectionStores(for: bsd)
            // Multi-store membership can change independently of the synthesized whole disk.
            if let lidBatch, let result, result.count == 1, let store = result.first,
               let id = mediaID(store) {
                lidBatch.backing[bsd] = (store, id)
            }
            return result
        }
        let others = externalGroups(in: mounted).filter { $0.key != wholeBSD }
        guard !others.isEmpty else { return false }
        let targetStores = stores(for: wholeBSD)
        for (other, volumes) in others {
            if let targetStores, let backing = stores(for: other),
               targetStores.isDisjoint(with: backing) { continue }
            if volumes.contains(where: { ExcludedVolumes.isExcluded($0.volumeUUID) || $0.isTimeMachine }) {
                return true
            }
        }
        return false
    }

    // The initial eject and the final sleep check must agree about SD cards, disk
    // images and helper partitions. Keep every sibling for the protection check.
    private static func externalGroups(in mounted: [String: DiskInfo]) -> [String: [DiskInfo]] {
        Dictionary(grouping: mounted.values, by: \.wholeDiskBSD).filter { _, group in
            let probe = group.first { $0.isWholeDisk } ?? group[0]
            return ExternalMediaPolicy.shouldInclude(
                isInternal: probe.isInternal, busProtocol: probe.busProtocol,
                isRemovable: probe.isRemovable, isEjectable: probe.isEjectable
            ) && probe.busProtocol != "Disk Image" && probe.busProtocol != "Virtual Interface"
        }
    }

    func confirmedUnmounted(_ targets: Set<SleepRemountTarget>) -> Bool {
        verifyUnmounted(targets).status == .clear
    }

    func verifyUnmounted(_ targets: Set<SleepRemountTarget>, forLidCue: Bool = false)
        -> (status: LidUnmountVerification, revision: UInt64) {
        queue.sync {
            let status = verifyUnmountedOnQueue(targets, forLidCue: forLidCue)
            lock.lock()
            defer { lock.unlock() }
            return (status, inventoryRevision)
        }
    }

    private func verifyUnmountedOnQueue(_ targets: Set<SleepRemountTarget>,
                                        forLidCue: Bool) -> LidUnmountVerification {
        if forLidCue, !pendingSleepUnmounts.isEmpty { return .unknown }
        guard pendingWakeMounts.isEmpty, let current = currentMountedDiskInfosOnQueue(),
              !current.isEmpty else { return .unknown }
        // A new drive may have appeared after the user's command. Stop here without
        // extending that command's authorization to the new physical device.
        for group in Self.externalGroups(in: current).values {
            // An attached external helper volume can still be disconnected with the cable.
            if group.contains(where: { forLidCue ? $0.mountPath != nil : $0.mountedVolume?.isEjectTarget == true }) {
                return .remaining
            }
        }
        let confirmed = targets.allSatisfy { target in
            physicalGenerations[target.wholeDiskBSD] == target.physicalGeneration
                && currentIOMediaRegistryEntryID(bsd: target.wholeDiskBSD) == target.mediaRegistryEntryID
                && !current.values.contains { $0.wholeDiskBSD == target.wholeDiskBSD && $0.mountPath != nil }
        }
        return confirmed ? .clear : .unknown
    }

    /// Wake remount 전용 whole-disk mount 제출. callback wait는 caller가 submit gate를 푼 뒤
    /// 수행해 새 system sleep/lid close가 uncancelable DA wait에 막히지 않게 한다.
    func submitMountForWake(target: SleepRemountTarget,
                            operationID: String) -> SleepDAMountSubmissionResult {
        var request: PendingSleepDAMount?
        var unavailableReason: String?

        queue.sync {
            if session == nil {
                startOnQueue()
            }
            guard let session else {
                unavailableReason = "DASession unavailable"
                return
            }

            let token = SleepDAPhysicalToken(
                wholeDiskBSD: target.wholeDiskBSD,
                generation: target.physicalGeneration,
                mediaRegistryEntryID: target.mediaRegistryEntryID
            )
            guard physicalGenerations[target.wholeDiskBSD] == target.physicalGeneration,
                  physicalRegistryEntryIDs[target.wholeDiskBSD] == target.mediaRegistryEntryID,
                  currentIOMediaRegistryEntryID(bsd: target.wholeDiskBSD)
                    == target.mediaRegistryEntryID else {
                unavailableReason = "physical disk generation changed before mount"
                return
            }

            if let existing = pendingWakeMounts[token] {
                request = existing
                log.notice("cycle \(operationID, privacy: .public) DA wake mount joined pending whole=\(target.wholeDiskBSD, privacy: .public) generation=\(target.physicalGeneration, privacy: .public)")
                return
            }

            guard let matching = IORegistryEntryIDMatching(target.mediaRegistryEntryID) else {
                unavailableReason = "IOMedia identity lookup unavailable"
                return
            }
            let mediaService = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            guard mediaService != 0 else {
                unavailableReason = "captured physical media is no longer present"
                return
            }
            defer { IOObjectRelease(mediaService) }
            guard let disk = DADiskCreateFromIOMedia(kCFAllocatorDefault, session, mediaService),
                  let bsdPointer = DADiskGetBSDName(disk),
                  String(cString: bsdPointer) == target.wholeDiskBSD,
                  mediaRegistryEntryID(for: disk) == target.mediaRegistryEntryID else {
                unavailableReason = "captured physical media no longer matches the mount target"
                return
            }

            let pending = PendingSleepDAMount(session: session,
                                              disk: disk,
                                              token: token,
                                              inventory: self)
            pendingWakeMounts[token] = pending
            request = pending
            let contextPointer = Unmanaged.passRetained(pending).toOpaque()
            log.notice("cycle \(operationID, privacy: .public) DA wake mount start whole=\(target.wholeDiskBSD, privacy: .public) generation=\(target.physicalGeneration, privacy: .public)")
            DADiskMount(disk,
                        nil,
                        DADiskMountOptions(kDADiskMountOptionWhole),
                        { (_, dissenter, contextPointer) in
                            guard let contextPointer else { return }
                            let pending = Unmanaged<PendingSleepDAMount>
                                .fromOpaque(contextPointer)
                                .takeRetainedValue()
                            guard let inventory = pending.inventory else {
                                _ = pending.finishOnce(.callbackFailure("DA inventory unavailable"))
                                return
                            }
                            inventory.finishWakeMountOnQueue(pending, dissenter: dissenter)
                        },
                        contextPointer)
        }

        guard let request else {
            return .unavailable(unavailableReason ?? "DA mount request unavailable")
        }
        return .request(request)
    }

    private func finishWakeMountOnQueue(_ request: PendingSleepDAMount,
                                        dissenter: DADissenter?) {
        let evidence: SleepDAMountEvidence
        if let dissenter {
            let status = DADissenterGetStatus(dissenter)
            let reason = (DADissenterGetStatusString(dissenter) as String?)
                ?? daDissenterStatusText(status)
            evidence = .callbackFailure(reason)
        } else if physicalGenerations[request.token.wholeDiskBSD] == request.token.generation,
                  physicalRegistryEntryIDs[request.token.wholeDiskBSD]
                    == request.token.mediaRegistryEntryID,
                  currentIOMediaRegistryEntryID(bsd: request.token.wholeDiskBSD)
                    == request.token.mediaRegistryEntryID {
            evidence = .callbackSuccess
        } else {
            evidence = .identityChangedBeforeCallback
        }

        let accepted = request.finishOnce(evidence)
        if pendingWakeMounts[request.token] === request {
            pendingWakeMounts.removeValue(forKey: request.token)
        }
        if accepted {
            log.notice("DAInventory: wake mount callback accepted whole=\(request.token.wholeDiskBSD, privacy: .public) generation=\(request.token.generation, privacy: .public)")
        } else {
            log.error("DAInventory: wake mount callback late-ignored whole=\(request.token.wholeDiskBSD, privacy: .public) generation=\(request.token.generation, privacy: .public)")
        }
    }

    private func currentWholeMediaRegistryEntryIDOnQueue(_ bsd: String) -> UInt64? {
        currentIOMediaRegistryEntryID(bsd: bsd)
    }

    private static func currentMediaIDs() -> Set<UInt64>? {
        guard let matching = IOServiceMatching("IOMedia") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS
        else { return nil }
        defer { IOObjectRelease(iterator) }
        var ids = Set<UInt64>()
        while case let media = IOIteratorNext(iterator), media != IO_OBJECT_NULL {
            defer { IOObjectRelease(media) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS else { return nil }
            ids.insert(id)
        }
        return IOIteratorIsValid(iterator) != 0 ? ids : nil
    }

    // Resolve once per new connection. A late APFS container on a pre-existing SSD
    // is not a replug, even if the container itself has a new IOMedia ID.
    private func reconnectEpisode(wholeBSD: String, entryID: UInt64) -> UInt64? {
        guard let startupMediaIDs, !startupMediaIDs.contains(entryID),
              LidCloseEject.allowsEject, let episode = closedLidEpisode?(),
              let stores = AppDelegate.protectionStores(for: wholeBSD) else { return nil }
        for store in stores where store != wholeBSD {
            guard let id = currentIOMediaRegistryEntryID(bsd: store),
                  !startupMediaIDs.contains(id) else { return nil }
            if physicalRegistryEntryIDs[store] == id && connectionLidEpisodes[store] != episode {
                return nil
            }
        }
        return episode
    }

    private func currentIOMediaRegistryEntryID(bsd: String) -> UInt64? {
        guard let matching = IOServiceMatching("IOMedia") else { return nil }
        (matching as NSMutableDictionary)["BSD Name"] = bsd
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var entryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(service, &entryID) == KERN_SUCCESS else {
            return nil
        }
        return entryID
    }

    private func mediaRegistryEntryID(for disk: DADisk) -> UInt64? {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        var entryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(media, &entryID) == KERN_SUCCESS else {
            return nil
        }
        return entryID
    }

    /// `wholeBSD`의 현재 exact IOMedia를 appearance generation에 결합한다.
    /// 같은 diskN에 다른 registry entry가 나타나면 이전 pending request는 unsafe terminal로
    /// 고정하고 새 generation을 발급한다. DA serial queue에서만 호출한다.
    @discardableResult
    private func bindCurrentPhysicalIdentityOnQueue(_ wholeBSD: String) -> SleepDiskIdentity? {
        guard let currentEntryID = currentWholeMediaRegistryEntryIDOnQueue(wholeBSD) else {
            return nil
        }

        let previousGeneration = physicalGenerations[wholeBSD]
        let previousEntryID = physicalRegistryEntryIDs[wholeBSD]
        if previousGeneration == nil || previousEntryID != currentEntryID {
            if let previousGeneration, let previousEntryID {
                let oldToken = SleepDAPhysicalToken(
                    wholeDiskBSD: wholeBSD,
                    generation: previousGeneration,
                    mediaRegistryEntryID: previousEntryID
                )
                if let oldRequests = pendingSleepUnmounts.removeValue(forKey: oldToken) {
                    oldRequests.forEach {
                        _ = $0.finishOnce(.disconnectedBeforeCallback)
                    }
                }
                if let oldMount = pendingWakeMounts.removeValue(forKey: oldToken),
                   oldMount.finishOnce(.identityChangedBeforeCallback) {
                    log.info("DAInventory: prior wake mount identity invalidated whole=\(wholeBSD, privacy: .public) generation=\(previousGeneration, privacy: .public)")
                }
            }
            nextPhysicalGeneration &+= 1
            if nextPhysicalGeneration == 0 { nextPhysicalGeneration = 1 }
            connectionLidEpisodes[wholeBSD] = reconnectEpisode(wholeBSD: wholeBSD, entryID: currentEntryID)
            physicalGenerations[wholeBSD] = nextPhysicalGeneration
            physicalRegistryEntryIDs[wholeBSD] = currentEntryID
            log.info("DAInventory: physical generation bound whole=\(wholeBSD, privacy: .public) generation=\(self.nextPhysicalGeneration, privacy: .public) registryEntryID=\(currentEntryID, privacy: .public)")
        }

        guard let generation = physicalGenerations[wholeBSD],
              physicalRegistryEntryIDs[wholeBSD] == currentEntryID else {
            return nil
        }
        return SleepDiskIdentity(wholeDiskBSD: wholeBSD,
                                 generation: generation,
                                 mediaRegistryEntryID: currentEntryID)
    }

    /// 마운트 표에서 대상과 형제 볼륨을 먼저 고른 뒤 DA로 경로와 장치 식별자를 다시 확인한다.
    /// 전체 작업과 잠자기 검증, 범위를 확정하지 못한 경우에는 모든 장치를 확인한다.
    private func mountedEntries() -> [MountedDiskScope.Entry]? {
        var mountBuffer: UnsafeMutablePointer<statfs>?
        let mountCount = getmntinfo_r_np(&mountBuffer, MNT_NOWAIT)
        defer { free(mountBuffer) }
        guard mountCount > 0, let buffer = mountBuffer else { return nil }

        var entries: [MountedDiskScope.Entry] = []
        for index in 0..<Int(mountCount) {
            var entry = buffer[index]
            let source = withUnsafePointer(to: &entry.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) {
                    String(cString: $0)
                }
            }
            guard source.hasPrefix("/dev/disk") else { continue }
            let path = withUnsafePointer(to: &entry.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) {
                    String(cString: $0)
                }
            }
            entries.append((source, path))
        }
        return entries
    }

    private func currentMountedDiskInfosOnQueue(scope: MountedDiskScope? = nil,
                                               lidBatch: LidUnmountBatch? = nil) -> [String: DiskInfo]? {
        guard let session, let entries = mountedEntries() else {
            lidBatch?.mounted = nil
            return nil
        }
        // DA callbacks can trail kernel changes. Re-read MNT_NOWAIT at every submission and
        // check IOMedia as well: a replacement can reuse both the path and the BSD name.
        let batch = scope == nil ? lidBatch : nil
        if let batch, let cached = batch.mounted, let revision = batch.revision,
           isCurrentSnapshotRevision(revision), entries.elementsEqual(batch.entries, by: ==),
           cached.values.allSatisfy({ info in
               guard !info.isInternal || info.busProtocol == "Secure Digital" else { return true }
               guard let id = info.mediaRegistryEntryID,
                     let wholeID = batch.wholeIDs[info.wholeDiskBSD] else { return false }
               return currentIOMediaRegistryEntryID(bsd: info.bsd) == id
                   && currentIOMediaRegistryEntryID(bsd: info.wholeDiskBSD) == wholeID
           }) {
            return cached
        }
        batch?.mounted = nil
        batch?.backing.removeAll(keepingCapacity: true)
        let selected = scope?.select(in: entries)
        var mounted: [String: DiskInfo] = [:]
        for (source, path) in selected ?? entries {
            guard let disk = DADiskCreateFromVolumePath(
                kCFAllocatorDefault,
                session,
                URL(fileURLWithPath: path, isDirectory: true) as CFURL
            ),
            let info = parseDescription(disk: disk),
            info.mountPath == path,
            selected == nil || source == "/dev/" + info.bsd,
            bindCurrentPhysicalIdentityOnQueue(info.wholeDiskBSD) != nil else {
                log.error("DAInventory: authoritative mounted volume could not be resolved source=\(source, privacy: .public) path=\(path, privacy: .public)")
                return nil
            }
            mounted[info.bsd] = info
        }

        var activityInventoryChanged = false
        for info in mounted.values {
            if cacheDiskInfo(info).changed {
                activityInventoryChanged = true
            }
        }
        // 한 장치만 조회한 결과로 최초 전체 열거가 끝났다고 판단하지 않는다.
        if selected == nil {
            lock.lock()
            ready = true
            batch?.revision = inventoryRevision
            lock.unlock()
            batch?.wholeIDs = physicalRegistryEntryIDs
            batch?.entries = entries
            batch?.mounted = mounted
        }
        if activityInventoryChanged {
            onInventoryChanged?(.other)
        }
        return mounted
    }

    private func parseDescription(disk: DADisk) -> DiskInfo? {
        guard let bsdC = DADiskGetBSDName(disk) else { return nil }
        let bsd = String(cString: bsdC)
        guard let descCF = DADiskCopyDescription(disk) else { return nil }
        let dict = descCF as NSDictionary

        let isWhole = (dict[kDADiskDescriptionMediaWholeKey] as? NSNumber)?.boolValue ?? false
        let isInternal = (dict[kDADiskDescriptionDeviceInternalKey] as? NSNumber)?.boolValue ?? false
        let isRemovable = (dict[kDADiskDescriptionMediaRemovableKey] as? NSNumber)?.boolValue
        let isEjectable = (dict[kDADiskDescriptionMediaEjectableKey] as? NSNumber)?.boolValue
        let busProtocol = dict[kDADiskDescriptionDeviceProtocolKey] as? String
        let mediaContent = dict[kDADiskDescriptionMediaContentKey] as? String
        let volumeName = dict[kDADiskDescriptionVolumeNameKey] as? String
        let mountPath = (dict[kDADiskDescriptionVolumePathKey] as? URL)?.path
        let mediaRegistryEntryID = mediaRegistryEntryID(for: disk)

        var volumeUUID: String? = nil
        if let uuidObj = dict[kDADiskDescriptionVolumeUUIDKey] {
            // CFUUID — toll-free bridging 안 되므로 명시적 캐스트 후 string 화.
            let cfUUID = uuidObj as! CFUUID
            volumeUUID = CFUUIDCreateString(kCFAllocatorDefault, cfUUID) as String?
        }

        let wholeDiskBSD: String
        if isWhole {
            wholeDiskBSD = bsd
        } else {
            wholeDiskBSD = BSDName.wholeDisk(from: bsd) ?? bsd
        }

        return DiskInfo(
            bsd: bsd,
            wholeDiskBSD: wholeDiskBSD,
            mediaRegistryEntryID: mediaRegistryEntryID,
            isWholeDisk: isWhole,
            isInternal: isInternal,
            isRemovable: isRemovable,
            isEjectable: isEjectable,
            busProtocol: busProtocol,
            mountPath: mountPath,
            volumeName: volumeName,
            volumeUUID: volumeUUID,
            mediaContent: mediaContent
        )
    }

    /// 자동 sleep unmount target을 BSD 이름뿐 아니라 현재 DA appearance generation에 묶는다.
    /// path가 사라지거나 같은 diskN이 replacement media에 재사용되면 nil/다른 generation이 된다.
    func sleepIdentity(at volumePath: String) -> SleepDiskIdentity? {
        var identity: SleepDiskIdentity?
        queue.sync {
            if session == nil {
                startOnQueue()
            }
            lock.lock()
            let wholeBSD = disks.values.first { $0.mountPath == volumePath }?.wholeDiskBSD
            lock.unlock()
            if let wholeBSD,
               let generation = physicalGenerations[wholeBSD],
               let entryID = physicalRegistryEntryIDs[wholeBSD],
               currentWholeMediaRegistryEntryIDOnQueue(wholeBSD) == entryID {
                identity = SleepDiskIdentity(wholeDiskBSD: wholeBSD,
                                             generation: generation,
                                             mediaRegistryEntryID: entryID)
                return
            }

            // Initial enumeration이 늦어도 현재 mounted path로 public DA object를 동기 해석한다.
            // diskutil fallback이 SSD를 찾았는데 inventory callback만 늦은 cold-start 창을 보호한다.
            guard let session,
                  let disk = DADiskCreateFromVolumePath(
                    kCFAllocatorDefault,
                    session,
                    URL(fileURLWithPath: volumePath) as CFURL
                  ),
                  let info = parseDescription(disk: disk),
                  info.mountPath == volumePath else { return }

            // A synchronous lookup can be the first observation, before DA delivers appeared.
            guard let bound = bindCurrentPhysicalIdentityOnQueue(info.wholeDiskBSD) else { return }
            if cacheDiskInfo(info).changed {
                onInventoryChanged?(.other)
            }
            identity = bound
            log.notice("DAInventory: synchronously resolved sleep identity path=\(volumePath, privacy: .public) whole=\(info.wholeDiskBSD, privacy: .public) generation=\(bound.generation, privacy: .public)")
        }
        return identity
    }

    /// wake remount가 clean-unmount했던 바로 그 physical appearance에만 적용되게 한다.
    func isCurrentPhysicalGeneration(_ target: SleepRemountTarget) -> Bool {
        var matches = false
        queue.sync {
            guard physicalGenerations[target.wholeDiskBSD] == target.physicalGeneration,
                  physicalRegistryEntryIDs[target.wholeDiskBSD] == target.mediaRegistryEntryID,
                  currentIOMediaRegistryEntryID(bsd: target.wholeDiskBSD)
                    == target.mediaRegistryEntryID else {
                return
            }
            lock.lock()
            matches = disks.values.contains { $0.wholeDiskBSD == target.wholeDiskBSD }
            lock.unlock()
        }
        return matches
    }

    /// Sleep protection inventory. Unlike the menu snapshot, this includes every mounted sibling
    /// (including hidden/non-browsable helper volumes) so an excluded or Time Machine sibling can
    /// protect the whole physical disk. Drive metadata and physical identity are captured together.
    func automaticSleepVolumeSnapshot(
        selectedVolumePaths: Set<String>? = nil, forLid: Bool = false
    ) -> SleepAutomaticInventorySnapshot? {
        start()
        var snap: [String: DiskInfo] = [:]
        var generations: [String: UInt64] = [:]
        var entryIDs: [String: UInt64] = [:]
        var capturedRevision: UInt64?
        queue.sync {
            if session == nil {
                startOnQueue()
            }
            let scope: MountedDiskScope? = selectedVolumePaths?.count == 1
                ? selectedVolumePaths?.first.map(MountedDiskScope.volumePath) : nil
            guard let mounted = currentMountedDiskInfosOnQueue(scope: scope) else { return }
            snap = mounted
            let wholeBSDs = Set(snap.values.compactMap { info -> String? in
                guard let selectedVolumePaths else { return info.wholeDiskBSD }
                guard let mountPath = info.mountPath,
                      selectedVolumePaths.contains(mountPath) else { return nil }
                return info.wholeDiskBSD
            })
            let checkLidLayouts = forLid && selectedVolumePaths == nil
            for wholeBSD in wholeBSDs {
                _ = bindCurrentPhysicalIdentityOnQueue(wholeBSD)
                if !checkLidLayouts, let info = mounted.values.first(where: {
                    $0.wholeDiskBSD == wholeBSD && isExternalDrive($0)
                }) {
                    rememberMountedSSDLayout(info)
                }
            }
            if checkLidLayouts { refreshLidSSDLayouts(in: mounted) }
            generations = physicalGenerations
            entryIDs = physicalRegistryEntryIDs
            lock.lock()
            capturedRevision = inventoryRevision
            lock.unlock()
        }
        guard !snap.isEmpty, let capturedRevision else {
            // 정상 macOS에는 root `/dev/disk*` mount가 항상 있다. Empty는 initial-enumeration
            // 누락을 "외장 없음" 성공으로 바꾸지 않도록 fail closed한다.
            log.error("DAInventory: authoritative mounted-volume snapshot was empty")
            return nil
        }

        var result: [SleepAutomaticVolumeSnapshot] = []
        for (wholeBSD, group) in Self.externalGroups(in: snap) {
            let mountedVolumePaths = Set(group.compactMap { info in
                info.mountPath.flatMap { $0.isEmpty ? nil : $0 }
            })
            guard SleepSnapshotGroupSelectionPolicy.shouldInspectGroup(
                mountedVolumePaths: mountedVolumePaths,
                selectedVolumePaths: selectedVolumePaths
            ) else { continue }
            let probe = group.first { $0.isWholeDisk } ?? group[0]
            guard let generation = generations[wholeBSD],
                  let entryID = entryIDs[wholeBSD] else {
                if group.contains(where: { $0.mountPath?.isEmpty == false }) {
                    log.error("DAInventory: mounted external group lacks stable physical identity whole=\(wholeBSD, privacy: .public)")
                    return nil
                }
                continue
            }

            let mountedVolumeBSDs = Set(group.compactMap { info in
                info.mountPath?.isEmpty == false ? info.bsd : nil
            })
            let identity = SleepDiskIdentity(wholeDiskBSD: wholeBSD,
                                             generation: generation,
                                             mediaRegistryEntryID: entryID,
                                             mountedVolumeBSDs: mountedVolumeBSDs)
            for volume in group {
                guard let mounted = volume.mountedVolume else { continue }
                let drive = ExternalDrive(
                    name: mounted.name,
                    url: mounted.url,
                    kind: probe.busProtocol == "Secure Digital" ? .sdCard : .disk,
                    volumeUUID: volume.volumeUUID,
                    isTimeMachine: volume.isTimeMachine
                )
                result.append(SleepAutomaticVolumeSnapshot(drive: drive,
                                                           identity: identity,
                                                           isEjectTarget: mounted.isEjectTarget))
            }
        }
        return SleepAutomaticInventorySnapshot(
            volumes: result.sorted { $0.drive.url.path < $1.drive.url.path },
            revision: capturedRevision
        )
    }

    /// nil 반환 = 인벤토리 아직 ready 아님 → 호출자가 diskutil fallback 으로.
    func snapshot(displayOnly: Bool = false) -> (drives: [ExternalDrive], unmounted: [UnmountedExternal], revision: UInt64)? {
        lock.lock()
        guard ready else { lock.unlock(); return nil }
        let snap = disks
        let revision = inventoryRevision
        lock.unlock()

        // wholeDisk BSD 별 그룹핑
        var groups: [String: [DiskInfo]] = [:]
        for info in snap.values {
            groups[info.wholeDiskBSD, default: []].append(info)
        }

        var drives: [ExternalDrive] = []
        var mountedWholeDiskBSDs = Set<String>()

        for (wholeBSD, group) in groups {
            // whole-disk 엔트리에서 internal/protocol 판단 (없으면 group 의 첫 항목)
            let probe = group.first { $0.isWholeDisk } ?? group.first!
            if !ExternalMediaPolicy.shouldInclude(
                isInternal: probe.isInternal,
                busProtocol: probe.busProtocol,
                isRemovable: probe.isRemovable,
                isEjectable: probe.isEjectable
            ) { continue }
            if let p = probe.busProtocol, p == "Disk Image" || p == "Virtual Interface" { continue }

            for vol in group {
                guard let path = vol.mountPath, !path.isEmpty else { continue }
                guard let name = vol.volumeName, !name.isEmpty else { continue }
                if SystemVolumeFilter.names.contains(name) { continue }
                if let content = vol.mediaContent, SystemVolumeFilter.contents.contains(content) { continue }
                if DiskImages.isKnownDiskImageMountPath(path) { continue }

                let url = URL(fileURLWithPath: path, isDirectory: true)
                drives.append(ExternalDrive(
                    name: name,
                    url: url,
                    kind: probe.busProtocol == "Secure Digital" ? .sdCard : .disk,
                    volumeUUID: vol.volumeUUID,
                    // Presentation reads the cached flag from MenuVolume on main.
                    isTimeMachine: displayOnly ? false : vol.isTimeMachine,
                    menuVolume: vol.menuVolume
                ))
                mountedWholeDiskBSDs.insert(wholeBSD)
            }
        }

        // unmounted 후보 — whole-disk 그룹 중 mount 된 sub-volume 0개 + name 있는 후보 1개+
        var unmounted: [UnmountedExternal] = []
        for (wholeBSD, group) in groups {
            if mountedWholeDiskBSDs.contains(wholeBSD) { continue }
            let probe = group.first { $0.isWholeDisk } ?? group.first!
            if !ExternalMediaPolicy.shouldInclude(
                isInternal: probe.isInternal,
                busProtocol: probe.busProtocol,
                isRemovable: probe.isRemovable,
                isEjectable: probe.isEjectable
            ) { continue }
            if let p = probe.busProtocol, p == "Disk Image" || p == "Virtual Interface" { continue }

            let firstNamed = group.first { vol in
                guard let n = vol.volumeName, !n.isEmpty,
                      !SystemVolumeFilter.names.contains(n) else { return false }
                if let c = vol.mediaContent, SystemVolumeFilter.contents.contains(c) { return false }
                return true
            }
            guard let candidate = firstNamed else { continue }
            unmounted.append(UnmountedExternal(
                bsdName: wholeBSD,
                displayName: candidate.volumeName ?? wholeBSD,
                kind: .disk,
                mediaRegistryEntryID: group.first(where: { $0.isWholeDisk })?
                    .mediaRegistryEntryID
            ))
        }

        return (drives, unmounted, revision)
    }

    func isCurrentSnapshotRevision(_ revision: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return ready && inventoryRevision == revision
    }

    func isCurrentMenuVolume(_ volume: MenuVolume) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return disks[volume.bsd]?.menuVolume === volume
    }

    func isCurrentExclusionTarget(_ drive: ExternalDrive) -> Bool {
        if let volume = drive.menuVolume { return isCurrentMenuVolume(volume) }
        // A cold-start diskutil result may predate DA enumeration.
        let path = drive.url.path
        lock.lock(); defer { lock.unlock() }
        guard let uuid = drive.volumeUUID else { return false }
        return disks.values.contains { $0.mountPath == path && $0.volumeUUID == uuid }
    }

    func resolveMenuVolume(for drive: ExternalDrive) -> MenuVolume? {
        let path = drive.url.path
        let identity = sleepIdentity(at: path)
        lock.lock(); defer { lock.unlock() }
        return disks.values.first {
            $0.mountPath == path && $0.menuVolume?.identity == identity &&
                (identity != nil || (drive.volumeUUID != nil && $0.mediaRegistryEntryID != nil)) &&
                (drive.volumeUUID == nil || $0.volumeUUID == drive.volumeUUID)
        }?.menuVolume
    }

    /// mountedVolumeURLs fallback 에서 internal media(내장 매체)를 판정할 때 쓰는 read-only 조회.
    /// nil 은 inventory 미준비 또는 삽입/제거 race 로 해당 mount path 를 아직 모른다는 뜻이다.
    fileprivate func shouldIncludeMountedInternalMedia(at path: String) -> Bool? {
        lock.lock(); defer { lock.unlock() }
        guard ready,
              let volume = disks.values.first(where: { $0.mountPath == path })
        else { return nil }

        let probe = disks[volume.wholeDiskBSD] ?? volume
        return ExternalMediaPolicy.shouldInclude(
            isInternal: probe.isInternal,
            busProtocol: probe.busProtocol,
            isRemovable: probe.isRemovable,
            isEjectable: probe.isEjectable
        )
    }

    /// `false` 만 반환할 때 호출자가 안전하게 skip 가능 — ready 전이거나 mounted 면 항상 true.
    /// (즉 "확실히 사라졌다" 는 강한 신호일 때만 false.)
    func isVolumePresent(at path: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if !ready { return true }  // uncertain → assume present
        for info in disks.values where info.mountPath == path {
            return true
        }
        return false
    }
}

// MARK: - Sleep Eject Toggle (UserDefaults)

    /// 뚜껑 닫기를 제외하고 macOS가 system sleep에 진입할 때 Whole normal 추출을 시도할지 여부.
    /// idle/active/unknown 분류가 이 값을 공유하며, 분류는 Force 권한을 추가하지 않는다.
    /// IOKit-confirmed forced sleep은 default-off `ForcedSleepEject`가 켜졌을 때 별도 실험 경로가 우선한다.
///
/// Legacy preference migration runs once at launch before either modern value is read.
enum SleepEject {
    private static let key = "ejectOnSleep"

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

/// 노트북 뚜껑(클램쉘)을 닫을 때 자동 추출 여부. `SleepEject`(잠자기 시) 와 별개 토글.
/// 담당 경로: ① 뚜껑 닫힘 선(先)추출(clamshell pre-eject), ② '뚜껑 닫음이 일으킨 잠자기' 경로.
/// **default = true** — 노트북 사용자의 가장 흔한 시나리오(자리 뜰 때 뚜껑 닫음).
/// Legacy values are resolved centrally at launch so the result cannot depend on getter order.
enum LidCloseEject {
    static var allowsEject: Bool { enabled && !AutoEjectPause.isPaused }

    private static let key = "ejectOnClamshell"

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

/// 화면 꺼질 때 자동 추출 여부. system sleep 과 별개 토글.
/// `pmset sleep = 0` (자동 sleep 비활성) 환경의 도킹 분리 사고 보호용.
/// **default = false** — 빈번한 추출/재마운트 위험 때문에 명시적 opt-in.
enum DisplaySleepEject {
    private static let key = "ejectOnDisplaySleep"

    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: key) as? Bool ?? false }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

// MARK: - Per-disk 자동 추출 제외 (Volume UUID 기반)

/// 사용자가 *"이 디스크는 자동 추출 안 함"* 으로 마크한 Volume UUID set.
/// 자동 (sleep / display sleep) path 에서만 적용 — 명시적 추출 (메뉴 클릭 / 단축키) 은 영향 없음.
/// Volume UUID 가 BSD/이름보다 안정적 (케이블 슬롯 변경에도 유지).
enum ExcludedVolumes {
    private static let key = "excludedVolumeUUIDs"

    static var uuids: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: key) }
    }

    static func setExcluded(_ excluded: Bool, for uuid: String) {
        var updated = uuids
        if excluded { updated.insert(uuid) } else { updated.remove(uuid) }
        uuids = updated
    }

    static func add(_ uuid: String) {
        var s = uuids
        s.insert(uuid)
        uuids = s
    }

    static func isExcluded(_ uuid: String?) -> Bool {
        guard let uuid else { return false }
        return uuids.contains(uuid)
    }
}

/// Time Machine 디스크 자동 등록 알림 1회 처리용 — 같은 UUID 에 알림 반복 방지.
enum TimeMachineNotified {
    private static let key = "tmAutoExcludeNotified"
    static var uuids: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: key) }
    }
    static func markNotified(_ uuid: String) {
        var s = uuids; s.insert(uuid); uuids = s
    }
    static func wasNotified(_ uuid: String) -> Bool { uuids.contains(uuid) }
}

// MARK: - 외장 라이브러리 앱 자동 종료 토글 (Music / Photos)

/// 자동 추출 직전에 Music.app / Photos.app 자동 quit, wake 후 자동 relaunch.
/// 외장 디스크에 라이브러리 둔 사용자 보호.
/// **default = false** — `NSRunningApplication.terminate()` 가 다른 앱을 죽이는 동작이라
/// 사용자 명시 opt-in 필요.
enum LibraryAppManagement {
    private static let key = "manageLibraryApps"

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: key) }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

// MARK: - Library App Handler (Music / Photos quit & relaunch)

/// 외장 디스크 라이브러리 lock 풀기 위해 sleep 직전 Music/Photos 종료, wake 후 재실행.
/// `LibraryAppManagement.enabled` 가 true 일 때만 호출됨.
///
/// **sandbox 호환성**: `NSRunningApplication.terminate()` 는 graceful terminate 로,
/// App Store sandbox 안에서도 동작 (Jettison 도 같은 패턴). 사용자가 명시 opt-in 했으니 의도 명확.
/// 만약 macOS 정책 변경으로 막히면 AppleScript fallback (`scripting-targets` entitlement) 검토.
enum LibraryAppHandler {
    private static let bundleIDs = ["com.apple.Music", "com.apple.Photos"]
    static var hasRunningLibraryApp: Bool {
        NSWorkspace.shared.runningApplications.contains {
            guard !$0.isTerminated, let id = $0.bundleIdentifier else { return false }
            return bundleIDs.contains(id)
        }
    }
    /// Overlapping display/system sleep requests can finish in either order. Union every accepted
    /// graceful quit until one valid wake/cancel path atomically drains the relaunch ledger.
    private static let relaunchLedger = LibraryAppRelaunchLedger()

    static func retainRelaunchOwnership(_ owner: LibraryAppRelaunchOwner) {
        relaunchLedger.retain(owner)
    }

    static func finishRelaunchOwnership(_ owner: LibraryAppRelaunchOwner) {
        relaunch(bundleIDs: relaunchLedger.finish(owner))
    }

    /// 실행 중인 Music / Photos 종료. 받아들여진 bundle 들은 relaunch ledger에 합쳐 기록.
    /// background thread 또는 main thread 어디서든 호출 가능 (NSWorkspace 는 thread-safe).
    /// terminate() 는 비동기라, 라이브러리 lock 이 풀릴 때까지 짧은 polling 으로 기다린다 —
    /// 그렇지 않으면 직후 추출이 lock 에 걸려 실패할 수 있다.
    static func quitLibraryApps() {
        let workspace = NSWorkspace.shared
        let targets = workspace.runningApplications.filter {
            guard let bid = $0.bundleIdentifier else { return false }
            return bundleIDs.contains(bid)
        }
        // wake 시 relaunch 하려고 종료한 bundle 기록 — overlapping calls must not overwrite it.
        let accepted = terminate(apps: targets, timeout: 3.0)
        relaunchLedger.record(accepted)
        log.info("LibraryAppHandler: quit \(accepted.count, privacy: .public) apps = \(accepted, privacy: .public)")
    }

    /// graceful terminate + 종료 완료 polling. 재사용 코어 — sleep 라이브러리 종료와 능동 복구
    /// (점유 앱 끄고 재시도) 가 공유. `forceTerminate()` 는 **절대 안 씀** (미저장 데이터 손실 방지).
    ///
    /// - 동작: 각 앱에 `terminate()` 요청 → 받아들여진 앱들에 대해 최대 `timeout` 초 종료 대기.
    ///   graceful 이라 보통 100~500ms 에 끝남. 앱이 미저장 문서로 종료 거부하면 timeout 후 진행.
    /// - polling 이 blocking(`Thread.sleep`) 이므로 **background 큐에서 호출**할 것 (main thread X).
    /// - 반환: 종료 요청이 받아들여진 앱들의 bundle ID. (state 변경 없음 — caller 가 보관 여부 결정.)
    @discardableResult
    static func terminate(apps: [NSRunningApplication], timeout: TimeInterval) -> [String] {
        var accepted: [NSRunningApplication] = []
        var acceptedIDs: [String] = []
        for app in apps {
            let bid = app.bundleIdentifier ?? "?"
            log.notice("LibraryAppHandler: terminating \(bid, privacy: .public)")
            // graceful terminate — 앱이 정리 시간 가짐 (write cache flush 등).
            if app.terminate() {
                accepted.append(app)
                if let realBID = app.bundleIdentifier { acceptedIDs.append(realBID) }
            } else {
                log.error("LibraryAppHandler: terminate denied for \(bid, privacy: .public)")
            }
        }

        let deadline = DispatchTime.now() + max(0, timeout)
        for target in accepted {
            while !target.isTerminated {
                let now = DispatchTime.now()
                guard now < deadline else { break }
                let remaining = TimeInterval(
                    deadline.uptimeNanoseconds - now.uptimeNanoseconds
                ) / 1_000_000_000
                Thread.sleep(forTimeInterval: min(0.1, remaining))
            }
            if !target.isTerminated {
                log.notice("LibraryAppHandler: \(target.bundleIdentifier ?? "?", privacy: .public) still running after \(Int(timeout), privacy: .public)s — proceeding anyway")
            }
        }
        return acceptedIDs
    }

    /// 앞서 종료한 앱들 재실행. 없으면 no-op.
    /// 사용자가 wake 후 즉시 화면 보지 못해도 백그라운드로 라이브러리 다시 마운트되어 있도록.
    private static func relaunch(bundleIDs: [String]) {
        guard !bundleIDs.isEmpty else { return }
        let workspace = NSWorkspace.shared
        for bid in bundleIDs {
            guard let url = workspace.urlForApplication(withBundleIdentifier: bid) else {
                log.error("LibraryAppHandler: app URL not found for \(bid, privacy: .public)")
                continue
            }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false   // 사용자 작업 방해 안 함, 백그라운드 실행
            cfg.hides = true        // dock 클릭 전엔 가려두기
            workspace.openApplication(at: url, configuration: cfg) { _, error in
                if let error = error {
                    log.error("LibraryAppHandler: relaunch failed \(bid, privacy: .public) — \(error.localizedDescription, privacy: .public)")
                } else {
                    log.info("LibraryAppHandler: relaunched \(bid, privacy: .public)")
                }
            }
        }
    }
}

// MARK: - Disk I/O Monitor (외장 읽기/쓰기 활동 감지)

/// 외장 물리 디스크의 I/O 를 폴링해 "최근 어떤 디스크가 읽기/쓰기 중" 을 감지 — 사용자가 활동
/// 도중 분리하지 않도록 메뉴바 + 메뉴에 표시하기 위한 신호.
///
/// **왜 물리 디스크 레벨인가**: APFS synthesized 볼륨(disk5 등)·virtual 컨테이너(disk4)는
/// `IOBlockStorageDriver` 가 없어 byte 카운터가 없다. 카운터는 물리 디바이스에만 있으므로
/// `IOBlockStorageDriver` 를 직접 열거하고 `DiskActivityMediaPolicy` 로 외장 장치와 분리 가능한
/// 내장 SDXC 만 포함한다 (내장 disk0 / 디스크 이미지[loc=File] 자동 제외).
///
/// 디스크별 누적 `Bytes (Read)`·`Bytes (Write)` 를 폴 간격마다 비교한다. threshold 이상이면
/// 활동을 시작하고, 이후 작은 I/O 도 상태를 유지하며, 3회 연속 완전한 무활동 뒤 해제한다.
/// 쓰는 중/읽는 중 **물리 whole-disk BSD** 집합(예: ["disk7","disk8"])을 보고한다. 볼륨→물리
/// 매핑은 메뉴 쪽(`physicalWholeDisks(forVolumeURL:)`)이 담당 — 여기선 물리 단위로만 본다.
/// spawn 0 (순수 IORegistry).
final class DiskIOMonitor {
    static let shared = DiskIOMonitor()

    /// 폴링 간격 — 반응성 vs 배터리. 대상 매체가 있을 때만 (AppDelegate 가 start/stop) 돈다.
    private let interval: TimeInterval = 1.5
    /// 폴 간 write 델타가 이 값 이상이면 "쓰는 중" — 작은 metadata flush 오탐 방지.
    private let writeThreshold: UInt64 = 256 * 1024   // 256 KB
    /// 폴 간 read 델타가 이 값 이상이면 "읽는 중". 읽기는 background(Spotlight 인덱싱·QuickLook
    /// 썸네일·Time Machine 스캔) 읽기가 잦아 오탐이 흔하다 — write 보다 훨씬 높게 잡는다.
    /// 16MB/폴(≈10.7MB/s): 관측된 Spotlight 첫 인덱싱(~10MB/s burst)은 거르고, 일반 복사
    /// (외장 보통 수십 MB/s↑)는 잡힌다. 느린 읽기를 놓치면 닷만 안 뜰 뿐(읽기 중 분리는
    /// 쓰기보다 위험 낮음). 거슬리거나 느린 복사를 놓치면 이 값만 조정.
    private let readThreshold: UInt64 = 16 * 1024 * 1024   // 16 MB

    private let queue = DispatchQueue(label: "com.yongza.ejectdrives.io-monitor", qos: .utility)
    private let queueKey = DispatchSpecificKey<UInt8>()
    private var timer: DispatchSourceTimer?
    /// 물리 whole-disk BSD → 직전 폴의 누적 (read, write) 바이트.
    private var lastIOByDisk: [String: (read: UInt64, write: UInt64)] = [:]
    private var hasBaseline = false
    /// 현재 마운트된 볼륨을 backing 하는 물리 디스크. nil이면 매핑이 불확실하므로
    /// 기존 IORegistry 전체 감지를 보존하고, 빈 집합이면 마운트된 대상이 없다는 뜻이다.
    private var mountedPhysicalBSDs: Set<String>?
    private var mountedInventoryRevision: UInt64?
    /// 가장 최근 polling interval에서 read/write counter가 모두 단조 증가해 delta를
    /// 신뢰할 수 있었던 물리 디스크. baseline·새 디스크·counter reset은 포함하지 않는다.
    private var validDeltaSampledDisks = Set<String>()
    /// macOS buffering 으로 polling 한두 구간의 물리 I/O 가 비어도 활동 표시를 유지한다.
    private var activityState = DiskActivityState()
    /// forced sleep은 UI 임계값보다 보수적으로, 1 byte라도 움직인 디스크를 최근 활동으로
    /// 유지한다. 이 상태는 메뉴바 표시와 분리되어 기존 표시 정책을 바꾸지 않는다.
    /// 1.5초 polling interval의 기존 3-poll grace와 같은 4.5초를 실제 경과 시간으로 유지한다.
    /// 제출 authorizer가 연속 poll해도 grace가 수 ms 안에 소진되지 않는다.
    private var forcedSleepActivityState = ForcedSleepRecentActivityState(
        retentionNanoseconds: 4_500_000_000
    )
    private var forcedSleepWritingSet = Set<String>()
    private var forcedSleepReadingSet = Set<String>()
    /// 직전에 보고한 "쓰는 중"/"읽는 중" 물리 BSD 집합 — 변화 감지용.
    private var lastWritingSet: Set<String> = []
    private var lastReadingSet: Set<String> = []

    /// 쓰는 중/읽는 중 물리 whole-disk BSD 집합이 변할 때 main thread 에서 호출.
    /// (writing, reading) 둘 다 빈 집합이면 비활성. 닷은 둘 중 하나라도 있으면 표시.
    var onActivityChanged: ((_ writing: Set<String>, _ reading: Set<String>) -> Void)?
    var onCharacterActivity: ((CharacterActivitySample) -> Void)?
    private var characterSampleTime: TimeInterval?

    private func reportCharacterActivity(rate: Double?, time: TimeInterval) {
        let sample = CharacterActivitySample(generation: mountedInventoryRevision, time: time,
            bytesPerSecond: rate, diskCount: mountedPhysicalBSDs?.count ?? 1)
        DispatchQueue.main.async { [weak self] in self?.onCharacterActivity?(sample) }
    }

    private init() {
        queue.setSpecific(key: queueKey, value: 1)
    }

    /// forced-sleep worker가 authoritative DA snapshot의 mapping/revision을 이 serial queue에
    /// 동기 적용한 뒤 I/O counter를 한 번 더 읽는다. Same-BSD replacement 또는 UI debounce가
    /// 있었다면 baseline을 버리므로, 새 generation의 다음 valid delta 전에는 unknown이다.
    func refreshedForcedSleepActivitySnapshot(mountedPhysicalDisks: Set<String>,
                                               inventoryRevision: UInt64)
        -> ForcedSleepActivitySnapshot {
        let snapshot = { () -> ForcedSleepActivitySnapshot in
            self.applyMountedPhysicalDisks(
                mountedPhysicalDisks,
                inventoryRevision: inventoryRevision
            )
            self.poll()
            return ForcedSleepActivitySnapshot(
                inventoryRevision: self.mountedInventoryRevision,
                mountedPhysicalDisks: self.mountedPhysicalBSDs,
                validDeltaSampledDisks: self.validDeltaSampledDisks,
                writing: self.forcedSleepWritingSet,
                reading: self.forcedSleepReadingSet
            )
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return snapshot()
        }
        return queue.sync(execute: snapshot)
    }

    /// 최신 mount inventory를 활동 표시에 반영한다. 내부 상태와 timer가 같은 serial queue를
    /// 사용하므로 poll과 겹쳐도, 추출된 디스크만 제거하고 다른 디스크의 grace는 보존한다.
    func updateMountedPhysicalDisks(_ disks: Set<String>?, inventoryRevision: UInt64?) {
        queue.async { [weak self] in
            self?.applyMountedPhysicalDisks(disks, inventoryRevision: inventoryRevision)
        }
    }

    /// Must run on `queue`.
    private func applyMountedPhysicalDisks(_ disks: Set<String>?,
                                           inventoryRevision: UInt64?) {
        guard DiskActivityInventoryGenerationPolicy.shouldReset(
            previousDisks: mountedPhysicalBSDs,
            newDisks: disks,
            previousRevision: mountedInventoryRevision,
            newRevision: inventoryRevision
        ) else { return }
        mountedPhysicalBSDs = disks
        mountedInventoryRevision = inventoryRevision
        // 동일 BSD가 재사용된 unplug/replug도 DA revision으로 구분한다. 새 generation에서
        // baseline과 delta를 다시 얻기 전까지 forced sleep은 fail closed.
        hasBaseline = false
        lastIOByDisk.removeAll()
        validDeltaSampledDisks.removeAll()
        let forcedCleared = forcedSleepActivityState.reset()
        forcedSleepWritingSet = forcedCleared.writing
        forcedSleepReadingSet = forcedCleared.reading
        guard let disks else {
            log.debug("DiskIOMonitor: mounted physical mapping unresolved; preserving IORegistry activity")
            return
        }

        let reconciled = activityState.reconcilePresentDisks(disks)
        setActive(writing: reconciled.writing, reading: reconciled.reading)
    }

    /// 대상 매체가 마운트됐을 때 호출. idempotent.
    func start() {
        queue.async { [weak self] in
            guard let self = self, self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 0.2, repeating: self.interval)
            t.setEventHandler { [weak self] in self?.poll() }
            t.resume()
            self.timer = t
            log.notice("DiskIOMonitor: started")
        }
    }

    /// 대상 매체가 모두 사라졌을 때 호출. idempotent. 상태 리셋 + (켜져 있었으면) 비활성 통지.
    func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            let wasRunning = self.timer != nil
            self.timer?.cancel()
            self.timer = nil
            self.hasBaseline = false
            self.lastIOByDisk = [:]
            self.validDeltaSampledDisks.removeAll()
            let cleared = self.activityState.reset()
            let forcedCleared = self.forcedSleepActivityState.reset()
            self.forcedSleepWritingSet = forcedCleared.writing
            self.forcedSleepReadingSet = forcedCleared.reading
            self.setActive(writing: cleared.writing, reading: cleared.reading)
            if wasRunning {
                log.notice("DiskIOMonitor: stopped")
            }
        }
    }

    /// A manual check must not reset the timer, the activity indicator or a sleep baseline.
    func manualSample() -> ManualActivitySample {
        queue.sync {
            ManualActivitySample(counters: Self.externalIOByDisk().io, recent: lastReadingSet.union(lastWritingSet))
        }
    }

    private func poll() {
        let sampleTime = ProcessInfo.processInfo.systemUptime
        let elapsed = characterSampleTime.map { sampleTime - $0 }
        characterSampleTime = sampleTime
        var displayBytes = Double(0)
        var displaySampleValid = false
        defer {
            let rate = displaySampleValid && elapsed.map({ $0 > 0 && $0 <= 5 }) == true
                ? displayBytes / (elapsed ?? 1) : nil
            reportCharacterActivity(rate: rate, time: sampleTime)
        }
        let (rawIO, hasEligibleMedia) = Self.externalIOByDisk()
        let io: [String: (read: UInt64, write: UInt64)]
        if let mountedPhysicalBSDs {
            io = rawIO.filter { mountedPhysicalBSDs.contains($0.key) }
        } else {
            io = rawIO
        }
        // 대상 매체가 없으면 baseline + grace 상태를 즉시 리셋한다.
        guard hasEligibleMedia, mountedPhysicalBSDs?.isEmpty != true else {
            hasBaseline = false
            lastIOByDisk = [:]
            validDeltaSampledDisks.removeAll()
            let cleared = activityState.reset()
            let forcedCleared = forcedSleepActivityState.reset()
            forcedSleepWritingSet = forcedCleared.writing
            forcedSleepReadingSet = forcedCleared.reading
            setActive(writing: cleared.writing, reading: cleared.reading)
            return
        }
        // 첫 폴은 baseline 만 기록 (직전 누적값을 모르므로 델타 계산 불가).
        guard hasBaseline else {
            lastIOByDisk = io
            validDeltaSampledDisks.removeAll()
            hasBaseline = true
            return
        }
        var detectedWriting = Set<String>()
        var detectedReading = Set<String>()
        var observedWriting = Set<String>()
        var observedReading = Set<String>()
        var validThisPoll = Set<String>()
        for (bsd, cur) in io {
            // 새 디스크와 counter reset은 delta를 0으로 단정하지 않고 이번 generation을
            // unknown으로 남긴다. 다음 단조 증가 interval부터 다시 certainty를 얻는다.
            guard let delta = DiskIOCounterDeltaPolicy.validatedDelta(
                previous: lastIOByDisk[bsd],
                current: cur
            ) else { continue }
            validThisPoll.insert(bsd)
            let wDelta = delta.write
            let rDelta = delta.read
            displayBytes += Double(wDelta) + Double(rDelta)
            if wDelta > 0 { observedWriting.insert(bsd) }
            if rDelta > 0 { observedReading.insert(bsd) }
            if wDelta >= writeThreshold { detectedWriting.insert(bsd) }
            if rDelta >= readThreshold  { detectedReading.insert(bsd) }
        }
        displaySampleValid = mountedPhysicalBSDs.map { !$0.isEmpty && validThisPoll == $0 } ?? false
        lastIOByDisk = io
        validDeltaSampledDisks = validThisPoll
        let activity = activityState.update(
            detectedWriting: detectedWriting,
            detectedReading: detectedReading,
            observedWriting: observedWriting,
            observedReading: observedReading,
            presentDisks: Set(io.keys)
        )
        let forcedActivity = forcedSleepActivityState.update(
            observedWriting: observedWriting,
            observedReading: observedReading,
            presentDisks: Set(io.keys),
            nowNanoseconds: DispatchTime.now().uptimeNanoseconds
        )
        forcedSleepWritingSet = forcedActivity.writing
        forcedSleepReadingSet = forcedActivity.reading
        setActive(writing: activity.writing, reading: activity.reading)
    }

    private func setActive(writing: Set<String>, reading: Set<String>) {
        guard writing != lastWritingSet || reading != lastReadingSet else { return }
        lastWritingSet = writing
        lastReadingSet = reading
        log.debug("DiskIOMonitor: writing=\(writing.sorted(), privacy: .public) reading=\(reading.sorted(), privacy: .public)")
        DispatchQueue.main.async { [weak self] in self?.onActivityChanged?(writing, reading) }
    }

    /// 대상 물리 디스크별 누적 (read, write) 바이트 (whole-disk BSD → bytes) + 대상 매체 존재 여부.
    /// IORegistry 만 사용.
    private static func externalIOByDisk() -> (
        io: [String: (read: UInt64, write: UInt64)],
        hasEligibleMedia: Bool
    ) {
        let opts = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,
                                           IOServiceMatching("IOBlockStorageDriver"),
                                           &iter) == KERN_SUCCESS else {
            return ([:], false)
        }
        defer { IOObjectRelease(iter) }

        var io: [String: (read: UInt64, write: UInt64)] = [:]
        var hasEligibleMedia = false
        var svc = IOIteratorNext(iter)
        while svc != IO_OBJECT_NULL {
            if let pc = IORegistryEntrySearchCFProperty(svc, kIOServicePlane,
                                                        "Protocol Characteristics" as CFString,
                                                        kCFAllocatorDefault, opts) as? [String: Any],
               let media = wholeDiskMedia(forDriver: svc),
               DiskActivityMediaPolicy.shouldInclude(
                   physicalLocation: pc["Physical Interconnect Location"] as? String,
                   busProtocol: pc["Physical Interconnect"] as? String,
                   isRemovable: media.isRemovable,
                   isEjectable: media.isEjectable
               ) {
                hasEligibleMedia = true
                if let stats = IORegistryEntryCreateCFProperty(svc, "Statistics" as CFString,
                                                               kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any],
                   let counters = DiskIOCounterAvailabilityPolicy.counters(
                    read: (stats["Bytes (Read)"] as? NSNumber)?.uint64Value,
                    write: (stats["Bytes (Write)"] as? NSNumber)?.uint64Value
                   ) {
                    io[media.bsd] = (read: counters.read, write: counters.write)
                }
            }
            IOObjectRelease(svc)
            svc = IOIteratorNext(iter)
        }
        return (io, hasEligibleMedia)
    }

    private struct WholeDiskMedia {
        let bsd: String
        let isRemovable: Bool?
        let isEjectable: Bool?
    }

    /// `IOBlockStorageDriver` 의 자식 whole `IOMedia` 속성. BSD name 은 I/O 카운터 귀속에,
    /// removable/ejectable 은 내장 SDXC 와 내장 SSD 구분에 사용한다.
    private static func wholeDiskMedia(forDriver driver: io_service_t) -> WholeDiskMedia? {
        var it: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(driver, kIOServicePlane, &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var found: WholeDiskMedia?
        var child = IOIteratorNext(it)
        while child != IO_OBJECT_NULL {
            if found == nil,
               IOObjectConformsTo(child, "IOMedia") != 0,
               (IORegistryEntryCreateCFProperty(child, "Whole" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Bool) == true,
               let bsd = IORegistryEntryCreateCFProperty(
                   child, "BSD Name" as CFString, kCFAllocatorDefault, 0
               )?.takeRetainedValue() as? String {
                let removable = IORegistryEntryCreateCFProperty(
                    child, "Removable" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? Bool
                let ejectable = IORegistryEntryCreateCFProperty(
                    child, "Ejectable" as CFString, kCFAllocatorDefault, 0
                )?.takeRetainedValue() as? Bool
                found = WholeDiskMedia(
                    bsd: bsd,
                    isRemovable: removable,
                    isEjectable: ejectable
                )
            }
            IOObjectRelease(child)
            child = IOIteratorNext(it)
        }
        return found
    }
}

// MARK: - Login Item (SMAppService)

/// 로그인 시 자동 실행 — `SMAppService.mainApp` (macOS 13+).
/// 사용자가 메뉴 토글로 ON/OFF, 시스템 설정 → 일반 → 로그인 항목 에 등록됨.
///
/// **status 의미**:
/// - `.notRegistered` — 미등록 (default)
/// - `.enabled` — 등록 + 시스템 설정에서 허용 → 자동 실행됨
/// - `.requiresApproval` — 등록 했으나 시스템 설정에서 사용자가 허용 안 함 → 자동 실행 안 됨
/// - `.notFound` — `Contents/Library/LoginItems/` 안 가짜 helper 못 찾음 (mainApp 모드는 무관)
enum LoginItem {
    static var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    static func register() throws {
        try SMAppService.mainApp.register()
    }

    static func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    /// 시스템 설정 → 일반 → 로그인 항목 페이지 직접 열기.
    /// 사용자가 requiresApproval 상태인 우리 앱을 거기서 토글 켤 수 있도록.
    static func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

// MARK: - Sparkle Delegates (조용한 알림 패턴)

/// 자동 업데이트 UX:
///   1. Sparkle 이 24h 주기로 백그라운드 체크
///   2. 새 버전 발견 → Sparkle 다이얼로그 띄우지 않고 우리에게 위임
///   3. 메뉴바 아이콘에 빨간 점 + 메뉴 안 "🔴 새 버전 X.Y.Z 사용 가능" 항목 표시
///   4. 사용자가 그 항목 클릭 → 표준 Sparkle 다이얼로그 표시 → 다운로드/설치
///   5. 사용자가 다이얼로그 본 시점에 빨간 점 제거
///
/// 메뉴 안 "업데이트 확인…" 은 사용자 직접 트리거 — userInitiated=true 라
/// 이 hook 들이 가로채지 않고 표준 다이얼로그가 바로 뜬다.
extension AppDelegate: SPUStandardUserDriverDelegate {

    /// gentle reminder 모드 활성화 — Sparkle 이 자동 체크에서 발견한 업데이트를
    /// 즉시 다이얼로그로 띄우지 않고, willHandleShowingUpdate 로 위임한다.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    /// 자동 체크에서 발견된 업데이트를 Sparkle 표준 다이얼로그로 띄울지 결정.
    /// 메뉴바 앱(LSUIElement)은 immediate focus 상황이 거의 없고, 갑자기 모달이
    /// 뜨면 사용자가 깜짝 놀란다. 항상 false → 우리가 메뉴바 알림으로 처리.
    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        return false
    }

    /// 다이얼로그 표시 직전 호출. handleShowingUpdate=false 면 Sparkle 이 안 띄움 → 우리 차례.
    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        if state.userInitiated {
            if handleShowingUpdate, userInitiatedUpdateCheckState == .presenting {
                scheduleUserInitiatedUpdateFocus(includeModalWindow: false)
            }
            return
        }

        if !handleShowingUpdate {
            log.notice("Sparkle: gentle reminder — pending update \(update.displayVersionString, privacy: .public)")
            DispatchQueue.main.async { [weak self] in
                self?.pendingUpdate = update
            }
        }
    }

    /// 사용자가 업데이트 다이얼로그 봤음 → 빨간 점 제거.
    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        log.notice("Sparkle: user saw update dialog for \(update.displayVersionString, privacy: .public)")
        cancelUserInitiatedUpdateFocusRetries()
        DispatchQueue.main.async { [weak self] in
            self?.pendingUpdate = nil
        }
    }

    /// No-update/error는 Sparkle이 checking 창을 닫은 뒤 NSAlert.runModal로 새 창을 만든다.
    /// callback 반환 뒤 modal loop에서만 modalWindow가 생기므로 별도 retry generation을 건다.
    func standardUserDriverWillShowModalAlert() {
        guard userInitiatedUpdateCheckState == .presenting else { return }
        activateForUserInitiatedUpdate()
        scheduleUserInitiatedUpdateFocus(includeModalWindow: true)
    }

    func standardUserDriverDidShowModalAlert() {
        guard userInitiatedUpdateCheckState == .presenting else { return }
        finishUserInitiatedUpdatePresentation()
    }

    func standardUserDriverWillFinishUpdateSession() {
        guard userInitiatedUpdateCheckState == .presenting else { return }
        finishUserInitiatedUpdatePresentation()
    }
}

extension AppDelegate: SPUUpdaterDelegate {
    /// `willInstallUpdate` proves only that Sparkle is about to attempt installation. Completion
    /// is emitted on the next successful launch and only when this target build is actually live.
    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        guard let source = AppLifecycleTelemetryController.currentBuild() else { return }
        let target = AppLifecycleBuild(
            version: item.displayVersionString,
            build: item.versionString
        )
        if let controller = lifecycleTelemetryController {
            controller.markPendingUpdate(source: source, target: target)
        } else {
            earlyUpdateMarker = (source, target, Date())
        }
    }

    /// A canceled or failed install cannot be promoted to update_completed on a later relaunch.
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        earlyUpdateMarker = nil
        lifecycleTelemetryController?.clearPendingUpdate()
    }

    // 나머지 옵셔널 hook 들은 기본 동작으로 충분 — 향후 필요 시 추가:
    //   - feedURLString(for:) : 동적으로 SUFeedURL 변경 (예: beta 채널)
    //   - allowedSystemProfileKeys(for:) : 익명 텔레메트리 옵트인
    //   - bestValidUpdate(in:for:) : 사용자 시스템에 맞는 best 버전 선택 로직 커스텀
}

// MARK: - 익명 오류 수집 (crash & error reporting)
//
// 직배포(Developer ID + Sparkle) 환경은 Apple 크래시 집계에 안 잡힌다. 외부 SaaS(Sentry 등) 없이
// 데이터 통제권을 유지하기 위해 자체 Cloudflare Worker(appcast 텔레메트리와 같은 스택)로 보낸다.
//
// 설계 핵심:
//   - 인프로세스 시그널 핸들러 없음. macOS 가 적어둔 `~/Library/Logs/DiagnosticReports/DiskOUT-*.ips`
//     를 *다음 실행* 때 수확(deferred harvest) → 파싱 → 스크럽 → POST. 견고하고 async-signal-safe 걱정 0.
//   - 프라이버시 최우선: 디스크명·볼륨명·경로·유저명·원본 IP 는 절대 전송 안 함. 불확실하면 필드 생략.
//   - 전부 best-effort: 모든 네트워크/파싱 에러 swallow. 앱을 절대 크래시시키지 않는다.
//   - `SettingsStore.crashReportingEnabled`(default ON) 으로 전체 게이트.

/// 리포트 전송 공통 인프라 — 엔드포인트, 버전 메타, 스크럽, 무시-실패 POST.
fileprivate enum ReportEndpoint {
    static let url = URL(string: "https://diskout-appcast.sukmack.workers.dev/report")!
    static let expectedBundleID = "com.yongza.ejectdrives"
    static let signatureLimit = 256
    static let detailLimit = 4096   // ~4KB cap
    private static let operations = CancelableOperationRegistry(enabled: false)

    /// Turning diagnostics off is a hard boundary: reject queued work and cancel active requests.
    static func setReportingEnabled(_ enabled: Bool) {
        operations.setEnabled(enabled)
    }

    /// CFBundleShortVersionString — 못 읽으면 "?".
    static var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
    }

    /// macOS 버전 — coarse "major.minor.patch" 만 (빌드 번호·하드웨어 미포함).
    static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// best-effort POST — 짧은 타임아웃, 모든 에러 swallow, 절대 throw/crash 안 함.
    /// payload 의 모든 문자열 값은 호출 전에 스크럽·truncate 가 끝나 있어야 한다.
    /// `completion(success)` 는 실제 2xx 응답일 때만 true (오프라인·타임아웃·non-2xx → false).
    /// 호출부가 결과에 따라 dedup 기록 여부를 정할 수 있게 (예: 크래시 at-least-once).
    static func post(_ payload: [String: String], completion: ((Bool) -> Void)? = nil) {
        guard SettingsStore.crashReportingEnabled else {
            completion?(false)
            return
        }
        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
            completion?(false)
            return
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let completionGate = OneShotBooleanCallback(completion)
        // 응답·에러는 best-effort. success = (에러 없음 && HTTP 2xx). completion 절대 throw/crash 안 함.
        let operationID = UUID()
        let task = session.dataTask(with: request) { _, response, error in
            let success = error == nil
                && ((response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false)
            operations.finish(id: operationID)
            completionGate.call(success)
            session.finishTasksAndInvalidate()
        }
        guard operations.register(id: operationID, cancel: {
            task.cancel()
            session.invalidateAndCancel()
        }) else {
            session.invalidateAndCancel()
            completionGate.call(false)
            return
        }
        task.resume()
    }
}

/// 전송 전 클라이언트 스크럽 — `.ips` 엔 홈 경로·유저명·마운트 볼륨명이 섞인다.
/// 설정 고지("디스크명·경로·신원 절대 미전송")의 약속을 지키는 마지막 방어선.
fileprivate enum ReportScrubber {
    /// `NSHomeDirectory()`/`/Users/<name>/…` → `~/…`, `/Volumes/<name>` 제거,
    /// 비경로 토큰에 박힌 유저명 치환, secret 패턴 마스킹.
    /// 순서 중요: 홈 경로 prefix 치환 먼저 → 그래야 그 뒤 패턴들이 익명화된 경로를 본다.
    static func scrub(_ input: String) -> String {
        var s = input

        // 1) 홈 경로 익명화.
        //    1a) 리터럴 NSHomeDirectory() prefix 를 먼저 ~ 로 — 공백·아포스트로피 등
        //        특수문자 포함 유저명까지 완전 커버 (제네릭 정규식이 꼬리를 흘리는 문제 차단).
        let home = NSHomeDirectory()
        if !home.isEmpty {
            s = s.replacingOccurrences(of: home, with: "~")
        }
        //    1b) 제네릭 /Users/<name>/  →  ~/   (이름 부분이 곧 유저명이라 함께 제거).
        //        세그먼트를 *다음 슬래시까지* 소비 → 공백·아포스트로피 포함 이름(다른 사용자
        //        경로 포함)도 꼬리 안 흘리고 제거. 과다 스크럽은 프라이버시상 안전한 방향.
        s = replace(s, pattern: #"/Users/[^/\n]+/"#, with: "~/")
        //    경로 끝(슬래시 없이 끝나는) /Users/<name> 도 처리
        s = replace(s, pattern: #"/Users/[^/\n]+"#, with: "~")
        // /private/var/folders/... (유저별 임시 경로) — 식별 가능성 차단
        s = replace(s, pattern: #"/private/var/folders/[^\s"']*"#, with: "~tmp")
        s = replace(s, pattern: #"/var/folders/[^\s"']*"#, with: "~tmp")

        // 2) 마운트된 볼륨 이름 제거 — 그 자체가 개인정보 (외장 라벨 등).
        //    멀티워드 라벨("My Passport")까지 먹도록 줄 끝/따옴표까지 소비
        //    (꼬리 토큰 과다 스크럽은 프라이버시 측면에서 안전한 방향).
        s = replace(s, pattern: #"/Volumes/[^"'\n]*"#, with: "/Volumes/…")

        // 3) 비경로 토큰에 남은 유저명 치환 — reverse-DNS id(com.<name>.helper),
        //    dispatch-queue 라벨, 서명 문자열 등은 위 경로 규칙을 안 거친다.
        //    word-boundary + 대소문자 무시로 단독 등장만 <user> 로.
        let user = NSUserName()
        if !user.isEmpty {
            let escaped = NSRegularExpression.escapedPattern(for: user)
            s = replace(s, pattern: #"(?i)\b"# + escaped + #"\b"#, with: "<user>")
        }

        // 4) 명백한 secret 패턴 마스킹 (key/token/password/secret = value)
        s = replace(s, pattern: #"(?i)(api[_-]?key|secret|token|password|passwd|pwd|bearer)\b\s*[:=]\s*\S+"#, with: "$1=***")
        // sk-/ghp_ 같은 잘 알려진 토큰 prefix
        s = replace(s, pattern: #"\b(sk|pk|ghp|gho|ghs|xox[baprs])[-_][A-Za-z0-9]{8,}"#, with: "***")

        return s
    }

    private static func replace(_ s: String, pattern: String, with template: String) -> String {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let range = NSRange(s.startIndex..., in: s)
        return re.stringByReplacingMatches(in: s, options: [], range: range, withTemplate: template)
    }
}

/// 핸들드 에러(eject 실패 등) 카테고리 집계 — `kind:"error"`.
/// 호출부는 **코스 카테고리만** 넘긴다 (디스크명·볼륨명·BSD·경로 금지).
/// 클라이언트 dedup: 같은 `(signature, app_version)` 은 영구히 1회만 전송.
fileprivate enum ErrorReporter {
    private static let sentKey = "errorReporting.sentSignatures"
    private static let sentCap = 500
    private static let lock = NSLock()

    /// 코스 카테고리 시그니처를 1회 한정 전송. crashReportingEnabled OFF 면 no-op.
    /// 모든 작업은 best-effort — 절대 throw/crash 안 함.
    static func report(signature rawSignature: String) {
        guard SettingsStore.crashReportingEnabled else { return }

        let version = ReportEndpoint.appVersion
        // 전송될 시그니처(truncate 후)로 dedup 키를 만든다 — POST 되는 값과 dedup 기준 일치.
        let signature = String(rawSignature.prefix(ReportEndpoint.signatureLimit))
        // dedup 키 = "signature|version" — 같은 버전에서 같은 에러는 한 번만.
        let dedupKey = "\(signature)|\(version)"

        lock.lock()
        // 순서 보존 array — cap 초과 trim 시 오래된 것부터 버리고 방금 넣은 키는 절대 안 버림.
        var sent = UserDefaults.standard.stringArray(forKey: sentKey) ?? []
        if sent.contains(dedupKey) {
            lock.unlock()
            return
        }
        sent.append(dedupKey)
        // array 무한 성장 방지 — 안전 상한 (시그니처 종류는 본질적으로 적음). 가장 오래된 것부터 drop.
        if sent.count > sentCap {
            sent.removeFirst(sent.count - sentCap)
        }
        UserDefaults.standard.set(sent, forKey: sentKey)
        lock.unlock()

        DispatchQueue.global(qos: .utility).async {
            guard SettingsStore.crashReportingEnabled else { return }
            ReportEndpoint.post([
                "kind": "error",
                "signature": signature,
                "app_version": version,
                "os_version": ReportEndpoint.osVersion,
            ])
        }
    }
}

/// 크래시 사후 수확 — DiagnosticReports 의 새 `.ips` 만 스캔·파싱·스크럽·전송.
fileprivate enum CrashReporter {
    // 이미 리포트한 크래시 신원(incident_id 등)의 *순서 보존* 배열을 보관한다.
    // 단일 watermark(lastSeenCrashDate) 방식은 파싱 실패한 .ips 를 영구히 건너뛰어
    // (spec §2 "진짜 새 크래시 영구 억제 금지" 위반) 폐기. 신원 집합으로 dedup 한다.
    private static let reportedKey = "crashReporting.reportedIdentities"
    private static let reportedCap = 200
    // mtime 은 디렉터리 스캔 범위를 좁히는 *나이 사전필터* 로만 사용 (식별엔 안 씀).
    // Time Machine/iCloud/마이그레이션이 mtime 을 리셋해도 신원 집합이 dedup 을 책임진다.
    private static let maxAgeSeconds: TimeInterval = 30 * 24 * 60 * 60   // ~30일
    private static let topFrameLimit = 20
    private static let lock = NSLock()

    /// crashReportingEnabled 면 백그라운드 utility 큐에서 수확 시작. launch 를 절대 막지 않음.
    static func harvestIfEnabled() {
        guard SettingsStore.crashReportingEnabled else { return }
        DispatchQueue.global(qos: .utility).async {
            harvest()
        }
    }

    /// 단일 패스 수확 — 어떤 `.ips` 가 malformed 여도 전체가 안전하게 진행.
    /// 신원이 이미 리포트 집합에 있으면 skip. 파싱 + 전송 2xx 성공 후에만 신원을 집합에 추가.
    private static func harvest() {
        let fm = FileManager.default
        guard let logsDir = fm.urls(for: .libraryDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Logs/DiagnosticReports", isDirectory: true) else { return }

        let candidates: [URL]
        do {
            let contents = try fm.contentsOfDirectory(
                at: logsDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])
            candidates = contents.filter {
                $0.pathExtension == "ips" && $0.lastPathComponent.hasPrefix("DiskOUT-")
            }
        } catch {
            return  // 폴더 없음/권한 등 — best-effort, 조용히 종료.
        }

        // 리포트된 신원 집합을 한 번 읽어와 메모리에서 비교 (순서 보존).
        // 이 스냅샷은 *이전 실행* 까지의 신원 — 같은 실행 내 파일은 신원이 서로 달라 중복 전송 없음.
        let reported = loadReported()
        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)

        for url in candidates {
            guard SettingsStore.crashReportingEnabled else { return }
            // 나이 사전필터: ~30일보다 오래된 .ips 는 스캔 비용 절감 위해 무시 (식별 아님).
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            guard mtime >= cutoff else { continue }

            // 파싱·전송은 개별 try? 로 격리 — 한 파일이 깨져도 다음 파일 계속.
            // 파싱 실패 → continue (신원 미기록 → 다음 실행 때 재시도).
            guard let parsed = parseIPS(at: url) else { continue }

            // 이미 리포트한 신원이면 skip.
            if reported.contains(parsed.identity) { continue }

            ReportEndpoint.post([
                "kind": "crash",
                "signature": parsed.signature,
                "detail": parsed.detail,
                "app_version": parsed.appVersion,
                "os_version": parsed.osVersion,
            ]) { success in
                // at-least-once: 실제 2xx 성공 시에만 신원 기록. 실패(오프라인·타임아웃·5xx)면
                // 미기록 → 다음 실행 때 재시도 (.ips 는 30일 내 디스크에 남아있음). 중복 전송은
                // 서버측 UNIQUE(day,install_hash,kind,signature) dedup 이 흡수.
                if success { recordReported(parsed.identity) }
            }
        }
    }

    /// 리포트된 신원 배열 로드 (순서 보존).
    private static func loadReported() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return UserDefaults.standard.stringArray(forKey: reportedKey) ?? []
    }

    /// 신원 1건 기록 후 cap 초과 시 *가장 오래된 것부터* drop (방금 추가한 건 절대 안 버림).
    /// POST 완료 콜백(백그라운드 큐)에서 호출 — 디스크 최신본을 다시 읽어 동시성 손실 방지.
    private static func recordReported(_ identity: String) {
        lock.lock(); defer { lock.unlock() }
        var arr = UserDefaults.standard.stringArray(forKey: reportedKey) ?? []
        if arr.contains(identity) { return }
        arr.append(identity)
        if arr.count > reportedCap {
            arr.removeFirst(arr.count - reportedCap)
        }
        UserDefaults.standard.set(arr, forKey: reportedKey)
    }

    private struct ParsedCrash {
        let identity: String
        let signature: String
        let detail: String
        let appVersion: String
        let osVersion: String
    }

    /// modern `.ips` = 헤더 JSON 한 줄 + 바디 JSON. 둘 다 파싱해 시그니처/디테일 추출.
    /// 어느 단계든 형식이 어긋나면 nil (best-effort).
    private static func parseIPS(at url: URL) -> ParsedCrash? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        guard let document = CrashReportParsing.document(
            from: raw,
            expectedBundleID: ReportEndpoint.expectedBundleID
        ) else { return nil }
        let header = document.header
        let body = document.body

        // 앱 버전 — 헤더의 app_version 우선, 없으면 현재 번들 버전.
        let crashAppVersion = (header["app_version"] as? String).map { String($0.prefix(64)) }
            ?? ReportEndpoint.appVersion
        // OS 버전 — 바디 osVersion.train / .build 사용, 없으면 현재 OS.
        let crashOSVersion = osVersionString(from: body) ?? ReportEndpoint.osVersion

        // 예외 타입 (signal). exception.type 가 핵심.
        let exception = body["exception"] as? [String: Any]
        let exceptionType = (exception?["type"] as? String) ?? "UNKNOWN_EXCEPTION"
        let exceptionSignal = exception?["signal"] as? String
        let exceptionLabel = exceptionSignal.map { "\(exceptionType) (\($0))" } ?? exceptionType

        // 크래시 스레드 백트레이스 추출.
        let (topAppSymbol, frameLines) = CrashReportParsing.backtrace(
            from: body,
            topFrameLimit: topFrameLimit
        )

        // SIGNATURE = 예외타입 + top 앱 프레임 심볼.
        let rawSignature = topAppSymbol.map { "\(exceptionLabel) @ \($0)" } ?? exceptionLabel
        let signature = String(ReportScrubber.scrub(rawSignature).prefix(ReportEndpoint.signatureLimit))

        // DETAIL = 스크럽된 백트레이스 (예외 라벨 + 상위 N 프레임), ~4KB cap.
        var detailLines = ["\(exceptionLabel)"]
        detailLines.append(contentsOf: frameLines)
        let scrubbedDetail = ReportScrubber.scrub(detailLines.joined(separator: "\n"))
        let detail = String(scrubbedDetail.prefix(ReportEndpoint.detailLimit))

        // 크래시 내재 타임스탬프 — 바디 captureTime 우선, 없으면 헤더 timestamp.
        // 신원 해시 fallback 에만 쓰고, mtime 은 절대 신원에 안 쓴다(dedup 은 신원 집합이 책임).
        let captureTime = (body["captureTime"] as? String) ?? (header["timestamp"] as? String)

        // 신원 = 헤더 incident_id(UUID) → crashReporterKey → (captureTime+signature) 안정 해시.
        let identity = crashIdentity(header: header, captureTime: captureTime, signature: signature)

        return ParsedCrash(identity: identity,
                           signature: signature,
                           detail: detail,
                           appVersion: crashAppVersion,
                           osVersion: crashOSVersion)
    }

    /// 크래시 신원 한 줄: incident_id(UUID) 우선, 없으면 crashReporterKey,
    /// 둘 다 없으면 (captureTime + signature) 의 안정 해시. dedup 의 기준.
    private static func crashIdentity(header: [String: Any], captureTime: String?, signature: String) -> String {
        if let incident = (header["incident_id"] as? String), !incident.isEmpty {
            return "iid:" + incident
        }
        if let key = (header["crashReporterKey"] as? String), !key.isEmpty {
            return "crk:" + key
        }
        // fallback: 외부 의존 없는 결정적 해시(FNV-1a 64-bit, hex). 같은 크래시는 항상 같은 값.
        let basis = (captureTime ?? "") + "|" + signature
        return "h:" + stableHashHex(basis)
    }

    /// FNV-1a 64-bit → 16자리 hex. CryptoKit 의존 없이 안정·결정적 (dedup 키 용도로 충분).
    private static func stableHashHex(_ s: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* prime
        }
        return String(hash, radix: 16)
    }

    /// 바디 osVersion = { "train": "macOS 14.5", "build": "..." } 형태. train 만 (build 미포함).
    private static func osVersionString(from body: [String: Any]) -> String? {
        guard let os = body["osVersion"] as? [String: Any] else { return nil }
        if let train = os["train"] as? String { return String(train.prefix(64)) }
        return nil
    }

}
