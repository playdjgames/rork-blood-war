//
//  GameModels.swift
//  TheShadow
//
//  Blood War — save record and all value types. The JSON file on device is
//  `bloodWarSave.json` and the record fields are exactly the master spec's.
//

import Foundation

// MARK: - Resources

/// The five resource piles. JSON keys are the spec words.
struct Resources: Codable, Equatable {
    var food: Int
    var wood: Int
    var stone: Int
    var iron: Int
    var gold: Int

    static let zero = Resources(food: 0, wood: 0, stone: 0, iron: 0, gold: 0)

    func value(_ name: String) -> Int {
        switch name {
        case "food": return food
        case "wood": return wood
        case "stone": return stone
        case "iron": return iron
        case "gold": return gold
        default: return 0
        }
    }

    mutating func add(_ name: String, _ amount: Int) {
        switch name {
        case "food": food += amount
        case "wood": wood += amount
        case "stone": stone += amount
        case "iron": iron += amount
        case "gold": gold += amount
        default: break
        }
    }

    mutating func subtract(_ name: String, _ amount: Int) {
        add(name, -amount)
    }
}

// MARK: - Troops

/// The four troop piles. JSON keys are footman, archer, rider, ram.
struct TroopCounts: Codable, Equatable {
    var footman: Int
    var archer: Int
    var rider: Int
    var ram: Int

    static let zero = TroopCounts(footman: 0, archer: 0, rider: 0, ram: 0)

    var total: Int { footman + archer + rider + ram }

    func value(_ type: String) -> Int {
        switch type {
        case "footman": return footman
        case "archer": return archer
        case "rider": return rider
        case "ram": return ram
        default: return 0
        }
    }

    mutating func add(_ type: String, _ amount: Int) {
        switch type {
        case "footman": footman += amount
        case "archer": archer += amount
        case "rider": rider += amount
        case "ram": ram += amount
        default: break
        }
    }

    mutating func subtract(_ type: String, _ amount: Int) {
        add(type, -amount)
    }

    mutating func add(_ other: TroopCounts) {
        footman += other.footman
        archer += other.archer
        rider += other.rider
        ram += other.ram
    }

    mutating func subtract(_ other: TroopCounts) {
        footman -= other.footman
        archer -= other.archer
        rider -= other.rider
        ram -= other.ram
    }
}

// MARK: - Buildings

/// One of the 14 buildings. JSON: {name, level} plus `pending` on the four
/// production plots — the yield waiting on the lot until the player collects
/// it. Old saves decode with pending nil.
///
/// `plot` marks an instance built on an outside plot (the index of the open
/// plot it stands on); nil is one of the 14 original singletons. Repeat
/// buildings are only allowed for the six plot types (farm, mill, stone and
/// iron mine, training grounds, medic tent), each with its own cap.
struct Building: Codable, Equatable, Identifiable {
    var name: String
    var level: Int
    var pending: Int?
    var plot: Int?
    var id: String { plot.map { "\(name)#\($0)" } ?? name }
}

// MARK: - Training

enum TrainingKind: String, Codable {
    case train
    case heal
}

/// One training-queue entry. Heals share the single queue (kind marks them).
struct TrainingRecord: Codable, Equatable {
    var type: String
    var count: Int
    var finishAt: Double
    var kind: TrainingKind = .train
}

/// The one running upgrade, stored as {buildingName, finishAt}. `plot` is
/// the outside plot index when the job is a new plot building going up.
struct UpgradeState: Codable, Equatable {
    var buildingName: String
    var finishAt: Double
    var plot: Int?
}

// MARK: - Marches

enum MarchJob: String, Codable {
    case gather
    case attack
    case attackHold = "attackHold"
    case scout
}

/// One floating combat result over the map: "Victory – 3% casualties".
/// Transient — shown on the map, never saved.
struct CombatFlash: Equatable, Identifiable {
    let id = UUID()
    let text: String
    let x: Int
    let y: Int
}

/// One march. JSON keys are exactly {id, fromX, fromY, toX, toY, job, troops,
/// heroName, startAt, arrivesAt, state}. state: going | working | returning.
struct March: Codable, Equatable, Identifiable {
    let id: String
    var fromX: Int
    var fromY: Int
    var toX: Int
    var toY: Int
    var job: MarchJob
    var troops: TroopCounts
    var heroName: String?
    var startAt: Double
    var arrivesAt: Double
    var state: String
}

