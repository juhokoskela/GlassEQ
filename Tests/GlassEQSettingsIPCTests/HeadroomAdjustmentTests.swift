import GlassEQCore
import Testing
@testable import GlassEQSettingsUI

@Suite
struct HeadroomAdjustmentTests {
    @Test(arguments: [
        (-20.0, -10.5, Double?(-30.5)),
        (-119, -2, nil),
    ])
    func stereoRecommendationMaintainsBalanceWithinThePersistedRange(
        rightPreampDB: Double, recommendation: Double, expectedRight: Double?
    ) throws {
        let profile = EQProfile(
            name: "Stereo", mode: .parametric, channelMode: .stereo, filters: [], leftPreampDB: 0,
            rightPreampDB: rightPreampDB)
        let adjusted = profileApplyingRecommendedHeadroom(profile, recommendedPreampDB: recommendation)
        if let expectedRight {
            let result = try #require(adjusted)
            #expect(result.leftPreampDB == recommendation)
            #expect(result.rightPreampDB == expectedRight)
        } else {
            #expect(adjusted == nil)
        }
    }
}
