import XCTest
@testable import PoECore

/// An unidentified unique's tooltip shows only its base, in unique colour.
final class UnidentifiedUniqueTests: XCTestCase {
    let data = TestData.poe1Data

    func parse(_ text: String, header: TextColor = .unique) -> ParsedItem {
        var lines = TestData.lines(text)
        lines[0].color = header
        return TestData.poe1Parser.parse(lines)
    }

    func testSingleUniqueOnBaseIsPicked() {
        let item = parse("""
        Fugitive Ring
        --------
        Item Level: 85
        --------
        +2% to maximum Chaos Resistance
        Cannot roll Modifiers of Non-Chaos Damage Types
        --------
        Unidentified
        """)
        XCTAssertEqual(item.rarity, .unique)
        XCTAssertEqual(item.baseType, "Fugitive Ring")
        XCTAssertEqual(item.name, "The Sundered Will")
        XCTAssertTrue(item.unidentified)
    }

    func testSynapticRingIsTheWillOfEsh() {
        let item = parse("""
        Synaptic Ring
        --------
        Item Level: 85
        --------
        +2% to maximum Lightning Resistance
        Cannot roll Modifiers of Non-Lightning Damage Types
        --------
        Unidentified
        """)
        XCTAssertEqual(item.rarity, .unique)
        XCTAssertEqual(item.baseType, "Synaptic Ring")
        XCTAssertEqual(item.name, "The Will of Esh")
        XCTAssertTrue(item.unidentified)
    }

    func testSharedBaseLeavesNameForThePicker() {
        let item = parse("""
        Leather Belt
        --------
        Item Level: 84
        --------
        +32 to maximum Life
        --------
        Unidentified
        """)
        XCTAssertEqual(item.rarity, .unique)
        XCTAssertEqual(item.baseType, "Leather Belt")
        XCTAssertNil(item.name)
        XCTAssertTrue(item.unidentified)
        XCTAssertTrue(data.uniquesByBase["Leather Belt"]?.contains("Headhunter") ?? false)
    }

    func testIdentifiedUniqueStillReadsItsName() {
        let item = parse("""
        The Sundered Will
        Fugitive Ring
        --------
        Item Level: 85
        """)
        XCTAssertEqual(item.name, "The Sundered Will")
        XCTAssertFalse(item.unidentified)
    }

    func testMagicUnidentifiedBaseIsNotAUnique() {
        let item = parse("""
        Leather Belt
        --------
        Item Level: 84
        --------
        Unidentified
        """, header: .magic)
        XCTAssertNotEqual(item.rarity, .unique)
    }

    func testUniquesByBaseIsSortedAndUnique() {
        for (_, names) in data.uniquesByBase {
            XCTAssertEqual(names, Array(Set(names)).sorted())
        }
    }
}
