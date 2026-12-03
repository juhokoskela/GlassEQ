import GlassEQCore
import Testing

@Suite
struct ProfileImporterTests {
    @Test(arguments: [
        ("  cHaNnEl: R", ImportedEQTextFormat.autoEQ),
        ("Preamp: -8 dB", .autoEQ),
        ("GraphicEQ: 20 -2; 20000 0", .autoEQ),
        ("Filter: ON PK Fc 250 Hz Gain -3 dB Q 1", .autoEQ),
        ("Filter 1: ON LS Fc 100 Hz Gain 12 dB Q 0.7", .autoEQ),
        ("# Preamp: -8 dB\nFilter 1: ON HSQ Fc 2000 Hz Gain 3 dB Q 0.7", .rew),
        ("Filter Settings file\nNotes: Measurement channels\nChannel: Right\nEqualiser: Generic", .rew),
        ("Preamp: -8 dB\r\nEqualiser: Generic", .rew),
        ("# Room EQ Wizard V5.40\nFilter 1: ON LS Fc 100 Hz Gain 12 dB Q 0.7", .rew),
        ("# Filter Settings file\nFilter 1: ON Unknown Fc 100 Hz", .rew),
    ])
    func detectsFilterSyntaxWhenACommentMentionsREW(directives: String, expected: ImportedEQTextFormat) {
        let text = "# Measurements from Room EQ Wizard\n" + directives
        #expect(ImportedEQTextDetector.format(for: text) == expected)
    }

    @Test
    func ignoresAnInlineMeasurementCreditWhenDetectingTheFormat() {
        let text = "Filter 1: ON PK Fc 250 Hz Gain -3 dB Q 1 # Measured in Room EQ Wizard"
        #expect(ImportedEQTextDetector.format(for: text) == .autoEQ)
    }

