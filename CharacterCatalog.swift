import Foundation

enum CharacterCollection: RawRepresentable, CaseIterable, Hashable {
    case basic, halloween, christmas
    case monthly(CharacterPack)

    static let allCases: [CharacterCollection] = [.basic, .halloween, .christmas]
        + CharacterPack.monthly2027.map(CharacterCollection.monthly)

    init?(rawValue: String) {
        switch rawValue {
        case "basic": self = .basic
        case "halloween": self = .halloween
        case "christmas": self = .christmas
        default:
            guard let pack = CharacterPack(rawValue: rawValue), pack.saleWindow != nil else { return nil }
            self = .monthly(pack)
        }
    }

    var rawValue: String {
        switch self {
        case .basic: return "basic"
        case .halloween: return "halloween"
        case .christmas: return "christmas"
        case .monthly(let pack): return pack.rawValue
        }
    }

    static func visible(artwork: Set<CharacterPack>, owned: Set<CharacterPack>, at now: Date) -> [Self] {
        allCases.filter { collection in
            guard case .monthly(let pack) = collection else { return true }
            return artwork.contains(pack) && (owned.contains(pack) || pack.saleWindow!.phase(at: now) != .upcoming)
        }
    }

    // The display name can change with a seasonal edition; persisted IDs and ownership stay stable.
    var title: String {
        switch self {
        case .basic: return String(localized: "Basic Characters")
        case .halloween: return String(localized: "2026 Halloween")
        case .christmas: return CharacterPack.christmas.title
        case .monthly(let pack): return pack.title
        }
    }
    var paidPack: CharacterPack? {
        switch self {
        case .basic: return nil
        case .halloween: return .halloween
        case .christmas: return .christmas
        case .monthly(let pack): return pack
        }
    }

    func visual(for count: Int) -> CharacterVisual {
        switch self {
        case .basic: return (0...12).contains(count) ? .basic(count: count, reactive: true) : .numbers
        case .halloween: return HalloweenCharacter.character(for: count).map { .halloween($0, animated: true) } ?? .numbers
        case .christmas: return ChristmasCharacter(rawValue: count).map(CharacterVisual.christmas) ?? .numbers
        case .monthly(let pack): return (0...9).contains(count) ? .monthly(pack, count: count) : .numbers
        }
    }

    func accessibilityTitle(for count: Int) -> String {
        switch visual(for: count) {
        case .halloween(let character, _): return character.previewTitle
        case .christmas(let character): return "\(count) · \(character.title)"
        case .monthly(let pack, _): return "\(count) · \(pack.title)"
        default: return String(localized: "Drive Count: \(count)")
        }
    }
}

enum ChristmasCharacter: Int, CaseIterable {
    case wreath, santa, bells, tree, reindeer, cookie, snowflake, cane, snowman, scroll

    var title: String {
        switch self {
        case .wreath: return String(localized: "Sleepy Wreath")
        case .santa: return String(localized: "Santa Hat")
        case .bells: return String(localized: "Twin Bells")
        case .tree: return String(localized: "Nodding Tree")
        case .reindeer: return String(localized: "Delivery Reindeer")
        case .cookie: return String(localized: "Star Cookie")
        case .snowflake: return String(localized: "Dancing Snowflake")
        case .cane: return String(localized: "Candy Cane")
        case .snowman: return String(localized: "Snowman")
        case .scroll: return String(localized: "Santa’s Gift List")
        }
    }
}
enum CharacterDisplayMode: String { case numbers, characters }

enum HalloweenCharacter: String, CaseIterable {
    case pumpkin = "pumpkin_zero", staff = "one_staff", bicycle = "two_wheel_bicycle"
    case hound = "three_head_hound", desk = "four_leg_desk", star = "five_point_witch"
    case web = "six_spoke_web", scythe = "seven_scythe", spider = "eight_leg_spider", fox = "nine_tail_fox"

    var driveCount: Int {
        switch self {
        case .pumpkin: return 0; case .staff: return 1; case .bicycle: return 2; case .hound: return 3
        case .desk: return 4; case .star: return 5; case .web: return 6; case .scythe: return 7
        case .spider: return 8; case .fox: return 9
        }
    }
    static func character(for count: Int) -> HalloweenCharacter? {
        allCases.first { $0.driveCount == count }
    }
    var title: String {
        switch self {
        case .pumpkin: return String(localized: "Pumpkin")
        case .staff: return String(localized: "Witch's Broom")
        case .bicycle: return String(localized: "Halloween Bicycle")
        case .hound: return String(localized: "Cerberus")
        case .desk: return String(localized: "Four-Legged Desk")
        case .star: return String(localized: "Witch-Hat Star")
        case .web: return String(localized: "Six-Spoke Web")
        case .scythe: return String(localized: "Seven-Shaped Scythe")
        case .spider: return String(localized: "Eight-Legged Spider")
        case .fox: return String(localized: "Nine-Tailed Fox")
        }
    }
    var previewTitle: String { "\(driveCount) · \(title)" }
}

struct CharacterSelection: Equatable {
    var display: CharacterDisplayMode = .characters
    var collection: CharacterCollection = .basic

    init() {}
    init(display: CharacterDisplayMode, collection: CharacterCollection) {
        self.display = display
        self.collection = collection
    }
    init(defaults: UserDefaults) {
        display = CharacterDisplayMode(rawValue: defaults.string(forKey: "character.display") ?? "") ?? .characters
        collection = CharacterCollection(rawValue: defaults.string(forKey: "character.collection") ?? "") ?? .basic
        // The old character.halloween choice is deliberately ignored: live artwork follows count.
    }
    func save(to defaults: UserDefaults) {
        defaults.set(display.rawValue, forKey: "character.display")
        defaults.set(collection.rawValue, forKey: "character.collection")
        defaults.removeObject(forKey: "character.halloween")
        defaults.removeObject(forKey: "character.basicReactive")
        defaults.removeObject(forKey: "character.halloweenAnimated")
    }
}

enum CharacterVisual: Equatable {
    case numbers
    case basic(count: Int, reactive: Bool)
    case halloween(HalloweenCharacter, animated: Bool)
    case christmas(ChristmasCharacter)
    case monthly(CharacterPack, count: Int)
}

enum CharacterPresentationPolicy {
    static func visual(selection: CharacterSelection, owned: Set<CharacterPack>, count: Int) -> CharacterVisual {
        guard selection.display == .characters else { return .numbers }
        if let required = selection.collection.paidPack, !owned.contains(required) {
            return CharacterCollection.basic.visual(for: count)
        }
        return selection.collection.visual(for: count)
    }
}
