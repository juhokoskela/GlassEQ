import Foundation
import GlassEQCore

func localized(_ value: String.LocalizationValue) -> String {
    String(localized: value, bundle: SettingsUIResources.bundle)
}

// The bundled Settings helper has no string catalog of its own and localizes against this one.
public enum SettingsUIResources {
    private static let settingsBundle = resourceBundle(named: "GlassEQ_GlassEQSettingsUI.bundle")
    public static var bundle: Bundle { settingsBundle }

    package static func resourceBundle(named name: String) -> Bundle {
        let main = Bundle.main
        for directory in [main.resourceURL, main.bundleURL, main.bundleURL.deletingLastPathComponent()] {
            if let directory, let bundle = Bundle(url: directory.appendingPathComponent(name)) { return bundle }
        }
        return main
    }
}

public func localizedDecimal(
    _ value: Double,
    minimumFractionDigits: Int,
    maximumFractionDigits: Int,
    signed: Bool = false
) -> String {
    value.formatted(
        .number
            .locale(.autoupdatingCurrent)
            .precision(.fractionLength(minimumFractionDigits...maximumFractionDigits))
            .sign(strategy: signed ? .always(includingZero: true) : .automatic))
}

func localizedDecimal(_ value: Double, fractionDigits: Int, signed: Bool = false) -> String {
    localizedDecimal(
        value, minimumFractionDigits: fractionDigits, maximumFractionDigits: fractionDigits, signed: signed)
}

func editableNumberText(_ value: Double, locale: Locale = .autoupdatingCurrent) -> String {
    let formatter = NumberFormatter()
    formatter.locale = locale
    formatter.numberStyle = .decimal
    formatter.usesGroupingSeparator = false
    formatter.usesSignificantDigits = true
    formatter.minimumSignificantDigits = 1
    formatter.maximumSignificantDigits = 17
    return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
}

func parseEditableNumber(_ text: String, locale: Locale = .autoupdatingCurrent) -> Double? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
        return nil
    }

    let formatter = NumberFormatter()
    formatter.locale = locale
    formatter.numberStyle = .decimal
    if let groupingSeparator = formatter.groupingSeparator,
        !groupingSeparator.isEmpty,
        groupingSeparator != formatter.decimalSeparator,
        trimmed.contains(groupingSeparator)
    {
        return nil
    }

    var normalized = trimmed
    for (local, ascii) in [(formatter.decimalSeparator, "."), (formatter.minusSign, "-"), (formatter.plusSign, "+")] {
        if let local, local != ascii {
            normalized = normalized.replacingOccurrences(of: local, with: ascii)
        }
    }
    var asciiNormalized = ""
    for scalar in normalized.unicodeScalars {
        if scalar.properties.numericType == .decimal,
            let numericValue = scalar.properties.numericValue,
            let asciiDigit = UnicodeScalar(Int(numericValue) + 48)
        {
            asciiNormalized.unicodeScalars.append(asciiDigit)
        } else {
            asciiNormalized.unicodeScalars.append(scalar)
        }
    }
    let parsed = Double(asciiNormalized)
    guard let parsed, parsed.isFinite else {
        return nil
    }
    return parsed
}

func clampedEditableNumber(
    _ text: String,
    range: ClosedRange<Double>,
    locale: Locale = .autoupdatingCurrent
) -> Double? {
    guard let parsed = parseEditableNumber(text, locale: locale) else {
        return nil
    }
    return min(max(parsed, range.lowerBound), range.upperBound)
}

// Quantizes slider output in the binding instead of passing `step:` to Slider. Stepped macOS
// sliders render a tick mark per step, which draws a dense line of dots under the track.
func quantized(_ value: Double, step: Double) -> Double {
    guard step > 0 else {
        return value
    }
    let scale = 1 / step
    return (value * scale).rounded() / scale
}

public func localizedInteger<Value: BinaryInteger>(_ value: Value) -> String {
    IntegerFormatStyle<Value>(locale: .autoupdatingCurrent).format(value)
}

public func localizedDecibels(_ value: Double, fractionDigits: Int = 1) -> String {
    let number = localizedDecimal(
        value,
        fractionDigits: fractionDigits,
        signed: true
    )
    return localized("\(number) dB")
}

public func localizedFrequency(_ value: Double) -> String {
    if value >= 1_000 {
        let number = localizedDecimal(value / 1_000, fractionDigits: 1)
        return localized("\(number) kHz")
    }
    let number = localizedDecimal(value, fractionDigits: 0)
    return localized("\(number) Hz")
}

public func localizedFrameCount<Value: BinaryInteger>(_ value: Value) -> String {
    let number = localizedInteger(value)
    return value == 1 ? localized("\(number) frame") : localized("\(number) frames")
}

func localizedLatency(milliseconds: Double) -> String {
    let number = localizedDecimal(milliseconds, fractionDigits: 2)
    return localized("\(number) ms")
}

extension Double {
    var dbLabel: String {
        localizedDecibels(self)
    }

    var frequencyLabel: String {
        localizedFrequency(self)
    }

    var axisFrequencyLabel: String {
        if self >= 1_000 {
            return localized(
                "\(localizedDecimal(self / 1_000, fractionDigits: 0)) kHz")
        }
        return localized("\(localizedDecimal(self, fractionDigits: 0)) Hz")
    }

    var dbAxisLabel: String {
        localizedDecimal(self, fractionDigits: 0, signed: self > 0)
    }

    subscript(quantizedTo step: Double) -> Double {
        get {
            self
        }
        set {
            self = quantized(newValue, step: step)
        }
    }
}

extension FilterKind {
    var usesGain: Bool {
        switch self {
        case .peak, .lowShelf, .highShelf: true
        case .highPass, .lowPass: false
        }
    }

    var title: String {
        switch self {
        case .peak:
            localized("Peak")
        case .lowShelf:
            localized("Low Shelf")
        case .highShelf:
            localized("High Shelf")
        case .highPass:
            localized("High Pass")
        case .lowPass:
            localized("Low Pass")
        }
    }

}
