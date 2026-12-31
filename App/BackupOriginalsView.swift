// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Mount inside the completed preflight form. Presenting the list does not
/// replace the host or start a new inspection or confirmation attempt.
struct BackupOriginalsButton: View {
    let report: BackupPreflight
    @State private var showing = false

    var body: some View {
        if !report.items.isEmpty {
            Button { showing = true } label: {
                HStack(spacing: 12) {
                    Image(systemName: "doc.text.magnifyingglass").accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(originalsText("Review originals")).font(.headline)
                        Text(originalsFormat("Files %lld · To check %lld · Unused %lld",
                                             Int64(report.items.count), Int64(report.unresolvedOriginals),
                                             Int64(report.unusedOriginals ?? 0)))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
                }
                .multilineTextAlignment(.leading)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("backup.originals.open")
            .sheet(isPresented: $showing) { BackupOriginalsView(report: report) }
            .onChange(of: report) { _, _ in showing = false }
        }
    }
}

private struct BackupOriginalsView: View {
    let report: BackupPreflight
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var filter: BackupPreflight.Filter
    @State private var order = BackupPreflight.Order.largest
    @State private var query = ""

    init(report: BackupPreflight) {
        self.report = report
        _filter = State(initialValue: report.unresolvedOriginals > 0 ? .unverified : .all)
    }

    var body: some View {
        let rows = report.matchingOriginals(query, filter: filter, order: order)
        NavigationStack {
            List {
                Section {
                    filters
                    Picker(originalsText("Sort by"), selection: $order) {
                        ForEach(BackupPreflight.Order.allCases, id: \.self) { option in
                            Text(orderTitle(option)).tag(option)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("backup.originals.order")
                } footer: {
                    Text(originalsText("The backup includes unused files too. Trimming a clip leaves the original size unchanged."))
                }

                Section {
                    if rows.isEmpty {
                        Text(originalsText("No matches. Try another filter or search."))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("backup.originals.empty")
                    } else {
                        ForEach(rows) { item in BackupOriginalRow(item: item) }
                    }
                } header: {
                    Text(originalsFormat("Showing %lld of %lld", Int64(rows.count), Int64(report.items.count)))
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: Text(originalsText("Name, exact bytes or clip count")))
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(originalsText("Original files"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(originalsText("Done")) { dismiss() }
                        .accessibilityIdentifier("backup.originals.done")
                }
            }
        }
    }

    private var filters: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            ForEach(BackupPreflight.Filter.allCases, id: \.self) { option in
                Button { filter = option } label: {
                    Text(filterTitle(option))
                        .font(.subheadline.weight(filter == option ? .semibold : .regular))
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.accentColor.opacity(filter == option ? 0.14 : 0),
                                    in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityAddTraits(filter == option ? .isSelected : [])
                .accessibilityIdentifier("backup.originals.filter." + option.rawValue)
            }
        }
    }

    private func filterTitle(_ option: BackupPreflight.Filter) -> String {
        switch option {
        case .all: originalsText("All")
        case .unverified: originalsText("To check")
        case .unused: originalsText("Unused")
        }
    }

    private func orderTitle(_ option: BackupPreflight.Order) -> String {
        switch option {
        case .largest: originalsText("Largest first")
        case .mostClips: originalsText("Most clips")
        case .name: originalsText("Filename")
        }
    }
}

private struct BackupOriginalRow: View {
    let item: BackupPreflight.Item

    var body: some View {
        let number = originalsFormat("File %lld", Int64(item.position))
        let clips = originalsFormat("Clips %lld", Int64(item.clipCount))
        let status = measurement
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: item.filename)
                .font(.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
            if item.measurement.issue != nil {
                Label(status, systemImage: "exclamationmark.triangle")
                    .font(.subheadline.weight(.semibold))
            } else {
                Text(status).font(.subheadline.monospacedDigit())
            }
            Text(number + " · " + clips)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: item.filename))
        .accessibilityValue(Text(verbatim: [number, status, clips].joined(separator: " · ")))
        .accessibilityIdentifier("backup.originals.row.\(item.position)")
    }

    private var measurement: String {
        switch item.measurement {
        case .missing: return originalsText("File not found")
        case .unknown: return originalsText("Size unavailable")
        case .unsafe: return originalsText("Link or unsupported file")
        case .bytes(0): return originalsText("Empty file · 0 B")
        case .bytes(let count):
            let exact = count.formatted() + " " + originalsText("B")
            guard count >= 1024 else { return exact }
            let scale: (Double, String)
            switch count {
            case 1_073_741_824...: scale = (1_073_741_824, originalsText("GiB"))
            case 1_048_576...: scale = (1_048_576, originalsText("MiB"))
            default: scale = (1024, originalsText("KiB"))
            }
            let size = (Double(count) / scale.0).formatted(.number.precision(.fractionLength(0...2)))
            return size + " " + scale.1 + " · " + exact
        }
    }
}

private func originalsText(_ key: String) -> String {
    NSLocalizedString(key, tableName: "BackupOriginals", comment: "")
}

private func originalsFormat(_ key: String, _ arguments: CVarArg...) -> String {
    String(format: originalsText(key), locale: Locale.current, arguments: arguments)
}
