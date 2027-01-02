import SwiftUI

struct StudioStart<TaskControl: View>: View {
    @Environment(\.editorPalette) private var palette
    @Environment(\.dynamicTypeSize) private var typeSize
    let photos: () -> Void
    let files: () -> Void
    let studio: () -> Void
    let projects: () -> Void
    let settings: () -> Void
    let fastCrop: () -> Void
    var cropQueueLabel: String? = nil
    @ViewBuilder let taskControl: () -> TaskControl
    @State private var choosingMarkup=false
#if DEBUG
    @State private var debugMarkup:[PickerOwnedFile]=[]
    @State private var debugMarkupOpen=false
#endif

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    taskControl()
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
                .background {
                    // Normalize the glow to the hero bounds. A fixed 180pt radius
                    // leaves colored pixels at the top/bottom of a shorter hero,
                    // producing a visible rectangular seam. The ellipse reaches
                    // zero before every edge, including compact landscape layouts.
                    GeometryReader { geometry in
                        let size = geometry.size
                        let diameter = max(1, min(size.width, size.height))
                        RadialGradient(stops: [
                            .init(color: palette.lavender.opacity(0.14), location: 0),
                            .init(color: palette.lavender.opacity(0.075), location: 0.45),
                            .init(color: palette.lavender.opacity(0.025), location: 0.72),
                            .init(color: .clear, location: 1)
                        ], center: .center, startRadius: 0, endRadius: diameter * 0.47)
                        .frame(width: diameter, height: diameter)
                        .scaleEffect(x: size.width / diameter, y: size.height / diameter)
                        .frame(width: size.width, height: size.height)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                action("Video editor", detail: "Import photos and videos from Photos",
                       symbol: "video.fill", accent: palette.mint, perform: photos)
                    .accessibilityIdentifier("home.videoEditor")
                action("Photo studio", detail: "AI cutout, filters and transparent PNG",
                       symbol: "person.crop.rectangle.stack.fill", accent: palette.lavender, perform: studio)
                VStack(spacing:4) {
                    action("Fast Photo", detail:"Crop borders, draw and make stickers • one photo selection",
                           symbol:"wand.and.stars",accent:palette.lavender,perform:{choosingMarkup=true})
                    Button(action:fastCrop) {
                        HStack(spacing:8) {
                            Image(systemName:"square.stack").font(.subheadline)
                            Text(cropQueueLabel ?? String(localized:"Background crop · up to 50 photos")).font(.caption.weight(.semibold))
                                .fixedSize(horizontal:false,vertical:true)
                            Spacer(minLength:0)
                            Image(systemName:"chevron.right").font(.caption)
                        }.frame(minHeight:44).padding(.horizontal,14).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                      .foregroundStyle(palette.mint)
                      .accessibilityIdentifier("home.fastcrop")
                      .accessibilityHint("Opens the recoverable background crop queue.")
                }
                Button(action: files) {
                    Label("Import video, photo or audio from Files", systemImage: "folder")
                        .font(.subheadline.weight(.medium)).frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(.plain)
                Label("Your projects stay on this device", systemImage: "internaldrive")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }.padding(.horizontal, 18).padding(.vertical, 10)
                .frame(maxWidth: 580).frame(maxWidth: .infinity)
        }.modifier(FastMarkupLauncher(choosing:$choosingMarkup))
#if DEBUG
            .onAppear {
                if ProcessInfo.processInfo.arguments.contains("--angel-fastphoto-matte-ui-test"),debugMarkup.isEmpty,
                   let source=try? MarkupQualification.darkHeaderSource() {
                    debugMarkup=[source];debugMarkupOpen=true
                } else if ProcessInfo.processInfo.arguments.contains("--angel-markup-demo"),debugMarkup.isEmpty,
                   let sources=try? (0..<4).map({ _ in try MarkupQualification.source() }) {
                    debugMarkup=sources;debugMarkupOpen=true
                }
            }
            .fullScreenCover(isPresented:$debugMarkupOpen) {
                if debugMarkup.count==4 {FastMarkup(qualificationSources:debugMarkup,seed:MarkupQualification.document())}
                else if let source=debugMarkup.first {FastMarkup(qualificationCropSource:source)}
            }
#endif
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
