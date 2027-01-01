// SPDX-License-Identifier: MIT
import SwiftUI
import UniformTypeIdentifiers
import EditingCore

@MainActor
struct SoundShelfView: View {
    private typealias Item = SoundShelf.Item
    private typealias Sort = SoundShelfSearch.Sort
    private enum Work {
        case refresh
        case play(Item)
        case playlistPlay(Item, SoundPlaylistPlayback.Ticket, automatic: Bool)
        case add([URL])
        case dropped(SoundShelfDrop)
        case favorite(Item)
        case remove(Item)
        case insert(Item, SoundShelfInsertion)
        case insertBatch(SoundTimelineAdmission, @MainActor @Sendable ([URL]) async throws -> Void)

        var canCancel: Bool {
            if case .refresh = self { return false }
            return true
        }
    }
    private enum Outcome: Sendable { case reload, added, batch(SoundShelfBatch), played, inserted }
    private struct Request {
        let id = UUID()
        let work: Work
        init(_ work: Work) { self.work = work }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.soundShelfStore) private var store
    @Environment(\.soundShelfInsertion) private var insertion
    @Environment(\.editorPalette) private var palette
    @Environment(\.scenePhase) private var phase
    @StateObject private var player = SoundShelfPlayer()
    @State private var catalogue = SoundShelfSearch([])
    @State private var loaded = false
    @State private var query = ""
    @State private var tag: String?
    @State private var sort = Sort.recent
    @State private var favorites = false
    @State private var job: Request? = Request(.refresh)
    @State private var activeWork: Task<Outcome, Error>?
    @State private var failure: String?
    @State private var deleting: Item?
    @State private var editing: Item?
    @State private var details: Item?
    @State private var converting: Item?
    @State private var processing: Item?
    @State private var picker = false
    @State private var choosingFile = false
    @State private var highlighted = false
    @State private var dropping = false
    @State private var promise: Progress?
    @State private var accepting: UUID?
    @State private var paneWidth: CGFloat = 0
    @State private var batchProgress: SoundShelfBatch?
    @State private var batchReceipt: SoundShelfBatch?
    @State private var batchFailedNames: [Int: String] = [:]
    @State private var showingBatchReceipt = false
    @AppStorage(SoundPlaylistPreferences.key) private var playlistBytes = Data()
    @State private var playlistID: UUID?
    @State private var playlistSeed: [UUID]?
    @State private var managingPlaylists = false
    @State private var playlistRun: SoundPlaylistPlayback?
    @State private var completionGate = SoundPlaylistCompletionGate()

    @State private var playlists: SoundPlaylists? = SoundPlaylists()
    private var allSounds: [Item] { catalogue.results(query: "", favorites: false, sort: .recent) }

    private var busy: Bool { job != nil || dropping }
    private var narrowed: Bool { favorites || tag != nil || !query.isEmpty || playlistID != nil }

