import GlassEQCore
import SwiftUI

extension Binding {
    // A native control can finish editing after its row moves or disappears.
    func binding<Row: Identifiable & Sendable>(to displayed: Row, at index: Int) -> Binding<Row> where Value == [Row] {
        @Sendable func currentIndex(in rows: [Row]) -> Int? {
            if rows.indices.contains(index), rows[index].id == displayed.id { return index }
            return rows.firstIndex { $0.id == displayed.id }
        }
        return Binding<Row>(
            get: {
                let rows = wrappedValue
                return currentIndex(in: rows).map { rows[$0] } ?? displayed
            },
            set: { row in
                guard let index = currentIndex(in: wrappedValue) else { return }
                wrappedValue[index] = row
            }
        )
    }
}

struct MagnitudeCurveEditor: View {
    @Binding var points: [EQMagnitudePoint]
    @State private var isExpanded = false

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $isExpanded) {
                if isExpanded {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(points.enumerated(), id: \.element.id) { index, point in
                            let row = $points.binding(to: point, at: index)
                            HStack(spacing: 10) {
                                EditableValueText(
                                    title: localized("Frequency"),
                                    value: row.frequency,
                                    range: ProfilePersistence.frequencyRange,
                                    display: point.frequency.frequencyLabel
                                )
                                Slider(value: row.gainDB[quantizedTo: 0.1], in: -24...12)
                                    .accessibilityLabel(Text(localized("Gain at \(point.frequency.frequencyLabel)")))
                                    .accessibilityValue(Text(point.gainDB.dbLabel))
                                EditableValueText(
                                    title: localized("Gain"),
                                    value: row.gainDB,
                                    range: ProfilePersistence.gainRange,
                                    display: point.gainDB.dbLabel
                                )
                                Button(role: .destructive) { [id = point.id] in
                                    removePoint(id)
                                } label: {
                                    IconButtonLabel(systemImage: "trash", size: 24)
                                }
                                .buttonStyle(.borderless)
                                .disabled(!canRemovePoint)
                                .accessibilityLabel(Text(localized("Delete response point")))
                                .accessibilityHint(Text(localized("Removes this magnitude point")))
                            }
                            .accessibilityElement(children: .contain)
                        }
                        Button(localized("Add Point"), systemImage: "plus", action: addPoint)
                            .disabled(!canAddPoint)
                            .accessibilityHint(Text(localized("Adds a magnitude point in the largest frequency gap")))
                    }
                }
            } label: {
                Text(localized("Response points (\(points.count))"))
            }
        } header: {
            Text(localized("Target Response"))
        } footer: {
            Text(
                localized(
                    "GlassEQ interpolates these points in log-frequency space and compiles a 16,384-tap minimum-phase filter when you apply the profile."
                ))
        }
    }

    private var canAddPoint: Bool { points.count < ProfilePersistence.magnitudePointCountRange.upperBound }

    private var canRemovePoint: Bool { points.count > ProfilePersistence.magnitudePointCountRange.lowerBound }

    func removePoint(_ id: UUID) {
        guard canRemovePoint, let index = points.firstIndex(where: { $0.id == id }) else { return }
        points.remove(at: index)
    }

    func addPoint() {
        guard canAddPoint else { return }
        let sorted = points.sorted { $0.frequency < $1.frequency }
        let candidates = Set([20.0, 20_000.0] + sorted.map(\.frequency))
            .filter { ProfilePersistence.frequencyRange.contains($0) }
            .sorted()
        let widestGap = zip(candidates, candidates.dropFirst()).max { lhs, rhs in
            log(lhs.1 / lhs.0) < log(rhs.1 / rhs.0)
        }
        let frequency = widestGap.map { sqrt($0.0 * $0.1) } ?? 1_000
        let gain = MinimumPhaseFIRCompiler.interpolatedGainDB(
            frequency: frequency,
            points: sorted
        )
        points = (sorted + [EQMagnitudePoint(frequency: frequency, gainDB: gain)])
            .sorted { $0.frequency < $1.frequency }
    }
}

struct ImportedImpulseResponseEditor: View {
    var source: ImpulseResponseSource

