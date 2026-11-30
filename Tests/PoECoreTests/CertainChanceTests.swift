import XCTest
@testable import PoECore

/// "#% chance to X" mods at 100% are shown in game as plain "X".
final class CertainChanceTests: XCTestCase {
    let data = TestData.poe1Data

    func testTriggerCraft() {
        for line in ["Trigger a Socketed Spell on Using a Skill, with a 8 second Cooldown",
                     "Trigger a Socketed Spell on Using a Skill, with a 8 second Cooldown\nSpells Triggered this way have 150% more Cost",
                     "Trigger a Sockoted Spell on Usinq a Skill, with a 8 second Cooldown"] {
            let match = data.matchStat(line)
            XCTAssertEqual(Set((match?.stats ?? []).map(\.hash)), ["stat_3079007202"], line)
            XCTAssertEqual(match?.values, [100], line)
        }
    }

    /// Another cooldown is a different stat with the same wording.
    func testOtherCooldown() {
        let match = data.matchStat("Trigger a Socketed Spell on Using a Skill, with a 4 second Cooldown")
        XCTAssertEqual(Set((match?.stats ?? []).map(\.hash)), ["stat_1582781759"])
    }

    func testWandSearch() {
        for (color, id) in [(TextColor.enchant, "crafted.stat_3079007202"), (.magic, "explicit.stat_3079007202")] {
            var lines = TestData.lines("""
            Dire Charm
            Convoking Wand
            --------
            Minions deal 28% increased Damage
            Trigger a Socketed Spell on Using a Skill, with a 8 second Cooldown
            Spells Triggered this way have 150% more Cost
            """, color: .magic)
            lines[0].color = .rare; lines[1].color = .rare
            lines[4].color = color; lines[5].color = color
            let search = RareQueryBuilder(data: data).build(TestData.poe1Parser.parse(lines))
            XCTAssertEqual(search.filters.first { $0.target == .stat(id) }?.rolled, 100)
        }
    }
}
