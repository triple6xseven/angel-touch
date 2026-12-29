import SwiftUI
import EditingCore

/// A small, source-time editor. Nothing touches the timeline until Apply;
/// zero preview rebuilds while moving the marker or editing its sections.
struct VelocityEditorPanel: View {
    @Environment(\.editorPalette) private var palette
    @State private var draft: VelocityDraft
    @State private var cursor: Int64
    @State private var notice: String?
    @State private var beforeSmooth: VelocityDraft?
    let cancel: () -> Void
    let apply: (VelocityPlan) -> Void

    init(plan: VelocityPlan, cancel: @escaping () -> Void, apply: @escaping (VelocityPlan) -> Void) {
        _draft = State(initialValue: VelocityDraft(plan: plan))
        _cursor = State(initialValue: plan.sourceDuration / 2)
        self.cancel = cancel
        self.apply = apply
    }

    private var selected: Int { draft.section(atSourceOffset: cursor) ?? 0 }
    private var rate: Double {
        let p = draft.sections[selected]
        return Double(p.sourceTicks)/Double(p.timelineTicks)
    }
    private func seconds(_ ticks: Int64) -> String {
        String(format:"%.2fs",Double(ticks)/Double(Project.timescale))
    }

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack(spacing:4) {
                Label("Velocity",systemImage:"waveform.path").font(.subheadline.weight(.bold))
                Spacer(minLength:0)
                Text(seconds(draft.sourceDuration) + " → " + seconds(draft.timelineDuration))
                    .font(.caption.monospacedDigit()).foregroundStyle(palette.mint)
                    .lineLimit(1).minimumScaleFactor(0.65)
            }
            HStack(spacing:4) {
                VStack {
                    Text("4×")
                    Spacer(minLength:0)
                    Text("1×")
                    Spacer(minLength:0)
                    Text("0.25×")
                }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                VelocityStepGraph(draft:draft,cursor:$cursor)
            }.frame(height:80)
            HStack(spacing:6) {
                Text("Source time").font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength:0)
                Text(seconds(cursor)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing:4) {
                Button { choose(selected-1) } label: {
                    Image(systemName:"chevron.left").frame(width:44,height:44)
                }.disabled(selected == 0).accessibilityLabel("Previous velocity section")
                Menu {
                    ForEach(VelocityRate.allCases,id:\.self) { choice in
                        Button(String(format:"%.2f×",choice.multiplier)) {
                            if !draft.setRate(choice,at:selected) { notice="This rate cannot preserve the source grid." }
                            else { notice=nil; beforeSmooth=nil }
                        }
                    }
                } label: {
                    VStack(spacing:2) {
                        Text(String(format:"%.2f×",rate)).font(.headline.monospacedDigit()).foregroundStyle(palette.mint)
                        Text("Section \(selected+1)/\(draft.sections.count)").font(.caption2).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,minHeight:44)
                }.accessibilityLabel("Section playback rate")
                Button { choose(selected+1) } label: {
                    Image(systemName:"chevron.right").frame(width:44,height:44)
                }.disabled(selected == draft.sections.count-1).accessibilityLabel("Next velocity section")
                Button {
                    if let cut=draft.split(atSourceOffset:cursor) { cursor=cut; notice=nil; beforeSmooth=nil }
                    else { notice="Move the marker away from the section edge." }
                } label: {
                    Image(systemName:"plus.circle").frame(width:44,height:44)
                }.disabled(draft.snappedSplit(atSourceOffset:cursor)==nil)
                    .accessibilityLabel("Add velocity boundary at marker")
                Button {
                    if draft.mergeWithNext(at:selected) { notice=nil; beforeSmooth=nil }
                    else { notice="These sections cannot be joined at an exact rate." }
                } label: {
                    Image(systemName:"minus.circle").frame(width:44,height:44)
                }.disabled(selected >= draft.sections.count-1)
                    .accessibilityLabel("Merge with next velocity section")
            }.buttonStyle(.plain)
            HStack(spacing: 6) {
                Menu {
                    ForEach([Int64(240), 480, 720, 1200, 2400], id: \.self) { window in
                        Button("Up to " + seconds(window)) {
                            let old = draft
                            if let transition = draft.smoothWithNext(at: selected, maximumWindow: window) {
                                beforeSmooth = old
                                notice = "\(transition.transitionSteps) ramp steps · " + seconds(transition.sourceWindow) + " source · duration unchanged"
                            } else {
                                notice = "Not enough exact source frames or already smooth."
                            }
                        }
                    }
                } label: {
                    Label("Smooth next join", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.caption.weight(.semibold))
                }.disabled(selected >= draft.sections.count-1)
                Spacer(minLength: 0)
                if let beforeSmooth {
                    Button("Undo smooth") {
                        draft = beforeSmooth
                        self.beforeSmooth = nil
                        notice = nil
                    }.font(.caption)
                }
            }.frame(minHeight: 34)
            if let notice { Text(notice).font(.caption2).foregroundStyle(.secondary) }
            else {
                Text("Drag the marker, add a boundary, and set each section's speed.")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            HStack(spacing:8) {
                Button("Cancel",action:cancel)
                    .frame(maxWidth:.infinity,minHeight:44)
                Button("Apply velocity") { apply(draft.plan) }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(palette.mint)
                    .frame(maxWidth:.infinity,minHeight:44)
            }.buttonStyle(.plain)
        }.padding(9).modifier(EditorGlass(radius:12))
            .accessibilityIdentifier("workspace.velocityEditor")
    }

    private func choose(_ index: Int) {
        guard let start=draft.sourceStart(of:index) else { return }
        cursor=start+draft.sections[index].sourceTicks/2
        notice=nil
    }
}

