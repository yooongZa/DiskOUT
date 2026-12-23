import AppKit

/// Exercise the real settings controls without opening a browser, touching Keychain or changing
/// the installed app's defaults. The renderer has a separate 130-tile artwork test.
@main enum MonthlyCharacterSettingsTests {
    static func main() {
        _ = NSApplication.shared
        let suite = "DiskOUT.MonthlyCharacterSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let january = CharacterPack.newYear2027, february = CharacterPack.valentine2027
        if let path = ProcessInfo.processInfo.environment["DISKOUT_MONTHLY_CALENDAR"] {
            checkWorkerCalendar(path)
        }
        let available: Set<CharacterPack> = [january, february]
        let store = CharacterPromotionStore(defaults: defaults, monthlyArtwork: available)
        let start = february.saleWindow!.trialStart
        let newYear = january.saleWindow!
        var date = newYear.trialStart.addingTimeInterval(-39 * 3600) // December 23, 09:00 KST
        var selected = CharacterSelection(display: .characters, collection: .basic)
        var owned: Set<CharacterPack> = []
        let seasonal: Set<CharacterPack> = [.halloween, .christmas]
        var checkouts = [CharacterPack]()
        let view = CharacterSettingsView(selection: { selected }, owned: { owned },
            purchasable: { (seasonal.contains($0) || $0.saleWindow?.phase(at: date) == .onSale) && !owned.contains($0) },
            busy: { false },
            apply: { selected = $0; store.cancelTrial() },
            purchase: { checkouts.append($0) },
            effectiveSelection: { store.effectiveSelection(saved: selected, owned: owned, at: date) },
            trialStatus: { store.status(for: $0, owned: owned, purchasable: seasonal, at: date) },
            startTrial: { pack in
                precondition(store.startTrial(CharacterLaunchCampaign.campaign(for: pack)!,
                    owned: owned, purchasable: seasonal, at: date))
            }, endTrial: { store.cancelTrial() }, monthlyArtwork: available, now: { date })
        func visible(_ item: NSView) -> [NSView] {
            guard !item.isHidden else { return [] }
            return [item] + ((item as? NSStackView)?.arrangedSubviews ?? item.subviews).flatMap(visible)
        }
        func layout() {
            view.refresh()
            view.setFrameSize(view.fittingSize)
            view.layoutSubtreeIfNeeded()
            precondition(abs(view.frame.width - UI.settingsContentWidth) < 1, "character pane width")
            for button in visible(view).compactMap({ $0 as? NSButton }) {
                precondition(button.frame.width + 1 >= button.intrinsicContentSize.width,
                             "truncated action \(button.title)")
            }
        }
        func button(_ text: String, exact: Bool = false) -> NSButton? {
            let actions = visible(view).compactMap { $0 as? NSButton }.filter { !($0 is NSPopUpButton) }
            return actions.first { $0.title == text } ?? (exact ? nil : actions.first { $0.title.contains(text) })
        }
        func press(_ text: String) {
            guard let action = button(text), action.isEnabled else { fatalError("Missing action \(text)") }
            action.performClick(nil)
            layout()
        }
        // Use the actual localized controls, including VoiceOver and the release tooltip.
        for (pack, days) in [(CharacterPack.halloween, 3), (.christmas, 7)] {
            let campaign = CharacterLaunchCampaign.campaign(for: pack)!
            let announcement = CharacterAnnouncementView(campaign: campaign, kind: .release)
            let started = CharacterAnnouncementView(campaign: campaign, kind: .trialStarted)
            let title = String(localized: "\(days)-Day Menu Bar Trial")
            precondition(announcement.primaryButton.toolTip == title && title.contains(String(days)))
            precondition(started.accessibilityLabel()?.contains(String(days)) == true)
            let message = String(localized: "\(pack.title) · \(days)-day trial started")
            precondition(message.contains(pack.title) && message.contains(String(days)))
            precondition(visible(started).compactMap { $0 as? NSTextField }.contains { $0.stringValue == message })
            view.preview(collection: campaign.collection)
            layout()
            precondition(button(january.title) == nil)
            precondition(visible(view).compactMap { $0 as? NSTextField }.contains { $0.stringValue == title })
            press(String(localized: "Try for \(days) Days"))
            precondition(store.expiration == date.addingTimeInterval(Double(days * 86_400)))
            if pack == .halloween { press(String(localized: "End Trial")) }
        }
        date = newYear.trialStart.addingTimeInterval(-1)
        layout()
        precondition(button(january.title) == nil)
        date = newYear.trialStart
        layout()
        press(january.title)
        // In Simplified Chinese the preview shortcut also contains the entire start-button title.
        precondition(store.activePack(at: date) == .christmas && button(String(localized: "Try for Free"), exact: true) == nil)
        press(String(localized: "End Trial"))
        precondition(button(String(localized: "Buy Pack…")) == nil)
        press(String(localized: "Try for Free"))
        precondition(store.activePack(at: date) == january && store.expiration == newYear.saleStart)
        date = newYear.saleStart
        precondition(store.expireTrial(at: date))
        layout()
        precondition(button(String(localized: "Buy Pack…"))?.isEnabled == true && checkouts.isEmpty)
        precondition(store.status(for: .christmas, owned: [], purchasable: seasonal, at: date) == .ended)

        owned = seasonal
        selected.collection = .halloween
        date = start.addingTimeInterval(-1)
        layout()
        precondition(button(january.title) != nil && button(february.title) == nil)
        date = start
        layout()
        precondition(button(january.title) != nil && button(february.title) != nil)
        checkMonthlyTitles()
        press(february.title)
        precondition(checkouts.isEmpty && store.activePack(at: date) == nil)
        precondition(button(String(localized: "Buy Pack…")) == nil)
        press(String(localized: "Try for Free"))
        precondition(store.activePack(at: date) == february && selected.collection == .halloween)
        press(january.title)
        press(String(localized: "Buy Pack…"))
        precondition(checkouts == [january])
        owned.insert(january)
        layout()
        precondition(store.activePack(at: date) == february && selected.collection == .halloween,
                     "buying a different pack must not interrupt the preview")
        press(february.title)
        press(String(localized: "End Trial"))
        press(String(localized: "Try for Free"))
        date = february.saleWindow!.saleStart
        precondition(store.expireTrial(at: date))
        layout()
        precondition(selected.collection == .halloween && store.activePack(at: date) == nil)
        precondition(button(String(localized: "Try for Free")) == nil)
        press(String(localized: "Buy Pack…"))
        precondition(checkouts == [january, february])
        date = february.saleWindow!.saleEnd
        layout()
        precondition(button(String(localized: "Sale Ended"))?.isEnabled == false)
        owned.insert(february)
        layout()
        precondition(selected.collection == .monthly(february))
        precondition(button(String(localized: "Sale Ended")) == nil)
        print("MonthlyCharacterSettingsTests: PASS (\(january.title))")
    }

