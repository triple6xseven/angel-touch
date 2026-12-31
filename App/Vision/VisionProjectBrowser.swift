// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// The Vision project library consumes only existing WorkspaceDraft summaries.
/// It never lists or reads files itself, creates media, or assumes disk usage.
/// Opening a card invokes the same host's actual open action.
struct VisionProjectBrowser<TaskControl: View>: View {
    let drafts: [WorkspaceDraft]
    let busy: String?
    let newProject: () -> Void
    let open: (String) -> Void
    let home: () -> Void
    let settings: () -> Void
    let manage: () -> Void
    let studio: () -> Void
    let cancel: () -> Void
    @ViewBuilder let taskControl: () -> TaskControl
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var query = ""

    @State private var scope:VisionLibraryScope = .all
    @State private var pageLimit=48

    var body: some View {
        let page=VisionLibrarySearch.page(rows:drafts,query:query,scope:scope,limit:pageLimit,
            title:{$0.title},clipCount:{$0.clipCount},references:{$0.mediaReferences})
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    summary
                    search
                    HStack {
                        Picker("Filter projects",selection:$scope) {
                            ForEach(VisionLibraryScope.allCases,id:\.self) { Text($0.rawValue).tag($0) }
                        }.pickerStyle(.menu).frame(minHeight:44)
                         .accessibilityIdentifier("vision.library.scope")
                        Spacer()
                        Text("\(page.total) matches").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }.padding(.horizontal,6)
                    if let busy {
                        HStack(spacing:8) {
                            ProgressView()
                            Text(busy).font(.subheadline)
                            Spacer()
                            Button("Cancel",action:cancel).frame(minHeight:44)
                        }.padding(8).modifier(VisionPanel())
                    }
                    if let featured=page.rows.first {
                        card(drafts[featured.index],featured:true,matchingFilename:featured.matchingFilename)
                        HStack {
                            Text("Recent projects").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            Spacer()
                            Button("Manage",action:manage).foregroundStyle(VisionChrome.accent)
                                .frame(minHeight:44)
                        }
                        let columns = [GridItem(.adaptive(minimum:typeSize.isAccessibilitySize ? 310 : 146),spacing:12)]
                        LazyVGrid(columns:columns,spacing:12) {
                            ForEach(Array(page.rows.dropFirst()),id:\.index) { match in
                                card(drafts[match.index],featured:false,matchingFilename:match.matchingFilename)
                            }
                        }
                        if page.rows.count<page.total {
                            Button("Show more") { pageLimit=min(page.total,pageLimit+48) }
                                .frame(maxWidth:.infinity,minHeight:44).buttonStyle(.bordered)
                        }
                    } else if drafts.isEmpty {
                        ContentUnavailableView("No saved projects",systemImage:"film.stack",
                            description:Text("Create a project to begin."))
                    } else if query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                        ContentUnavailableView("No matching projects",systemImage:"line.3.horizontal.decrease.circle")
                    } else {
                        ContentUnavailableView.search(text:query)
                    }
                }.padding(12)
            }.scrollDismissesKeyboard(.interactively)
            bottomTabs
        }
        .background(VisionChrome.ground.ignoresSafeArea())
        .environment(\.editorPalette,VisionChrome.palette)
        .tint(VisionChrome.accent)
        .accessibilityIdentifier("vision.projectLibrary")
        .onChange(of:query) { _,_ in pageLimit=48 }
        .onChange(of:scope) { _,_ in pageLimit=48 }
    }

    private var header: some View {
        ViewThatFits(in:.horizontal) {
            HStack(spacing:8) { brand; Spacer(minLength:4); createButton }
            VStack(alignment:.leading,spacing:8) { brand; createButton }
        }.padding(12)
    }

    private var brand: some View {
        HStack(spacing:8) {
            VisionWingMark()
            Text("Angel Touch").font(.title2.bold()).accessibilityAddTraits(.isHeader)
        }
    }

    private var createButton: some View {
        Button(action:newProject) {
            Label("New project",systemImage:"plus")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(VisionChrome.ground)
                .padding(.horizontal,14).frame(minHeight:44)
                .background(VisionChrome.accent,in: RoundedRectangle(cornerRadius:10))
        }.buttonStyle(.plain).disabled(busy != nil)
    }

    private var summary: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment:.leading,spacing:8)) : AnyLayout(HStackLayout(spacing:8))
        return layout {
            // This is a genuine count, not the total disk usage in the mockup.
            VStack(alignment:.leading,spacing:6) {
                Label("Local projects",systemImage:"internaldrive").font(.subheadline.weight(.semibold))
                Text(drafts.count.formatted()).font(.title3.monospacedDigit().weight(.medium))
            }.frame(maxWidth:.infinity,minHeight:64,alignment:.leading).padding(10).modifier(VisionPanel())
            HStack(spacing:6) {
                VStack(alignment:.leading,spacing:6) {
                    Text("Workspace tasks").font(.subheadline.weight(.semibold))
                    Text(busy == nil ? "Open status" : "In progress").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength:0)
                taskControl()
            }.frame(maxWidth:.infinity,minHeight:64,alignment:.leading).padding(10).modifier(VisionPanel())
        }
    }

    private var search: some View {
        HStack(spacing:8) {
            Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
            TextField("Search projects or media names",text:$query).submitLabel(.search)
                .accessibilityIdentifier("vision.library.search")
            if !query.isEmpty {
                Button { query="" } label: {
                    Image(systemName:"xmark.circle.fill").frame(width:44,height:44)
                }.buttonStyle(.plain).accessibilityLabel("Clear search")
            }
        }.padding(.horizontal,12).frame(minHeight:44).modifier(VisionPanel())
    }

    private func card(_ draft: WorkspaceDraft, featured: Bool, matchingFilename:String?) -> some View {
        VStack(alignment:.leading,spacing:6) {
            Button { open(draft.id) } label: {
                ZStack(alignment:.bottomTrailing) {
                    Group {
                        if let cover=draft.cover {
                            TimelineThumbnailView(asset:cover.asset,sourceTick:cover.tick,purpose:.projectCover)
                        } else {
                            ZStack {
                                VisionChrome.raised
                                Image(systemName:draft.clipCount == nil ? "exclamationmark.triangle" : "film.stack")
                                    .font(.title2).foregroundStyle(.secondary)
                            }
                        }
                    }.aspectRatio(16.0/9.0,contentMode:.fit)
                        .clipShape(RoundedRectangle(cornerRadius:12))
                    if draft.clipCount != nil {
                        Text(duration(draft.durationTicks)).font(.caption.monospacedDigit().weight(.medium))
                            .padding(6).background(.black.opacity(0.75),in: RoundedRectangle(cornerRadius:7))
                            .padding(6)
                    }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(busy != nil)
                .accessibilityLabel("Open project " + draft.title)
            HStack {
                VStack(alignment:.leading,spacing:3) {
                    Text(draft.title).font(featured ? .title2.bold() : .headline).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    if let matchingFilename {
                        Text(matchingFilename).font(.caption2).foregroundStyle(VisionChrome.accent).lineLimit(1)
                    }
                    if draft.clipCount == nil { Text("Recovery required").font(.caption).foregroundStyle(.orange) }
                    else { Text(draft.modified.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer(minLength:0)
                // Existing manager owns rename/copy/backup/deletion confirmations.
                Button(action:manage) { Image(systemName:"ellipsis").frame(width:44,height:44) }
                    .buttonStyle(.plain).accessibilityLabel("Open project management")
            }.padding(.horizontal,6).padding(.bottom,5)
        }.padding(6).modifier(VisionPanel())
    }

    private var bottomTabs: some View {
        // Buttons route to verified existing destinations; do not imply that
        // a separate asset browser or metadata search engine already exists.
        HStack(spacing:6) {
            tab("Home","house",home)
            tab("Projects","folder",manage)
            tab("Photo studio","camera.filters",studio)
            tab("Settings","gearshape",settings)
        }.padding(8).background(VisionChrome.panel)
    }
    private func tab(_ title:String,_ icon:String,_ action:@escaping ()->Void)->some View {
        Button(action:action) {
            VStack(spacing:4) {
                Image(systemName:icon).font(.title3)
                Text(title).font(.caption2.weight(.medium)).lineLimit(1)
            }.frame(maxWidth:.infinity,minHeight:44)
        }.buttonStyle(.plain)
    }
    private func duration(_ ticks:Int64)->String {
        let seconds = max(0,ticks)/Int64(Project.timescale)
        return String(format:"%lld:%02lld",seconds/60,seconds%60)
    }
}
