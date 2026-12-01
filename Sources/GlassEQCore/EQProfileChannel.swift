package enum EQProfileChannel: String, CaseIterable, Sendable {
    case linked
    case left
    case right
}

package struct EQChannelSettings: Equatable, Sendable {
    package var preampDB: Double
    package var filters: [EQFilter]
    package var convolution: EQConvolutionSource?
}

package extension EQProfile {
    subscript(channel channel: EQProfileChannel) -> EQChannelSettings {
        get {
            switch channel {
            case .linked:
                EQChannelSettings(preampDB: preampDB, filters: filters, convolution: convolution)
            case .left:
                EQChannelSettings(preampDB: leftPreampDB, filters: leftFilters, convolution: leftConvolution)
            case .right:
                EQChannelSettings(preampDB: rightPreampDB, filters: rightFilters, convolution: rightConvolution)
            }
        }
        set {
            switch channel {
            case .linked:
                preampDB = newValue.preampDB
                filters = newValue.filters
                convolution = newValue.convolution
            case .left:
                leftPreampDB = newValue.preampDB
                leftFilters = newValue.filters
                leftConvolution = newValue.convolution
            case .right:
                rightPreampDB = newValue.preampDB
                rightFilters = newValue.filters
                rightConvolution = newValue.convolution
            }
        }
    }

    var activeChannels: [EQProfileChannel] {
        channelMode == .linked ? [.linked] : [.left, .right]
    }

    var activePreampDB: Double {
        switch channelMode {
        case .linked:
            preampDB
        case .stereo:
            max(leftPreampDB, rightPreampDB)
        }
    }
}