    private static func checkWorkerCalendar(_ path: String) {
        struct Edition: Decodable {
            let id: String
            let amount: String
            let trialAt, startsAt, endsAt: Double
        }
        let data = try! Data(contentsOf: URL(fileURLWithPath: path))
        let editions = try! JSONDecoder().decode([Edition].self, from: data)
        precondition(editions.map(\.id) == CharacterPack.monthly2027.map(\.rawValue))
        for (pack, edition) in zip(CharacterPack.monthly2027, editions) {
            let window = pack.saleWindow!
            precondition(window.trialStart.timeIntervalSince1970 * 1000 == edition.trialAt)
            precondition(window.saleStart.timeIntervalSince1970 * 1000 == edition.startsAt)
            precondition(window.saleEnd.timeIntervalSince1970 * 1000 == edition.endsAt)
            precondition(pack.priceUSD.replacingOccurrences(of: ".", with: "") == edition.amount)
        }
    }

    private static func checkMonthlyTitles() {
        for pack in CharacterPack.monthly2027 {
            let titles = [String(localized: "\(pack.title) · Free Trial"),
                          String(localized: "\(pack.title) · This Month")]
            for title in titles {
                let button = NSButton(title: title, target: nil, action: nil)
                button.bezelStyle = .roundRect; button.controlSize = .small
                precondition(button.fittingSize.width <= (UI.settingsContentWidth - UI.rowSpacing) / 2, title)
            }
        }
    }
}
