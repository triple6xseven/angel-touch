import SwiftUI
import EditingCore

struct StudioControls: View {
    @ObservedObject var session: StudioSession
    let tool: StudioTool
    @Binding var brush: StudioBrush
    @Binding var brushSize: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch tool {
            case .cutout: cutout
            case .looks: looks
            case .adjust:
                slider("Exposure", \.exposure, -2...2)
                slider("Contrast", \.contrast, -1...1)
                slider("Saturation", \.saturation, -1...1)
                slider("Warmth", \.warmth, -1...1)
                slider("Vignette", \.vignette)
            case .crop: crop
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var cutout: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Cutout tool", selection: $brush) {
                ForEach(StudioBrush.allCases, id: \.self) { mode in Text(mode.rawValue).tag(mode) }
            }.pickerStyle(.segmented)
                .onChange(of: brush) { _, _ in
                    if session.pickingMore { session.showAllForPicking(false) }
                }
            if brush == .select {
                if session.pickingMore {
                    Button("Cancel adding a subject") { session.showAllForPicking(false) }
                        .buttonStyle(.bordered)
                } else {
                    HStack {
                        Button { session.select(nil) } label: {
                            Label(session.recipe.hasMask ? "All subjects" : "Remove background", systemImage: "sparkles")
                                .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(EditorPalette.ground)
                                .background(EditorPalette.mint, in: RoundedRectangle(cornerRadius: 12))
                        }.buttonStyle(.plain)
                        if let points = session.recipe.subjects, !points.isEmpty {
                            Button("Add", systemImage: "plus") { session.showAllForPicking(true) }
                                .buttonStyle(.bordered).accessibilityLabel("Add another subject")
                        }
                    }
                }
                Text(session.pickingMore ? "Tap another subject to keep both."
                     : "Tap one subject to keep it, or let AI find all subjects on device.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("Brush").font(.subheadline.weight(.medium))
                    Slider(value: $brushSize, in: 0.008...0.28)
                        .accessibilityLabel("Brush size")
                    Circle().fill(brush == .erase ? Color.pink : EditorPalette.mint)
                        .frame(width: 4 + brushSize * 95, height: 4 + brushSize * 95)
                        .frame(width: 34)
                }
                Text(brush == .erase ? "Paint over the areas you want to hide." : "Paint to bring back the original pixels.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if session.recipe.hasMask && !session.pickingMore {
                backdrop
                slider("Edge", \.edge, -1...1)
                slider("Outline", \.outline)
                Button("Clear cutout", systemImage: "xmark.circle") { session.clearMask(); brush = .select }
                    .font(.subheadline).frame(minHeight: 44)
            }
        }
    }

    private var backdrop: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(PhotoBackdrop.allCases) { background in
                    Button {
                        session.change { $0.edit.backdrop = background }
                    } label: {
                        VStack(spacing: 4) {
                            swatch(background)
                                .frame(width: 36, height: 36).clipShape(Circle())
                                .overlay { Circle().strokeBorder(.white.opacity(0.22)) }
                                .padding(3).overlay {
                                    if session.edit.backdrop == background {
                                        Circle().strokeBorder(EditorPalette.mint, lineWidth: 2)
                                    }
                                }
                            Text(background.title).font(.caption2.weight(.medium))
                        }.frame(minWidth: 46)
                    }.buttonStyle(.plain).accessibilityLabel("Background " + background.title)
                        .accessibilityAddTraits(session.edit.backdrop == background ? .isSelected : [])
                }
            }.padding(.vertical, 3)
        }
    }

    @ViewBuilder private func swatch(_ value: PhotoBackdrop) -> some View {
        switch value {
        case .clear: TransparencyGrid()
        case .blur:
            if let original = session.thumbnails[.original] {
                Image(decorative: original, scale: 1).resizable().blur(radius: 3)
            } else { Image(systemName: "drop") }
        case .white: Color.white
        case .charcoal: Color(red: 0.10, green: 0.11, blue: 0.15)
        case .sky: Color(red: 0.54, green: 0.79, blue: 1)
        case .peach: Color(red: 1, green: 0.74, blue: 0.62)
        }
    }

    private var looks: some View {
        VStack(spacing: 12) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(PhotoLook.allCases) { look in
                        Button {
                            session.change { $0.edit.look = look }
                        } label: {
                            VStack(spacing: 6) {
                                Group {
                                    if let thumb = session.thumbnails[look] {
                                        Image(decorative: thumb, scale: 1).resizable()
                                    } else { EditorPalette.raised }
                                }
                                .frame(width: 76, height: 76)
                                .clipShape(RoundedRectangle(cornerRadius: 13))
                                .overlay {
                                    if session.edit.look == look {
                                        RoundedRectangle(cornerRadius: 13).strokeBorder(EditorPalette.mint, lineWidth: 3)
                                    }
                                }
                                Text(look.title).font(.caption.weight(.medium))
                            }
                        }.buttonStyle(.plain).accessibilityAddTraits(session.edit.look == look ? .isSelected : [])
                    }
                }
            }
            slider("Strength", \.intensity, reset: 1).disabled(session.edit.look == .original)
        }
    }

    private var crop: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Aspect ratio", selection: Binding(get: { session.edit.crop }, set: { value in
                session.change { $0.edit.crop = value; $0.edit.offsetX = 0; $0.edit.offsetY = 0 }
            })) {
                ForEach(PhotoCrop.allCases) { ratio in Text(ratio.title).tag(ratio) }
            }.pickerStyle(.segmented)
            HStack {
                Button("Rotate", systemImage: "rotate.right") {
                    let delta = session.edit.mirrored ? -1 : 1
                    session.change {
                        $0.edit.quarterTurns += delta
                        let oldX = $0.edit.offsetX
                        $0.edit.offsetX = -$0.edit.offsetY
                        $0.edit.offsetY = oldX
                    }
                }
                Button("Flip", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                    session.change { $0.edit.mirrored.toggle(); $0.edit.offsetX.negate() }
                }
                Button("Center", systemImage: "scope") {
                    session.change { $0.edit.offsetX = 0; $0.edit.offsetY = 0 }
                }
            }.font(.caption.weight(.medium)).buttonStyle(.bordered)
            slider("Zoom", \.zoom, 1...4, reset: 1)
            Text("Drag the photo to move it inside the frame.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func slider(_ label: String, _ key: WritableKeyPath<PhotoEdit, Double>,
                        _ range: ClosedRange<Double> = 0...1, reset: Double = 0) -> some View {
        let binding = Binding(get: { session.edit[keyPath: key] }, set: { value in
            session.change { $0.edit[keyPath: key] = value }
        })
        return HStack(spacing: 8) {
            Text(label).font(.caption.weight(.semibold)).frame(minWidth: 66, alignment: .leading)
            Slider(value: binding, in: range, onEditingChanged: { active in
                if active { session.startGesture() } else { session.endGesture() }
            }).accessibilityLabel(label)
            Button { binding.wrappedValue = reset } label: {
                Text(String(format: "%.2f", binding.wrappedValue))
                    .font(.caption.monospacedDigit()).frame(minWidth: 44, minHeight: 44)
            }.accessibilityLabel("Reset " + label).accessibilityValue(String(format: "%.2f", binding.wrappedValue))
        }
    }
}
