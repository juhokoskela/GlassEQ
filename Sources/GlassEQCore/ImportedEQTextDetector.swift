public enum ImportedEQTextFormat: Equatable, Sendable {
    case autoEQ
    case rew
}

public enum ImportedEQTextDetector {
    public static func format(for text: String) -> ImportedEQTextFormat {
        var inferred = ImportedEQTextFormat.autoEQ
        var hasEqualizerAPOCommand = false
        for line in text.lowercased().split(whereSeparator: \.isNewline) {
            let content = line.drop(while: \.isWhitespace)
            let fields = content.drop(while: { $0 == "#" || $0 == "*" || $0.isWhitespace })
                .split(maxSplits: 4) { $0 == ":" || $0.isWhitespace }
            let header = isREWHeader(fields)
            if content.first == "#" {
                if header { inferred = .rew }
                continue
            }
            if header { return .rew }
            if isREWFilter(fields) { inferred = .rew }
            switch fields.first {
            case "channel", "preamp", "graphiceq": hasEqualizerAPOCommand = true
            case "filter" where fields.dropFirst().first == "on": hasEqualizerAPOCommand = true
            default: break
            }
        }
        return hasEqualizerAPOCommand ? .autoEQ : inferred
    }

    private static func isREWHeader(_ fields: [Substring]) -> Bool {
        if fields.starts(with: ["filter", "settings", "file"]) || fields.starts(with: ["equaliser", "generic"]) {
            return true
        }
        guard fields.starts(with: ["room", "eq"]) else { return false }
        let title = fields.dropFirst(2)
        let hasWizard = title.first == "wizard"
        guard let version = (hasWizard ? title.dropFirst() : title).first else { return hasWizard }
        return version.first == "v" && version.dropFirst().first?.isNumber == true
    }

    private static func isREWFilter(_ fields: [Substring]) -> Bool {
        fields.count >= 4 && fields[0] == "filter" && Int(fields[1]) != nil && fields[2] == "on"
            && ["modal", "lsq", "hsq"].contains(fields[3])
    }
}
