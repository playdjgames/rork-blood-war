//
//  GameStore.swift
//  TheShadow
//
//  Blood War — the whole engine: save file (bloodWarSave.json), production,
//  training, healing, upgrades, marches, combat, shields, research, heroes,
//  alliance and the log. Views read `game` and call the action methods; every
//  mutation ends in `save()`.
//

import Combine
import Foundation
import SwiftUI
import UserNotifications

@MainActor
final class GameStore: ObservableObject {
    @Published private(set) var game: SaveRecord

    // MARK: Online state (nil/false while playing locally)

    /// Supabase user id once the anonymous session is up.
    @Published var userId: String?
    @Published var isOnline = false
    @Published var syncBusy = false
    @Published var syncError: String?
    @Published var pendingSyncCount = 0
    /// The latest combat result, shown floating over its map tile.
    @Published var combatFlash: CombatFlash?
    /// The online layer; nil until `startOnline()` (tests never start it).
    private(set) var sync: SupabaseSync?

    /// The 14 buildings in their exact spec order.
    static let buildingOrder = ["Keep", "Farm", "Timber yard", "Quarry", "Mine", "Vault",
                                "Barracks", "Range", "Stable", "Workshop", "Wall",
                                "Hospital", "Academy", "Rally yard"]

    static let troopTypes = ["footman", "archer", "rider", "ram"]

    /// Per-head cost and time, and the building that unlocks the type.
    static let troopSpecs: [String: (food: Int, wood: Int, stone: Int, iron: Int,
                                     seconds: Double, building: String)] = [
        "footman": (50, 20, 0, 0, 5, "Barracks"),
        "archer": (40, 40, 0, 0, 5, "Range"),
        "rider": (80, 0, 0, 40, 5, "Stable"),
        "ram": (0, 100, 100, 50, 8, "Workshop"),
    ]

    /// Research rows in display order.
    static let researchRows: [(field: ResearchField, name: String)] = [
        (.gather, "Gather lore"),
        (.train, "Drill"),
        (.march, "Route maps"),
        (.hospital, "Field beds"),
    ]

    private let saveURL: URL
    private let defaults: UserDefaults
    private let lastProductionKey = "bw.lastProductionAt"
    private let lastIncomingKey = "bw.lastIncomingAt"
    private let nextRaidKey = "bw.nextRaidAt"
    private let registryKey = "bw.allianceRegistry"

    /// Milliseconds since 1970. Injectable so tests can drive the clock.
    var now: () -> Double

