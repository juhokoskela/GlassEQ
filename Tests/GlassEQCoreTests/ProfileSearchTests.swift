import GlassEQCore
import Testing

@Suite
struct ProfileSearchTests {
    @Test
    func savedProfilesMatchModelNumbersAndLocalizedNamesInLibraryOrder() {
        let desk = "Sennheiser HD 600 at desk"
        let travel = "Denon AH-D600 for travel"
        let backup = "HD600 backup"
        let sony = "Sony WH-1000XM5 commute"
        let olderSony = "Sony WH-1000XM4 commute"
        let studio = "Sennheiser HD 650 at desk"
        let evening = "Studio café evening"
        let names = [desk, travel, backup, sony, olderSony, studio, evening]
        let profiles = names.map { EQProfile(name: $0, mode: .parametric, filters: []) }
        func matches(_ query: String) -> [String] {
            EQProfile.matching(query, in: profiles).map(\.name)
        }

        #expect(matches("HD600") == [desk, backup])
        #expect(matches("hd6") == [desk, backup, studio])
        #expect(matches("wh1000xm5") == [sony])
        #expect(matches("600") == [desk, travel, backup])
        #expect(matches("desk") == [desk, studio])
        #expect(matches(" \tdesk\n") == [desk, studio])
        #expect(matches("   ") == names)
        #expect(matches("cafe") == [evening])
        #expect(matches("HD.600").isEmpty)
        #expect(matches("") == names)
    }

    @Test
    func compactModelSearchKeepsWholeLettersAndWordStarts() {
        let examples = [
            ("HD601", "studio_HD-601", false),
            ("HD601", "studio·HD—601", true),
            ("В1", "Studio ᲀ-1", true),
            ("ᲀ1", "Studio В-1", true),
            ("室内12", "室内—12", true),
            ("café15", "Cafe\u{301} 15", true),
            ("ß15", "SS-15", true),
            ("ß15", "S S-15", false),
            ("SS15", "ß-15", false),
            ("K1K1", "AK1 K1 K1", true),
        ]
        for (query, name, expected) in examples {
            #expect(headphoneModelNumberMatcher(for: query, maximumUTF8Bytes: 120)?(name) == expected)
        }
    }

    @Test
    func longModelNumbersMatchAcrossMachineWordBoundaries() {
        for length in [63, 64, 65, 120, 511, 512] {
            let letters = String(repeating: "S", count: length - 3)
            let matcher = headphoneModelNumberMatcher(for: "HD" + letters + "7", maximumUTF8Bytes: 512)
            #expect(matcher?("Studio HD " + letters + "-7 Mk II") == true)
            #expect(matcher?("Studio UHD " + letters + "-7 Mk II") == false)
        }
    }
}
