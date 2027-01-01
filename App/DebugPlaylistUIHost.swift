#if DEBUG
import SwiftUI
import EditingCore

/// This launch route deliberately bypasses the real project and personal
/// sound catalogue. Both the file store and preferences are isolated.
@MainActor
struct DebugPlaylistUIHost: View {
    private struct Setup {
        let store:SoundShelfStore
        let defaults:UserDefaults
    }
    @State private var setup:Setup?
    @State private var failure:String?
    var body:some View {
        Group {
            if let setup {
                SoundShelfView()
                    .environment(\.soundShelfStore,setup.store)
                    .environment(\.soundPlaylistDefaults,setup.defaults)
                    .defaultAppStorage(setup.defaults)
            } else if let failure {
                Text(verbatim:failure).accessibilityIdentifier("sound.fixture.failure")
            } else { ProgressView() }
        }.task {
            guard setup==nil,failure==nil else { return }
            do { setup=try await makeFixture() }
            catch { failure=error.localizedDescription }
        }
    }

    private func makeFixture() async throws->Setup {
        let key="Angel-Playlist-UI-"+UUID().uuidString
        guard let defaults=UserDefaults(suiteName:key) else { throw SoundShelf.Issue.unavailable }
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(key,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        let shelf=SoundShelfStore(root:root.appendingPathComponent("Library",isDirectory:true))
        let source=try DemoFixture.makeAudio()
        defer { DemoFixture.discardAudio(at:source) }
        let bytes=try Data(contentsOf:source)
        guard bytes.count>48 else { throw SoundShelf.Issue.unavailable }
        for (index,title) in ["Kick one","Kick two","Voice note"].enumerated() {
            var variant=bytes;variant[48] ^= UInt8(index)
            let url=root.appendingPathComponent("fixture-\(index).wav")
            try variant.write(to:url,options:.withoutOverwriting)
            let item=try await shelf.add(url,title:title)
            if index<2 { _=try await shelf.update(item,title:title,tags:["Kick"],favorite:true) }
            try FileManager.default.removeItem(at:url)
        }
        return Setup(store:shelf,defaults:defaults)
    }
}
#endif
