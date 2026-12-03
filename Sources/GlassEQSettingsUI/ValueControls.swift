import SwiftUI

extension EnvironmentValues {
    @Entry var editorContext: EditorContextID?
}

struct EditableValueContext: Equatable {
    var editor: EditorContextID?
    var valueID: UUID?
}

enum SliderScale {
    case linear
    case logarithmic
}

struct SliderRow: View {
    var title: String
    @Binding var value: Double
    // An open text field finishes editing its original row when the table selection changes.
    var textValue: Binding<Double>?
    var range: ClosedRange<Double>
    var validationRange: ClosedRange<Double>? = nil
    var step: Double
    var suffix: String
    var scale = SliderScale.linear
    var valueID: UUID?

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .fixedSize()
                .frame(minWidth: 64, alignment: .leading)
            Slider(value: sliderValue, in: sliderRange)
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .accessibilityLabel(Text(title))
                .accessibilityValue(Text(label))
                .accessibilityHint(Text(localized("Adjusts \(title.lowercased())")))
            EditableValueText(
                title: title,
                value: textValue ?? $value,
                range: validationRange ?? range,
                display: label,
                valueID: valueID
            )
        }
        .accessibilityElement(children: .contain)
    }

    private var sliderValue: Binding<Double> {
        switch scale {
        case .linear:
            $value[quantizedTo: step]
        case .logarithmic:
            Binding(
                get: { log10(min(max(value, range.lowerBound), range.upperBound)) },
                set: {
                    let restored = min(max(pow(10, $0), range.lowerBound), range.upperBound)
                    value = quantized(restored, step: step)
                }
            )
        }
    }

    private var sliderRange: ClosedRange<Double> {
        switch scale {
        case .linear:
            range
        case .logarithmic:
            log10(range.lowerBound)...log10(range.upperBound)
        }
    }

    private var label: String {
        if suffix == "Hz" {
            return value.frequencyLabel
        }
        if suffix == "dB" {
            return value.dbLabel
        }
        return localizedDecimal(value, fractionDigits: 2)
    }
}

// Value readout that becomes a text field on click, so exact values can be typed instead of
// approximated by dragging the slider.
struct EditableValueText: View {
    var title: String
    @Binding var value: Double
    var range: ClosedRange<Double>
    var display: String
    var valueID: UUID?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.editorContext) private var editorContext
    @State private var editText = ""
    @State private var editSession = EditableValueEditSession()
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            if editSession.isEditing {
                TextField(title, text: Binding(get: { editText }, set: updateText))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.caption.monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .focused($isFocused)
                    .onAppear {
                        isFocused = true
                    }
                    .onSubmit(finishEditing)
                    .onExitCommand(perform: cancel)
                    .onChange(of: value) { _, newValue in
                        guard editSession.isEditing,
                            editSession.valueChanged(newValue)
                        else {
                            return
                        }
                        editText = editableNumberText(newValue)
                    }
                    .onChange(of: isFocused) { _, focused in
                        if !focused {
                            finishEditing()
                        }
                    }
            } else {
                Button {
                    editText = editableNumberText(value)
                    editSession.begin(value: value, context: context)
                } label: {
                    Text(display)
                        .font(.caption.monospacedDigit())
                        .contentTransition(.numericText(value: value))
                        .animation(reduceMotion ? nil : .snappy(duration: 0.15), value: value)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .contentShape(.rect)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(localized("Click to type a value"))
                .accessibilityLabel(Text(localized("\(title) value")))
                .accessibilityValue(Text(display))
                .accessibilityHint(Text(localized("Enter an exact value")))
            }
        }
        .frame(width: 80)
        .onChange(of: context) {
            if editSession.isEditing { finishEditing() }
        }
        .transaction(value: context) { $0.disablesAnimations = true }
    }

    private var context: EditableValueContext {
        EditableValueContext(editor: editorContext, valueID: valueID)
    }

    private func finishEditing() {
        editSession.finish()
        isFocused = false
    }

    // Command-Return can read the draft before SwiftUI delivers onChange for the last keystroke.
    private func updateText(_ text: String) {
        editText = text
        if let number = editSession.update(text: text, in: range, context: context), number != value {
            value = number
        }
    }

    private func cancel() {
        if editSession.isActive(in: context), let originalValue = editSession.cancel(), originalValue != value {
            value = originalValue
        }
        finishEditing()
    }
}

struct EditableValueEditSession: Equatable {
    private var originalValue: Double?
    private var textDrivenValue: Double?
    private var context: EditableValueContext?

    mutating func begin(value: Double, context: EditableValueContext) {
        originalValue = value
        textDrivenValue = nil
        self.context = context
    }

    var isEditing: Bool { originalValue != nil }

    func isActive(in context: EditableValueContext) -> Bool {
        isEditing && self.context == context
    }

    mutating func update(text: String, in range: ClosedRange<Double>, context: EditableValueContext) -> Double? {
        guard self.context == context, let originalValue else { return nil }
        let number = clampedEditableNumber(text, range: range) ?? originalValue
        textDrivenValue = number
        return number
    }

    mutating func valueChanged(_ value: Double) -> Bool {
        if textDrivenValue == value {
            textDrivenValue = nil
            return false
        }
        finish()
        return true
    }

    mutating func cancel() -> Double? {
        let value = originalValue
        finish()
        return value
    }

    mutating func finish() {
        originalValue = nil
        textDrivenValue = nil
        context = nil
    }
}