    var body: some View {
        Section {
            LabeledContent(
                localized("Length"),
                value: localized("\(source.samples.count) taps")
            )
            LabeledContent(
                localized("Sample rate"),
                value: source.sampleRate.frequencyLabel
            )
        } header: {
            Text(localized("Imported Impulse Response"))
        } footer: {
            Text(localized("GlassEQ preserves the file's phase and samples. To replace it, import another WAV file."))
        }
    }
}

struct GraphicFilterEditor: View {
    @Binding var filters: [EQFilter]

    var body: some View {
        Section(localized("Bands")) {
            // Graphic bands are fixed slots; switching profiles only replaces their values.
            LazyVStack(spacing: 12) {
                ForEach(filters.enumerated(), id: \.offset) { index, displayed in
                    GraphicFilterRow(filter: $filters.binding(to: displayed, at: index))
                }
            }
        }
    }
}

private struct GraphicFilterRow: View {
    @Binding var filter: EQFilter

    var body: some View {
        HStack {
            Text(filter.frequency.frequencyLabel)
                .font(.caption.monospacedDigit())
                .frame(width: 64, alignment: .trailing)
            Slider(value: $filter.gainDB[quantizedTo: 0.1], in: -12...12)
                .accessibilityLabel(Text(localized("Gain at \(filter.frequency.frequencyLabel)")))
                .accessibilityValue(Text(filter.gainDB.dbLabel))
                .accessibilityHint(Text(localized("Adjusts this graphic EQ band")))
            EditableValueText(
                title: localized("Gain"),
                value: $filter.gainDB,
                range: ProfilePersistence.gainRange,
                display: filter.gainDB.dbLabel,
                valueID: filter.id
            )
        }
        .accessibilityElement(children: .contain)
    }
}

struct ParametricFilterEditor: View {
    @Binding var filters: [EQFilter]
    @Binding var selectedFilterID: UUID?
    @State private var showsColumns = false

    var body: some View {
        let layout =
            showsColumns
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 24))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
        Section {
            layout {
                Table(
                    filters, selection: Binding(get: { effectiveSelectedFilterID }, set: { selectedFilterID = $0 })
                ) {
                    TableColumn(localized("Type")) { filter in
                        Text(filter.kind.title)
                            .foregroundStyle(filter.isEnabled ? .primary : .secondary)
                            .strikethrough(!filter.isEnabled)
                            .accessibilityValue(
                                Text(filter.isEnabled ? localized("Enabled") : localized("Disabled")))
                    }
                    .width(min: 63, ideal: 77)
                    TableColumn(localized("Freq")) { Text($0.frequency.frequencyLabel) }
                        .width(min: 48, ideal: 58)
                    TableColumn(localized("Gain")) { filter in
                        Text(filter.kind.usesGain ? filter.gainDB.dbLabel : "—")
                    }
                    .width(min: 48, ideal: 58)
                    TableColumn(localized("Q")) { filter in
                        Text(localizedDecimal(filter.q, fractionDigits: 2))
                    }
                    .width(min: 30, ideal: 36)
                }
                .onDeleteCommand(perform: deleteSelectedFilter)
                .monospacedDigit()
                .accessibilityLabel(Text(localized("Filters")))
                .frame(height: min(210, CGFloat(filters.count) * 26 + 34))
                .frame(minWidth: 260, idealWidth: 320, maxWidth: 420)

                if let index = selectedFilterIndex {
                    let displayed = filters[index]
                    ParametricFilterInspector(
                        filter: $filters.binding(to: displayed, at: index),
                        isEnabled: enabledBinding(for: displayed),
                        selection: selectionBinding(for: displayed),
                        onDelete: deleteSelectedFilter
                    )
                    .frame(minWidth: 260, maxWidth: .infinity, alignment: .topLeading)
                } else {
                    ContentUnavailableView(localized("No Filter Selected"), systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity, minHeight: 150)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: Bool.self) { geometry in
                geometry.size.width >= 640
            } action: {
                showsColumns = $0
            }
            .padding(.vertical, 4)
        } header: {
            HStack {
                Text(localized("Filters"))
                Spacer()
                Button(localized("Add Filter"), systemImage: "plus", action: addFilter)
                    .disabled(!canAddFilter)
                    .accessibilityHint(Text(localized("Adds a new parametric filter and selects it")))
            }
        }
    }

    private var canAddFilter: Bool { filters.count < ProfilePersistence.maxFiltersPerChannel }

    func addFilter() {
        guard canAddFilter else { return }
        let filter = EQFilter(kind: .peak, frequency: 1_000, gainDB: 0, q: 1)
        filters.append(filter)
        selectedFilterID = filter.id
    }

    func deleteSelectedFilter() {
        guard let index = selectedFilterIndex else { return }
        filters.remove(at: index)
        selectedFilterID = filters.isEmpty ? nil : filters[min(index, filters.count - 1)].id
    }

    func enabledBinding(for displayed: EQFilter) -> Binding<Bool> {
        Binding(
            get: { selectedFilterIndex.map { filters[$0].isEnabled } ?? displayed.isEnabled },
            set: { enabled in
                guard let index = selectedFilterIndex else { return }
                let current = filters[index]
                // NSSwitch sends the inverse of its last rendered state, even after the table selection changes.
                filters[index].isEnabled = current.id == displayed.id ? enabled : !current.isEnabled
            }
        )
    }

    func selectionBinding(for displayed: EQFilter) -> Binding<EQFilter> {
        Binding(
            get: { selectedFilterIndex.map { filters[$0] } ?? displayed },
            set: { filter in
                guard let index = selectedFilterIndex else { return }
                let current = filters[index]
                guard current.id == filter.id else { return }
                // A gain slider can still send an action as the table switches to a cutoff filter.
                guard current.kind.usesGain || current.gainDB == filter.gainDB else { return }
                filters[index] = filter
            }
        )
    }

    private var effectiveSelectedFilterID: UUID? {
        selectedFilterIndex.map { filters[$0].id }
    }

    private var selectedFilterIndex: Int? {
        filters.firstIndex { $0.id == selectedFilterID } ?? filters.indices.first
    }
}