    var body: some View {
        let matching = catalogue.results(query: query, favorites: favorites, tag: tag, sort: sort)
        let results = playlistID.flatMap { playlists?.ordered(matching, in: $0) } ?? matching
        let request = job
        NavigationStack {
            List {
                if loaded {
                    Section {
                        playlistControls
                        if results.count>1 {
                            Button(soundFormat("Add %lld displayed sounds to playlist",Int64(results.count)),systemImage:"text.badge.plus") {
                                openPlaylists(members:results.map(\.id))
                            }.frame(minHeight:44).disabled(busy)
                                .accessibilityIdentifier("sound.playlist.fromResults")
                        }
                        if let playlistID, let list = playlists?[playlistID] {
                            playlistTransport(list)
                            if let insertBatch=insertion?.insertBatch,results.count>1 {
                                if let admitted=try? SoundTimelineAdmission(results) {
                                    Button(soundFormat("Add %lld displayed sounds to timeline",Int64(admitted.items.count)),systemImage:"plus.square.on.square") {
                                        endPlaylist();player.stop();begin(.insertBatch(admitted,insertBatch))
                                    }.frame(minHeight:44).disabled(busy)
                                        .accessibilityIdentifier("sound.playlist.insertBatch")
                                    Text(soundText("Adds independent copies in playlist order at the end of the audio lane. Undo once removes the batch."))
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let preview=insertion?.destination?()?.preview(admitted), preview.picturelessTailTicks>0 {
                                        let seconds=(preview.picturelessTailTicks-1)/Int64(Project.timescale)+1
                                        Label(soundFormat("Audio may continue for about %lld s after the last picture. Trim on the timeline if needed.",seconds),systemImage:"info.circle")
                                            .font(.caption).foregroundStyle(.secondary)
                                            .accessibilityIdentifier("sound.playlist.picturelessTail")
                                    }
                                } else {
                                    Text(soundText("Filter to at most 12 sounds and 512 MiB to add them together."))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }.listRowBackground(palette.panel)
                }
                if loaded && catalogue.count > 0 {
                    Section {
                        filters
                        if !catalogue.tags.isEmpty {
                            ScrollView(.horizontal) {
                                LazyHStack(spacing: 8) {
                                    ForEach(catalogue.tags, id: \.self) { value in
                                        Button { tag = tag == value ? nil : value } label: {
                                            Text(verbatim: value).font(.footnote.weight(.medium))
                                                .foregroundStyle(tag == value ? palette.ground : Color.primary)
                                                .padding(.horizontal, 12).padding(.vertical, 7)
                                                .background(tag == value ? palette.lavender : palette.raised, in: Capsule())
                                                .frame(minHeight: 44).contentShape(Rectangle())
                                        }
                                        .buttonStyle(.borderless)
                                        .accessibilityAddTraits(tag == value ? .isSelected : [])
                                    }
                                }
                            }
                        }
                        if results.isEmpty {
                            Button(soundText("Clear filters"), action: clearFilters)
                                .frame(minHeight: 44).accessibilityIdentifier("sound.reset")
                        } else {
                            ForEach(results) { item in
                                SoundShelfRow(item: item, store: store, isCurrent: player.id == item.id,
                                              playing: player.id == item.id && player.isPlaying,
                                              compact: paneWidth < 460, play: { play(item) },
                                              favorite: { begin(.favorite(item)) },
                                              edit: { endPlaylist(); editing = item }, convert: { endPlaylist(); player.stop(); converting = item },
                                              process: { endPlaylist(); player.stop(); processing = item },
                                              showDetails: { endPlaylist(); player.stop(); details = item },
                                              remove: { deleting = item },
                                              insert: insertAction(for: item),
                                              playlist: { openPlaylists(seed: item.id) })
                                    .disabled(busy)
                            }
                        }
                    } footer: {
                        Text(summary(results.count)).monospacedDigit().accessibilityIdentifier("sound.summary")
                    }
                    .listRowBackground(palette.panel)
                } else if loaded {
                    Section {
                        ContentUnavailableView {
                            Label(soundText("Keep sounds for other projects"), systemImage: "waveform")
                        } description: {
                            Text(soundText("Import up to 50 audio files from Files, drop one recording here, or save a copy from the clip mixer."))
                        } actions: {
                            Button(soundText("Import audio"), action: openPicker)
                                .buttonStyle(.borderedProminent).tint(palette.mint)
                                .foregroundStyle(palette.ground).frame(minHeight: 44)
                                .disabled(busy)
                        }
                        .accessibilityIdentifier("sound.empty")
                    }
                    .listRowBackground(palette.panel)
                }
                if let failure {
                    Section {
                        Label(failure, systemImage: "exclamationmark.triangle")
                            .font(.subheadline).foregroundStyle(.orange).accessibilityIdentifier("sound.error")
                        Button(soundText("Refresh library")) { begin(.refresh) }.disabled(busy)
                    }
                    .listRowBackground(palette.panel)
                }
            }
            .scrollContentBackground(.hidden).background(palette.ground)
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(soundText("Sound library"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: soundText("Name, tag or format"))
            .toolbar { bar }
            .safeAreaInset(edge: .bottom, spacing: 0) { transport(results) }
            .overlay {
                if highlighted {
                    RoundedRectangle(cornerRadius: 22).strokeBorder(palette.mint, style: .init(lineWidth: 3, dash: [8, 6]))
                        .background(palette.mint.opacity(0.10)).allowsHitTesting(false)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { paneWidth = $0 }
            .onDrop(of: [.audio], isTargeted: $highlighted, perform: accept)
        }
        .fileImporter(isPresented: $picker, allowedContentTypes: [.audio], allowsMultipleSelection: true) { result in
            choosingFile = false
            switch result {
            case .success(let urls):
                guard !busy, !urls.isEmpty else { return }
                guard let batch = SoundShelfBatch(count: urls.count) else {
                    failure = soundText("Select up to 50 audio files at once.")
                    return
                }
                batchProgress = batch
                batchReceipt = nil
                batchFailedNames = [:]
                begin(.add(urls))
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { failure = soundIssue(error) }
            }
        } onCancellation: {
            choosingFile = false
        }
        .sheet(isPresented: $showingBatchReceipt) {
            if let receipt = batchReceipt {
                NavigationStack {
                    List {
                        Section { Text(batchSummary(receipt)) }
                        if !receipt.failureReasons.isEmpty {
                            Section(soundText("Files needing attention")) {
                                ForEach(receipt.failureReasons.keys.sorted(), id: \.self) { index in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(verbatim: batchFailedNames[index] ?? soundFormat("File %lld", Int64(index + 1)))
                                            .font(.subheadline.weight(.semibold))
                                        if let reason = receipt.failureReasons[index] {
                                            Text(soundIssue(reason)).font(.footnote).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .navigationTitle(soundText("Import results"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(soundText("Close")) { showingBatchReceipt = false }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $managingPlaylists,onDismiss: { begin(.refresh) }) {
            SoundPlaylistPanel(bytes: $playlistBytes, selected: $playlistID, sounds:allSounds,catalogue:catalogue,seed:playlistSeed,store:store)
        }
        .onChange(of: playlistBytes, initial: true) { _, data in
            // Decode once per preference revision, not on each player/UI update.
            playlists = try? SoundPlaylistPreferences.decode(data)
            if let playlistID, playlists?[playlistID] == nil { self.playlistID = nil }
            if let run = playlistRun, playlists?[run.playlistID]?.members != run.membership { endPlaylist() }
        }
        .onChange(of: playlistID) { _, _ in endPlaylist() }
        .onChange(of: player.finishedTicket) { _, ticket in
            if let ticket { acceptPlaylistCompletion(ticket) }
        }
        .onChange(of: job?.id) { _, _ in drainPlaylistCompletion() }
        .onChange(of: player.interruptionEpoch) { _, _ in endPlaylist() }
        .sheet(item: $details, onDismiss: { begin(.refresh) }) { selected in
            MediaDetailsSheet(library: selected, store: store).id(selected.revision)
        }
        .sheet(item: $processing, onDismiss: { begin(.refresh) }) { selected in
            SoundEditSheet(item: selected).id(selected.revision)
        }
        .sheet(item: $converting, onDismiss: { begin(.refresh) }) { selected in
            SoundConversionSheet(item: selected).id(selected.revision)
        }
        .sheet(item: $editing) { selected in
            SoundShelfEditor(item: selected) { updated in
                player.updateTitle(updated.title, id: updated.id)
                begin(.refresh)
            }
        }
        .alert(soundText("Remove library copy?"), isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { item in
            Button(soundText("Remove copy"), role: .destructive) {
                if player.id == item.id { endPlaylist(); player.stop() }
                begin(.remove(item))
            }
            Button(soundText("Cancel"), role: .cancel) {}
        } message: { item in
            Text(item.title + "\n" + soundText("Your original file and copies already in projects will stay in place."))
        }
        .task(id: request?.id) { if let request { await execute(request) } }
        .onChange(of: phase) { _, value in
            if value != .active { endPlaylist(); player.pause() }
            else if !busy && !choosingFile && editing == nil && details == nil &&
                processing == nil && converting == nil && deleting == nil && !managingPlaylists { begin(.refresh) }
        }
        .onDisappear { endPlaylist(); stopDrop(); player.stop() }
    }

    @ToolbarContentBuilder private var bar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(soundText("Close")) { endPlaylist(); player.stop(); stopDrop(); dismiss() }
                .accessibilityIdentifier("sound.close")
        }
        ToolbarItem(placement: .primaryAction) {
            Button(action: openPicker) { Image(systemName: "plus") }
                .accessibilityLabel(soundText("Import audio")).accessibilityIdentifier("sound.import")
                .help(soundText("Import audio")).disabled(busy)
        }
    }

    private var playlistControls: some View {
        HStack(spacing: 8) {
            Menu {
                Button(soundText("All sounds")) { playlistID = nil }
                if let playlists {
                    ForEach(playlists.playlists) { list in
                        Button {
                            playlistID = list.id
                        } label: {
                            if playlistID == list.id { Label(list.name, systemImage: "checkmark") }
                            else { Text(verbatim: list.name) }
                        }
                    }
                }
                Divider()
                Button(soundText("Manage playlists"), systemImage: "music.note.list") { openPlaylists() }
            } label: {
                Label(playlists.flatMap { book in playlistID.flatMap { book[$0]?.name } } ?? soundText("All sounds"),
                      systemImage: "music.note.list")
                    .font(.subheadline.weight(.medium)).lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .accessibilityIdentifier("sound.playlist.filter")
            Button { openPlaylists() } label: {
                Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
            }.buttonStyle(.borderless)
             .accessibilityLabel(soundText("Manage playlists"))
             .accessibilityIdentifier("sound.playlist.manage")
        }.disabled(busy)
    }

    private func openPlaylists(seed: UUID? = nil,members:[UUID]?=nil) {
        guard !busy else { return }
        let intended=members ?? seed.map { [$0] }
        if let intended {
            let available=Set(allSounds.map(\.id))
            guard !intended.isEmpty,Set(intended).count==intended.count,
                  intended.allSatisfy(available.contains) else { return }
        }
        endPlaylist()
        playlistSeed=intended
        managingPlaylists=true
    }

    private func playlistTransport(_ list: SoundPlaylists.Playlist) -> some View {
        let playable = playlists?.ordered(allSounds, in: list.id) ?? []
        return HStack(spacing: 8) {
            Button {
                if playlistRun != nil { endPlaylist(); player.stop() }
                else { startPlaylist(list, shuffle: false) }
            } label: {
                Label(soundText(playlistRun == nil ? "Play playlist" : "Stop playlist"),
                      systemImage: playlistRun == nil ? "play.fill" : "stop.fill")
                    .font(.subheadline.weight(.medium)).frame(minHeight: 44)
            }.buttonStyle(.borderless)
             .disabled(playlistRun == nil && (busy || playable.isEmpty))
             .accessibilityIdentifier("sound.playlist.play")
            Button { startPlaylist(list, shuffle: true) } label: {
                Image(systemName: "shuffle").frame(width: 44, height: 44)
            }.buttonStyle(.borderless)
             .accessibilityLabel(soundText("Shuffle playlist"))
             .accessibilityIdentifier("sound.playlist.shuffle")
             .disabled(busy || playable.isEmpty)
            Spacer(minLength: 0)
            if let run = playlistRun {
                Text(soundFormat("%lld of %lld in queue", Int64(run.index + 1), Int64(run.order.count)))
                    .font(.caption.monospacedDigit()).foregroundStyle(palette.mint)
                    .accessibilityIdentifier("sound.playlist.queue")
            }
        }
    }

    private var playlistMayPlay: Bool {
        phase == .active && !choosingFile && !managingPlaylists && !showingBatchReceipt &&
            editing == nil && details == nil && converting == nil && processing == nil && deleting == nil
    }

    private func startPlaylist(_ list: SoundPlaylists.Playlist, shuffle: Bool) {
        guard !busy, playlistMayPlay, playlistID == list.id, playlists?[list.id] == list else { return }
        let available = playlists?.ordered(allSounds, in: list.id) ?? []
        let ids = available.map(\.id)
        guard let run = SoundPlaylistPlayback(playlistID: list.id, membership: list.members,
                                             order: shuffle ? ids.shuffled() : ids),
              let first = available.first(where: { $0.id == run.ticket.soundID }) else { return }
        endPlaylist()
        playlistRun = run
        player.pause()
        begin(.playlistPlay(first, run.ticket, automatic: false))
    }

    private func endPlaylist() {
        completionGate.cancel()
        playlistRun = nil
        player.endPlaylist()
        if let job, case .playlistPlay = job.work { activeWork?.cancel() }
    }

    /// Only read-only refresh and an ordinary favorite toggle are safe to
    /// wait behind. An extremely short sound may also finish before its own
    /// admitted play request clears; that exact admission is safe to drain.
    private var completionWork: SoundPlaylistCompletionGate.Work {
        if dropping { return .blocking }
        guard let job else { return .idle }
        switch job.work {
        case .refresh, .favorite: return .catalogue
        case .playlistPlay(_, let ticket, _):
            return playlistRun?.ticket == ticket ? .catalogue : .blocking
        default: return .blocking
        }
    }

    private var completionPermitted: Bool {
        guard let run = playlistRun, playlistMayPlay, !player.isPlaying,
              player.audition?.isRepeating != true, player.id == run.ticket.soundID, playlistID == run.playlistID,
              playlists?[run.playlistID]?.members == run.membership else { return false }
        return true
    }

    private func acceptPlaylistCompletion(_ ticket: SoundPlaylistPlayback.Ticket) {
        let outcome = completionGate.receive(ticket, current: playlistRun?.ticket,
                                             permitted: completionPermitted, work: completionWork)
        handleCompletion(outcome)
    }

    private func drainPlaylistCompletion() {
        let outcome = completionGate.drain(current: playlistRun?.ticket,
                                           permitted: completionPermitted, work: completionWork)
        handleCompletion(outcome)
    }

    private func handleCompletion(_ outcome: SoundPlaylistCompletionGate.Decision) {
        switch outcome {
        case .ignore, .wait: break
        case .stop: endPlaylist()
        case .advance(let ticket): advancePlaylist(.forward, after: ticket, automatic: true)
        }
    }

    private func advancePlaylist(_ direction: SoundPlaylistPlayback.Direction,
                                 after ticket: SoundPlaylistPlayback.Ticket, automatic: Bool) {
        // Old natural completion callbacks are no-ops, not a cancellation
        // of a newer run started manually in the meantime.
        guard var run = playlistRun, run.ticket == ticket else { return }
        guard !busy, playlistMayPlay, playlistID == run.playlistID,
              let list = playlists?[run.playlistID] else { endPlaylist(); return }
        let sounds = allSounds
        guard let next = run.move(direction, after: ticket, membership: list.members,
                                  available: Set(sounds.map(\.id))),
              let item = sounds.first(where: { $0.id == next.soundID }) else {
            if automatic { endPlaylist() }
            return
        }
        completionGate.cancel()
        playlistRun = run
        player.pause()
        begin(.playlistPlay(item, next, automatic: automatic))
    }

    private var filters: some View {
        HStack(spacing: 8) {
            Button {
                favorites.toggle()
            } label: {
                Image(systemName: favorites ? "star.fill" : "star")
                    .foregroundStyle(favorites ? palette.mint : Color.secondary)
                    .frame(width: 46, height: 46).contentShape(Rectangle())
            }
            .accessibilityLabel(soundText("Favorites"))
            .accessibilityAddTraits(favorites ? .isSelected : [])
            .accessibilityIdentifier("sound.favorites")
            .help(soundText("Favorites"))
            Menu {
                Picker(soundText("Sort"), selection: $sort) {
                    ForEach(Sort.allCases, id: \.self) { value in Text(order(value)).tag(value) }
                }.disabled(playlistID != nil)
                Divider()
                Button(soundText("Refresh library"), systemImage: "arrow.clockwise") { begin(.refresh) }
                    .disabled(busy)
            } label: {
                Label(playlistID == nil ? order(sort) : soundText("Playlist order"), systemImage: "arrow.up.arrow.down").font(.subheadline)
                    .lineLimit(1)
                    .frame(minWidth: 46, minHeight: 46).contentShape(Rectangle())
            }
            .accessibilityIdentifier("sound.sort")
            Spacer(minLength: 0)
            if narrowed {
                Button(action: clearFilters) {
                    Image(systemName: "xmark.circle.fill").frame(width: 46, height: 46)
                }
                .accessibilityLabel(soundText("Clear filters"))
                .accessibilityIdentifier("sound.filters.clear")
            }
        }
        .buttonStyle(.borderless)
    }

    private func order(_ value: Sort) -> String {
        switch value {
        case .recent: soundText("Recent")
        case .title: soundText("Name")
        case .shortest: soundText("Shortest")
        case .longest: soundText("Longest")
        case .largest: soundText("Largest files")
        }
    }

    private func summary(_ found: Int) -> String {
        let bytes = ByteCountFormatter.string(fromByteCount: catalogue.bytes, countStyle: .file)
        return soundFormat("%lld of %lld sounds", Int64(found), Int64(catalogue.count)) + " · " + bytes
    }

    private func batchSummary(_ receipt: SoundShelfBatch) -> String {
        soundFormat("Added %lld · Duplicates %lld · Failed %lld · Not processed %lld",
                    Int64(receipt.added), Int64(receipt.duplicates), Int64(receipt.failures), Int64(receipt.remaining))
    }

    private func compactBatchSummary(_ receipt: SoundShelfBatch) -> String {
        if receipt.failures + receipt.remaining > 0 {
            return soundFormat("%lld added · %lld need attention", Int64(receipt.added),
                               Int64(receipt.failures + receipt.remaining))
        }
        return soundFormat("%lld added · %lld duplicates", Int64(receipt.added), Int64(receipt.duplicates))
    }

    @ViewBuilder private func transport(_ results: [Item]) -> some View {
        VStack(spacing: 0) {
            if busy {
                HStack {
                    if let batch = batchProgress {
                        Text(soundFormat("Importing %lld of %lld sounds", Int64(min(batch.completed + 1, batch.total)), Int64(batch.total)))
                            .font(.footnote.weight(.medium)).accessibilityIdentifier("sound.batch.progress")
                        ProgressView(value: Double(batch.completed), total: Double(batch.total))
                            .frame(maxWidth: 80).accessibilityHidden(true)
                    } else {
                        ProgressView().controlSize(.small)
                        Text(soundText("Checking local files")).font(.footnote.weight(.medium))
                    }
                    Spacer(minLength: 0)
                    if dropping || activeWork != nil {
                        Button(soundText("Cancel")) {
                            activeWork?.cancel()
                            activeWork = nil
                            stopDrop()
                        }
                        .frame(minHeight: 44).accessibilityIdentifier("sound.cancel")
                    }
                }
                .padding(.horizontal, 14)
                .background(palette.raised)
            } else if let receipt = batchReceipt {
                HStack(spacing: 8) {
                    Button {
                        showingBatchReceipt = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: receipt.failures + receipt.remaining > 0 ? "exclamationmark.circle" : "checkmark.circle")
                                .foregroundStyle(receipt.failures + receipt.remaining > 0 ? Color.orange : palette.mint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(soundText("Import results")).font(.footnote.weight(.semibold))
                                Text(compactBatchSummary(receipt))
                                    .font(.caption).lineLimit(1).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.up").font(.caption)
                        }
                        .frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(Text(batchSummary(receipt)))
                    .accessibilityIdentifier("sound.batch.receipt")
                    Button {
                        batchReceipt = nil
                        batchFailedNames = [:]
                    } label: {
                        Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityLabel(soundText("Dismiss import results"))
                    .accessibilityIdentifier("sound.batch.dismiss")
                }
                .padding(.horizontal, 14)
                .background(palette.raised)
            }
            if player.id != nil {
                SoundShelfPlayerView(player: player, previous: neighbor(-1, results), next: neighbor(1, results),
                                     onStop: endPlaylist)
            }
        }
    }

    private func clearFilters() { tag = nil; favorites = false; query = ""; playlistID = nil }
    private func openPicker() {
        guard !busy, !choosingFile else { return }
        endPlaylist()
        player.pause()
        // Files clears its presentation binding before the result arrives.
        // Reserve this slot until completion, including across activation.
        choosingFile = true
        picker = true
    }

    private func insertAction(for item: Item) -> (() -> Void)? {
        guard let captured = insertion else { return nil }
        return { endPlaylist(); player.stop(); begin(.insert(item, captured)) }
    }

    private func neighbor(_ delta: Int, _ items: [Item]) -> (() -> Void)? {
        if let run = playlistRun, player.id == run.ticket.soundID {
            let direction: SoundPlaylistPlayback.Direction = delta < 0 ? .backward : .forward
            guard !busy, let list = playlists?[run.playlistID],
                  run.candidate(direction, membership: list.members, available: Set(allSounds.map(\.id))) != nil
            else { return nil }
            return { advancePlaylist(direction, after: run.ticket, automatic: false) }
        }
        guard !busy, let current = items.firstIndex(where: { $0.id == player.id }),
              items.indices.contains(current + delta) else { return nil }
        let item = items[current + delta]
        return { play(item) }
    }

    private func play(_ item: Item) {
        guard !busy else { return }
        if player.id == item.id { player.togglePlayback() }
        else { endPlaylist(); player.pause(); begin(.play(item)) }
    }

    private func begin(_ work: Work) {
        guard !busy else { return }
        failure = nil
        job = Request(work)
    }

    private func stopDrop() {
        accepting = nil
        promise?.cancel()
        promise = nil
        dropping = false
    }

    private func accept(_ providers: [NSItemProvider]) -> Bool {
        guard providers.count == 1, let provider = providers.first, !busy, !choosingFile,
              provider.hasItemConformingToTypeIdentifier(UTType.audio.identifier) else { return false }
        let key = UUID()
        accepting = key
        dropping = true
        failure = nil
        promise = provider.loadTransferable(type: SoundShelfDrop.self) { result in
            Task { @MainActor in
                guard accepting == key else { return }
                dropping = false
                promise = nil
                accepting = nil
                switch result {
                case .success(let drop): begin(.dropped(drop))
                case .failure(let error): failure = soundIssue(error)
                }
            }
        }
        return true
    }

    private func perform(_ step: Request) async throws -> Outcome {
        try Task.checkCancellation()
        switch step.work {
        case .refresh:
            return .reload
        case .add(let urls):
            let requestID = step.id
            let receipt = try await store.addBatch(urls) { @MainActor @Sendable progress in
                guard job?.id == requestID else { return }
                batchProgress = progress
            }
            return .batch(receipt)
        case .dropped(let drop):
            _ = try await store.add(drop.url, title: drop.title)
            withExtendedLifetime(drop) {}
            return .added
        case .favorite(let item):
            _ = try await store.update(item, title: item.title, tags: item.tags, favorite: !item.favorite)
            return .reload
        case .remove(let item):
            try await store.remove(item)
            return .reload
        case .play(let item):
            let url = try await store.url(for: item)
            guard !Task.isCancelled, job?.id == step.id, phase == .active else { throw CancellationError() }
            try player.play(url, id: item.id, title: item.title)
            return .played
        case .playlistPlay(let item, let ticket, let automatic):
            guard playlistRun?.ticket == ticket, playlistMayPlay else { throw CancellationError() }
            let url = try await store.url(for: item)
            guard !Task.isCancelled, job?.id == step.id, playlistMayPlay,
                  let run = playlistRun, run.ticket == ticket, playlistID == run.playlistID,
                  playlists?[run.playlistID]?.members == run.membership else { throw CancellationError() }
            try player.play(url, id: item.id, title: item.title, ticket: ticket, continuationOnly: automatic)
            return .played
        case .insert(let item, let captured):
            let url = try await store.url(for: item)
            guard !Task.isCancelled, job?.id == step.id, phase == .active else { throw CancellationError() }
            try await captured.insert(url)
            return .inserted
        case .insertBatch(let admission, let insert):
            let requestID=step.id
            try await store.insertTimelineBatch(admission) { urls in
                guard !Task.isCancelled,job?.id==requestID,phase == .active else { throw CancellationError() }
                try await insert(urls)
            }
            return .inserted
        }
    }

    private func execute(_ step: Request) async {
        guard !Task.isCancelled, job?.id == step.id else { return }
        defer {
            if job?.id == step.id {
                activeWork = nil
                batchProgress = nil
                // Reopen with a fresh snapshot after a disappearing sheet.
                // A cancelled request must never be replayed.
                job = Task.isCancelled ? Request(.refresh) : nil
            }
        }
        do {
            // Cancel only the requested operation. Wait for its actual result
            // before unlocking the UI. A completed atomic rename takes
            // precedence over cancellation and still needs a fresh listing.
            let task = Task { @MainActor in try await perform(step) }
            if step.work.canCancel { activeWork = task }
            let outcome = try await withTaskCancellationHandler(operation: {
                try await task.value
            }, onCancel: { task.cancel() })
            guard !Task.isCancelled, job?.id == step.id else { return }
            activeWork = nil
            switch outcome {
            case .reload: break
            case .added: clearFilters()
            case .batch(let receipt):
                if case .add(let urls) = step.work {
                    batchFailedNames = Dictionary(uniqueKeysWithValues: receipt.failureReasons.keys.compactMap { index in
                        guard urls.indices.contains(index) else { return nil }
                        // Session-only basename, never a path or persisted log.
                        return SoundShelfBatch.safeFailureName(urls[index].lastPathComponent).map { (index, $0) }
                    })
                }
                batchReceipt = receipt
                if receipt.added > 0 { clearFilters() }
            case .played: return
            case .inserted: dismiss(); return
            }
            let rows = try await store.list()
            let index = await Task.detached(priority: .userInitiated) { SoundShelfSearch(rows) }.value
            guard !Task.isCancelled, job?.id == step.id else { return }
            if let id = player.id {
                if let row = rows.first(where: { $0.id == id }) { player.updateTitle(row.title, id: id) }
                else { endPlaylist(); player.stop() }
            }
            catalogue = index
            if let tag { self.tag = index.displayTag(matching: tag) }
            loaded = true
        } catch is CancellationError {
            if case let .playlistPlay(_, ticket, _) = step.work, playlistRun?.ticket == ticket { endPlaylist() }
            return
        } catch {
            if case let .playlistPlay(_, ticket, _) = step.work, playlistRun?.ticket == ticket { endPlaylist() }
            if !Task.isCancelled, job?.id == step.id { failure = soundIssue(error) }
        }
    }
}