// MARK: - Research

/// The four research fields. JSON keys gather / train / march / hospital.
enum ResearchField: String, Codable, CaseIterable {
    case gather
    case train
    case march
    case hospital
}

/// Four booleans plus 5-level tracks, JSON keys gather / train / march /
/// hospital (and gatherLevel / trainLevel / marchLevel / hospitalLevel).
/// All new logic reads the level fields; the booleans are kept so old saves
/// and old checks keep working.
struct ResearchState: Codable, Equatable {
    var gather: Bool
    var train: Bool
    var march: Bool
    var hospital: Bool

    // Level tracks, 0–5. Default 0 so old saves that only carry the
    // booleans load with the tracks at zero.
    var gatherLevel: Int = 0
    var trainLevel: Int = 0
    var marchLevel: Int = 0
    var hospitalLevel: Int = 0

    static let allFalse = ResearchState(gather: false, train: false, march: false, hospital: false)
}

/// Levels are optional on decode: saves written before the tracks existed
/// load with every level at 0.
extension ResearchState {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gather = try c.decode(Bool.self, forKey: .gather)
        train = try c.decode(Bool.self, forKey: .train)
        march = try c.decode(Bool.self, forKey: .march)
        hospital = try c.decode(Bool.self, forKey: .hospital)
        gatherLevel = try c.decodeIfPresent(Int.self, forKey: .gatherLevel) ?? 0
        trainLevel = try c.decodeIfPresent(Int.self, forKey: .trainLevel) ?? 0
        marchLevel = try c.decodeIfPresent(Int.self, forKey: .marchLevel) ?? 0
        hospitalLevel = try c.decodeIfPresent(Int.self, forKey: .hospitalLevel) ?? 0
    }
}

// MARK: - Heroes

/// One hero. JSON: {name, title, level, assignedMarchId, skill, skillLevel}.
/// `skill` is one of "gather", "attack", "march" (see `HeroSkill`).
struct Hero: Codable, Equatable, Identifiable {
    var name: String
    var title: String
    var level: Int
    var assignedMarchId: String?
    var skill: String
    var skillLevel: Int = 1
    var id: String { name }
}

extension Hero {
    private enum CodingKeys: String, CodingKey {
        case name, title, level, assignedMarchId, skill, skillLevel
    }

    /// Old saves have no skill fields: the three starting heroes get their
    /// fixed skill back by name, skill level starts at 1.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        title = try c.decode(String.self, forKey: .title)
        level = try c.decode(Int.self, forKey: .level)
        assignedMarchId = try c.decodeIfPresent(String.self, forKey: .assignedMarchId)
        skill = try c.decodeIfPresent(String.self, forKey: .skill) ?? Hero.defaultSkill(for: name)
        skillLevel = try c.decodeIfPresent(Int.self, forKey: .skillLevel) ?? 1
    }

    static func defaultSkill(for name: String) -> String {
        switch name {
        case "Lira": return HeroSkill.gather.rawValue
        case "Holt": return HeroSkill.march.rawValue
        default: return HeroSkill.attack.rawValue
        }
    }

    var heroSkill: HeroSkill? { HeroSkill(rawValue: skill) }
}

/// The three hero skills. Level 1 gives the base bonus; each level above
/// adds another 5 percentage points.
enum HeroSkill: String, CaseIterable {
    case gather, attack, march

    var displayName: String {
        switch self {
        case .gather: return "Forager"
        case .attack: return "Warlord"
        case .march: return "Pathfinder"
        }
    }

    /// Base bonus in percent at skill level 1.
    var basePercent: Int {
        switch self {
        case .gather: return 20
        case .attack: return 15
        case .march: return 15
        }
    }

    /// Highest skill level (keeps march time from reaching zero).
    static let maxLevel = 10

    /// Total bonus in percent at a skill level.
    func percent(level: Int) -> Int {
        basePercent + 5 * (min(max(level, 1), HeroSkill.maxLevel) - 1)
    }

    /// The multiplier applied to power, gather yield, or travel time.
    func multiplier(level: Int) -> Double {
        let p = Double(percent(level: level)) / 100
        return self == .march ? 1 - p : 1 + p
    }

    /// "+20% gather yield", "−15% march time".
    func effectText(level: Int) -> String {
        switch self {
        case .gather: return "+\(percent(level: level))% gather yield"
        case .attack: return "+\(percent(level: level))% march power"
        case .march: return "−\(percent(level: level))% travel time"
        }
    }
}

