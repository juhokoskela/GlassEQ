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
        #expect(matches("cafe") == [evening])
        #expect(matches("HD.600").isEmpty)
        #expect(matches("") == names)
    }
}
