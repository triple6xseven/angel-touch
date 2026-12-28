import SwiftUI

struct StudioStart: View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    let photos: () -> Void
    let files: () -> Void
    let studio: () -> Void
    let projects: () -> Void
    let settings: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    if typeSize.isAccessibilitySize {
                        Label("On device", systemImage: "lock.shield")
                            .labelStyle(.iconOnly).foregroundStyle(palette.mint)
                    } else {
                        Label("On device", systemImage: "lock.shield").foregroundStyle(palette.mint)
                    }
                    Spacer()
                    Button(action: projects) {
                        if typeSize.isAccessibilitySize {
                            Label("Projects", systemImage: "square.stack").labelStyle(.iconOnly)
                                .frame(width: 44, height: 44)
                        } else {
                            Label("Projects", systemImage: "square.stack").frame(minHeight: 44)
                        }
                    }.buttonStyle(.plain)
                    Button(action: settings) {
                        Image(systemName: "gearshape").font(.headline)
                            .frame(width: 44, height: 44)
                    }.buttonStyle(.plain).accessibilityLabel("Settings")
                }.font(.subheadline.weight(.semibold))
                VStack(spacing: 0) {
                    PixelAngelMark(palette: palette).frame(height: 94)
                    Text("Angel Touch").font(.system(.largeTitle, design: .rounded, weight: .heavy))
                        .tracking(-1.3)
                    Text("Local editing • No watermark")
                        .font(.subheadline).foregroundStyle(.secondary).padding(.top, 5)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 14)
                .background(RadialGradient(colors: [palette.lavender.opacity(0.14), .clear],
                                           center: .center, startRadius: 0, endRadius: 180))
                action("Video editor", detail: "Import photos and videos from Photos",
                       symbol: "video.fill", accent: palette.mint, perform: photos)
                action("Photo studio", detail: "AI cutout, filters and transparent PNG",
                       symbol: "person.crop.rectangle.stack.fill", accent: palette.lavender, perform: studio)
                Button(action: files) {
                    Label("Import video, photo or audio from Files", systemImage: "folder")
                        .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(.plain)
                Label("Your projects stay on this device", systemImage: "internaldrive")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }.padding(.horizontal, 18).padding(.vertical, 10)
                .frame(maxWidth: 580).frame(maxWidth: .infinity)
        }
    }

    private func action(_ name: LocalizedStringKey, detail: LocalizedStringKey, symbol: String, accent: Color,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.title2).foregroundStyle(palette.ground)
                    .frame(width: 50, height: 50)
                    .background(accent, in: RoundedRectangle(cornerRadius: 15))
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).font(.title3.bold())
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.headline).foregroundStyle(accent)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(LinearGradient(colors: [accent.opacity(0.14), palette.panel],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 21))
            .overlay { RoundedRectangle(cornerRadius: 21).strokeBorder(accent.opacity(0.25)) }
        }.buttonStyle(.plain)
    }
}