// MARK: - Holds

/// One rival hold. JSON: {name, x, y, power, food, wood, stone, iron,
/// garrison, shieldUntil}. Stone, iron and garrison default to empty so old
/// saves still load.
struct Hold: Codable, Equatable, Identifiable {
    var name: String
    var x: Int
    var y: Int
    var power: Int
    var food: Int
    var wood: Int
    var stone: Int = 0
    var iron: Int = 0
    /// Troops the player has stationed here; they add to the hold's defense.
    var garrison: TroopCounts = .zero
    var shieldUntil: Double
    var owner: String?
    var id: String { name }
}

/// Stone, iron and garrison are optional on decode: saves written before the
/// fields existed load with them empty.
extension Hold {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        x = try c.decode(Int.self, forKey: .x)
        y = try c.decode(Int.self, forKey: .y)
        power = try c.decode(Int.self, forKey: .power)
        food = try c.decode(Int.self, forKey: .food)
        wood = try c.decode(Int.self, forKey: .wood)
        stone = try c.decodeIfPresent(Int.self, forKey: .stone) ?? 0
        iron = try c.decodeIfPresent(Int.self, forKey: .iron) ?? 0
        garrison = try c.decodeIfPresent(TroopCounts.self, forKey: .garrison) ?? .zero
        shieldUntil = try c.decode(Double.self, forKey: .shieldUntil)
        owner = try c.decodeIfPresent(String.self, forKey: .owner)
    }
}

// MARK: - Alliance

struct AlliancePost: Codable, Equatable {
    var at: Double
    var author: String
    var text: String
    /// Server user id of the author (online alliances only).
    var authorId: String? = nil
}

/// The alliance record, or null. JSON: {name, code, owner, members, board}.
struct AllianceRecord: Codable, Equatable {
    var name: String
    var code: String
    var owner: String
    var members: [String]
    var board: [AlliancePost]
    // Online fields — all optional so older saves decode unchanged.
    /// Server user id of the owner.
    var ownerId: String? = nil
    /// Server user ids, parallel to `members`.
    var memberIds: [String]? = nil
    /// The alliance's server id; nil for device-only alliances.
    var serverId: String? = nil
    /// True while a create/join is queued offline and not yet confirmed.
    var pendingSync: Bool? = nil

    /// Lives on the server (or is queued to): shared across devices.
    var isShared: Bool { serverId != nil || pendingSync == true }
}

// MARK: - Map

enum TileType: String, Codable, CaseIterable {
    case plain
    case food
    case wood
    case stone
    case iron
    case gold
    case monster
    case castle
    case hold

    /// The white label word under the tile photo.
    var label: String {
        switch self {
        case .plain: return "Plain"
        case .food: return "Food"
        case .wood: return "Wood"
        case .stone: return "Stone"
        case .iron: return "Iron"
        case .gold: return "Gold"
        case .monster: return "Monster"
        case .castle: return "Castle"
        case .hold: return "Hold"
        }
    }

    /// The resource a gather march on this tile brings home.
    var resourceName: String? {
        switch self {
        case .food: return "food"
        case .wood: return "wood"
        case .stone: return "stone"
        case .iron: return "iron"
        case .gold: return "gold"
        default: return nil
        }
    }

    /// True for the five gatherable node types.
    var isNode: Bool { resourceName != nil }
}

/// One map tile. JSON: {type, x, y} plus `remaining` on nodes only.
struct MapTile: Codable, Equatable, Identifiable {
    var type: TileType
    var x: Int
    var y: Int
    var remaining: Int?
    var id: String { "\(x),\(y)" }

    /// The sheet/label title, example "Food 10,10".
    var title: String { "\(type.label) \(x),\(y)" }
}

// MARK: - Save record

/// The whole Blood War save. Fields are exactly the master spec's.
struct SaveRecord: Codable, Equatable {
    var playerName: String
    var keepLevel: Int
    var x: Int
    var y: Int
    var resources: Resources
    var buildings: [Building]
    var troops: TroopCounts
    var wounded: TroopCounts
    var training: [TrainingRecord]
    var upgrade: UpgradeState?
    var marches: [March]
    var research: ResearchState
    var heroes: [Hero]
    var shieldUntil: Double
    var holds: [Hold]
    var mapTiles: [MapTile]
    var alliance: AllianceRecord?
    var log: [String]
    var victory: Bool
    var victoryWinner: String?

