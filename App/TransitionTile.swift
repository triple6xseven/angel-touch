import SwiftUI
import EditingCore

private extension ClipTransition.Style {
    var title:LocalizedStringKey {
        switch self {
        case .black:"Fade to black"
        case .white:"White flash"
        case .softBlur:"Blur cut"
        case .zoom:"Zoom cut"
        }
    }
    var icon:String {
        switch self {
        case .black:"circle.lefthalf.filled"
        case .white:"sun.max.fill"
        case .softBlur:"drop.halffull"
        case .zoom:"plus.magnifyingglass"
        }
    }
}

struct TransitionTile:View {
    @Environment(\.editorPalette) private var palette
    let project:Project
    let clip:Clip
    let epoch:UUID
    let apply:(Clip,ClipTransition.Style,Int64?,Project,UUID)->Void
    private struct Draft:Identifiable {
        let id=UUID()
        let project:Project
        let clip:Clip
        let epoch:UUID
    }
    @State private var draft:Draft?

    private var current:ClipTransition? {project.transitions.first{$0.toClipID==clip.id}}
    private var maxTicks:Int64 {project.maximumTransitionDuration(into:clip.id) ?? 0}
    var body:some View {
        Button { draft=Draft(project:project,clip:clip,epoch:epoch) } label:{
            ShelfTile(title:current == nil ? "Transition":"Edit transition",icon:current?.style.icon ?? "rectangle.split.2x1",
                      accent:current == nil ? palette.lavender:palette.mint)
        }.buttonStyle(.plain)
            .disabled(maxTicks<80 && current==nil)
            .popover(item:$draft) { snapshot in
                TransitionEditor(current:snapshot.project.transitions.first { $0.toClipID == snapshot.clip.id },
                    maximum:snapshot.project.maximumTransitionDuration(into:snapshot.clip.id) ?? 0,
                    advancedAllowed:CanvasResolution(width:snapshot.project.canvasWidth,height:snapshot.project.canvasHeight)?.exceedsUHD == false,
                    apply:{style,duration in draft=nil;apply(snapshot.clip,style,duration,snapshot.project,snapshot.epoch)},cancel:{draft=nil})
                    .presentationCompactAdaptation(.popover)
            }
            .accessibilityHint("Choose a picture transition at this adjacent cut. Audio and timeline length stay unchanged.")
    }
}

private struct TransitionEditor:View {
    @Environment(\.editorPalette) private var palette
    @State private var style:ClipTransition.Style
    @State private var duration:Double
    let current:ClipTransition?
    let maximum:Int64
    let advancedAllowed:Bool
    let apply:(ClipTransition.Style,Int64?)->Void
    let cancel:()->Void
    init(current:ClipTransition?,maximum:Int64,advancedAllowed:Bool,apply:@escaping(ClipTransition.Style,Int64?)->Void,cancel:@escaping()->Void){
        self.current=current;self.maximum=maximum;self.advancedAllowed=advancedAllowed;self.apply=apply;self.cancel=cancel
        _style=State(initialValue:current?.style ?? .black)
        _duration=State(initialValue:Double(min(maximum,max(80,current?.durationTicks ?? 360))))
    }
    var body:some View {
        VStack(spacing:8) {
            HStack {
                Button("Cancel",action:cancel).frame(minHeight:44).contentShape(Rectangle())
                Spacer();Text("Transition").font(.headline);Spacer()
                Button("Apply") {apply(style,min(maximum,Int64(duration.rounded())/2*2))}
                    .fontWeight(.semibold).frame(minHeight:44).contentShape(Rectangle()).disabled(maximum<80 || (style != .black && !advancedAllowed))
            }
            LazyVGrid(columns:[GridItem(.flexible()),GridItem(.flexible())],spacing:7) {
                ForEach(ClipTransition.Style.allCases,id:\.self) { choice in
                    Button {style=choice} label:{
                        VStack(spacing:4) {
                            Image(systemName:choice.icon).font(.title2)
                            Text(choice.title).font(.caption.weight(.semibold))
                        }.frame(maxWidth:.infinity,minHeight:60).contentShape(Rectangle())
                            .background(style==choice ? palette.mint.opacity(0.17):palette.raised,in:RoundedRectangle(cornerRadius:10))
                            .foregroundStyle(style==choice ? palette.mint:.primary)
                    }.buttonStyle(.plain).disabled(choice != .black && !advancedAllowed)
                        .accessibilityAddTraits(style==choice ? .isSelected:[])
                }
            }
            HStack {
                Text("Duration").font(.caption)
                Spacer()
                Text("\(duration/600,specifier:"%.2f")s").font(.caption.monospacedDigit())
            }
            AdjustmentRuler(value:$duration,range:80...Double(max(82,maximum)),step:2,label:"Transition duration")
                .frame(minHeight:44).disabled(maximum<=80).accessibilityIdentifier("transition.duration")
            Text(advancedAllowed ? "Picture only. No overlap, audio and duration stay unchanged." : "Creative transitions require a 4K or smaller canvas.")
                .font(.caption).foregroundStyle(.secondary)
            if current != nil {
                Button("Remove transition",role:.destructive){apply(.black,nil)}
                    .frame(minHeight:44)
            }
        }.padding(12).frame(idealWidth:300,maxWidth:330)
    }
}
