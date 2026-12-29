import SwiftUI

struct PrivacyButton: View {
    @State private var show = false

    var body: some View {
        Button { show = true } label: {
            Label("Privacy and storage", systemImage: "lock.shield")
                .font(.subheadline.weight(.semibold))
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Privacy and storage")
        .sheet(isPresented: $show) { LocalPrivacy() }
    }
}

private struct LocalPrivacy: View {
    @Environment(\.dismiss) private var dismiss
    @State private var usage: EvidenceCache.StorageUsage?
    @State private var unavailable = false
    @State private var clearing = false
    @State private var failed = false

    @MainActor private func refresh() async {
        do { usage = try await EvidenceCache.shared.storageUsage(); unavailable = false }
        catch { usage = nil; unavailable = true }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("privacy.processing")
                    Text("privacy.providers")
                } header: {
                    Label("On device", systemImage: "lock.shield")
                }
                Section {
                    Text("privacy.retention")
                    Text("privacy.exports")
                } header: {
                    Label("Projects", systemImage: "square.stack")
                }
                Section {
                    HStack {
                        Text("Analysis cache on disk")
                        Spacer()
                        if let usage {
                            Text(ByteCountFormatter.string(fromByteCount: usage.diskBytes, countStyle: .file))
                                .monospacedDigit().foregroundStyle(.secondary)
                        } else if unavailable { Text("Cache size unavailable") }
                        else { ProgressView() }
                    }
                    if let usage {
                        HStack {
                            Text("Session cache entries");Spacer()
                            Text("\(usage.sessionEntries)").monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                    Button("Clear analysis cache") {
                        clearing = true
                        failed = false
                        Task {
                            do { try await EvidenceCache.shared.clear() }
                            catch { failed = true }
                            await refresh()
                            clearing = false
                        }
                    // An empty snapshot can still have an admitted scan in
                    // flight. Clearing is idempotent and retires that lease.
                    }.disabled(clearing)
                    if failed { Text("Couldn’t clear the cache.").foregroundStyle(.orange) }
                } footer: {
                    Text("privacy.analysis")
                }
                Section {
                    Text("privacy.permissions")
                    Text("privacy.links")
                    if let url = URL(string: "https://github.com/triple6xseven/angel-touch/issues") {
                        Link("Project support on GitHub", destination: url)
                    }
                }
            }
            .task { await refresh() }
            .navigationTitle("Privacy and storage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