struct ParametricFilterInspector: View {
    @Binding var filter: EQFilter
    @Binding var isEnabled: Bool
    @Binding var selection: EQFilter
    var onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(localized("Selected Filter"))
                    .font(.headline)
                Spacer()
                Text(localized("Enabled"))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Toggle(localized("Enabled"), isOn: $isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityLabel(Text(localized("Filter enabled")))
                    .accessibilityValue(Text(isEnabled ? localized("On") : localized("Off")))
                    .accessibilityHint(Text(localized("Includes or bypasses this filter")))
                Button(role: .destructive) {
                    onDelete()
                } label: {
                    IconButtonLabel(systemImage: "trash")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text(localized("Delete filter")))
                .accessibilityHint(Text(localized("Removes the selected filter")))
            }
            .frame(height: 28)

            LabeledContent(localized("Type")) {
                Picker(localized("Type"), selection: $selection.kind) {
                    ForEach(FilterKind.allCases, id: \.self) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .labelsHidden()
                .accessibilityLabel(Text(localized("Filter type")))
                .accessibilityValue(Text(selection.kind.title))
                .accessibilityHint(Text(localized("Changes the selected filter type")))
            }

            SliderRow(
                title: localized("Frequency"),
                value: $selection.frequency,
                textValue: $filter.frequency,
                range: 20...20_000,
                validationRange: ProfilePersistence.frequencyRange,
                step: 1,
                suffix: "Hz",
                scale: .logarithmic,
                valueID: filter.id
            )
            SliderRow(
                title: localized("Gain"),
                value: $selection.gainDB,
                textValue: $filter.gainDB,
                range: -24...24,
                validationRange: ProfilePersistence.gainRange,
                step: 0.1,
                suffix: "dB",
                valueID: filter.id
            )
            .disabled(!selection.kind.usesGain)
            SliderRow(
                title: localized("Q"),
                value: $selection.q,
                textValue: $filter.q,
                range: 0.1...10,
                validationRange: ProfilePersistence.qRange,
                step: 0.01,
                suffix: "",
                scale: .logarithmic,
                valueID: filter.id
            )
        }
    }
}