    @Test
    func mixedFilterSyntaxCannotDropChannelSelectionAndPreamp() {
        let text = "Preamp: -8 dB\nChannel: R\nFilter 1: ON HSQ Fc 2000 Hz Gain 3 dB Q 0.7"
        #expect(ImportedEQTextDetector.format(for: text) == .autoEQ)
        #expect(throws: ProfileImportError.unsupportedEqualizerAPOFilter(line: 3, kind: "HSQ")) {
            try EQProfileTextImporter.importAutoEQ(text)
        }
    }

    @Test
    func importsEqualizerAPOText() throws {
        let text = """
            Preamp: -5.4 dB
            Filter 1: ON PK Fc 105 Hz Gain -2.1 dB Q 1.41
            Filter 2: ON LS Fc 80 Hz Gain 3.0 dB Q 0.70
            """

        let profile = try EQProfileTextImporter.importAutoEQ(text)

        #expect(profile.preampDB == -5.4)
        #expect(profile.filters.count == 2)
        #expect(profile.filters[0].kind == .peak)
        #expect(profile.filters[0].frequency == 105)
        #expect(profile.filters[0].gainDB == -2.1)
        #expect(profile.filters[1].kind == .lowShelf)
    }

    // Responses from the Equalizer APO filter factory and biquad at 48 kHz.
    @Test(arguments: [
        ("LS Fc 100 Hz Gain 12 dB Q 0.70710678118", 100.0, 9.25553265),
        ("HS Fc 3000 Hz Gain -12 dB Q 1", 3_000, -9.45201686),
        ("LSC Fc 100 Hz Gain 12 dB Q 0.70710678118", 100, 6),
        ("HSC Fc 3000 Hz Gain -12 dB Q 1", 3_000, -6),
        ("LS Fc 300 Hz Gain 5 dB", 150, 4.57918141),
        ("LSC Fc 300 Hz Gain 5 dB", 150, 4.57918141),
        ("HS Fc 3000 Hz Gain -12 dB", 1_500, -1.17449376),
        ("HSC Fc 3000 Hz Gain -12 dB", 1_500, -1.17449376),
    ])
    func importsEqualizerAPOShelfResponse(directive: String, frequency: Double, expectedDB: Double) throws {
        let profile = try EQProfileTextImporter.importAutoEQ("Filter: ON \(directive)")
        let filter = try #require(profile.filters.first)
        let response = FrequencyResponse.magnitudeDB(
            for: BiquadCoefficients.make(filter: filter, sampleRate: 48_000),
            frequency: frequency, sampleRate: 48_000)
        #expect(abs(response - expectedDB) < 0.00001)
    }

    @Test
    func enforcesLimitsOnConvertedEqualizerAPOShelves() {
        var limits = ProfileImportLimits.default
        limits.qRange = 0.7...2
        #expect(throws: ProfileImportError.self) {
            try EQProfileTextImporter.importAutoEQ("Filter: ON LSC Fc 100 Hz Gain 12 dB", limits: limits)
        }
        #expect(throws: ProfileImportError.self) {
            try EQProfileTextImporter.importAutoEQ("Filter: ON LS Fc 20000 Hz Gain 24 dB Q 0.7")
        }
        #expect(throws: ProfileImportError.self) {
            try EQProfileTextImporter.importAutoEQ("Filter: ON HS Fc 1 Hz Gain 24 dB Q 0.7")
        }
    }

    @Test
    func importsEqualizerAPOGraphicEQAsMagnitudeCurve() throws {
        let text = """
            Preamp: -6.2 dB
            GraphicEQ: 20 -0.2; 100 3.5; 1000 -2.1; 20000 0.4
            """

        let profile = try EQProfileTextImporter.importAutoEQ(text)

        #expect(profile.mode == .convolution)
        #expect(profile.preampDB == -6.2)
        #expect(profile.filters.isEmpty)
        let curve = try requireCurve(profile.convolution)
        #expect(curve.synthesisVersion == MinimumPhaseFIRCompiler.synthesisVersion)
        #expect(curve.points.map(\.frequency) == [20, 100, 1_000, 20_000])
        #expect(curve.points.map(\.gainDB) == [-0.2, 3.5, -2.1, 0.4])
    }

    @Test
    func importsUnsortedGraphicEQPointsInFrequencyOrder() throws {
        let profile = try EQProfileTextImporter.importAutoEQ(
            "GraphicEQ: 1000 -2; 20 1; 20000 0"
        )

        #expect(try requireCurve(profile.convolution).points.map(\.frequency) == [20, 1_000, 20_000])
    }

    @Test(arguments: [
        ("GraphicEQ: 20 0; 100 1; 100 -1", ProfileImportError.duplicateMagnitudeFrequency(line: 1, frequency: 100)),
        (
            "Preamp: -4 dB\nGraphicEQ: 20 0; 1000 3; 20000 0\nFilter 1: ON PK Fc 1000 Hz Gain -2 dB Q 1",
            .mixedEqualizerAPOFormats(graphicEQLine: 2, filterLine: 3)
        ),
        (
            "Filter 1: ON PK Fc 2000 Hz Gain 3 dB Q 1\nFilter 2: ON BP Fc 1000 Hz Gain 6 dB Q 1",
            .unsupportedEqualizerAPOFilter(line: 2, kind: "BP")
        ),
        ("Filter 1: ON PK Fc 2000 Hz Gain 3 dB Q 1\nFilter 2: ON", .unsupportedEqualizerAPOFilter(line: 2, kind: nil)),
        (
            "Filter 1: ON PK Fc 1000 Hz Gain 6 dB BW Oct 1",
            .unsupportedFilterParameters(line: 1, format: "EqualizerAPO", parameters: "BW Oct")
        ),
        (
            "Channel: C\nFilter 1: ON PK Fc 1000 Hz Gain 2 dB Q 1",
            .unsupportedEqualizerAPOChannel(line: 1, selectors: "C")
        ),
        (
            "GraphicEQ: 20 0; 20000 0\nChannel: L\nGraphicEQ: 20 1; 20000 1",
            .multipleEqualizerAPOGraphicEQ(line: 3, channel: "left")
        ),
        ("Filter 1: ON PK 45.0 Hz Gain -4.5 dB Q 3.20", .missingNumber(line: 1, field: "frequency")),
        ("Filter: ON PK Fc 1.2,345 Hz Gain 3 dB Q 1", .invalidNumber(line: 1, field: "frequency", value: "1.2,345")),
        ("Filter: ON PK Fc 1.2.345 Hz Gain 3 dB Q 1", .invalidNumber(line: 1, field: "frequency", value: "1.2.345")),
    ])
    func rejectsInvalidEqualizerAPODirectives(text: String, expected: ProfileImportError) {
        #expect(throws: expected) { try EQProfileTextImporter.importAutoEQ(text) }
    }

    @Test
    func importsChannelGraphicEQWithCommentsAndPreamps() throws {
        let text = """
            # Filter 1: this comment is not an active filter
            Preamp: -4 dB
            Channel: L
            Preamp: -5 dB
            GraphicEQ: 20 0; 20000 -1
            Channel: R
            GraphicEQ: 20 -2; 20000 1
            """

        let profile = try EQProfileTextImporter.importAutoEQ(text)

        #expect(profile.channelMode == .stereo)
        #expect(profile.preampDB == -4)
        #expect(profile.leftPreampDB == -9)
        #expect(profile.rightPreampDB == -4)
        _ = try requireCurve(profile.leftConvolution)
        _ = try requireCurve(profile.rightConvolution)
    }

    @Test(arguments: [("", 0), (" 100 1", 1)])
    func rejectsInsufficientGraphicEQOnOneStereoChannelAtItsDeclaration(points: String, count: Int) {
        let text = """
            Channel: L
            GraphicEQ: 100 1; 200 2
            Channel: R
            GraphicEQ:\(points)
            """

        #expect(
            throws: ProfileImportError.insufficientMagnitudePoints(
                line: 4,
                count: count,
                minimum: 2
            )
        ) {
            _ = try EQProfileTextImporter.importAutoEQ(text)
        }
    }

    @Test
    func importsGraphicEQWithDisabledParametricFilter() throws {
        let text = """
            GraphicEQ: 20 0; 1000 3; 20000 0
            Filter 1: OFF PK Fc 1000 Hz Gain -2 dB Q 1
            """

        let profile = try EQProfileTextImporter.importAutoEQ(text)

        #expect(profile.mode == .convolution)
        let curve = try requireCurve(profile.convolution)
        #expect(curve.points.map(\.frequency) == [20, 1_000, 20_000])
        #expect(curve.points.map(\.gainDB) == [0, 3, 0])
    }

    private func requireCurve(
        _ source: EQConvolutionSource?, sourceLocation: SourceLocation = #_sourceLocation
    ) throws -> MagnitudeCurveSource {
        let curve: MagnitudeCurveSource? = if case .magnitudeCurve(let value) = source { value } else { nil }
        return try #require(curve, sourceLocation: sourceLocation)
    }

    @Test
    func graphicEQExportRoundTripsStereoCurvesAndPreamps() throws {
        let left = EQConvolutionSource.magnitudeCurve(
            MagnitudeCurveSource(points: [
                EQMagnitudePoint(frequency: 20, gainDB: 2),
                EQMagnitudePoint(frequency: 1_000.000_01, gainDB: 1.234_567_891),
                EQMagnitudePoint(frequency: 1_000.000_02, gainDB: -1e-8),
                EQMagnitudePoint(frequency: 20_000, gainDB: -1),
            ]))
        let right = EQConvolutionSource.magnitudeCurve(
            MagnitudeCurveSource(points: [
                EQMagnitudePoint(frequency: 20, gainDB: -3),
                EQMagnitudePoint(frequency: 20_000, gainDB: 1.5),
            ]))
        let profile = EQProfile(
            name: "Stereo Curve",
            mode: .convolution,
            channelMode: .stereo,
            preampDB: -4,
            filters: [],
            leftPreampDB: -5,
            leftFilters: [],
            rightPreampDB: -6,
            rightFilters: [],
            leftConvolution: left,
            rightConvolution: right
        )

        let exported = try EQProfileTextExporter.exportEqualizerAPO(profile)
        let imported = try EQProfileTextImporter.importAutoEQ(exported)

        #expect(imported.mode == .convolution)
        #expect(imported.channelMode == .stereo)
        #expect(imported.preampDB == 0)
        #expect(imported.leftPreampDB == -5)
        #expect(imported.rightPreampDB == -6)
        let importedLeft = try requireCurve(imported.leftConvolution)
        let importedRight = try requireCurve(imported.rightConvolution)
        let expectedLeft = try requireCurve(left)
        let expectedRight = try requireCurve(right)
        #expect(importedLeft.points.map(\.frequency) == expectedLeft.points.map(\.frequency))
        #expect(importedLeft.points.map(\.gainDB) == expectedLeft.points.map(\.gainDB))
        #expect(importedRight.points.map(\.frequency) == expectedRight.points.map(\.frequency))
        #expect(importedRight.points.map(\.gainDB) == expectedRight.points.map(\.gainDB))
    }

    @Test
    func ignoresDisabledEqualizerAPOFilters() throws {
        let text = """
            Filter 1: OFF BP Fc 1000 Hz Gain 6 dB Q 1
            Filter 2: OFF
            Filter 3: ON PK Fc 2000 Hz Gain 3 dB Q 1
            """

        let profile = try EQProfileTextImporter.importAutoEQ(text)

        #expect(profile.filters.count == 1)
        #expect(profile.filters[0].frequency == 2_000)
    }

    @Test
    func rejectsImpulseResponseEqualizerAPOExport() throws {
        let profile = EQProfile(
            name: "Imported IR",
            mode: .convolution,
            filters: [],
            convolution: .impulseResponse(
                ImpulseResponseSource(
                    sampleRate: 48_000,
                    samples: [1, 0]
                ))
        )

        #expect(throws: EQProfileTextExportError.impulseResponseUnsupported) {
            _ = try EQProfileTextExporter.exportEqualizerAPO(profile)
        }
    }

    @Test
    func importsEqualizerAPOChannelSectionsAsStereoProfile() throws {
        let text = """
            Preamp: -5.96 dB

            Channel: L
            Filter 1:  ON  PK  Fc 37 Hz  Gain 6 dB  Q 1
            Filter 2:  ON  PK  Fc 47 Hz  Gain -16.7 dB  Q 5

            Channel: R
            Filter 1:  ON  PK  Fc 61 Hz  Gain 2.7 dB  Q 7.5
            Filter 2:  ON  PK  Fc 67 Hz  Gain -6.8 dB  Q 5
            """

        let profile = try EQProfileTextImporter.importAutoEQ(text)

        #expect(profile.channelMode == EQChannelMode.stereo)
        #expect(profile.preampDB == -5.96)
        #expect(profile.leftPreampDB == -5.96)
        #expect(profile.rightPreampDB == -5.96)
        #expect(profile.filters.isEmpty)
        #expect(profile.leftFilters.count == 2)
        #expect(profile.rightFilters.count == 2)
        #expect(profile.leftFilters[0].frequency == 37)
        #expect(profile.leftFilters[1].gainDB == -16.7)
        #expect(profile.rightFilters[0].frequency == 61)
        #expect(profile.rightFilters[1].q == 5)
    }

    @Test
    func importsEqualizerAPOChannelPreampsWithoutFiltersAsStereoProfile() throws {
        let text = """
            Preamp: -1 dB

            Channel: L
            Preamp: -3 dB

            Channel: R
            Preamp: -4 dB
            """

        let profile = try EQProfileTextImporter.importAutoEQ(text)

        #expect(profile.channelMode == .stereo)
        #expect(profile.preampDB == -1)
        #expect(profile.leftPreampDB == -4)
        #expect(profile.rightPreampDB == -5)
        #expect(profile.filters.isEmpty)
        #expect(profile.leftFilters.isEmpty)
        #expect(profile.rightFilters.isEmpty)
    }

    @Test
    func importsEqualizerAPOChannelPreampsWithLinkedFiltersAsStereoFallback() throws {
        let text = """
            Preamp: -1 dB
            Filter 1: ON PK Fc 1000 Hz Gain 2 dB Q 1

            Channel: L
            Preamp: -3 dB

            Channel: R
            Preamp: -4 dB
            """

        let profile = try EQProfileTextImporter.importAutoEQ(text)

        #expect(profile.channelMode == .stereo)
        #expect(profile.preampDB == -1)
        #expect(profile.leftPreampDB == -4)
        #expect(profile.rightPreampDB == -5)
        #expect(profile.filters.count == 1)
        #expect(profile.leftFilters == profile.filters)
        #expect(profile.rightFilters == profile.filters)
    }

    @Test
    func accumulatesGlobalEqualizerAPOCommandsIntoSelectedChannels() throws {
        let text = """
            Preamp: -6 dB
            Filter 1: ON PK Fc 100 Hz Gain 2 dB Q 1
            Channel: L
            Preamp: -5 dB
            Filter 2: ON PK Fc 200 Hz Gain 3 dB Q 2
            """

        let profile = try EQProfileTextImporter.importAutoEQ(text)

        #expect(profile.channelMode == .stereo)
        #expect(profile.preampDB == -6)
        #expect(profile.leftPreampDB == -11)
        #expect(profile.rightPreampDB == -6)
        #expect(profile.filters.map(\.frequency) == [100])
        #expect(profile.leftFilters.map(\.frequency) == [100, 200])
        #expect(profile.rightFilters.map(\.frequency) == [100])
    }

    @Test(arguments: ["L R", "1 2"])
    func importsLeftAndRightSelectorsWithoutChangingFallback(_ selectors: String) throws {
        let profile = try EQProfileTextImporter.importAutoEQ(
            """
            Channel: \(selectors)
            Preamp: -3 dB
            Filter 1: ON PK Fc 100 Hz Gain 2 dB Q 1
            """)

        #expect(profile.channelMode == .stereo)
        #expect(profile.preampDB == 0)
        #expect(profile.leftPreampDB == -3)
        #expect(profile.rightPreampDB == -3)
        #expect(profile.filters.isEmpty)
        #expect(profile.leftFilters.map(\.frequency) == [100])
        #expect(profile.rightFilters.map(\.frequency) == [100])
    }

    @Test
    func importsAllChannelSelectorAsLinkedFallback() throws {
        let profile = try EQProfileTextImporter.importAutoEQ(
            """
            Channel: all
            Filter 1: ON PK Fc 100 Hz Gain 2 dB Q 1
            """)

        #expect(profile.channelMode == .linked)
        #expect(profile.filters.map(\.frequency) == [100])
    }

    @Test
    func importsOneSidedGraphicEQWithIdentityOnTheOtherChannel() throws {
        let profile = try EQProfileTextImporter.importAutoEQ(
            """
            Channel: L
            GraphicEQ: 20 2; 20000 -1
            """)

        #expect(profile.channelMode == .stereo)
        #expect(profile.convolution == nil)
        guard case .magnitudeCurve(let left) = profile.leftConvolution,
            case .magnitudeCurve(let right) = profile.rightConvolution
        else {
            Issue.record("Expected stereo magnitude curves")
            return
        }
        #expect(left.points.map(\.gainDB) == [2, -1])
        #expect(right.points.map(\.gainDB) == [0, 0])
    }

    @Test
    func stereoParametricExportPreservesEffectiveChannelSettings() throws {
        let left = EQFilter(kind: .peak, frequency: 31.25, gainDB: 3.125, q: 0.707_106_78)
        let right = EQFilter(kind: .peak, frequency: 200, gainDB: -3, q: 2)
        let profile = EQProfile(
            name: "Stereo Parametric",
            mode: .parametric,
            channelMode: .stereo,
            preampDB: -4,
            filters: [],
            leftPreampDB: -5.125,
            leftFilters: [left],
            rightPreampDB: -6,
            rightFilters: [right]
        )

        let exported = try EQProfileTextExporter.exportEqualizerAPO(profile)
        let imported = try EQProfileTextImporter.importAutoEQ(exported)

        #expect(imported.preampDB == 0)
        #expect(imported.channelMode == .stereo)
        #expect(imported.leftPreampDB == profile.leftPreampDB)
        #expect(imported.rightPreampDB == -6)
        #expect(imported.leftFilters.map(\.frequency) == [left.frequency])
        #expect(imported.leftFilters.map(\.gainDB) == [left.gainDB])
        #expect(imported.leftFilters.map(\.q) == [left.q])
        #expect(imported.rightFilters.map(\.frequency) == [right.frequency])
        #expect(imported.rightFilters.map(\.gainDB) == [right.gainDB])
    }

    @Test(arguments: [EQChannelMode.linked, .stereo])
    func flatParametricExportRoundTrips(channelMode: EQChannelMode) throws {
        var flat = EQProfile.flatParametric
        flat.channelMode = channelMode
        let exported = try EQProfileTextExporter.exportEqualizerAPO(flat)
        let imported = try EQProfileTextImporter.importAutoEQ(exported)

        #expect(imported.mode == .parametric)
        #expect(imported.channelMode == channelMode)
        #expect(imported.leftPreampDB == 0)
        #expect(imported.rightPreampDB == 0)
        #expect(imported.leftFilters.isEmpty)
        #expect(imported.rightFilters.isEmpty)
    }

    @Test
    func exportsShelfCentersWithUnambiguousEqualizerAPOFrequencies() throws {
        let filters = [
            EQFilter(kind: .lowShelf, frequency: 123.456, gainDB: 12),
            EQFilter(kind: .highShelf, frequency: 1_234.56, gainDB: -6),
        ]
        let profile = EQProfile(name: "Shelves", mode: .parametric, filters: filters)
        let text = try EQProfileTextExporter.exportEqualizerAPO(profile)

        #expect(text.contains("ON LSC Fc 123.4560 Hz"))
        #expect(text.contains("ON HSC Fc 1234.56 Hz"))
        #expect(try EQProfileTextImporter.importAutoEQ(text).filters.map(\.frequency) == filters.map(\.frequency))
    }

    @Test(
        arguments: [
            ("1.000 Hz", 1_000.0), ("1.001 Hz", 1_001), ("1,003 Hz", 1_003), ("8.001 Hz", 8_001),
            ("1,250 Hz", 1_250), ("12.345 Hz", 12_345), ("1\u{00A0}000Hz", 1_000), ("1\u{00A0}000\u{00A0}Hz", 1_000),
            ("1\u{00A0}234,5 Hz", 1_234.5), ("1.0000 Hz", 1), ("12,3450 Hz", 12.345), ("1.250e1 Hz", 12.5),
            ("1.250E1 Hz", 12.5), ("1.2e3 Hz", 1_200), ("1,2E3 Hz", 1_200),
        ], ["Fc", "Fc:"])
    func importsEqualizerAPOFrequencyNotation(_ notation: (String, Double), label: String) throws {
        let (written, expected) = notation
        let text = "Filter 1: ON PK \(label) \(written) Gain -1.125 dB Q 1.375"
        let profile = try EQProfileTextImporter.importAutoEQ(text)
        let filter = try #require(profile.filters.first)
        #expect(filter.frequency == expected)
        #expect(filter.gainDB == -1.125)
        #expect(filter.q == 1.375)
        let copy = try EQProfileTextExporter.exportEqualizerAPO(profile)
        if expected.rounded() == expected {
            #expect(copy.contains("Fc \(expected) Hz"))
        }
        #expect(try EQProfileTextImporter.importAutoEQ(copy).filters.first?.frequency == expected)
    }

    @Test
    func frequencyGroupingIsLimitedToEqualizerAPOFilterFrequencies() throws {
        let text = "Filter 1: ON PK Fc 25.000 Hz Gain 3 dB Q 1"
        #expect(
            throws: ProfileImportError.valueOutOfRange(line: 1, field: "frequency", value: 25_000, range: 1...24_000)
        ) {
            try EQProfileTextImporter.importAutoEQ(text)
        }
        #expect(try EQProfileTextImporter.importREW(text).filters.first?.frequency == 25)
        let graphic = try EQProfileTextImporter.importAutoEQ("GraphicEQ: 1.125 3.125; 20 0")
        #expect(try requireCurve(graphic.convolution).points.first?.frequency == 1.125)
    }

    @Test
    func importsPreampsThatCancelOut() throws {
        let profile = try EQProfileTextImporter.importAutoEQ("Preamp: -5 dB\nPreamp: 5 dB")
        #expect(profile.channelMode == .linked)
        #expect(profile.preampDB == 0)
    }

    @Test(arguments: ["", "# A comment\nUnknown: 0", "Channel: L\nFilter 1: OFF PK Fc 100 Hz Gain 2 dB Q 1"])
    func rejectsEqualizerAPOWithoutActiveSettings(text: String) {
        #expect(throws: ProfileImportError.noSupportedFilters) { try EQProfileTextImporter.importAutoEQ(text) }
    }

    @Test
    func importsREWText() throws {
        let text = """
            Filter 1: ON PK Fc 45.0 Hz Gain -4.5 dB Q 3.20
            Filter 2: ON PK Fc 120.0 Hz Gain 2.0 dB Q 1.10
            """

        let profile = try EQProfileTextImporter.importREW(text)

        #expect(profile.filters.count == 2)
        #expect(profile.filters[0].frequency == 45)
        #expect(profile.filters[0].gainDB == -4.5)
        #expect(profile.filters[0].q == 3.2)
    }

    @Test
    func ignoresDisabledREWFilters() throws {
        let text = """
            Filter 1: OFF BP Fc 1000 Hz Gain 6 dB Q 1
            Filter 2: None
            Filter 3: ON PK Fc 2000 Hz Gain 3 dB Q 1
            """

        let profile = try EQProfileTextImporter.importREW(text)

        #expect(profile.filters.count == 1)
        #expect(profile.filters[0].frequency == 2_000)
    }

    @Test(arguments: [
        (
            "Filter 1: ON PK Fc 2000 Hz Gain 3 dB Q 1\nFilter 2: ON NO Fc 1000 Hz Gain 6 dB Q 1",
            ProfileImportError.unsupportedREWFilter(line: 2, kind: "NO")
        ),
        ("Filter 1: ON", .unsupportedREWFilter(line: 1, kind: nil)),
        (
            "Filter 1: ON PK Fc 1000 Hz Gain 6 dB BW Oct 1",
            .unsupportedFilterParameters(line: 1, format: "REW", parameters: "BW Oct")
        ),
        (
            "Filter 1: ON LSC 10.8 dB Fc 100 Hz Gain 6 dB",
            .unsupportedFilterParameters(line: 1, format: "REW", parameters: "10.8 dB")
        ),
        ("Filter 1: ON PK Fc 0x1p10 Hz Gain 0 dB Q 1", .invalidNumber(line: 1, field: "frequency", value: "0x1p10")),
        ("Filter 1: ON PK 45.0 Gain -4.5 dB Q 3.20", .missingNumber(line: 1, field: "frequency")),
        ("Filter 1: ON PK Fc nope Hz Gain 0 dB Q 1", .invalidNumber(line: 1, field: "frequency", value: "nope")),
    ])
    func rejectsInvalidREWDirectives(text: String, expected: ProfileImportError) {
        #expect(throws: expected) { try EQProfileTextImporter.importREW(text) }
    }

    @Test
    func importsREWTextWithUncommentedFilterSettingsHeader() throws {
        let text = """
            Filter Settings file

            Room EQ V5.31.3
            Equaliser: Generic
            Filter 1: ON PK Fc 45.0 Hz Gain -4.5 dB Q 3.20
            """

        let profile = try EQProfileTextImporter.importREW(text)

        #expect(profile.filters.count == 1)
        #expect(profile.filters[0].frequency == 45)
    }

    @Test
    func importsREWFilterKindsAndDecimalCommas() throws {
        let text = """
            Filter 1: ON LS Fc 80,5 Hz Gain 3,5 dB Q 0,70
            Filter 2: ON HS Fc 12000 Hz Gain -2 dB Q 0.80
            Filter 3: ON HP Fc 30 Hz Gain 0 dB Q 0.707
            Filter 4: ON LP Fc 18000 Hz Gain 0 dB Q 0.707
            """

        let profile = try EQProfileTextImporter.importREW(text)

        #expect(profile.filters.map(\.kind) == [.lowShelf, .highShelf, .highPass, .lowPass])
        #expect(profile.filters[0].frequency == 80.5)
        #expect(profile.filters[0].gainDB == 3.5)
        #expect(profile.filters[0].q == 0.7)
    }

    @Test(arguments: [
        ("LSQ", 12.0, 0.43, 48_000.0, 8.89923131, 2.06941448),
        ("HSQ", -12.0, 1.35, 96_000.0, 2.00968882, -13.25074828),
    ])
    func importsREWAdjustableShelves(
        kind: String, gain: Double, q: Double, sampleRate: Double, at500Hz: Double, at2700Hz: Double
    ) throws {
        let text = """
            Filter Settings file
            Equaliser: Generic
            Filter  1: ON  \(kind)      Fc  1000 Hz  Gain  \(gain) dB Q  \(q)
            """
        let profile = try EQProfileTextImporter.importREW(text)
        // Off-center gains come from REW V5.40 beta 154's filter impulse responses.
        for (frequency, expected) in [(500.0, at500Hz), (1_000.0, gain / 2), (2_700.0, at2700Hz)] {
            let actual = FrequencyResponse.magnitudeDB(
                for: profile.filters, preampDB: 0, frequency: frequency, sampleRate: sampleRate)
            #expect(abs(actual - expected) < 0.00001)
        }
    }

    @Test(arguments: ["LSQ", "HSQ"])
    func adjustableShelfRequiresREWAndExplicitQ(kind: String) {
        let line = "Filter 1: ON \(kind) Fc 100 Hz Gain 6 dB"
        #expect(throws: ProfileImportError.missingNumber(line: 1, field: "Q")) {
            try EQProfileTextImporter.importREW(line)
        }
        #expect(throws: ProfileImportError.unsupportedEqualizerAPOFilter(line: 1, kind: kind)) {
            try EQProfileTextImporter.importAutoEQ(line + " Q 0.8")
        }
    }

    @Test
    func importsREWMissingQAsDefaultInsteadOfLastNumericToken() throws {
        let profile = try EQProfileTextImporter.importREW("Filter 1: ON PK Fc 45.0 Hz Gain -4.5 dB")

        #expect(profile.filters.count == 1)
        #expect(profile.filters[0].q == 0.707_106_781_18)
    }

    @Test(arguments: [EQMode.graphic10, .graphic31])
    func importsGraphicProfileRoundTripAsGraphicMode(mode: EQMode) throws {
        let original: EQProfile = mode == .graphic10 ? .flatGraphic10 : .flatGraphic31
        let exported = try EQProfileTextExporter.exportEqualizerAPO(original)

        let profile = try EQProfileTextImporter.importAutoEQ(exported)

        #expect(profile.mode == original.mode)
        #expect(profile.filters.map(\.frequency) == original.filters.map(\.frequency))
        #expect(profile.filters.map(\.q) == original.filters.map(\.q))
    }

    @Test
    func importsGraphicBandFrequenciesWithNonGraphicQAsParametric() throws {
        let text = GraphicEQBands.tenBand.enumerated().map { index, frequency in
            "Filter \(index + 1): ON PK Fc \(frequency) Hz Gain 0 dB Q 1.00"
        }.joined(separator: "\n")

        let profile = try EQProfileTextImporter.importAutoEQ(text)

        #expect(profile.mode == .parametric)
        #expect(profile.filters.map(\.frequency) == GraphicEQBands.tenBand)
    }

    @Test
    func importsStereoGraphicProfileAndPersistsWithEmptyLinkedFilters() throws {
        let stereoGraphic = EQProfile(
            name: "Stereo Graphic",
            mode: .graphic10,
            channelMode: .stereo,
            filters: [],
            leftFilters: EQProfile.flatGraphic10.filters,
            rightFilters: EQProfile.flatGraphic10.filters
        )
        let exported = try EQProfileTextExporter.exportEqualizerAPO(stereoGraphic)

        let profile = try EQProfileTextImporter.importAutoEQ(exported)
        let store = ProfileStore(profiles: [profile], fallbackProfileID: profile.id)
        let decoded = try ProfilePersistence.decode(ProfilePersistence.encode(store))

        #expect(profile.mode == .graphic10)
        #expect(profile.channelMode == .stereo)
        #expect(profile.filters.isEmpty)
        #expect(profile.leftFilters.count == GraphicEQBands.tenBand.count)
        #expect(profile.rightFilters.count == GraphicEQBands.tenBand.count)
        #expect(decoded.profiles == [profile])
    }

    @Test(arguments: ["45.0 Hz", "F 45.0 Hz"])
    func importsREWFrequencyWithOptionalFLabel(frequency: String) throws {
        let profile = try EQProfileTextImporter.importREW("Filter 1: ON PK \(frequency) Gain -4.5 dB Q 3.20")

        #expect(profile.filters.count == 1)
        #expect(profile.filters[0].frequency == 45)
    }

    @Test
    func rejectsInputOverUTF8ByteLimit() throws {
        var limits = ProfileImportLimits.default
        limits.maxUTF8Bytes = 8

        let expected = ProfileImportError.inputTooLarge(byteCount: 39, maximum: 8)
        let actual = #expect(throws: expected) {
            try EQProfileTextImporter.importAutoEQ("Filter 1: ON PK Fc 100 Hz Gain 0 dB Q 1", limits: limits)
        }
        #expect(actual?.errorDescription?.contains("UTF-8 bytes") == true)
    }

    @Test
    func rejectsInputOverLineLimit() throws {
        var limits = ProfileImportLimits.default
        limits.maxLineCount = 2

        #expect(throws: ProfileImportError.tooManyLines(lineCount: 3, maximum: 2)) {
            try EQProfileTextImporter.importAutoEQ("one\ntwo\nthree", limits: limits)
        }
    }

    @Test
    func rejectsAutoEQNumericFieldsOutsideLimitsWithLineNumber() throws {
        let text = """
            Preamp: -3 dB
            Filter 1: ON PK Fc 25000 Hz Gain 0 dB Q 1
            """

        let expected = ProfileImportError.valueOutOfRange(line: 2, field: "frequency", value: 25_000, range: 1...24_000)
        let actual = #expect(throws: expected) { try EQProfileTextImporter.importAutoEQ(text) }
        #expect(actual?.errorDescription?.contains("Line 2") == true)
    }

    @Test
    func enforcesPerChannelFilterLimit() throws {
        var limits = ProfileImportLimits.default
        limits.maxFiltersPerChannel = 1
        let text = """
            Filter 1: ON PK Fc 100 Hz Gain 0 dB Q 1
            Filter 2: ON PK Fc 200 Hz Gain 0 dB Q 1
            """

        #expect(throws: ProfileImportError.tooManyFilters(line: 2, channel: "linked", count: 2, maximum: 1)) {
            try EQProfileTextImporter.importAutoEQ(text, limits: limits)
        }
    }

    @Test
    func enforcesTotalFilterLimitAcrossStereoChannels() throws {
        var limits = ProfileImportLimits.default
        limits.maxFiltersPerChannel = 4
        limits.maxTotalFilters = 2
        let text = """
            Channel: L
            Filter 1: ON PK Fc 100 Hz Gain 0 dB Q 1
            Filter 2: ON PK Fc 200 Hz Gain 0 dB Q 1
            Channel: R
            Filter 1: ON PK Fc 300 Hz Gain 0 dB Q 1
            """

        #expect(throws: ProfileImportError.tooManyTotalFilters(line: 5, count: 3, maximum: 2)) {
            try EQProfileTextImporter.importAutoEQ(text, limits: limits)
        }
    }
}
