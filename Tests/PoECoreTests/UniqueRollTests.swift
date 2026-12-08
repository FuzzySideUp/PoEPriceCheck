import XCTest
@testable import PoECore

/// Identified uniques searched by their rolls (advanced mod descriptions show the ranges).
final class UniqueRollTests: XCTestCase {
    let data = TestData.poe1Data

    func parse(_ text: String, mutatedLine: String? = nil) -> ParsedItem {
        var lines = TestData.lines(text, color: .magic)
        lines[0].color = .unique; lines[1].color = .unique
        for i in lines.indices where lines[i].text == mutatedLine { lines[i].color = .mutated }
        for i in lines.indices where lines[i].text == "--------" || lines[i].text.contains(":") { lines[i].color = .white }
        return TestData.poe1Parser.parse(lines)
    }

    func ids(_ s: RareSearch) -> [String: StatFilter] {
        Dictionary(s.filters.compactMap { f -> (String, StatFilter)? in
            if case let .stat(id) = f.target { return (id, f) }; return nil
        }, uniquingKeysWith: { a, _ in a })
    }

    func testRangesAreRead() {
        XCTAssertEqual(ItemParser.rollRanges("Adds 11(7-11) to 21(17-23) Chaos Damage"), [[7, 11], [17, 23]])
        XCTAssertEqual(ItemParser.rollRanges("-21(-30-30)% to Fire Resistance"), [[-30, 30]])
        XCTAssertEqual(ItemParser.rollRanges("31(35-20)% reduced Reservation Efficiency of Skills"), [[35, 20]])
        XCTAssertEqual(ItemParser.rollRanges("20% increased Movement Speed"), [])
    }

    func testFoulbornInfinitePursuit() throws {
        let item = parse("""
        Foulborn The Infinite Pursuit
        Titan Greaves
        --------
        Armour: 249 (241-278)
        --------
        Item Level: 85
        --------
        20% increased Movement Speed
        20% increased Movement Speed while Bleeding
        50% chance to be inflicted with Bleeding when Hit by an Attack
        Bleeding on you expires 75% slower while Moving
        Cannot be Stunned while Bleeding
        Cannot be Poisoned while Bleeding
        53(50-100)% increased Armour while Bleeding
        """, mutatedLine: "53(50-100)% increased Armour while Bleeding")
        XCTAssertEqual(item.name, "The Infinite Pursuit")
        XCTAssertTrue(item.foulborn)
        let mutated = try XCTUnwrap(item.mods.first { $0.kind == .mutated })
        XCTAssertEqual(mutated.ranges, [[50, 100]])

        let b = UniqueQueryBuilder(data: data)
        XCTAssertTrue(b.applies(to: item))
        let s = b.build(item)
        XCTAssertEqual(s.mutated, true)
        XCTAssertEqual(s.filters.count, 1, "\(s.filters.map(\.label))")   // fixed mods are left out
        let f = try XCTUnwrap(s.filters.first)
        XCTAssertTrue(f.enabled)
        XCTAssertEqual(f.minValue(margin: 0.1), 48)                        // 53 - 10% of 50
        let q = try XCTUnwrap(s.queryJSON()["query"] as? [String: Any])
        XCTAssertEqual(q["name"] as? String, "The Infinite Pursuit")
        let misc = (q["filters"] as? [String: Any])?["misc_filters"] as? [String: Any]
        XCTAssertEqual(((misc?["filters"] as? [String: Any])?["mutated"] as? [String: String])?["option"], "true")
    }

    func testSunderedWillRolls() throws {
        let item = parse("""
        The Sundered Will
        Fugitive Ring
        --------
        Item Level: 85
        --------
        +2% to maximum Chaos Resistance
        Cannot roll Modifiers of Non-Chaos Damage Types
        --------
        +11(7-13) to all Attributes
        Adds 11(7-11) to 21(17-23) Chaos Damage
        +21(13-29)% to Chaos Resistance
        20(20-30)% increased Area of Effect of Aura Skills
        31(35-20)% reduced Reservation Efficiency of Skills
        """)
        let s = UniqueQueryBuilder(data: data).build(item)
        XCTAssertEqual(s.mutated, false)
        XCTAssertEqual(s.filters.count, 5, "\(s.filters.map(\.label))")
        // "reduced" is searched as negative "increased": worse than the roll means more reduced.
        let res = try XCTUnwrap(s.filters.first { $0.label.contains("Reservation Efficiency") })
        XCTAssertEqual(res.rolled, -31)
        XCTAssertEqual(res.range, [-35, -20])
        XCTAssertLessThanOrEqual(res.minValue(margin: 0.1), -31)
        // Worst-rolled mods weigh least, so auto-relax drops them first.
        let aura = try XCTUnwrap(s.filters.first { $0.label.contains("Aura") })
        let attrs = try XCTUnwrap(s.filters.first { $0.label.contains("all Attributes") })
        XCTAssertLessThan(aura.weight, attrs.weight)
        // Every filter must keep the item itself.
        for f in s.filters { XCTAssertLessThanOrEqual(f.minValue(margin: 0.1), f.rolled, f.label) }
    }

    func testNegativeRollsStillIncludeTheItem() throws {
        let item = parse("""
        Uul-Netol's Vow
        Unset Amulet
        --------
        Item Level: 85
        --------
        -21(-30-30)% to Fire Resistance
        -29(-30-30)% to Cold Resistance
        +20(-23-23)% to Chaos Resistance
        """)
        let s = UniqueQueryBuilder(data: data).build(item)
        XCTAssertEqual(s.filters.count, 3, "\(s.filters.map(\.label))")
        for f in s.filters { XCTAssertLessThanOrEqual(f.minValue(margin: 0.1), f.rolled, f.label) }
    }

    func testCorruptionImplicitIsSearched() throws {
        let item = parse("""
        Amanamu's Gaze
        Ghastly Eye Jewel
        --------
        Item Level: 85
        --------
        Damage Penetrates 1% Fire Resistance
        --------
        +10(5-10) to all Attributes
        Minions have +6% to Damage over Time Multiplier per
        Ghastly Eye Jewel affecting you, up to a maximum of +30%
        --------
        Corrupted
        """)
        XCTAssertTrue(item.corrupted)
        let implicit = try XCTUnwrap(item.mods.first { $0.kind == .implicit }, "\(item.mods)")
        XCTAssertTrue(implicit.text.contains("Penetrates"))
        let s = UniqueQueryBuilder(data: data).build(item)
        let pen = try XCTUnwrap(s.filters.first { $0.label.contains("Penetrates") }, "\(s.filters.map(\.label))")
        XCTAssertTrue(pen.enabled)
        XCTAssertTrue(s.filters.first { $0.label.contains("all Attributes") }?.enabled ?? false)
    }

    func testNoRangesKeepsNinjaPrice() {
        let item = parse("""
        Kaom's Roots
        Titan Greaves
        --------
        Item Level: 85
        --------
        20% reduced Movement Speed
        Cannot be Stunned
        """)
        XCTAssertFalse(UniqueQueryBuilder(data: data).applies(to: item))
    }
}
