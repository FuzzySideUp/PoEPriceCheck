import Foundation

public struct NinjaPrice: Codable, Sendable, Equatable {
    public var name: String
    public var baseType: String?
    public var divine: Double          // price in Divine Orbs
    public var volume: Double?         // exchange volume (divine) or listing count
    public var category: String
    public var corrupted: Bool
    /// PoE 1 uniques: 5- or 6-link variant (nil = fewer links).
    public var links: Int? = nil
    /// Inventory art URL (uniques), for telling unidentified uniques apart.
    public var icon: String? = nil
}

public struct NinjaSnapshot: Codable, Sendable {
    public var league: String
    public var fetched: Date
    public var exaltedPerDivine: Double
    public var chaosPerDivine: Double
    public var prices: [NinjaPrice]
    /// trade currency id ("exalted", "chaos", ...) -> divine value
    public var currencyById: [String: Double]
    /// Bumped when a snapshot gains fields: an older cache is refetched at once instead of after maxAge.
    public var format: Int? = NinjaSnapshot.currentFormat

    /// 2: unique icons.
    public static let currentFormat = 2
}

extension NinjaPrice {
    /// Exchange items: poe.ninja only sees completed currency-exchange trades, once an hour. A price resting on
    /// a trade or two (seen: a rune at 0.5 div from 0.17 div of volume, trading at ~5 ex on the exchange) can be
    /// wildly off. Uniques: too few listings.
    public var isThin: Bool {
        guard let volume else { return true }
        if category.hasPrefix("Unique") || links != nil { return volume < 5 }
        return volume < max(0.5, 2 * divine)
    }

    /// Roughly how many exchange trades the price is based on.
    public var approxTrades: Int? {
        guard let volume, divine > 0, !category.hasPrefix("Unique") else { return nil }
        return Int((volume / divine).rounded())
    }
}

extension NinjaSnapshot {
    /// Units of the game's everyday currency per Divine Orb: chaos (PoE 1) or exalted (PoE 2).
    public func smallPerDivine(_ game: Game) -> Double { game == .poe1 ? chaosPerDivine : exaltedPerDivine }
}

