import SwiftUI

/// A still, scalable version of the wing and halo motif from the app icon.
private struct Halo: View {
    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 300, size.height / 144)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            context.scaleBy(x: scale, y: scale)
            let mint = EditorPalette.mint
            let lilac = EditorPalette.lavender
            let light = Gradient(colors: [.white, lilac, mint])
            for side: CGFloat in [-1, 1] {
                var wing = context
                wing.scaleBy(x: side, y: 1)
                for i in 0..<4 {
                    let y = CGFloat(i) * 13 + 7
                    let x = CGFloat(i) * 8 + 30
                    let tip = 104 - CGFloat(i) * 8
                    var feather = Path()
                    feather.move(to: CGPoint(x: x, y: y))
                    feather.addQuadCurve(to: CGPoint(x: tip, y: y - 59),
                                         control: CGPoint(x: tip - 21, y: y - 12))
                    feather.addQuadCurve(to: CGPoint(x: x, y: y + 8),
                                         control: CGPoint(x: tip + 5, y: y - 4))
                    feather.closeSubpath()
                    wing.fill(feather, with: .linearGradient(light, startPoint: CGPoint(x: tip, y: y - 53),
                                                            endPoint: CGPoint(x: x, y: y + 6)))
                }
                for (x,y,r): (CGFloat,CGFloat,CGFloat) in [(122,-4,4), (77,-43,3), (33,-19,2), (23,48,3)] {
                    wing.fill(Path(CGRect(x: x-r, y: y-1, width: r*2, height: 2)), with: .color(mint))
                    wing.fill(Path(CGRect(x: x-1, y: y-r, width: 2, height: r*2)), with: .color(.white))
                }
            }
            let halo = Path(ellipseIn: CGRect(x: -25, y: -40, width: 50, height: 13))
            context.stroke(halo, with: .color(.yellow.opacity(0.9)), lineWidth: 3)
            var tile = context
            tile.translateBy(x: 0, y: 12)
            tile.rotate(by: .degrees(45))
            tile.stroke(Path(roundedRect: CGRect(x: -19, y: -19, width: 38, height: 38), cornerRadius: 6),
                        with: .linearGradient(light, startPoint: CGPoint(x: -20, y: -18),
                                              endPoint: CGPoint(x: 19, y: 20)), lineWidth: 2.5)
            context.draw(Image(systemName: "play.fill"), at: CGPoint(x: 1, y: 12))
        }
        .foregroundStyle(.white)
        .shadow(color: EditorPalette.lavender.opacity(0.35), radius: 12)
        .accessibilityHidden(true)
    }
}

struct StudioStart: View {
    let photos: () -> Void
    let files: () -> Void
    let studio: () -> Void
    let projects: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("On device", systemImage: "lock.shield")
                        .foregroundStyle(EditorPalette.mint)
                    Spacer()
                    Button(action: projects) {
                        Label("Projects", systemImage: "square.stack").frame(minHeight: 44)
                    }.buttonStyle(.plain)
                }.font(.subheadline.weight(.semibold))
                VStack(spacing: 0) {
                    Halo().frame(height: 148)
                    Text("Angel Touch").font(.system(.largeTitle, design: .rounded, weight: .heavy))
                        .tracking(-1.3)
                    Text("Local editing • No watermark")
                        .font(.subheadline).foregroundStyle(.secondary).padding(.top, 5)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 22)
                .background(RadialGradient(colors: [EditorPalette.lavender.opacity(0.14), .clear],
                                           center: .center, startRadius: 0, endRadius: 180))
                action("Video editor", detail: "Import photos and videos from Photos",
                       symbol: "video.fill", accent: EditorPalette.mint, perform: photos)
                action("Photo studio", detail: "AI cutout, filters and transparent PNG",
                       symbol: "person.crop.rectangle.stack.fill", accent: EditorPalette.lavender, perform: studio)
                Button(action: files) {
                    Label("Import video, photo or audio from Files", systemImage: "folder")
                        .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(.plain)
            }.padding(.horizontal, 22).padding(.vertical, 12)
                .frame(maxWidth: 580).frame(maxWidth: .infinity)
        }
    }

    private func action(_ name: LocalizedStringKey, detail: LocalizedStringKey, symbol: String, accent: Color,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.title2).foregroundStyle(EditorPalette.ground)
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
            .padding(18)
            .background(LinearGradient(colors: [accent.opacity(0.14), EditorPalette.panel],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 21))
            .overlay { RoundedRectangle(cornerRadius: 21).strokeBorder(accent.opacity(0.25)) }
        }.buttonStyle(.plain)
    }
}
