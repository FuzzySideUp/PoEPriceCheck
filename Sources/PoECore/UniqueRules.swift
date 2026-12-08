import Foundation

/// Which mods of one unique set its price, from Data/<game>/unique_rules.json.
/// Uniques with a rule get a stat search (name + these mods) instead of a name-only one.
public struct UniqueRule: Codable, Sendable, Equatable {
    public struct Stat: Codable, Sendable, Equatable {
        /// Trade stat id, type included ("explicit.stat_…", "implicit.stat_…").
        public var id: String
        /// Searched by default. Default true.
        public var enabled: Bool?
        /// Higher = more important; auto-relax drops the lowest first. Default 7.
        public var weight: Int?
    }

    /// Why these mods matter, for the next person editing the file.
    public var note: String?
    /// Every implicit on the tooltip becomes a filter (synthesised or otherwise random implicits).
    public var allImplicits: Bool?
    /// Whether those implicit filters start enabled. Default true.
    public var implicitsEnabled: Bool?
    /// Explicit (or fixed-id implicit) mods whose roll or presence changes the price.
    public var stats: [Stat]?

    public static func load(_ url: URL) throws -> [String: UniqueRule] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        var raw = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
        raw = raw.filter { !$0.key.hasPrefix("_") }          // "_doc" and other comments
        let data = try JSONSerialization.data(withJSONObject: raw)
        return try JSONDecoder().decode([String: UniqueRule].self, from: data)
    }
}

/// Builds the stat search for an identified unique, from its rolls.
///
/// Without a rule: every mod whose tooltip shows a roll range (advanced mod descriptions) becomes a filter,
/// weighted by how well it rolled, so auto-relax drops the least special rolls first. Implicits are listed but off,
/// except on corrupted uniques, where they are searched (corruption implicits).
/// A Foulborn unique's mutated mod is always on, and the search is limited to Foulborn copies (or excludes them).
/// A rule (unique_rules.json) picks the stats and weights itself; mods it doesn't name are left out.
public struct UniqueQueryBuilder {
    let data: GameData
    public var margin: Double
    public var maxEnabled: Int
    public var status: String

    public init(data: GameData, margin: Double = 0.1, maxEnabled: Int = 6, status: String = "available") {
        self.data = data
        self.margin = margin
        self.maxEnabled = maxEnabled
        self.status = status
    }

    /// Worth a stat search instead of poe.ninja's one price: something on it varies between copies.
    public func applies(to item: ParsedItem) -> Bool {
        guard item.rarity == .unique, !item.unidentified, let name = item.name else { return false }
        return data.uniqueRules[name] != nil || item.foulborn
            || item.corrupted && item.mods.contains { $0.kind == .implicit }
            || item.mods.contains { $0.kind == .mutated || Self.span($0.ranges) > 0 }
    }