/// poe.ninja economy prices (PoE 1 or PoE 2), cached to disk and refreshed every 15 minutes.
/// Prices are stored in Divine Orbs for both games; PoE 1's chaos values are converted.
public actor NinjaClient {
    public let game: Game
    private let session: URLSession
    private let cacheURL: URL
    private let userAgent: String
    public private(set) var snapshot: NinjaSnapshot?
    private var byName: [String: [NinjaPrice]] = [:]
    private var refreshTask: Task<NinjaSnapshot, Error>?
    public var maxAge: TimeInterval = 15 * 60

    public init(cacheDirectory: URL, userAgent: String, game: Game = .poe2, session: URLSession = .shared) {
        self.game = game
        self.session = session
        self.userAgent = userAgent
        cacheURL = cacheDirectory.appendingPathComponent("ninja-\(game.rawValue).json")
        if let d = try? Data(contentsOf: cacheURL), let s = try? JSONDecoder.iso.decode(NinjaSnapshot.self, from: d) {
            snapshot = s
            byName = Self.index(s)
        }
    }

    static func index(_ s: NinjaSnapshot) -> [String: [NinjaPrice]] {
        var d: [String: [NinjaPrice]] = [:]
        for p in s.prices { d[TextUtil.normalize(p.name), default: []].append(p) }
        return d
    }

    /// Returns a fresh-enough snapshot for the league, fetching if needed.
    public func ensure(league: String) async throws -> NinjaSnapshot {
        if let s = snapshot, s.league == league, s.format == NinjaSnapshot.currentFormat,
           Date().timeIntervalSince(s.fetched) < maxAge { return s }
        if let t = refreshTask { return try await t.value }
        let task = Task { try await self.fetchAll(league: league) }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            let s = try await task.value
            snapshot = s
            byName = Self.index(s)
            if let d = try? JSONEncoder.iso.encode(s) {
                try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? d.write(to: cacheURL)
            }
            return s
        } catch {
            if let s = snapshot, s.league == league { return s }   // stale beats nothing
            throw error
        }
    }

    /// The current challenge league (softcore, non-Standard), e.g. "Forbidden Rites".
    public func currentLeague() async throws -> String {
        try Self.currentLeague(indexState: try await get(URL(string: "\(game.ninjaBase)/api/data/index-state")!))
    }

    /// poe.ninja's `indexed` flag doesn't mean current (seen: it marked the previous PoE 2 league), and old leagues
    /// stay listed while they can still be traded. The newest league is the one with the shortest price history
    /// (time-machine labels such as "week-8"); without history, poe.ninja's list order, which puts it first.
    static func currentLeague(indexState data: Data) throws -> String {
        struct S: Decodable {
            struct L: Decodable { let name: String; let hardcore: Bool? }
            struct Snapshot: Decodable { let name: String; let timeMachineLabels: [String]? }
            let economyLeagues: [L]
            let snapshotVersions: [Snapshot]?
        }
        let s = try JSONDecoder().decode(S.self, from: data)
        // PoE 1's index-state has no hardcore flag: go by name too.
        let candidates = s.economyLeagues.filter {
            $0.hardcore != true && !$0.name.hasPrefix("Hardcore") && !$0.name.hasPrefix("HC ") && $0.name != "Standard"
        }
        func days(_ label: String) -> Int {
            let parts = label.split(separator: "-")
            guard parts.count == 2, let n = Int(parts[1]) else { return 0 }
            return parts[0] == "week" ? n * 7 : parts[0] == "day" ? n : 0
        }
        var age: [String: Int] = [:]
        for snap in s.snapshotVersions ?? [] {
            age[snap.name] = max(age[snap.name] ?? 0, (snap.timeMachineLabels ?? []).map(days).max() ?? 0)
        }
        let aged = candidates.filter { age[$0.name] != nil }
        if let newest = aged.min(by: { age[$0.name]! < age[$1.name]! }) { return newest.name }
        if let first = candidates.first { return first.name }
        throw PriceError.noData("poe.ninja has no current league")
    }

    /// `links`: the 5L/6L variant the user picked (PoE 1); nil prefers the unlinked price.
    public func lookup(name: String, baseType: String?, corrupted: Bool, links: Int? = nil) -> NinjaPrice? {
        guard let hits = byName[TextUtil.normalize(name)], !hits.isEmpty else { return nil }
        var pool = hits
        if let b = baseType {
            let nb = TextUtil.normalize(b)
            let sameBase = pool.filter { $0.baseType.map(TextUtil.normalize) == nb }
            if !sameBase.isEmpty { pool = sameBase }
        }
        let sameCorruption = pool.filter { $0.corrupted == corrupted }
        if !sameCorruption.isEmpty { pool = sameCorruption }
        let sameLinks = pool.filter { $0.links == links }
        if !sameLinks.isEmpty { pool = sameLinks }
        // Most-listed variant is the representative one.
        return pool.max { ($0.volume ?? 0) < ($1.volume ?? 0) }
    }

    private func get(_ url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw PriceError.http((resp as? HTTPURLResponse)?.statusCode ?? -1, url.absoluteString)
        }
        return data
    }

    private func fetchAll(league: String) async throws -> NinjaSnapshot {
        let q = league.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? league
        var prices: [NinjaPrice] = []
        var exPerDiv = 0.0, chaosPerDiv = 0.0
        var currencyById: [String: Double] = ["divine": 1]

        struct Exchange: Decodable {
            struct Core: Decodable { let rates: [String: Double]; let primary: String }
            struct Line: Decodable { let id: String; let primaryValue: Double; let volumePrimaryValue: Double? }
            struct Item: Decodable { let id: String; let name: String; let category: String? }
            let core: Core; let lines: [Line]; let items: [Item]

            /// Divine Orbs per unit of `primary` (PoE 2 is priced in divine, PoE 1 in chaos).
            var toDivine: Double { core.primary == "divine" ? 1 : (core.rates["divine"] ?? 0) }
        }
        struct Stash: Decodable {
            struct Line: Decodable {
                let name: String; let baseType: String?
                let primaryValue: Double?        // PoE 2 (divine)
                let chaosValue: Double?          // PoE 1
                let divineValue: Double?         // PoE 1
                let listingCount: Double?; let category: String?; let corrupted: Bool?; let links: Int?
                let icon: String?
            }
            let lines: [Line]
        }

        var exchanges: [(String, Exchange)] = []
        var stashes: [(String, Stash)] = []
        let base = game.ninjaBase
        try await withThrowingTaskGroup(of: (String, Data).self) { group in
            for t in game.ninjaExchangeTypes {
                let url = URL(string: "\(base)/api/economy/exchange/current/overview?league=\(q)&type=\(t)")!
                group.addTask { ("x:" + t, try await self.get(url)) }
            }
            for t in game.ninjaStashTypes {
                let url = URL(string: "\(base)/api/economy/stash/current/item/overview?league=\(q)&type=\(t)")!
                group.addTask { ("s:" + t, try await self.get(url)) }
            }
            for try await (key, data) in group {
                let type = String(key.dropFirst(2))
                if key.hasPrefix("x:") {
                    if let x = try? JSONDecoder().decode(Exchange.self, from: data) { exchanges.append((type, x)) }
                } else if let st = try? JSONDecoder().decode(Stash.self, from: data) {
                    stashes.append((type, st))
                }
            }
        }

        for (type, x) in exchanges {
            let k = x.toDivine
            guard k > 0 else { continue }
            if type == "Currency" {
                if x.core.primary == "divine" {
                    exPerDiv = x.core.rates["exalted"] ?? exPerDiv
                    chaosPerDiv = x.core.rates["chaos"] ?? chaosPerDiv
                } else {
                    chaosPerDiv = 1 / k
                    if let ex = x.lines.first(where: { $0.id == "exalted" }), ex.primaryValue > 0 { exPerDiv = chaosPerDiv / ex.primaryValue }
                }
            }
            let names = Dictionary(x.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for l in x.lines {
                guard let it = names[l.id] else { continue }
                currencyById[l.id] = l.primaryValue * k
                prices.append(NinjaPrice(name: it.name, baseType: nil, divine: l.primaryValue * k,
                                         volume: l.volumePrimaryValue.map { $0 * k }, category: type, corrupted: false))
            }
        }
        for (type, st) in stashes {
            for l in st.lines {
                let divine: Double
                if let c = l.chaosValue, chaosPerDiv > 0 { divine = c / chaosPerDiv }
                else if let d = l.divineValue ?? l.primaryValue { divine = d }
                else { continue }
                prices.append(NinjaPrice(name: l.name, baseType: l.baseType, divine: divine, volume: l.listingCount,
                                         category: type, corrupted: l.corrupted ?? false, links: l.links, icon: l.icon))
            }
        }
        guard !prices.isEmpty else { throw PriceError.noData("poe.ninja returned no prices for \(league)") }
        return NinjaSnapshot(league: league, fetched: Date(), exaltedPerDivine: exPerDiv, chaosPerDivine: chaosPerDiv,
                             prices: prices, currencyById: currencyById)
    }
}

public enum PriceError: LocalizedError {
    case http(Int, String)
    case noData(String)
    case rateLimited(TimeInterval)
    case api(String)

    public var errorDescription: String? {
        switch self {
        case let .http(code, url): return "HTTP \(code) from \(URL(string: url)?.host ?? url)"
        case let .noData(s): return s
        case let .rateLimited(s): return "Trade API rate limit — wait \(Int(s.rounded(.up)))s"
        case let .api(s): return s
        }
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

extension JSONEncoder {
    static var iso: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}