private struct VelocityStepGraph: View {
    @Environment(\.editorPalette) private var palette
    let draft: VelocityDraft
    @Binding var cursor: Int64

    var body: some View {
        GeometryReader { area in
            Canvas { context,size in
                let horizontal=max(1,size.width-12), vertical=max(1,size.height-12)
                func x(_ tick:Int64)->CGFloat {
                    6+CGFloat(Double(tick)/Double(draft.sourceDuration))*horizontal
                }
                func y(_ rate:Double)->CGFloat {
                    6+CGFloat((2-log2(rate))/4)*vertical
                }
                var guide=Path()
                for r in [0.25,1.0,4.0] {
                    guide.move(to:CGPoint(x:6,y:y(r))); guide.addLine(to:CGPoint(x:size.width-6,y:y(r)))
                }
                context.stroke(guide,with:.color(palette.hairline),lineWidth:1)
                var trace=Path(), start:Int64=0
                let selected=draft.section(atSourceOffset:cursor)
                for (i,p) in draft.sections.enumerated() {
                    let end=start+p.sourceTicks
                    let level=y(Double(p.sourceTicks)/Double(p.timelineTicks))
                    let first=CGPoint(x:x(start),y:level), last=CGPoint(x:x(end),y:level)
                    if i==0 { trace.move(to:first) } else { trace.addLine(to:first) }
                    trace.addLine(to:last)
                    if selected==i {
                        let region=CGRect(x:x(start),y:0,width:max(1,x(end)-x(start)),height:size.height)
                        context.fill(Path(region),with:.color(palette.mint.opacity(0.12)))
                    }
                    start=end
                }
                context.stroke(trace,with:.color(palette.mint),style:StrokeStyle(lineWidth:2,lineCap:.round,lineJoin:.round))
                var marker=Path(); marker.move(to:CGPoint(x:x(cursor),y:0)); marker.addLine(to:CGPoint(x:x(cursor),y:size.height))
                context.stroke(marker,with:.color(.white.opacity(0.85)),lineWidth:1.5)
            }
            .background(palette.ground,in:RoundedRectangle(cornerRadius:8))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged { value in
                let width=max(1,area.size.width-12)
                let fraction=min(1,max(0,Double((value.location.x-6)/width)))
                if fraction>=1 { cursor=draft.sourceDuration }
                else if fraction<=0 { cursor=0 }
                else if let tick=Int64(exactly:(Double(draft.sourceDuration)*fraction).rounded()) {
                    cursor=min(draft.sourceDuration,max(0,tick))
                }
            })
            .accessibilityLabel("Velocity step graph, source-time marker")
            .accessibilityValue(String(format:"%.2f seconds",Double(cursor)/Double(Project.timescale)))
            .accessibilityAdjustableAction { direction in
                let step=max(1,draft.sourceDuration/20)
                switch direction {
                case .increment: cursor += min(step,draft.sourceDuration-cursor)
                case .decrement: cursor -= min(step,cursor)
                @unknown default: break
                }
            }
        }
    }
}