    public func build(_ item: ParsedItem, rule: UniqueRule? = nil) -> RareSearch {
        let wanted = Dictionary((rule?.stats ?? []).map { (Self.hash($0.id), $0) }, uniquingKeysWith: { a, _ in a })
        var filters: [StatFilter] = []
        for mod in item.mods {
            guard let match = data.matchStat(mod.text) else { continue }
            let values = match.values
            let avg = values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
            let range = Self.tradeRange(mod, matched: values)
            let candidates: [TradeStat] = match.stats
            func label(_ s: TradeStat) -> String { s.text.replacingOccurrences(of: " (Local)", with: "") }

            if let ruleStat = candidates.compactMap({ wanted[$0.hash] }).first {
                let ruleHash = Self.hash(ruleStat.id)
                let stat = candidates.first { $0.hash == ruleHash } ?? candidates[0]
                filters.append(StatFilter(label: label(stat), target: .stat(ruleStat.id), rolled: avg,
                                          weight: ruleStat.weight ?? 7, enabled: ruleStat.enabled ?? true,
                                          sources: [mod.text], valueless: values.isEmpty, range: range))
                continue
            }
            if mod.kind == .implicit {
                let allImplicits = rule?.allImplicits == true
                // Corrupted: the implicit is usually what the corruption added ("Damage Penetrates 1% Fire
                // Resistance") and sets the price. A base's own implicit is on every copy, so searching it costs nothing.
                let corruption = item.corrupted && !allImplicits
                guard allImplicits || corruption || (rule == nil && range != nil),
                      let stat = data.pick(match.stats.filter { $0.type == "implicit" }, kind: .implicit, preferLocal: false)
                else { continue }
                filters.append(StatFilter(label: label(stat), target: .stat(stat.id), rolled: avg, weight: corruption ? 9 : 6,
                                          enabled: corruption || (allImplicits && rule?.implicitsEnabled != false),
                                          sources: [mod.text], valueless: values.isEmpty, range: range))
                continue
            }
            let mutated = mod.kind == .mutated
            // With a rule, only its stats (and the Foulborn mod); without, every mod that rolls.
            guard mutated || (rule == nil && range != nil),
                  let stat = data.pick(candidates, kind: mod.kind, preferLocal: true) else { continue }
            let weight = mutated ? 10 : 3 + Int((Self.percentile(avg, in: range) * 5).rounded())
            filters.append(StatFilter(label: (mutated ? "Foulborn: " : "") + label(stat), target: .stat(stat.id),
                                      rolled: avg, weight: weight, enabled: true,
                                      sources: [mod.text], valueless: values.isEmpty, range: range))
        }
        // Keep at most maxEnabled on, highest weight first.
        let on: [Int] = filters.indices.filter { filters[$0].enabled }
        let order: [Int] = on.sorted { (a: Int, b: Int) -> Bool in filters[a].weight > filters[b].weight }
        for idx in order.dropFirst(maxEnabled) { filters[idx].enabled = false }
        filters.sort { (a: StatFilter, b: StatFilter) -> Bool in a.weight != b.weight ? a.weight > b.weight : a.label < b.label }

        var s = RareSearch(filters: filters, margin: margin, category: nil, baseType: item.baseType, useBaseType: true,
                           itemLevel: nil, useItemLevel: false, nonCorruptedOnly: !item.corrupted, status: status,
                           unidentifiedTier: nil, game: data.game, uniqueName: item.name)
        if data.game == .poe1 { s.mutated = item.foulborn }
        return s
    }

    static func hash(_ id: String) -> String { id.split(separator: ".").last.map(String.init) ?? id }

    static func span(_ ranges: [[Double]]) -> Double {
        ranges.reduce(0) { $0 + ($1.count == 2 ? abs($1[1] - $1[0]) : 0) }
    }

    /// The mod's range in the trade stat's terms, [worst, best], averaged like the values ("Adds # to #").
    /// "31(35-20)% reduced X" is searched as "-31% increased X": the range flips sign with the value.
    static func tradeRange(_ mod: ModLine, matched values: [Double]) -> [Double]? {
        let pairs = mod.ranges.filter { $0.count == 2 }
        guard !pairs.isEmpty, span(pairs) > 0 else { return nil }
        let lo = pairs.map { min($0[0], $0[1]) }.reduce(0, +) / Double(pairs.count)
        let hi = pairs.map { max($0[0], $0[1]) }.reduce(0, +) / Double(pairs.count)
        let flipped = !values.isEmpty && !mod.values.isEmpty && values[0] == -mod.values[0] && values[0] != 0
        return flipped ? [-hi, -lo] : [lo, hi]
    }

    /// 0 = worst roll, 1 = best.
    static func percentile(_ v: Double, in range: [Double]?) -> Double {
        guard let r = range, r.count == 2, r[1] != r[0] else { return 0.5 }
        return min(1, max(0, (v - r[0]) / (r[1] - r[0])))
    }
}