    // Daily reward + daily quests.
    /// When the daily reward was last claimed (ms since 1970; 0 = never).
    var lastDailyClaimAt: Double = 0
    /// Consecutive daily claims, 1–7 (0 before the first claim).
    var dailyStreak: Int = 0
    /// Quest ids claimed since the last quest reset.
    var dailyQuestsClaimed: [String: Bool] = [:]
    /// Food brought into the storehouse since the last quest reset.
    var questFoodGathered: Int = 0
    /// Troops finished training since the last quest reset.
    var questTroopsTrained: Int = 0
    /// Holds attacked successfully since the last quest reset.
    var questHoldsAttacked: Int = 0
    /// When the quests last reset (ms since 1970; 0 = never). Stops the
    /// reset from wiping progress on every tick while its window is open.
    var questsResetAt: Double = 0

    // Expansion goals — the long track past the 5-hold victory.
    /// How many expansion goals have been claimed.
    var expansionGoalsCompleted: Int = 0
    /// Which expansion goals are claimed, by id.
    var expansionGoalsClaimed: [String: Bool] = [:]
    /// The player chose to keep playing after the 5-hold victory overlay.
    var continuedAfterVictory: Bool = false

    // Wastes Raiders — the AI faction.
    /// The three AI camps. Empty on saves written before the faction existed.
    var aiHolds: [Hold] = []
}

/// Saves written before victory existed load with victory false.
extension SaveRecord {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        playerName = try c.decode(String.self, forKey: .playerName)
        keepLevel = try c.decode(Int.self, forKey: .keepLevel)
        x = try c.decode(Int.self, forKey: .x)
        y = try c.decode(Int.self, forKey: .y)
        resources = try c.decode(Resources.self, forKey: .resources)
        buildings = try c.decode([Building].self, forKey: .buildings)
        troops = try c.decode(TroopCounts.self, forKey: .troops)
        wounded = try c.decode(TroopCounts.self, forKey: .wounded)
        training = try c.decode([TrainingRecord].self, forKey: .training)
        upgrade = try c.decodeIfPresent(UpgradeState.self, forKey: .upgrade)
        marches = try c.decode([March].self, forKey: .marches)
        research = try c.decode(ResearchState.self, forKey: .research)
        heroes = try c.decode([Hero].self, forKey: .heroes)
        shieldUntil = try c.decode(Double.self, forKey: .shieldUntil)
        holds = try c.decode([Hold].self, forKey: .holds)
        mapTiles = try c.decode([MapTile].self, forKey: .mapTiles)
        alliance = try c.decodeIfPresent(AllianceRecord.self, forKey: .alliance)
        log = try c.decode([String].self, forKey: .log)
        victory = try c.decodeIfPresent(Bool.self, forKey: .victory) ?? false
        victoryWinner = try c.decodeIfPresent(String.self, forKey: .victoryWinner)
        lastDailyClaimAt = try c.decodeIfPresent(Double.self, forKey: .lastDailyClaimAt) ?? 0
        dailyStreak = try c.decodeIfPresent(Int.self, forKey: .dailyStreak) ?? 0
        dailyQuestsClaimed = try c.decodeIfPresent([String: Bool].self, forKey: .dailyQuestsClaimed) ?? [:]
        questFoodGathered = try c.decodeIfPresent(Int.self, forKey: .questFoodGathered) ?? 0
        questTroopsTrained = try c.decodeIfPresent(Int.self, forKey: .questTroopsTrained) ?? 0
        questHoldsAttacked = try c.decodeIfPresent(Int.self, forKey: .questHoldsAttacked) ?? 0
        questsResetAt = try c.decodeIfPresent(Double.self, forKey: .questsResetAt) ?? 0
        expansionGoalsCompleted = try c.decodeIfPresent(Int.self, forKey: .expansionGoalsCompleted) ?? 0
        expansionGoalsClaimed = try c.decodeIfPresent([String: Bool].self, forKey: .expansionGoalsClaimed) ?? [:]
        continuedAfterVictory = try c.decodeIfPresent(Bool.self, forKey: .continuedAfterVictory) ?? false
        aiHolds = try c.decodeIfPresent([Hold].self, forKey: .aiHolds) ?? []
    }
}