    static func defaultSaveURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("bloodWarSave.json")
    }

    init(saveURL: URL? = nil,
         defaults: UserDefaults = .standard,
         startsTimer: Bool = true,
         clock: @escaping () -> Double = { Date().timeIntervalSince1970 * 1000 }) {
        self.now = clock
        self.defaults = defaults
        let url = saveURL ?? Self.defaultSaveURL()
        self.saveURL = url

        if let data = try? Data(contentsOf: url),
           let record = try? JSONDecoder().decode(SaveRecord.self, from: data) {
            self.game = record
        } else {
            self.game = Self.newGame(now: clock())
            if let data = try? JSONEncoder().encode(self.game) {
                try? data.write(to: url, options: [.atomic])
            }
        }
        if defaults.double(forKey: lastProductionKey) == 0 {
            defaults.set(clock(), forKey: lastProductionKey)
        }
        if defaults.double(forKey: lastIncomingKey) == 0 {
            defaults.set(clock(), forKey: lastIncomingKey)
        }
        catchUp()
    }

    /// Test/seed hook: mutates the record directly and saves.
    func inject(_ mutate: (inout SaveRecord) -> Void) {
        mutate(&game)
        save()
    }

    // MARK: - Local notifications

    /// Set once notification permission is granted; every schedule guards on
    /// it, so a denial silences everything without touching game logic.
    private var notificationsAllowed = false
    /// Set once the "daily reward ready" reminder is scheduled; reset on claim.
    private var dailyNotificationScheduled = false

    /// Asks once for notification permission (iOS re-answers instantly after
    /// the first prompt).
    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) {
            [weak self] granted, _ in
            DispatchQueue.main.async { self?.notificationsAllowed = granted }
        }
    }

    /// Schedules one local notification. Does nothing without permission.
    func scheduleNotification(id: String, title: String, body: String, after seconds: Double) {
        guard notificationsAllowed else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - New game

    /// The exact new-game record from the master spec.
    static func newGame(now: Double) -> SaveRecord {
        // All 2500 tiles; plain is every tile not assigned below.
        var tiles: [MapTile] = []
        for y in 0..<50 {
            for x in 0..<50 {
                tiles.append(MapTile(type: .plain, x: x, y: y, remaining: nil))
            }
        }
        func assign(_ type: TileType, _ x: Int, _ y: Int, remaining: Int? = nil) {
            if let i = tiles.firstIndex(where: { $0.x == x && $0.y == y }) {
                tiles[i] = MapTile(type: type, x: x, y: y, remaining: remaining)
            }
        }
        let nodes: [(TileType, [(Int, Int)])] = [
            (.food, [(10, 10), (14, 30), (40, 12)]),
            (.wood, [(8, 20), (33, 8), (42, 40)]),
            (.stone, [(18, 42), (36, 22), (6, 36)]),
            (.iron, [(44, 18), (22, 14), (12, 44)]),
            (.gold, [(30, 40), (16, 16)]),
        ]
        for (type, spots) in nodes {
            for (x, y) in spots {
                assign(type, x, y, remaining: 5000)
            }
        }
        for (x, y) in [(20, 20), (28, 32), (38, 14), (11, 27)] {
            assign(.monster, x, y)
        }
        assign(.castle, 25, 25)
        let holdSpots = [(10, 25), (40, 25), (25, 10), (25, 40), (12, 12), (38, 12), (12, 38), (38, 38)]
        for spot in holdSpots {
            assign(.hold, spot.0, spot.1)
        }

        let buildings = buildingOrder.map { Building(name: $0, level: 1) }
        let holds = holdSpots.enumerated().map { i, spot in
            Hold(name: "Hold \(i + 1)", x: spot.0, y: spot.1, power: 800,
                 food: 2000, wood: 2000, stone: 500, iron: 500,
                 shieldUntil: 0, owner: nil)
        }
        let heroes = [
            Hero(name: "Bram", title: "the Stone", level: 1, assignedMarchId: nil, skill: "attack"),
            Hero(name: "Lira", title: "the Reed", level: 1, assignedMarchId: nil, skill: "gather"),
            Hero(name: "Holt", title: "the Ash", level: 1, assignedMarchId: nil, skill: "march"),
        ]

        var record = SaveRecord(
            playerName: "Lord",
            keepLevel: 1,
            x: 25,
            y: 25,
            resources: Resources(food: 1000, wood: 1000, stone: 1000, iron: 500, gold: 100),
            buildings: buildings,
            troops: TroopCounts(footman: 20, archer: 10, rider: 0, ram: 0),
            wounded: .zero,
            training: [],
            upgrade: nil,
            marches: [],
            research: .allFalse,
            heroes: heroes,
            shieldUntil: 0,
            holds: holds,
            mapTiles: tiles,
            alliance: nil,
            log: [],
            victory: false,
            victoryWinner: nil
        )
        // The Wastes Raiders: three AI camps that grow a little each day.
        record.aiHolds = [
            Hold(name: "Raider Camp 1", x: 5, y: 5, power: 600,
                 food: 1000, wood: 1000, stone: 200, iron: 200,
                 shieldUntil: 0, owner: "Wastes Raiders"),
            Hold(name: "Raider Camp 2", x: 45, y: 5, power: 700,
                 food: 1200, wood: 1200, stone: 300, iron: 300,
                 shieldUntil: 0, owner: "Wastes Raiders"),
            Hold(name: "Raider Camp 3", x: 5, y: 45, power: 800,
                 food: 1500, wood: 1500, stone: 400, iron: 400,
                 shieldUntil: 0, owner: "Wastes Raiders"),
        ]
        return record
    }

    /// Marks that the player chose to keep playing after the 5-hold victory:
    /// the victory flag stays true, but the overlay no longer blocks play.
    func continueAfterVictory() {
        game.continuedAfterVictory = true
        save()
    }

    // MARK: - Save / load

    /// Writes the save file. Called after every change.
    func save() {
        if let data = try? JSONEncoder().encode(game) {
            try? data.write(to: saveURL, options: [.atomic])
        }
    }

    /// Deletes the save file and starts over from the new-game record. The
    /// production and raid clocks restart now so nothing catches up.
    func resetSave() {
        try? FileManager.default.removeItem(at: saveURL)
        let t = now()
        defaults.set(t, forKey: lastProductionKey)
        defaults.set(t, forKey: lastIncomingKey)
        game = Self.newGame(now: t)
        save()
    }

    // MARK: - Derived values

    /// Actions only block while the victory overlay is still up: once the
    /// player has continued, play goes on with the victory flag still true.
    var actionsBlocked: Bool {
        game.victory && !game.continuedAfterVictory
    }

    func building(_ name: String, plot: Int?) -> Building? {
        game.buildings.first { $0.name == name && $0.plot == plot }
    }

    func building(_ name: String) -> Building? {
        building(name, plot: nil)
    }

    func level(_ name: String, plot: Int?) -> Int {
        building(name, plot: plot)?.level ?? 0
    }

    func level(_ name: String) -> Int {
        level(name, plot: nil)
    }

    var keepLevel: Int { game.keepLevel }

    var beds: Int {
        totalLevel("Hospital") * 100 + (game.research.hospital ? 100 : 0)
            + game.research.hospitalLevel * 100
    }

    var woundedTotal: Int { game.wounded.total }

    var tile: MapTile? { game.mapTiles.first { $0.x == game.x && $0.y == game.y } }

    func tile(_ x: Int, _ y: Int) -> MapTile? {
        game.mapTiles.first { $0.x == x && $0.y == y }
    }

    func hold(at x: Int, y: Int) -> Hold? {
        game.holds.first { $0.x == x && $0.y == y }
    }

    /// Expected incoming raid strength against a hold of this power —
    /// 1.1× to 1.4× its garrison.
    func raidPowerRange(_ power: Int) -> (low: Int, high: Int) {
        (Int((Double(power) * 1.1).rounded()), Int((Double(power) * 1.4).rounded()))
    }

    func hero(_ name: String) -> Hero? {
        game.heroes.first { $0.name == name }
    }

    var isShielded: Bool { game.shieldUntil > now() }

    var isBusy: Bool { game.upgrade != nil }

    /// The four production plots and the resource each piles on its lot.
    static let plotResource: [String: String] = ["Farm": "food", "Timber yard": "wood",
                                                 "Quarry": "stone", "Mine": "iron"]

    /// The only buildings that may stand on an outside plot, with their
    /// maximum counts (the starting lot counts toward the cap): ten each of
    /// Farm, Mill, Stone Mine and Iron Mine; eight each of Training Grounds
    /// and Medic Tent. No other building type is ever offered a plot.
    static let plotBuildings: [String: Int] = ["Farm": 10, "Timber yard": 10,
                                               "Quarry": 10, "Mine": 10,
                                               "Barracks": 8, "Hospital": 8]

    /// Outside the wall there are exactly 42 plot spaces: the 9 starting
    /// lots plus 33 open plots.
    static let totalPlotSpaces = 42

    /// Of those, the 9 starting lots are always standing.
    static let standingLotCount = 9

    /// Open plots unlocked at the current Keep level. The Keep gates the
    /// whole 42-space schedule — the 9 starting lots included — so the open
    /// plots are 42-step minus the 9 standing: Keep 1–2 → 3 open, 3–4 → 9,
    /// 5 → 15, 6–9 → 21, 10–14 → 27, 15+ → all 33.
    func unlockedOpenPlots() -> Int {
        switch game.keepLevel {
        case ..<3: return 3
        case ..<5: return 9
        case ..<6: return 15
        case ..<10: return 21
        case ..<15: return 27
        default: return 33
        }
    }

    /// A lot holds at most level × 100 of its yield — five minutes of
    /// production at level 1 — so lots must be collected regularly.
    func plotCap(_ level: Int) -> Int { level * 100 }

    /// How many of a building stand right now (all instances).
    func count(_ name: String) -> Int {
        game.buildings.filter { $0.name == name }.count
    }

    /// Summed levels of every instance — a repeat building adds its whole
    /// level to the type's output.
    func totalLevel(_ name: String) -> Int {
        game.buildings.filter { $0.name == name }.reduce(0) { $0 + $1.level }
    }

    /// Production per minute for a resource name, from every instance of
    /// its building (a second Farm adds its level to food).
    func productionPerMinute(_ resource: String) -> Int {
        switch resource {
        case "food": return totalLevel("Farm") * 20
        case "wood": return totalLevel("Timber yard") * 20
        case "stone": return totalLevel("Quarry") * 20
        case "iron": return totalLevel("Mine") * 20
        case "gold": return level("Vault") * 5
        default: return 0
        }
    }

    /// Combat power: footman 10, archer 12, rider 15, ram 20, +50 per hero level.
    static func power(_ troops: TroopCounts, heroLevel: Int) -> Int {
        troops.footman * 10 + troops.archer * 12 + troops.rider * 15 + troops.ram * 20
            + heroLevel * 50
    }

    /// March power with its hero: an "attack" hero multiplies the total by
    /// 1.15 (+0.05 per skill level above 1).
    func power(_ troops: TroopCounts, heroName: String?) -> Int {
        let h = heroName.flatMap { hero($0) }
        let base = Self.power(troops, heroLevel: h?.level ?? 0)
        return Int((Double(base) * skillMultiplier(.attack, heroName: heroName)).rounded(.down))
    }

    /// The skill multiplier the named hero gives for `skill`, or 1 when the
    /// hero is missing or has a different skill.
    func skillMultiplier(_ skill: HeroSkill, heroName: String?) -> Double {
        guard let h = heroName.flatMap({ hero($0) }), h.heroSkill == skill else { return 1 }
        return skill.multiplier(level: h.skillLevel)
    }

    /// Travel time in ms: 2000 × manhattan distance, minimum 4 s,
    /// ×(1 − 0.08 × march research level),
    /// ×0.85 (−0.05 per skill level above 1) with a "march" hero.
    func travelTime(distance: Int, heroName: String? = nil) -> Double {
        var ms = max(4000, Double(distance) * 2000)
        ms *= 1 - 0.08 * Double(game.research.marchLevel)
        ms *= skillMultiplier(.march, heroName: heroName)
        return ms.rounded()
    }

    /// Upgrade cost at current level L, paid up front. Keep levels 6–20
    /// follow the master schedule: wood doubles from 2000 to 7500 by level
    /// 9, then +50% per level to level 20; metal doubles from 1000 to 3500
    /// by level 9, then +50% per level.
    func upgradeCost(_ level: Int) -> Resources {
        guard level >= 6, level <= 20 else {
            return Resources(food: level * 200, wood: level * 200, stone: level * 150, iron: level * 100, gold: 0)
        }
        let woodSchedule = [2000, 3000, 5000, 7500]
        let metalSchedule = [1000, 1500, 2500, 3500]
        var wood: Int
        var metal: Int
        if level <= 9 {
            wood = woodSchedule[level - 6]
            metal = metalSchedule[level - 6]
        } else {
            wood = woodSchedule[3]
            metal = metalSchedule[3]
            for _ in 10...level {
                wood = Int((Double(wood) * 1.5).rounded(.down))
                metal = Int((Double(metal) * 1.5).rounded(.down))
            }
        }
        return Resources(food: 0, wood: wood, stone: 0, iron: metal, gold: 0)
    }

    func mmss(_ ms: Double) -> String {
        let total = max(0, Int(ceil(ms / 1000)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static let commaFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        f.groupingSeparator = ","
        f.groupingSize = 3
        return f
    }()

    func comma(_ n: Int) -> String {
        Self.commaFormatter.string(from: NSNumber(value: n)) ?? String(n)
    }

    // MARK: - Log

    /// Prepends a time-stamped line, keeping at most 30.
    func addLog(_ text: String) {
        let time = Self.timeString(Date())
        game.log.insert("\(time) \(text)", at: 0)
        if game.log.count > 30 {
            game.log = Array(game.log.prefix(30))
        }
    }

    static func timeString(_ date: Date) -> String {
        let f = DateFormatter()
        f.timeStyle = .medium
        f.dateStyle = .none
        return f.string(from: date)
    }

    // MARK: - The tick (1 s while open; full catch-up on launch)

    func tick() {
        let t = now()
        var changed = false
        changed = runProduction(t) || changed
        changed = resolveTraining(t) || changed
        changed = resolveUpgrade(t) || changed
        changed = resolveMarches(t) || changed
        changed = runIncomingCheck(t) || changed
        changed = resetDailyQuestsIfNeeded() || changed
        // The daily reward just became claimable: remind an hour later.
        if canClaimDaily(), !dailyNotificationScheduled {
            dailyNotificationScheduled = true
            scheduleNotification(id: "daily-reward", title: "Daily reward ready",
                                 body: "Your daily reward is waiting.", after: 3600)
        }
        if changed { save() }
    }

    /// Full catch-up on launch: daily AI growth, production (max 4 h),
    /// queues, marches, incoming.
    private func catchUp() {
        growAI()
        tick()
    }

    /// Adds per-minute production for elapsed minutes, capped at 4 h.
    private func runProduction(_ t: Double) -> Bool {
        let last = defaults.double(forKey: lastProductionKey)
        guard t >= last + 60_000 else { return false }
        var minutes = Int((t - last) / 60_000)
        if minutes > 240 { minutes = 240 }
        // The four plot types pile their yield on each of their lots; only
        // the Vault (gold) drips straight into the storehouse. Plot yield is
        // safe from raids until the player collects it.
        for building in Self.plotResource.keys {
            for i in game.buildings.indices where game.buildings[i].name == building {
                let lvl = game.buildings[i].level
                guard lvl > 0 else { continue }
                let cap = plotCap(lvl)
                game.buildings[i].pending = min(cap, (game.buildings[i].pending ?? 0) + lvl * 20 * minutes)
            }
        }
        let gold = productionPerMinute("gold") * minutes
        if gold > 0 { game.resources.add("gold", gold) }
        defaults.set(minutes < 240 ? last + Double(minutes) * 60_000 : t, forKey: lastProductionKey)
        return minutes > 0 || gold > 0
    }

    /// Collects the yield waiting on one plot instance into the storehouse.
    /// Returns the amount moved (0 when the lot is empty).
    @discardableResult
    func collect(_ name: String, plot: Int? = nil) -> Int {
        let amount = collectOne(name, plot: plot)
        if amount > 0 { SoundPlayer.shared.playCollect() }
        return amount
    }

    /// Moves one lot's pending stock into the vault, silently.
    private func collectOne(_ name: String, plot: Int?) -> Int {
        guard !actionsBlocked else { return 0 }
        guard let i = game.buildings.firstIndex(where: { $0.name == name && $0.plot == plot }),
              let pending = game.buildings[i].pending, pending > 0 else { return 0 }
        let resource = Self.plotResource[name] ?? ""
        guard !resource.isEmpty else { return 0 }
        game.buildings[i].pending = nil
        game.resources.add(resource, pending)
        if resource == "food" { game.questFoodGathered += pending }
        return pending
    }

    /// Collects every plot lot at once. Returns the total collected.
    @discardableResult
    func collectAll() -> Int {
        guard !actionsBlocked else { return 0 }
        var total = 0
        for i in game.buildings.indices where game.buildings[i].pending != nil {
            total += collectOne(game.buildings[i].name, plot: game.buildings[i].plot)
        }
        // One sound for the whole sweep, not one per lot.
        if total > 0 { SoundPlayer.shared.playCollect() }
        return total
    }

    /// Completes finished training and healing records.
    private func resolveTraining(_ t: Double) -> Bool {
        var changed = false
        while let first = game.training.min(by: { $0.finishAt < $1.finishAt }), t >= first.finishAt {
            game.training.removeAll { $0 == first }
            switch first.kind {
            case .train:
                game.troops.add(first.type, first.count)
                game.questTroopsTrained += first.count
            case .heal:
                let moved = min(first.count, game.wounded.value(first.type))
                game.wounded.subtract(first.type, moved)
                game.troops.add(first.type, moved)
            }
            changed = true
        }
        return changed
    }

    /// Completes the running upgrade.
    private func resolveUpgrade(_ t: Double) -> Bool {
        guard let up = game.upgrade, t >= up.finishAt else { return false }
        if let i = game.buildings.firstIndex(where: { $0.name == up.buildingName && $0.plot == up.plot }) {
            game.buildings[i].level += 1
            if game.buildings[i].level == 1, up.plot != nil {
                addLog("Built \(up.buildingName)")
            } else {
                addLog("Upgraded \(up.buildingName)")
            }
        }
        game.upgrade = nil
        if up.buildingName == "Keep" {
            game.keepLevel = level("Keep")
        }
        SoundPlayer.shared.playUpgrade()
        return true
    }

    /// Moves marches through going → working → returning, then removes them.
    /// Each march is advanced through every stage the elapsed time allows in
    /// one call, so the launch catch-up finishes marches that came home while
    /// the player was away. Live 1-second ticks run the same loop and still
    /// advance one stage at a time, since a stage never completes within a tick.
    private func resolveMarches(_ t: Double) -> Bool {
        var changed = false
        var i = 0
        while i < game.marches.count {
            let travel = game.marches[i].arrivesAt - game.marches[i].startAt
            let id = game.marches[i].id
            while true {
                let m = game.marches[i]
                var progressed = false
                switch m.state {
                case "going":
                    if t >= m.arrivesAt {
                        switch m.job {
                        case .gather:
                            game.marches[i].state = "working"
                        case .scout:
                            if let h = hold(at: m.toX, y: m.toY) {
                                addLog("Scout \(h.name) power \(h.power)")
                            }
                            game.marches[i].state = "returning"
                        case .attack, .attackHold:
                            game.marches[i] = resolveCombat(game.marches[i], t: t)
                            game.marches[i].state = "returning"
                        }
                        progressed = true
                    }
                case "working":
                    if t >= m.arrivesAt + 60_000 {
                        applyGather(game.marches[i])
                        game.marches[i].state = "returning"
                        progressed = true
                    }
                case "returning":
                    let backAt = m.arrivesAt + (m.job == .gather ? 60_000 : 0) + travel
                    if t >= backAt {
                        game.troops.add(m.troops)
                        if let hn = m.heroName,
                           let hi = game.heroes.firstIndex(where: { $0.name == hn }) {
                            game.heroes[hi].assignedMarchId = nil
                        }
                        game.marches.remove(at: i)
                        progressed = true
                    }
                default:
                    break
                }
                guard progressed else { break }
                changed = true
                // A removal puts the next march at index i: step back so the
                // outer loop's i += 1 lands on it instead of skipping it.
                if game.marches.count <= i || game.marches[i].id != id {
                    i -= 1
                    break
                }
            }
            i += 1
        }
        return changed
    }

    /// Gather yield on work completion: 200 per troop, capped at 2000,
    /// ×(1 + 0.10 × gather research level), and at the tile's remaining amount.
    private func applyGather(_ m: March) {
        guard let tile = tile(m.toX, m.toY), let resource = tile.type.resourceName,
              let remaining = tile.remaining, remaining > 0 else { return }
        let perHead = 200
        let cap = 2000
        let base = min(m.troops.total * perHead, cap)
        let amount = min(Int((Double(base) * (1 + 0.10 * Double(game.research.gatherLevel))).rounded()), remaining)
        guard amount > 0 else { return }
        if let i = game.mapTiles.firstIndex(where: { $0.x == m.toX && $0.y == m.toY }) {
            game.mapTiles[i].remaining = remaining - amount
        }
        // A "gather" hero multiplies what comes home; the node only loses the base amount.
        let yield = Int((Double(amount) * skillMultiplier(.gather, heroName: m.heroName)).rounded(.down))
        game.resources.add(resource, yield)
        if resource == "food" { game.questFoodGathered += yield }
    }

    /// Monster power at a tile: 400 base + 40 per manhattan step from the
    /// player's castle at 25,25 — farther monsters hit harder.
    func monsterPower(x: Int, y: Int) -> Int {
        400 + (abs(x - game.x) + abs(y - game.y)) * 40
    }

    /// Resource plunder scales with the army's mix: each troop type carries
    /// its own food and wood weight, averaged over the whole stack.
    func troopResourceMultiplier(_ troops: TroopCounts) -> (food: Double, wood: Double) {
        let total = max(1, troops.total)
        let foot = Double(troops.footman) / Double(total)
        let arch = Double(troops.archer) / Double(total)
        let ride = Double(troops.rider) / Double(total)
        let ram = Double(troops.ram) / Double(total)
        // Exact multipliers (do not change these numbers):
        // footman: food 1.2, wood 0.8
        // archer: food 0.9, wood 1.1
        // rider: food 1.0, wood 1.3
        // ram: food 0.6, wood 1.6
        let food = foot * 1.2 + arch * 0.9 + ride * 1.0 + ram * 0.6
        let wood = foot * 0.8 + arch * 1.1 + ride * 1.3 + ram * 1.6
        return (food, wood)
    }

    /// Combat on arrival: strict-greater wins. The winner takes 0–5%
    /// casualties, the loser 15–25%, moved to wounded while beds remain and
    /// deleted beyond them. A won hold attack plunders 8% of the defender's
    /// stores and takes the hold; a lost one still carries off 10%. Both
    /// plunder shares scale with the marching army's troop mix.
    /// Returns the march with the wounded removed from the returning stack.
    private func resolveCombat(_ m: March, t: Double) -> March {
        let my = power(m.troops, heroName: m.heroName)
        var holdRef: Hold?
        let target: Int
        if m.job == .attackHold {
            holdRef = hold(at: m.toX, y: m.toY)
            target = holdRef?.power ?? 0
        } else {
            target = monsterPower(x: m.toX, y: m.toY)
        }
        var win = my > target
        // Online, the shared map's shields are binding: a shielded hold cannot change hands.
        if win, sync != nil, m.job == .attackHold, let h = holdRef, h.shieldUntil > t {
            win = false
            addLog("\(h.name) is shielded — the march turned back.")
        }
        SoundPlayer.shared.playCombat()
        let pct = win ? Int.random(in: 0...5) : Int.random(in: 15...25)
        if win, m.job == .attack {
            defeatMonster(m)
        }
        if win, m.job == .attackHold, let h = holdRef,
           let hi = game.holds.firstIndex(where: { $0.id == h.id }) {
            // The victor plunders 8% of the defender's stores (all four
            // resources; food and wood scale with the army's troop mix).
            let mult = troopResourceMultiplier(m.troops)
            let food = Int(floor(Double(game.holds[hi].food) * 0.08 * mult.food))
            let wood = Int(floor(Double(game.holds[hi].wood) * 0.08 * mult.wood))
            let stone = Int(floor(Double(game.holds[hi].stone) * 0.08))
            let iron = Int(floor(Double(game.holds[hi].iron) * 0.08))
            game.resources.food += food
            game.resources.wood += wood
            game.resources.stone += stone
            game.resources.iron += iron
            game.holds[hi].food -= food
            game.holds[hi].wood -= wood
            game.holds[hi].stone -= stone
            game.holds[hi].iron -= iron
            game.holds[hi].shieldUntil = t + 300_000
            let newOwner = game.alliance != nil ? game.alliance!.code : game.playerName
            game.holds[hi].owner = newOwner
            game.questHoldsAttacked += 1
            addLog("\(game.holds[hi].name) taken by \(newOwner) — plundered \(comma(food + wood + stone + iron)) supplies.")
            claimOnServer(x: game.holds[hi].x, y: game.holds[hi].y, power: my)
            let owned = game.holds.filter { $0.owner == newOwner }.count
            if owned >= 5 {
                game.victory = true
                game.victoryWinner = newOwner
                addLog("Victory — \(newOwner) controls 5 holds.")
            }
        }
        if !win, m.job == .attackHold, let h = holdRef,
           let hi = game.holds.firstIndex(where: { $0.id == h.id }) {
            // Driven off, but the assault still carried off 10% of the
            // hold's stores (all four resources; food and wood scale with
            // the army's troop mix).
            let mult = troopResourceMultiplier(m.troops)
            let food = Int(floor(Double(game.holds[hi].food) * 0.1 * mult.food))
            let wood = Int(floor(Double(game.holds[hi].wood) * 0.1 * mult.wood))
            let stone = Int(floor(Double(game.holds[hi].stone) * 0.1))
            let iron = Int(floor(Double(game.holds[hi].iron) * 0.1))
            game.resources.food += food
            game.resources.wood += wood
            game.resources.stone += stone
            game.resources.iron += iron
            game.holds[hi].food -= food
            game.holds[hi].wood -= wood
            game.holds[hi].stone -= stone
            game.holds[hi].iron -= iron
            if food + wood + stone + iron > 0 {
                addLog("Driven off \(game.holds[hi].name) — carried off \(comma(food + wood + stone + iron)) supplies.")
            }
        }
        combatFlash = CombatFlash(text: "\(win ? "Victory" : "Defeat") – \(pct)% casualties",
                                  x: m.toX, y: m.toY)
        let woundedOut = applyWounds(m.troops, fraction: Double(pct) / 100)
        var out = m
        out.troops.subtract(woundedOut)
        return out
    }

    /// Monster kill loot: random 200–600 food, 200–600 wood, 100–300 iron
    /// and 20–80 gold.
    static func monsterLoot() -> Resources {
        Resources(food: .random(in: 200...600), wood: .random(in: 200...600),
                  stone: 0, iron: .random(in: 100...300), gold: .random(in: 20...80))
    }

    /// Pays a monster kill's loot and clears the tile back to plain so the
    /// monster does not respawn immediately.
    private func defeatMonster(_ m: March) {
        let loot = Self.monsterLoot()
        for resource in ["food", "wood", "iron", "gold"] {
            game.resources.add(resource, loot.value(resource))
        }
        addLog("Defeated monster at \(m.toX),\(m.toY) — gained resources")
        if let i = game.mapTiles.firstIndex(where: { $0.x == m.toX && $0.y == m.toY }),
           game.mapTiles[i].type == .monster {
            game.mapTiles[i] = MapTile(type: .plain, x: m.toX, y: m.toY, remaining: nil)
        }
    }

    /// Wounds the given share of each troop type (rounded up) while beds
    /// remain; extras die. Returns the counts that actually reached the beds.
    @discardableResult
    private func applyWounds(_ troops: TroopCounts, fraction: Double) -> TroopCounts {
        var room = beds - woundedTotal
        var died = 0
        var movedTotal = TroopCounts.zero
        for type in Self.troopTypes {
            let n = troops.value(type)
            guard n > 0 else { continue }
            let hurt = Int(ceil(Double(n) * fraction))
            let moved = min(hurt, max(0, room))
            game.wounded.add(type, moved)
            movedTotal.add(type, moved)
            room -= moved
            died += hurt - moved
        }
        if died > 0 { addLog("\(died) died, hospital full.") }
        return movedTotal
    }

    // MARK: - Garrison

    /// The defense a hold's garrison adds to its own power.
    func garrisonPower(_ hold: Hold) -> Int {
        Self.power(hold.garrison, heroLevel: 0)
    }

    /// Stations idle troops in an owned hold. Returns the red error line,
    /// or nil on success.
    @discardableResult
    func stationTroops(holdName: String, troops: TroopCounts) -> String? {
        guard let hi = game.holds.firstIndex(where: { $0.name == holdName }) else { return "No such hold." }
        guard game.holds[hi].owner == (game.alliance?.code ?? game.playerName) else { return "You do not own that hold." }
        // Check the player has the troops
        for type in Self.troopTypes {
            if game.troops.value(type) < troops.value(type) { return "Not enough \(type)." }
        }
        // Move troops from idle into the hold
        for type in Self.troopTypes {
            let n = troops.value(type)
            if n > 0 {
                game.troops.subtract(type, n)
                game.holds[hi].garrison.add(type, n)
            }
        }
        save()
        return nil
    }

    /// Recalls garrisoned troops back to idle. Returns the red error line,
    /// or nil on success.
    @discardableResult
    func recallTroops(holdName: String, troops: TroopCounts) -> String? {
        guard let hi = game.holds.firstIndex(where: { $0.name == holdName }) else { return "No such hold." }
        for type in Self.troopTypes {
            if game.holds[hi].garrison.value(type) < troops.value(type) { return "Not enough \(type) in garrison." }
        }
        for type in Self.troopTypes {
            let n = troops.value(type)
            if n > 0 {
                game.holds[hi].garrison.subtract(type, n)
                game.troops.add(type, n)
            }
        }
        save()
        return nil
    }

    // MARK: - Wastes Raiders

    private let aiGrowthKey = "bw.aiGrowthAt"

    /// Once per real-world day: every Wastes Raiders camp gains 50 power
    /// (capped at 2000) plus 200 food and 200 wood. A save from before the
    /// faction existed gets its three camps on the first call. The first
    /// call only starts the daily clock.
    func growAI() {
        // One-time migration: an old save loaded with an empty aiHolds.
        if game.aiHolds.isEmpty {
            game.aiHolds = [
                Hold(name: "Raider Camp 1", x: 5, y: 5, power: 600,
                     food: 1000, wood: 1000, stone: 200, iron: 200,
                     shieldUntil: 0, owner: "Wastes Raiders"),
                Hold(name: "Raider Camp 2", x: 45, y: 5, power: 700,
                     food: 1200, wood: 1200, stone: 300, iron: 300,
                     shieldUntil: 0, owner: "Wastes Raiders"),
                Hold(name: "Raider Camp 3", x: 5, y: 45, power: 800,
                     food: 1500, wood: 1500, stone: 400, iron: 400,
                     shieldUntil: 0, owner: "Wastes Raiders"),
            ]
            save()
        }
        let t = now()
        let last = defaults.double(forKey: aiGrowthKey)
        guard last > 0 else {
            defaults.set(t, forKey: aiGrowthKey)
            return
        }
        guard t - last >= 86_400_000 else { return }
        defaults.set(t, forKey: aiGrowthKey)
        guard !game.aiHolds.isEmpty else { return }
        for i in game.aiHolds.indices {
            game.aiHolds[i].power = min(2000, game.aiHolds[i].power + 50)
            game.aiHolds[i].food += 200
            game.aiHolds[i].wood += 200
        }
        save()
    }

    /// Raid clock: the next raid lands 90–300 s after the last one. It hits
    /// the Keep or any hold the player (or their alliance) owns — stronger
    /// holds are chosen slightly more often. A hold's raid power is its own
    /// garrison strength × 1.1–1.4, so it overruns the walls and carries off
    /// 10% of the hold's stores. The Keep raid is beaten by troops and wall.
    private func runIncomingCheck(_ t: Double) -> Bool {
        var next = defaults.double(forKey: nextRaidKey)
        if next == 0 {
            // First run on an old save: continue the old fixed-3-minute clock.
            next = max(defaults.double(forKey: lastIncomingKey), t - 300_000)
                + Double.random(in: 90_000...300_000)
            defaults.set(next, forKey: nextRaidKey)
        }
        guard t >= next else { return false }
        let raidAt = t + Double.random(in: 90_000...300_000)
        defaults.set(raidAt, forKey: nextRaidKey)
        scheduleNotification(id: "incoming-raid", title: "Incoming raid",
                             body: "A raid is approaching.", after: (raidAt - t) / 1000)
        guard game.shieldUntil <= t else { return true }
        // Candidates with a slight preference for stronger targets. Raids
        // can also muster at a Wastes Raiders camp (aiIndex) and march on
        // the Keep with the camp's current power.
        var candidates: [(name: String, holdIndex: Int?, aiIndex: Int?, power: Int, weight: Double)] = [
            (name: "the Keep", holdIndex: nil, aiIndex: nil, power: 0, weight: 1)
        ]
        let ownCode = game.alliance?.code ?? game.playerName
        for (i, h) in game.holds.enumerated() where h.owner == ownCode {
            candidates.append((name: h.name, holdIndex: i, aiIndex: nil, power: h.power,
                               weight: 1 + Double(h.power) / 2000))
        }
        for (i, h) in game.aiHolds.enumerated() {
            candidates.append((name: h.name, holdIndex: nil, aiIndex: i, power: h.power,
                               weight: 1 + Double(h.power) / 2000))
        }
        let total = candidates.reduce(0) { $0 + $1.weight }
        var roll = Double.random(in: 0..<total)
        var pick = candidates[candidates.count - 1]
        for c in candidates {
            roll -= c.weight
            if roll < 0 { pick = c; break }
        }
        // A raid mustering at a Wastes Raiders camp picks its target: half
        // the time a random owned hold (when the player owns one), otherwise
        // the Keep. The camp's power (pick.power) is the raid's base strength
        // either way.
        // Remember where the raid mustered so AI hold-raids can name the
        // camp in the log (pick.name is overwritten with the hold's name).
        let sourceName = pick.name
        if pick.aiIndex != nil, Int.random(in: 0..<2) == 0 {
            let owned = game.holds.indices.filter { game.holds[$0].owner == ownCode }
            if let target = owned.randomElement() {
                pick.holdIndex = target
                pick.name = game.holds[target].name
            }
        }
        guard let hi = pick.holdIndex else {
            // The Keep raid: it scales with the Keep's level, and is beaten
            // by troops and wall. A raid mustering at a Wastes Raiders camp
            // uses the camp's current power instead.
            let keepRaidPower: Int
            if pick.aiIndex != nil {
                keepRaidPower = pick.power
            } else {
                keepRaidPower = 400 + (game.keepLevel * 80)
            }
            let defense = Self.power(game.troops, heroLevel: 0) + level("Wall") * 50
            let win = keepRaidPower <= defense
            // Casualties: 0–5% holding the wall, 15–25% when it falls.
            let pct = win ? Int.random(in: 0...5) : Int.random(in: 15...25)
            if win {
                addLog("Held the wall")
                // Counts toward the "defend10" expansion goal.
                defaults.set(defaults.integer(forKey: raidsRepelledKey) + 1, forKey: raidsRepelledKey)
            } else {
                // Wound the raid's share of the idle troops: they move out of
                // idle into beds.
                var hurt = TroopCounts.zero
                for type in Self.troopTypes {
                    let n = game.troops.value(type)
                    if n > 0 { hurt.add(type, Int(ceil(Double(n) * Double(pct) / 100))) }
                }
                for type in Self.troopTypes {
                    let n = hurt.value(type)
                    if n > 0 { game.troops.subtract(type, n) }
                }
                applyWoundsFromIdle(hurt)
                // Raiders take 10% of each material, but never below the
                // Vault-protected floor (Vault level × 500).
                let floor = level("Vault") * 500
                var plundered: [String] = []
                for resource in ["food", "wood", "stone", "iron"] {
                    let pile = game.resources.value(resource)
                    let loot = min(max(0, pile - floor), pile / 10)
                    if loot > 0 {
                        game.resources.subtract(resource, loot)
                        plundered.append("\(comma(loot)) \(resource)")
                    }
                }
                if !plundered.isEmpty {
                    addLog("Raiders plundered \(plundered.joined(separator: ", ")).")
                }
                addLog("\(pick.name) hit the Keep")
            }
            combatFlash = CombatFlash(text: "\(win ? "Victory" : "Defeat") – \(pct)% casualties",
                                      x: game.x, y: game.y)
            return true
        }
        // A hold raid: raid power is the garrison's 1.1–1.4×. A raid stronger
        // than the hold overruns the walls and carries off 10% of its stores;
        // a weaker one is repelled and takes nothing.
        let raidPower = Int((Double(pick.power) * Double.random(in: 1.1...1.4)).rounded())
        if raidPower > game.holds[hi].power + garrisonPower(game.holds[hi]) {
            let food = Int(floor(Double(game.holds[hi].food) * 0.1))
            let wood = Int(floor(Double(game.holds[hi].wood) * 0.1))
            let stone = Int(floor(Double(game.holds[hi].stone) * 0.1))
            let iron = Int(floor(Double(game.holds[hi].iron) * 0.1))
            game.holds[hi].food -= food
            game.holds[hi].wood -= wood
            game.holds[hi].stone -= stone
            game.holds[hi].iron -= iron
            if pick.aiIndex != nil {
                addLog("Raid from \(sourceName) (power \(comma(raidPower))) overran \(game.holds[hi].name) — \(comma(food + wood + stone + iron)) supplies lost.")
            } else {
                addLog("Raid (power \(comma(raidPower))) overran \(pick.name) — \(comma(food + wood + stone + iron)) supplies lost.")
            }
        } else {
            if pick.aiIndex != nil {
                addLog("Raid from \(sourceName) (power \(comma(raidPower))) was repelled at \(game.holds[hi].name).")
            } else {
                addLog("Raid (power \(comma(raidPower))) was repelled at \(pick.name).")
            }
            // Counts toward the "defend10" expansion goal.
            defaults.set(defaults.integer(forKey: raidsRepelledKey) + 1, forKey: raidsRepelledKey)
        }
        return true
    }

    /// Wounded during an incoming attack come out of idle; no beds → deleted.
    private func applyWoundsFromIdle(_ troops: TroopCounts) {
        var room = beds - woundedTotal
        var died = 0
        for type in Self.troopTypes {
            let n = troops.value(type)
            guard n > 0 else { continue }
            let moved = min(n, max(0, room))
            game.wounded.add(type, moved)
            room -= moved
            died += n - moved
        }
        if died > 0 { addLog("\(died) died, hospital full.") }
    }

    // MARK: - Expansion goals

    /// The seven expansion goals, in order — the long track that continues
    /// past the 5-hold victory.
    static let expansionGoals: [(id: String, title: String)] = [
        ("keep10", "Upgrade the Keep to level 10"),
        ("research1", "Complete any one research field"),
        ("hold8", "Own a Hold with power 1200 or higher"),
        ("defend10", "Repel 10 incoming raids"),
        ("keep15", "Upgrade the Keep to level 15"),
        ("researchAll", "Complete all four research fields"),
        ("keep20", "Upgrade the Keep to level 20"),
    ]

    /// Claims counter for "defend10": raids the walls have turned back.
    private let raidsRepelledKey = "bw.raidsRepelled"

    /// True when the goal's condition holds in the real game state.
    func expansionGoalDone(_ id: String) -> Bool {
        let ownCode = game.alliance?.code ?? game.playerName
        switch id {
        case "keep10": return level("Keep") >= 10
        case "research1":
            return game.research.gatherLevel >= 1 || game.research.trainLevel >= 1 || game.research.marchLevel >= 1 || game.research.hospitalLevel >= 1
        case "hold8": return game.holds.contains { $0.owner == ownCode && $0.power >= 1200 }
        case "defend10": return defaults.integer(forKey: raidsRepelledKey) >= 10
        case "keep15": return level("Keep") >= 15
        case "researchAll": return game.research.gatherLevel >= 5 && game.research.trainLevel >= 5 && game.research.marchLevel >= 5 && game.research.hospitalLevel >= 5
        case "keep20": return level("Keep") >= 20
        default: return false
        }
    }

    /// The reward a goal pays at its tier: goals 1–3, goals 4–6, and the
    /// last goal each pay their own bonus of food and wood.
    static func expansionGoalReward(_ id: String) -> Resources? {
        guard let index = expansionGoals.firstIndex(where: { $0.id == id }) else { return nil }
        switch index {
        case 0...2: return Resources(food: 5000, wood: 2000, stone: 0, iron: 0, gold: 0)
        case 3...5: return Resources(food: 15000, wood: 7000, stone: 0, iron: 0, gold: 0)
        default: return Resources(food: 50000, wood: 25000, stone: 0, iron: 0, gold: 0)
        }
    }

    /// Claims an expansion goal: pays its resource bonus when its condition
    /// holds. Does nothing when it is already claimed or not yet finished.
    /// Returns the red error line, or nil on success.
    @discardableResult
    func claimExpansionGoal(_ id: String) -> String? {
        guard game.expansionGoalsClaimed[id] != true else { return nil }
        guard let reward = Self.expansionGoalReward(id) else { return "Unknown goal." }
        guard expansionGoalDone(id) else { return "Not finished yet." }
        game.expansionGoalsClaimed[id] = true
        game.expansionGoalsCompleted += 1
        game.resources.add("food", reward.food)
        game.resources.add("wood", reward.wood)
        addLog("Expansion goal completed: \(id)")
        save()
        return nil
    }

    // MARK: - Upgrade

    /// Tries to start an upgrade. Returns the red error line, or nil on success.
    /// Pass `plot` for an outside plot instance.
    @discardableResult
    func upgrade(_ name: String, plot: Int? = nil) -> String? {
        guard !actionsBlocked else { return "Game over." }
        let t = now()
        guard game.upgrade == nil else { return "Busy" }
        guard let b = building(name, plot: plot) else { return nil }
        if name != "Keep" && b.level >= game.keepLevel {
            return "Raise the Keep first."
        }
        let cost = upgradeCost(b.level)
        for resource in ["food", "wood", "stone", "iron"] {
            if game.resources.value(resource) < cost.value(resource) {
                return "Need \(comma(cost.value(resource) - game.resources.value(resource))) more \(resource)."
            }
        }
        game.resources.food -= cost.food
        game.resources.wood -= cost.wood
        game.resources.stone -= cost.stone
        game.resources.iron -= cost.iron
        game.upgrade = UpgradeState(buildingName: name, finishAt: t + Double(b.level) * 30_000,
                                    plot: plot)
        save()
        return nil
    }

    // MARK: - Building on outside plots

    /// Builds a new instance of one of the six plot building types on an
    /// open, unlocked plot. Costs a level-1 build (200/200/150/100) and
    /// takes 30 s. Returns a red error line, or nil on success.
    @discardableResult
    func build(_ name: String, onPlot plot: Int) -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard Self.plotBuildings[name] != nil else {
            return "Only farms, mills, mines, training grounds and medic tents stand on plots."
        }
        guard plot >= 0, plot < Self.totalPlotSpaces - Self.standingLotCount else { return nil }
        guard game.upgrade == nil else { return "Busy" }
        guard !game.buildings.contains(where: { $0.plot == plot }) else {
            return "That plot is taken."
        }
        guard plot < unlockedOpenPlots() else { return "Raise the Keep to unlock this plot." }
        let cap = Self.plotBuildings[name] ?? 0
        guard count(name) < cap else { return "\(name) limit: \(cap)." }
        let cost = upgradeCost(1)
        for resource in ["food", "wood", "stone", "iron"] {
            if game.resources.value(resource) < cost.value(resource) {
                return "Need \(comma(cost.value(resource) - game.resources.value(resource))) more \(resource)."
            }
        }
        game.resources.food -= cost.food
        game.resources.wood -= cost.wood
        game.resources.stone -= cost.stone
        game.resources.iron -= cost.iron
        game.buildings.append(Building(name: name, level: 0, pending: nil, plot: plot))
        game.upgrade = UpgradeState(buildingName: name, finishAt: now() + 30_000, plot: plot)
        addLog("Breaking ground on a \(name).")
        save()
        return nil
    }

    // MARK: - Daily reward

    private static let hourMs: Double = 3_600_000

    /// True on a fresh save, or once more than 20 hours have passed since
    /// the last claim.
    func canClaimDaily() -> Bool {
        game.lastDailyClaimAt == 0 || now() - game.lastDailyClaimAt > 20 * Self.hourMs
    }

    /// The reward for a given streak day (day 7 repeats from then on).
    static func dailyReward(streak: Int) -> Resources {
        switch max(1, streak) {
        case 1: return Resources(food: 500, wood: 500, stone: 0, iron: 0, gold: 0)
        case 2: return Resources(food: 800, wood: 800, stone: 200, iron: 0, gold: 0)
        case 3: return Resources(food: 1000, wood: 1000, stone: 400, iron: 200, gold: 0)
        case 4: return Resources(food: 1200, wood: 1200, stone: 600, iron: 400, gold: 50)
        case 5: return Resources(food: 1500, wood: 1500, stone: 800, iron: 600, gold: 100)
        case 6: return Resources(food: 2000, wood: 2000, stone: 1000, iron: 800, gold: 150)
        default: return Resources(food: 2500, wood: 2500, stone: 1200, iron: 1000, gold: 200)
        }
    }

    /// The streak the next claim would land on: back to 1 after a gap of
    /// more than 28 hours (or on the first claim), otherwise +1, capped at 7.
    var nextDailyStreak: Int {
        let last = game.lastDailyClaimAt
        if last == 0 || now() - last > 28 * Self.hourMs { return 1 }
        return min(7, game.dailyStreak + 1)
    }

    /// Claims today's reward and advances the streak.
    func claimDaily() {
        guard !actionsBlocked, canClaimDaily() else { return }
        dailyNotificationScheduled = false
        game.dailyStreak = nextDailyStreak
        game.lastDailyClaimAt = now()
        let reward = Self.dailyReward(streak: game.dailyStreak)
        for resource in ["food", "wood", "stone", "iron", "gold"] {
            game.resources.add(resource, reward.value(resource))
        }
        addLog("Claimed daily reward (streak \(game.dailyStreak))")
        save()
    }

    // MARK: - Daily quests

    /// One daily quest: what to do, the goal, and what it pays.
    struct DailyQuest: Identifiable {
        let id: String
        let title: String
        let goal: Int
        let reward: Resources
    }

    static let dailyQuests: [DailyQuest] = [
        DailyQuest(id: "gather_food", title: "Gather 1,000 food", goal: 1000,
                   reward: Resources(food: 0, wood: 300, stone: 100, iron: 0, gold: 0)),
        DailyQuest(id: "train_troops", title: "Train 20 troops", goal: 20,
                   reward: Resources(food: 500, wood: 0, stone: 0, iron: 200, gold: 0)),
        DailyQuest(id: "attack_hold", title: "Attack a hold", goal: 1,
                   reward: Resources(food: 0, wood: 0, stone: 0, iron: 0, gold: 200)),
    ]

    /// Progress toward a quest since the last reset.
    func questProgress(_ id: String) -> Int {
        switch id {
        case "gather_food": return game.questFoodGathered
        case "train_troops": return game.questTroopsTrained
        case "attack_hold": return game.questHoldsAttacked
        default: return 0
        }
    }

    func isQuestClaimed(_ id: String) -> Bool { game.dailyQuestsClaimed[id] == true }

    func isQuestComplete(_ id: String) -> Bool {
        guard let quest = Self.dailyQuests.first(where: { $0.id == id }) else { return false }
        return questProgress(id) >= quest.goal
    }

    /// Clears claimed quests and their counters once the daily reward is
    /// unclaimed (never) or more than 24 hours old. Fires once per window —
    /// not again until 24 hours after the last reset — so the 1-second tick
    /// can't wipe progress every second while the window stays open.
    @discardableResult
    func resetDailyQuestsIfNeeded() -> Bool {
        let t = now()
        let dayMs = 24 * Self.hourMs
        let windowOpen = game.lastDailyClaimAt == 0 || t - game.lastDailyClaimAt > dayMs
        let resetDue = game.questsResetAt == 0 || t - game.questsResetAt > dayMs
        guard windowOpen, resetDue else { return false }
        game.dailyQuestsClaimed = [:]
        game.questFoodGathered = 0
        game.questTroopsTrained = 0
        game.questHoldsAttacked = 0
        game.questsResetAt = t
        return true
    }

    /// Pays out a finished quest once per reset. Unfinished or already
    /// claimed quests do nothing.
    func claimQuest(_ id: String) {
        guard !actionsBlocked, !isQuestClaimed(id), isQuestComplete(id),
              let quest = Self.dailyQuests.first(where: { $0.id == id }) else { return }
        game.dailyQuestsClaimed[id] = true
        for resource in ["food", "wood", "stone", "iron", "gold"] {
            game.resources.add(resource, quest.reward.value(resource))
        }
        addLog("Quest complete: \(quest.title)")
        save()
    }

    // MARK: - Purchased boosts

    /// Credits a purchased supply bundle in full — the storehouse has no cap.
    func grantBundle(food: Int, wood: Int, stone: Int, iron: Int) {
        for (resource, amount) in [("food", food), ("wood", wood),
                                   ("stone", stone), ("iron", iron)] {
            game.resources.add(resource, amount)
        }
        addLog("Supplies delivered to the storehouse.")
        save()
    }

    /// Cuts one hour off the running upgrade. Returns a red error line or nil.
    @discardableResult
    func useSpeedUp() -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard var up = game.upgrade else { return "No upgrade running." }
        up.finishAt = max(now(), up.finishAt - 3_600_000)
        game.upgrade = up
        addLog("Upgrade sped up by an hour.")
        save()
        return nil
    }

    /// Finishes the running upgrade immediately (paid power-up).
    @discardableResult
    func finishUpgradeNow() -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard let up = game.upgrade else { return "No upgrade running." }
        if let i = game.buildings.firstIndex(where: { $0.name == up.buildingName && $0.plot == up.plot }) {
            game.buildings[i].level += 1
            if game.buildings[i].level == 1, up.plot != nil {
                addLog("Built \(up.buildingName)")
            } else {
                addLog("Upgraded \(up.buildingName)")
            }
        }
        game.upgrade = nil
        if up.buildingName == "Keep" {
            game.keepLevel = level("Keep")
        }
        save()
        return nil
    }

    /// Exactly what the player is short of for the next upgrade of a
    /// building (a plot instance with `plot`), or nil when they can already
    /// afford it.
    func upgradeShortfall(_ name: String, plot: Int? = nil) -> Resources? {
        guard let b = building(name, plot: plot) else { return nil }
        let cost = upgradeCost(b.level)
        var missing = Resources.zero
        var any = false
        for resource in ["food", "wood", "stone", "iron"] {
            let gap = max(0, cost.value(resource) - game.resources.value(resource))
            if gap > 0 {
                missing.add(resource, gap)
                any = true
            }
        }
        return any ? missing : nil
    }

    /// The shortfall as a fraction of one Supply Sack's contents
    /// (1000 food, 1000 wood, 750 stone, 500 iron). Drives the fill price.
    func upgradeShortfallFraction(_ name: String, plot: Int? = nil) -> Double? {
        guard let missing = upgradeShortfall(name, plot: plot) else { return nil }
        let foodFraction = Double(missing.food) / 1000.0
        let woodFraction = Double(missing.wood) / 1000.0
        let stoneFraction = Double(missing.stone) / 750.0
        let ironFraction = Double(missing.iron) / 500.0
        return max(foodFraction, woodFraction, stoneFraction, ironFraction)
    }

    /// Credits exactly the missing materials for the next upgrade (paid fill).
    @discardableResult
    func grantUpgradeGap(_ name: String, plot: Int? = nil) -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard let missing = upgradeShortfall(name, plot: plot) else { return "Nothing missing." }
        for resource in ["food", "wood", "stone", "iron"] where missing.value(resource) > 0 {
            game.resources.add(resource, missing.value(resource))
        }
        addLog("Materials bought for the \(name).")
        save()
        return nil
    }

    // MARK: - Training & healing

    /// Max count the player can afford of a troop type right now.
    func affordMax(_ type: String) -> Int {
        let spec = Self.troopSpecs[type] ?? (0, 0, 0, 0, 5, "")
        var m = Int.max
        for (resource, cost) in [("food", spec.food), ("wood", spec.wood),
                                 ("stone", spec.stone), ("iron", spec.iron)] where cost > 0 {
            m = min(m, game.resources.value(resource) / cost)
        }
        return m == Int.max ? 0 : m
    }

    func healCost(_ type: String, count: Int) -> Resources {
        let spec = Self.troopSpecs[type] ?? (0, 0, 0, 0, 5, "")
        return Resources(food: spec.food / 2 * count, wood: spec.wood / 2 * count,
                         stone: spec.stone / 2 * count, iron: spec.iron / 2 * count, gold: 0)
    }

    func healShortLine(_ type: String, count: Int) -> String? {
        let cost = healCost(type, count: count)
        for resource in ["food", "wood", "stone", "iron"] {
            if game.resources.value(resource) < cost.value(resource) {
                return "Need \(comma(cost.value(resource) - game.resources.value(resource))) more \(resource)."
            }
        }
        return nil
    }

    /// Trains `count` of a type into the single queue. Returns a red error line or nil.
    @discardableResult
    func train(_ type: String, count: Int) -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard count > 0 else { return nil }
        guard let spec = Self.troopSpecs[type] else { return nil }
        guard level(spec.building) >= 1 else { return nil }
        guard game.training.isEmpty else { return "Busy" }
        guard count <= affordMax(type) else { return nil }
        game.resources.food -= spec.food * count
        game.resources.wood -= spec.wood * count
        game.resources.stone -= spec.stone * count
        game.resources.iron -= spec.iron * count
        let perHead = spec.seconds * (1 - 0.08 * Double(game.research.trainLevel))
        game.training.append(TrainingRecord(type: type, count: count,
                                            finishAt: now() + perHead * 1_000 * Double(count),
                                            kind: .train))
        SoundPlayer.shared.playTrain()
        save()
        return nil
    }

    /// Heals `count` wounded of a type (half cost, 3 s each, shared queue).
    @discardableResult
    func heal(_ type: String, count: Int) -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard count > 0 else { return nil }
        guard game.wounded.value(type) >= count else { return nil }
        guard game.training.isEmpty else { return "Busy" }
        if let line = healShortLine(type, count: count) { return line }
        let cost = healCost(type, count: count)
        game.resources.food -= cost.food
        game.resources.wood -= cost.wood
        game.resources.stone -= cost.stone
        game.resources.iron -= cost.iron
        game.training.append(TrainingRecord(type: type, count: count,
                                            finishAt: now() + 3_000 * Double(count),
                                            kind: .heal))
        save()
        return nil
    }

    // MARK: - Research

    @discardableResult
    func study(_ field: ResearchField) -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard level("Academy") >= 1 else { return nil }
        let current: Int
        switch field {
        case .gather: current = game.research.gatherLevel
        case .train: current = game.research.trainLevel
        case .march: current = game.research.marchLevel
        case .hospital: current = game.research.hospitalLevel
        }
        // Every track caps at level 5.
        guard current < 5 else { return "Max" }
        // The next level costs 500 × (currentLevel + 1) of each resource.
        let cost = 500 * (current + 1)
        for resource in ["food", "wood", "stone", "iron", "gold"] {
            if game.resources.value(resource) < cost {
                return "Need \(comma(cost - game.resources.value(resource))) more \(resource)."
            }
        }
        for resource in ["food", "wood", "stone", "iron", "gold"] {
            game.resources.subtract(resource, cost)
        }
        switch field {
        case .gather:
            game.research.gatherLevel += 1
            game.research.gather = true
        case .train:
            game.research.trainLevel += 1
            game.research.train = true
        case .march:
            game.research.marchLevel += 1
            game.research.march = true
        case .hospital:
            game.research.hospitalLevel += 1
            game.research.hospital = true
        }
        save()
        return nil
    }

    // MARK: - Heroes

    func heroUpCost(_ h: Hero) -> Int { 100 * h.level }

    @discardableResult
    func levelUp(hero name: String) -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard let i = game.heroes.firstIndex(where: { $0.name == name }) else { return nil }
        guard game.heroes[i].level < 5 else { return "Max" }
        guard game.heroes[i].assignedMarchId == nil else { return nil }
        let cost = heroUpCost(game.heroes[i])
        guard game.resources.gold >= cost else {
            return "Need \(comma(cost - game.resources.gold)) more gold."
        }
        game.resources.gold -= cost
        game.heroes[i].level += 1
        save()
        return nil
    }

    static let skillUpCost = 100

    /// Raises a hero's skill level by 1 for 100 gold. Heroes on a march
    /// can't train. Returns a red error line, or nil on success.
    @discardableResult
    func levelUpSkill(hero name: String) -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard let i = game.heroes.firstIndex(where: { $0.name == name }) else { return nil }
        guard game.heroes[i].skillLevel < HeroSkill.maxLevel else { return "Max" }
        guard game.heroes[i].assignedMarchId == nil else { return "\(name) is on a march." }
        guard game.resources.gold >= Self.skillUpCost else {
            return "Need \(comma(Self.skillUpCost - game.resources.gold)) more gold."
        }
        game.resources.gold -= Self.skillUpCost
        game.heroes[i].skillLevel += 1
        let h = game.heroes[i]
        addLog("\(h.name) skill level \(h.skillLevel)")
        save()
        return nil
    }

    // MARK: - Marches

    /// Sends a march. Returns a red error line, or nil on success.
    @discardableResult
    func sendMarch(toX: Int, toY: Int, job: MarchJob,
                   troops: TroopCounts, heroName: String?) -> String? {
        guard !actionsBlocked else { return "Game over." }
        let t = now()
        guard game.marches.count < 3 else { return "Marches allowed: 3" }
        guard troops.footman <= game.troops.footman,
              troops.archer <= game.troops.archer,
              troops.rider <= game.troops.rider,
              troops.ram <= game.troops.ram else { return nil }
        if let hn = heroName, let hi = game.heroes.firstIndex(where: { $0.name == hn }) {
            guard game.heroes[hi].assignedMarchId == nil else { return nil }
        }
        game.troops.subtract(troops)
        let id = UUID().uuidString
        if let hn = heroName, let hi = game.heroes.firstIndex(where: { $0.name == hn }) {
            game.heroes[hi].assignedMarchId = id
        }
        let distance = abs(toX - game.x) + abs(toY - game.y)
        let march = March(id: id, fromX: game.x, fromY: game.y, toX: toX, toY: toY,
                          job: job, troops: troops, heroName: heroName,
                          startAt: t, arrivesAt: t + travelTime(distance: distance, heroName: heroName),
                          state: "going")
        game.marches.append(march)
        let jobBody: String
        switch job {
        case .gather: jobBody = "Your gatherers reached the node."
        case .attack: jobBody = "Your attack reached the monster's lair."
        case .attackHold: jobBody = "Your army reached the hold's walls."
        case .scout: jobBody = "Your scouts reached their destination."
        }
        // Gather marches work for 60 s after arrival; fire then, not early.
        let gatherDelay: Double = job == .gather ? 60_000 : 0
        scheduleNotification(id: "march-\(id)", title: "March arrived", body: jobBody,
                             after: (march.arrivesAt - t + gatherDelay) / 1000)
        SoundPlayer.shared.playMarch()
        save()
        return nil
    }

    /// Scout: no troops, no hero, logs on arrival and returns.
    @discardableResult
    func scout(x: Int, y: Int) -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard game.marches.count < 3 else { return "Marches allowed: 3" }
        return sendMarch(toX: x, toY: y, job: .scout, troops: .zero, heroName: nil)
    }

    /// Marches on another player's hold (online only). Re-uses the standard
    /// attack-hold march; resolveCombat already resolves .attackHold on
    /// arrival, winner takes the hold, the loser still carries off supplies.
    /// A hold that is not in the local array (a remote player's) is attacked
    /// at the supplied coordinates.
    @discardableResult
    func attackPlayerHold(targetOwner: String, holdName: String,
                          x: Int, y: Int,
                          troops: TroopCounts, heroName: String?) -> String? {
        guard sync != nil else { return "Online only." }
        // If the hold is already local, use it; otherwise trust the supplied
        // coordinates.
        let destX: Int
        let destY: Int
        if let local = game.holds.first(where: { $0.name == holdName && $0.owner == targetOwner }) {
            destX = local.x
            destY = local.y
        } else {
            destX = x
            destY = y
        }
        let error = sendMarch(toX: destX, toY: destY, job: .attackHold,
                              troops: troops, heroName: heroName)
        guard error == nil else { return error }
        addLog("Marching on \(targetOwner)'s \(holdName).")
        return nil
    }

    /// When a returning march comes home (for the Troops screen countdown).
    func returnsAt(_ m: March) -> Double {
        let travel = m.arrivesAt - m.startAt
        return m.arrivesAt + (m.job == .gather ? 60_000 : 0) + travel
    }

    // MARK: - Shield

    func raiseShield() {
        guard !actionsBlocked else { return }
        game.shieldUntil = now() + 900_000
        save()
    }

    func dropShield() {
        guard !actionsBlocked else { return }
        game.shieldUntil = 0
        save()
    }

    // MARK: - Alliance

    private func registry() -> [String: AllianceRecord] {
        guard let data = defaults.data(forKey: registryKey),
              let dict = try? JSONDecoder().decode([String: AllianceRecord].self, from: data) else { return [:] }
        return dict
    }

    private func writeRegistry(_ dict: [String: AllianceRecord]) {
        if let data = try? JSONEncoder().encode(dict) {
            defaults.set(data, forKey: registryKey)
        }
    }

    /// Creates an alliance with a 5-letter code. Returns a red error line or nil.
    @discardableResult
    func createAlliance(name: String) -> String? {
        guard !actionsBlocked else { return "Game over." }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3, trimmed.count <= 16, trimmed.allSatisfy({ $0.isLetter }) else {
            return "3 to 16 letters"
        }
        guard game.alliance == nil else { return nil }
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let code = String((0..<5).map { _ in letters.randomElement()! })
        let record = AllianceRecord(name: trimmed, code: code, owner: game.playerName,
                                    members: [game.playerName], board: [])
        game.alliance = record
        var reg = registry()
        reg[code] = record
        writeRegistry(reg)
        save()
        return nil
    }

    /// Creates an alliance with a player-chosen 4-letter code; the player is
    /// owner and only member. Returns a red error line or nil.
    @discardableResult
    func createAlliance(name: String, code: String) -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard game.alliance == nil else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3, trimmed.count <= 16, trimmed.allSatisfy({ $0.isLetter }) else {
            return "Name: 3 to 16 letters"
        }
        let tag = code.trimmingCharacters(in: .whitespaces).uppercased()
        guard tag.count == 4, tag.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return "Code: exactly 4 letters"
        }
        if let sync {
            // Online: the server owns the code. Write there first, then the poll
            // fills local state; offline it is founded locally and queued.
            let pending = AllianceRecord(name: trimmed, code: tag, owner: game.playerName,
                                         members: [game.playerName], board: [],
                                         ownerId: userId, memberIds: userId.map { [$0] },
                                         serverId: nil, pendingSync: true)
            runOnline(.create(name: trimmed, code: tag), via: sync) { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case .done:
                    self.addLog("Founded \(trimmed) [\(tag)]")
                case .queued:
                    if self.game.alliance == nil { self.game.alliance = pending }
                    self.addLog("Founded \(trimmed) [\(tag)] — syncs when online")
                case .failed:
                    break
                }
            }
            return nil
        }
        var reg = registry()
        guard reg[tag] == nil else { return "Code \(tag) is taken." }
        let record = AllianceRecord(name: trimmed, code: tag, owner: game.playerName,
                                    members: [game.playerName], board: [])
        game.alliance = record
        reg[tag] = record
        writeRegistry(reg)
        addLog("Founded \(trimmed) [\(tag)]")
        save()
        return nil
    }

    /// Joins by code. Online it joins the shared alliance; locally only codes
    /// created on this device work.
    @discardableResult
    func joinAlliance(code: String) -> String? {
        guard !actionsBlocked else { return "Game over." }
        guard game.alliance == nil else { return nil }
        if let sync {
            let tag = code.trimmingCharacters(in: .whitespaces).uppercased()
            guard tag.count == 4, tag.allSatisfy({ $0.isASCII && $0.isLetter }) else {
                return "Code: exactly 4 letters"
            }
            let pending = AllianceRecord(name: "Joining…", code: tag, owner: "—",
                                         members: [game.playerName], board: [],
                                         ownerId: nil, memberIds: userId.map { [$0] },
                                         serverId: nil, pendingSync: true)
            runOnline(.join(code: tag), via: sync) { [weak self] outcome in
                guard let self else { return }
                switch outcome {
                case .done:
                    self.addLog("Joined \(self.game.alliance?.name ?? tag) [\(tag)]")
                case .queued:
                    if self.game.alliance == nil { self.game.alliance = pending }
                    self.addLog("Join [\(tag)] queued — syncs when online")
                case .failed:
                    break
                }
            }
            return nil
        }
        var reg = registry()
        guard var record = reg[code.uppercased()] else { return "No code match." }
        if !record.members.contains(game.playerName) {
            record.members.append(game.playerName)
        }
        game.alliance = record
        reg[code.uppercased()] = record
        writeRegistry(reg)
        save()
        return nil
    }

    func post(_ text: String) {
        guard !actionsBlocked else { return }
        guard var a = game.alliance, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let clean = text.trimmingCharacters(in: .whitespaces)
        a.board.append(AlliancePost(at: now(), author: game.playerName, text: clean,
                                    authorId: a.isShared ? userId : nil))
        if a.board.count > 20 { a.board = Array(a.board.suffix(20)) }
        game.alliance = a
        syncRegistry(a)
        save()
        // Shown at once; the server insert then refreshes the board.
        if let sync, a.isShared {
            runOnline(.post(text: String(clean.prefix(280))), via: sync) { _ in }
        }
    }

    /// Owner removes the member at `index` (online: by server id).
    func removeMember(at index: Int) {
        guard let a = game.alliance, a.members.indices.contains(index) else { return }
        if let sync, a.isShared {
            guard isAllianceOwner, let ids = a.memberIds, ids.indices.contains(index),
                  ids[index] != a.ownerId else { return }
            let target = ids[index]
            var updated = a
            updated.members.remove(at: index)
            updated.memberIds?.remove(at: index)
            game.alliance = updated
            save()
            runOnline(.kick(userId: target), via: sync) { _ in }
        } else {
            removeMember(a.members[index])
        }
    }

    /// True when the player founded the current alliance.
    var isAllianceOwner: Bool {
        guard let a = game.alliance else { return false }
        if let oid = a.ownerId, let uid = userId { return oid == uid }
        return a.owner == game.playerName
    }

    func removeMember(_ name: String) {
        guard !actionsBlocked else { return }
        guard var a = game.alliance, a.owner == game.playerName, name != a.owner else { return }
        a.members.removeAll { $0 == name }
        game.alliance = a
        syncRegistry(a)
        save()
    }

    func leaveAlliance() {
        guard let a = game.alliance, !isAllianceOwner else { return }
        game.alliance = nil
        save()
        if let sync, a.isShared {
            runOnline(.leave, via: sync) { _ in }
        }
    }

    func disbandAlliance() {
        guard let a = game.alliance, isAllianceOwner else { return }
        if let sync, a.isShared {
            game.alliance = nil
            addLog("Disbanded \(a.name).")
            save()
            runOnline(.leave, via: sync) { _ in }
            return
        }
        var reg = registry()
        reg.removeValue(forKey: a.code)
        writeRegistry(reg)
        game.alliance = nil
        save()
    }

    private func syncRegistry(_ a: AllianceRecord) {
        guard !a.isShared else { return }
        var reg = registry()
        if reg[a.code] != nil {
            reg[a.code] = a
            writeRegistry(reg)
        }
    }

    // MARK: - Online (Supabase)

    /// Signs in anonymously and starts the 4 s shared-state poll. Without
    /// Supabase keys in the build this does nothing and play stays local.
    func startOnline() {
        requestNotificationPermission()
        guard sync == nil, let s = SupabaseSync.make(store: self) else { return }
        sync = s
        s.start()
    }

    /// Sends one action, showing "Syncing…" meanwhile and the server's
    /// refusal as the red error line. `then` runs on the main actor.
    private func runOnline(_ action: SyncAction, via sync: SupabaseSync,
                           then: @escaping (SyncOutcome) -> Void) {
        syncError = nil
        syncBusy = true
        Task { [weak self] in
            let outcome = await sync.send(action)
            guard let self else { return }
            self.syncBusy = false
            if case let .failed(message) = outcome { self.syncError = message }
            then(outcome)
            self.save()
        }
    }

    private func claimOnServer(x: Int, y: Int, power: Int) {
        guard let sync else { return }
        Task { [weak self] in
            let outcome = await sync.send(.claim(x: x, y: y, power: power))
            guard let self else { return }
            if case let .failed(message) = outcome {
                self.addLog("Hold claim refused: \(message)")
                self.save()
            }
        }
    }

    /// Mirrors the server's view of the player's alliance. Clears a shared
    /// alliance the server no longer lists (kicked or disbanded) once no
    /// queued work could still create it.
    func applyServerAlliance(_ snap: ServerAllianceSnapshot?, queueEmpty: Bool) {
        if let snap {
            let ownerName = snap.members.first { $0.id == snap.ownerId }?.name ?? "Former ally"
            let record = AllianceRecord(
                name: snap.name, code: snap.code, owner: ownerName,
                members: snap.members.map(\.name),
                board: snap.posts.map { AlliancePost(at: $0.at, author: $0.authorName,
                                                     text: $0.text, authorId: $0.authorId) },
                ownerId: snap.ownerId, memberIds: snap.members.map(\.id),
                serverId: snap.id, pendingSync: nil)
            if game.alliance != record {
                game.alliance = record
                save()
            }
        } else if queueEmpty, let a = game.alliance, a.isShared {
            game.alliance = nil
            addLog(a.pendingSync == true ? "Could not sync \(a.code)." : "You are no longer in \(a.name).")
            save()
        }
    }

    /// Mirrors the shared holds table: owner, power and shield per hold.
    /// Holds your alliance owns carry its code (so victory counts them).
    func applyServerHolds(_ rows: [ServerHold]) {
        let mine = game.alliance?.serverId
        var changed = false
        for row in rows {
            guard let i = game.holds.firstIndex(where: { $0.x == row.x && $0.y == row.y }) else { continue }
            let owner: String?
            if let oid = row.ownerAllianceId {
                owner = oid == mine ? game.alliance?.code : (row.ownerName ?? "Rival alliance")
            } else {
                owner = nil
            }
            let shield = (row.shieldUntil?.timeIntervalSince1970 ?? 0) * 1000
            if game.holds[i].owner != owner || game.holds[i].power != row.power
                || abs(game.holds[i].shieldUntil - shield) > 2000 {
                game.holds[i].owner = owner
                game.holds[i].power = row.power
                game.holds[i].shieldUntil = shield
                changed = true
            }
        }
        guard changed else { return }
        if !game.victory, let code = game.alliance?.code,
           game.holds.filter({ $0.owner == code }).count >= 5 {
            game.victory = true
            game.victoryWinner = code
            addLog("Victory — \(code) controls 5 holds.")
        }
        save()
    }

    // MARK: - Player name

    private let nameClaimsKey = "bw.nameClaims"

    /// Every name in use on this device, lowercased: the player's own, every
    /// name the player has ever claimed, and the rival holds' names.
    private func nameClaims() -> Set<String> {
        var claims = Set(defaults.stringArray(forKey: nameClaimsKey) ?? [])
        claims.insert(game.playerName.lowercased())
        claims.formUnion(["hold 1", "hold 2", "hold 3"])
        return claims
    }

    private func writeNameClaims(_ claims: Set<String>) {
        defaults.set(Array(claims), forKey: nameClaimsKey)
    }

    /// True when `raw` can become the player's name: 2–18 characters after
    /// trimming, not already in use.
    func isNameAvailable(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 18 else { return false }
        return !nameClaims().contains(trimmed.lowercased())
    }

    /// Claims a new player name. Returns a red error line, or nil on success.
    /// A name stays claimed after being released, so no name is ever reused
    /// by a different player on this device.
    @discardableResult
    func setName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 18 else { return "2 to 18 characters." }
        if trimmed == game.playerName { return nil }
        let key = trimmed.lowercased()
        guard key != game.playerName.lowercased() else {
            game.playerName = trimmed
            save()
            return nil
        }
        guard !nameClaims().contains(key) else { return "That name is already in use." }
        var claims = nameClaims()
        claims.remove(game.playerName.lowercased())
        claims.insert(key)
        writeNameClaims(claims)
        game.playerName = trimmed
        save()
        return nil
    }

    private let freeRenameKey = "bw.freeRenameUsed"

    /// The first rename is free; every later one is a $0.99 purchase.
    var hasFreeRename: Bool { !defaults.bool(forKey: freeRenameKey) }

    func markFreeRenameUsed() {
        defaults.set(true, forKey: freeRenameKey)
    }

    /// Alternates for a taken name — the name with digits or letters appended.
    func suggestNames(for raw: String) -> [String] {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var claims = nameClaims()
        let digits = "0123456789"
        let letters = "abcdefghijkmnpqrstuvwxyz"
        var out: [String] = []
        while out.count < 3 {
            let tail: String
            switch out.count {
            case 0: tail = String((0..<2).map { _ in digits.randomElement()! })
            case 1: tail = String((0..<3).map { _ in letters.randomElement()! })
            default: tail = String((0..<4).map { _ in digits.randomElement()! })
            }
            let s = base + tail
            if !claims.contains(s.lowercased()) {
                claims.insert(s.lowercased())
                out.append(s)
            }
        }
        return out
    }
}
