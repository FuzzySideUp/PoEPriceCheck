import XCTest
@testable import PoECore

/// Data/poe1/unique_rules.json: uniques priced by their mods.
final class UniqueRuleTests: XCTestCase {
    let data = TestData.poe1Data

    /// Every rule must name a real unique and real trade stats, or it silently never applies.
    func testRulesPointAtRealUniquesAndStats() throws {
        let statsFile = TestData.root.appendingPathComponent("Data/poe1/stats.json")
        let text = try String(contentsOf: statsFile, encoding: .utf8)
        XCTAssertFalse(data.uniqueRules.isEmpty)
        for (name, rule) in data.uniqueRules {
            XCTAssertNotNil(data.uniqueBases[name], "\(name) is not a unique in items.json")
            XCTAssertTrue(rule.allImplicits == true || !(rule.stats ?? []).isEmpty, "\(name) has nothing to search on")
            for s in rule.stats ?? [] {
                XCTAssertTrue(text.contains("\"id\":\"\(s.id)\""), "\(name): \(s.id) is not in stats.json")
            }
        }
    }

    func rationalDoctrine() -> ParsedItem {
        var lines = TestData.lines("""
        Rational Doctrine
        Synthesised Cobalt Jewel
        --------
        Item Level: 87
        --------
        3% chance to Poison on Hit
        2(2-3)% increased Melee Damage
        1% increased Attack and Cast Speed
        --------
        You have Consecrated Ground around you while
        stationary if Strength is your highest Attribute
        25% chance to create Profane Ground on Critical
        Strike if Intelligence is your highest Attribute
        Effects of Consecrated Ground you create Linger for 4 seconds
        Effects of Profane Ground you create Linger for 4 seconds
        """)
        lines[0].color = .unique; lines[1].color = .unique
        return TestData.poe1Parser.parse(lines)
    }

    func testRationalDoctrineSearchesItsImplicits() throws {
        let item = rationalDoctrine()
        XCTAssertEqual(item.rarity, .unique)
        XCTAssertEqual(item.name, "Rational Doctrine")
        let rule = try XCTUnwrap(data.uniqueRules["Rational Doctrine"])
        let s = UniqueQueryBuilder(data: data).build(item, rule: rule)

        let ids = s.filters.compactMap { f -> String? in if case let .stat(id) = f.target { return id }; return nil }
        XCTAssertEqual(ids.count, 3, "\(s.filters.map(\.label))")
        XCTAssertTrue(ids.allSatisfy { $0.hasPrefix("implicit.") }, "\(ids)")
        XCTAssertTrue(s.filters.allSatisfy(\.enabled))

        let q = try XCTUnwrap(s.queryJSON()["query"] as? [String: Any])
        XCTAssertEqual(q["name"] as? String, "Rational Doctrine")
        XCTAssertEqual(q["type"] as? String, "Cobalt Jewel")
        let type = (q["filters"] as? [String: Any])?["type_filters"] as? [String: Any]
        XCTAssertEqual(((type?["filters"] as? [String: Any])?["rarity"] as? [String: String])?["option"], "unique")
    }

    func testUniqueWithoutRuleKeepsNameSearch() {
        XCTAssertNil(data.uniqueRules["Abberath's Horn"])
    }
}
