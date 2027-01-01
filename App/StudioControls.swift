import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import EditingCore

struct StudioControls: View {
    @Environment(\.editorPalette) private var palette
    @AppStorage(AdjustmentRulerPreference.storageKey) private var precisionRulers =
        AdjustmentRulerPreference.defaultEnabled
    @ObservedObject var session: StudioSession
    let tool: StudioTool
    @Binding var brush: StudioBrush
    @Binding var brushSize: Double
    @State private var choosingPhoto = false
    @State private var choosingFile = false
    @State private var backgroundPhoto: PhotosPickerItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch tool {
            case .cutout: cutout
            case .markup: EmptyView() // The shared Photo Studio markup shelf owns these controls.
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
            // The chosen operation is explicit; a background fill is never
            // represented as a colored eraser brush.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(StudioBrush.allCases, id: \.self) { mode in
                        Button {
                            if session.pickingSubjects { session.showAllForPicking(false) }
                            brush = mode
                        } label: {
                            Text(LocalizedStringKey(mode.rawValue))
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .frame(minHeight: 44)
                                .foregroundStyle(brush == mode ? palette.mint : .primary)
                                .background(brush == mode ? palette.mint.opacity(0.18) : palette.raised,
                                            in: RoundedRectangle(cornerRadius: 12))
                        }.buttonStyle(.plain)
                            .accessibilityAddTraits(brush == mode ? .isSelected : [])
                    }
                }
            }
            if brush == .select {
                if session.pickingSubjects {
                    Button("Cancel subject selection") { session.showAllForPicking(false) }
                        .buttonStyle(.bordered)
                } else {
                    HStack {
                        Button { session.select(nil) } label: {
                            Label(LocalizedStringKey(session.recipe.hasMask ? "All subjects" : "Remove background"), systemImage: "sparkles")
                                .font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 44)
                                .foregroundStyle(palette.ground)
                                .background(palette.mint, in: RoundedRectangle(cornerRadius: 12))
                        }.buttonStyle(.plain)
                        if let points = session.recipe.subjects, !points.isEmpty {
                            Button("Add", systemImage: "plus") { session.showAllForPicking(true) }
                                .buttonStyle(.bordered).accessibilityLabel("Add another subject")
                        }
                    }
                }
                if session.recipe.hasMask && !session.pickingSubjects {
                    Button("Choose different subject", systemImage: "viewfinder") { session.chooseDifferentSubject() }
                        .buttonStyle(.bordered).frame(minHeight: 44)
                        .accessibilityIdentifier("photo.replaceSubject")
                }
                Text(LocalizedStringKey(session.subjectPicking == .replace
                    ? "Tap the subject to keep. Existing mask is unchanged until the new selection succeeds."
                    : session.subjectPicking == .add ? "Tap another subject to keep both."
                    : "Tap one subject to keep it, or let AI find all subjects on device."))
                    .font(.caption).foregroundStyle(.secondary)
            } else if brush.isMaskBrush {
                HStack {
                    Text("Brush").font(.subheadline.weight(.medium))
                    AdjustmentRuler(value: $brushSize, range: 0.008...0.28, neutral: 0.085, label: "Brush size")
                        .accessibilityLabel("Brush size")
                    Circle().fill(brush == .erase ? Color.pink : EditorPalette.classic.mint)
                        .frame(width: 4 + brushSize * 95, height: 4 + brushSize * 95)
                        .frame(width: 34)
                }
                Text(LocalizedStringKey(brush == .erase
                    ? "Erase removes opacity and reveals the stage underneath."
                    : "Restore brings back original pixels."))
                    .font(.caption).foregroundStyle(.secondary)
                Text("Mask preview only. Export uses the selected background.")
                    .font(.caption2).foregroundStyle(.secondary)
                Button("Preview background", systemImage: "photo") { brush = .background }
                    .font(.caption.weight(.semibold)).frame(minHeight: 44)
            } else {
                Text("Background fill").font(.subheadline.weight(.semibold))
                backdrop
                if session.recipe.background == nil && session.edit.backdrop == .blur {
                    slider("Blur strength", \.backdropBlur, reset: 0.5)
                }
                if session.recipe.hasMask {
                    slider("Edge", \.edge, -1...1)
                    slider("Outline", \.outline)
                    Text("The fill appears behind the retained subject. Use Erase or Restore to change the mask.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Choose a fill now. It appears after a cutout or a manual erase.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Remove background", systemImage: "sparkles") { session.select(nil) }
                        .buttonStyle(.borderedProminent).frame(minHeight: 44)
                }
            }
            if session.recipe.hasMask && !session.pickingSubjects {
                Button("Reset cutout and background", systemImage: "xmark.circle") {
                    session.clearMask(); brush = .select
                }.font(.caption).frame(minHeight: 44)
            }
        }
    }

    private var backdrop: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                Menu {
                    Button("Choose from Photos", systemImage: "photo.on.rectangle") { choosingPhoto = true }
                    Button("Browse Files", systemImage: "folder") { choosingFile = true }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "photo.badge.plus")
                            .frame(width: 42, height: 42)
                            .background(palette.raised, in: Circle())
                            .overlay {
                                if session.recipe.background != nil {
                                    Circle().strokeBorder(palette.mint, lineWidth: 2)
                                }
                            }
                        Text("Background photo").font(.caption2.weight(.medium))
                    }
                }.accessibilityLabel("Replace background")
                ForEach(PhotoBackdrop.allCases) { background in
                    let name = LocalizedStringKey(background == .clear ? "background.clear" : background.title)
                    let active = session.recipe.background == nil && session.edit.backdrop == background
                    Button {
                        session.change { $0.background = nil; $0.edit.backdrop = background }
                    } label: {
                        VStack(spacing: 4) {
                            swatch(background)
                                .frame(width: 36, height: 36).clipShape(Circle())
                                .overlay { Circle().strokeBorder(.white.opacity(0.22)) }
                                .padding(3).overlay {
                                    if active {
                                        Circle().strokeBorder(palette.mint, lineWidth: 2)
                                    }
                                }
                            Text(name).font(.caption2.weight(.medium))
                        }.frame(minWidth: 46)
                    }.buttonStyle(.plain).accessibilityLabel(Text("Background \(Text(name))"))
                        .accessibilityAddTraits(active ? .isSelected : [])
                }
            }.padding(.vertical, 3)
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $backgroundPhoto,
                      matching: .images, preferredItemEncoding: .current)
        .onChange(of: backgroundPhoto) { _, item in
            if let item { session.replaceBackground(photo: item); backgroundPhoto = nil }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.image]) { result in
            switch result {
            case .success(let url): session.replaceBackground(fileURL: url)
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { session.issue = error.localizedDescription }
            }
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
                                    } else { palette.raised }
                                }
                                .frame(width: 76, height: 76)
                                .clipShape(RoundedRectangle(cornerRadius: 13))
                                .overlay {
                                    if session.edit.look == look {
                                        RoundedRectangle(cornerRadius: 13).strokeBorder(palette.mint, lineWidth: 3)
                                    }
                                }
                                Text(LocalizedStringKey(look.title)).font(.caption.weight(.medium))
                            }
                        }.buttonStyle(.plain).accessibilityAddTraits(session.edit.look == look ? .isSelected : [])
                    }
                }
            }
            slider("Strength", \.intensity, reset: 1).disabled(session.edit.look == .original)
        }
    }

    private var crop: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if session.borderScanning {
                    ProgressView().controlSize(.small)
                    Text("Checking photo borders").font(.caption)
                    Spacer(minLength: 0)
                    Button("Cancel") { session.cancelBorderScan() }.frame(minHeight: 44)
                } else if session.borderCandidate != nil {
                    Button("Apply detected borders", systemImage: "crop") { session.applyDetectedBorders() }
                        .buttonStyle(.borderedProminent).frame(minHeight: 44)
                    Button { session.cancelBorderScan() } label: {
                        Image(systemName: "xmark.circle").frame(width: 44, height: 44)
                    }.accessibilityLabel("Dismiss crop suggestion")
                } else {
                    Button("Smart border crop", systemImage: "crop") { session.scanPhotoBorders() }
                        .buttonStyle(.bordered).frame(minHeight: 44)
                        .accessibilityIdentifier("photo.smartBorderCrop")
                }
            }
            HStack(spacing: 8) {
                Picker("Aspect ratio", selection: Binding(get: { session.edit.crop }, set: { value in
                    let current = session.original.flatMap { session.edit.cropRegion(width: $0.width, height: $0.height) }
                    session.change {
                        if value == .free, let current {
                            $0.edit.setFreeCrop(displayRegion: current)
                        } else {
                            $0.edit.crop = value; $0.edit.freeCrop = nil
                            $0.edit.offsetX = 0; $0.edit.offsetY = 0; $0.edit.zoom = 1
                        }
                    }
                })) {
                    ForEach(PhotoCrop.allCases) { ratio in
                        Text(LocalizedStringKey(ratio == .original ? "crop.original" : ratio.title)).tag(ratio)
                    }
                }.pickerStyle(.menu).frame(minHeight: 44)
                Spacer(minLength: 0)
                if let original = session.original,
                   let frame = session.edit.cropRect(width: original.width, height: original.height) {
                    Text("Preview: \(frame.width) × \(frame.height)")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                cropAction("Rotate",icon:"rotate.right") { session.change { $0.edit.rotateCropClockwise() } }
                    .accessibilityIdentifier("photo.crop.rotate")
                cropAction("Flip",icon:"arrow.left.and.right.righttriangle.left.righttriangle.right") {
                    session.change { $0.edit.flipCropHorizontally() }
                }
                    .accessibilityIdentifier("photo.crop.flip")
                cropAction("Reset",icon:"scope") {
                    session.change {
                        $0.edit.crop = .original; $0.edit.freeCrop = nil
                        $0.edit.offsetX = 0; $0.edit.offsetY = 0; $0.edit.zoom = 1
                    }
                }
                    .accessibilityIdentifier("photo.crop.reset")
            }
            if session.edit.crop != .free {
                slider("Zoom", \.zoom, 1...4, reset: 1)
            }
            Text("Drag one or several corners together. Drag inside with one finger to move the frame.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func cropAction(_ title:LocalizedStringKey,icon:String,action:@escaping()->Void)->some View {
        Button(action:action) {
            VStack(spacing:3) {
                Image(systemName:icon).font(.body.weight(.medium))
                Text(title).font(.caption.weight(.medium)).multilineTextAlignment(.center)
            }.frame(maxWidth:.infinity,minHeight:48).contentShape(Rectangle())
                .background(palette.raised,in:RoundedRectangle(cornerRadius:10))
        }.buttonStyle(.plain)
    }

    private func slider(_ label: String, _ key: WritableKeyPath<PhotoEdit, Double>,
                        _ range: ClosedRange<Double> = 0...1, reset: Double = 0) -> some View {
        let binding = Binding(get: { session.edit[keyPath: key] }, set: { value in
            session.change { $0.edit[keyPath: key] = value }
        })
        return HStack(spacing: 8) {
            Text(LocalizedStringKey(label)).font(.caption.weight(.semibold)).frame(minWidth: 66, alignment: .leading)
            if precisionRulers {
                AdjustmentRuler(value: binding, range: range, neutral: reset, label: label) { active in
                    if active { session.beginControlGesture() } else { session.endGesture() }
                }
            } else {
                VStack(spacing:0) {
                    Slider(value: binding, in: range, onEditingChanged: { active in
                        if active { session.beginControlGesture() } else { session.endGesture() }
                    }).accessibilityLabel(Text(LocalizedStringKey(label)))
                        .accessibilityIdentifier("photo.adjustment."+label).frame(minHeight:33)
                    Canvas { context,size in
                        for i in 0...20 {
                            let x=CGFloat(i)*size.width/20
                            var tick=Path();tick.move(to:CGPoint(x:x,y:0))
                            tick.addLine(to:CGPoint(x:x,y:i.isMultiple(of:5) ? 8:4))
                            context.stroke(tick,with:.color(i.isMultiple(of:5) ? palette.mint.opacity(0.7):palette.hairline),lineWidth:1)
                        }
                    }.frame(height:9).padding(.horizontal,12).allowsHitTesting(false).accessibilityHidden(true)
                }.frame(minHeight:44)
            }
            Button { binding.wrappedValue = reset } label: {
                Text(binding.wrappedValue, format: .number.precision(.fractionLength(2)))
                    .font(.caption.monospacedDigit()).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }.accessibilityLabel(Text("Reset \(Text(LocalizedStringKey(label)))"))
                .accessibilityValue(Text(binding.wrappedValue, format: .number.precision(.fractionLength(2))))
                .accessibilityIdentifier("photo.adjustment.value."+label)
        }
    }
}
