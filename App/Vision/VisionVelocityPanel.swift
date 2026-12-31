// SPDX-License-Identifier: MIT
import SwiftUI
import EditingCore

/// Alternative presentation of the existing VelocityDraft. A host presents
/// this OR the OG panel, never both. This uses the shared rational rate/clock
/// operations and sends exactly one plan to the existing commit callback.
struct VisionVelocityPanel: View {
    let clip: Clip
    let asset: MediaAsset
    let initial: VelocityPlan
    let cancel: () -> Void
    let apply: (VelocityPlan) -> Void
    @State private var draft: VelocityDraft
    @State private var cursor: Int64
    @State private var notice: String?

    init(clip: Clip, asset: MediaAsset, plan: VelocityPlan,
         cancel: @escaping () -> Void, apply: @escaping (VelocityPlan) -> Void) {
        self.clip=clip; self.asset=asset; initial=plan; self.cancel=cancel; self.apply=apply
        _draft=State(initialValue:VelocityDraft(plan:plan))
        _cursor=State(initialValue:plan.sourceDuration/2)
    }

    private var projection:VisionVelocityCursor? { VisionVelocityCursor(draft:draft,sourceOffset:cursor) }
    private var selected:Int { projection?.section ?? 0 }
    private var actualRate: Double {
        let p=draft.sections[selected]
        return Double(p.sourceTicks)/Double(p.timelineTicks)
    }
    private var sampleTick: Int64 {
        // One stable representative sample, not the source cursor or
        // player clock. Dragging the graph never schedules new media decodes.
        clip.sourceStartTicks+max(0,(clip.sourceDurationTicks-1)/2)
    }

    var body: some View {
        VisionVelocityWorkspace(
            header: .init(.header) { _ in
                HStack { VisionWingMark(); Text("Velocity").font(.headline)
                    Spacer(); Text(asset.filename).foregroundStyle(.secondary).font(.caption).lineLimit(1) }
                    .frame(minHeight:44).padding(.horizontal,8)
            },
            preview: .init(.preview,scrolls:true) { _ in
                VStack(alignment:.leading,spacing:4) {
                    TimelineThumbnailView(asset:asset,sourceTick:sampleTick,purpose:.projectCover)
                        .aspectRatio(16.0/9.0,contentMode:.fit)
                    Text("Source midpoint sample").font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }.padding(6).modifier(VisionPanel())
            },
            graph: .init(.secondary,scrolls:true) { size in
                VStack(alignment:.leading,spacing:5) {
                    Text("Playback rate").font(.subheadline.bold())
                    graph.frame(height:size.map { max(64,$0.height-55) } ?? 160)
                    Text("Source time · exact rational sections").font(.caption2).foregroundStyle(.secondary)
                }.padding(8).modifier(VisionPanel())
            },
            inspector: .init(.inspector,scrolls:true) { _ in
                inspector.padding(8).modifier(VisionPanel())
            },
            timeline: .init(.timeline,scrolls:true) { _ in
                VStack(alignment:.leading,spacing:7) {
                    Text("Source sections").font(.subheadline.bold())
                    ScrollView(.horizontal,showsIndicators:true) {
                        HStack(spacing:4) {
                            ForEach(draft.sections.indices,id:\.self) { i in
                                Button { choose(i) } label: {
                                    VStack(spacing:3) {
                                        Text("Section \(i+1)").font(.caption.weight(.medium))
                                        Text(rateLabel(draft.sections[i])).font(.caption.monospacedDigit())
                                    }.padding(8).frame(minWidth:76,minHeight:44)
                                     .background(i==selected ? VisionChrome.accent.opacity(0.25) : VisionChrome.raised,
                                                 in: RoundedRectangle(cornerRadius:7))
                                }.buttonStyle(.plain)
                                    .accessibilityAddTraits(i==selected ? .isSelected : [])
                            }
                        }
                    }
                    Text("Output "+seconds(draft.timelineDuration)+" · Source "+seconds(draft.sourceDuration))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text("Independent channel waveform is not available in this editor.")
                        .font(.caption2).foregroundStyle(.secondary)
                }.padding(8).modifier(VisionPanel())
            },
            commands: .init(.commands) { _ in
                VisionCommandStrip(commands:[
                    .init(title:"Add section",icon:"plus.circle",action:draft.snappedSplit(atSourceOffset:cursor)==nil ? nil : {
                        if let cut=draft.split(atSourceOffset:cursor) { cursor=cut;notice=nil }
                    }),
                    .init(title:"Merge",icon:"minus.circle",action:selected >= draft.sections.count-1 ? nil : {
                        notice=draft.mergeWithNext(at:selected) ? nil : "No exact joint rate"
                    }),
                    .init(title:"Ease",icon:"point.topleft.down.to.point.bottomright.curvepath",action:selected >= draft.sections.count-1 ? nil : {
                        notice=draft.smoothWithNext(at:selected,maximumWindow:720)==nil ? "No exact ramp available" : nil
                    }),
                    .init(title:"Reset",icon:"arrow.counterclockwise",action:{
                        draft=VelocityDraft(plan:initial);cursor=min(cursor,draft.sourceDuration);notice=nil
                    }),
                    .init(title:"Cancel",icon:"xmark",action:cancel),
                    .init(title:"Apply",icon:"checkmark",action:{ apply(draft.plan) })
                ])
            })
    }

    private var inspector: some View {
        VStack(alignment:.leading,spacing:7) {
            Text("Section \(selected+1)/\(draft.sections.count)").font(.headline)
            if let projection {
                Text("Source +"+seconds(projection.sourceOffset)+" · \(projection.sourceOffset) ticks")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text("Output +"+seconds(projection.outputOffset)+" · \(projection.outputOffset) ticks")
                    .font(.caption.monospacedDigit()).accessibilityIdentifier("vision.velocity.outputCursor")
                if let snap=projection.snappedSplit,snap != cursor {
                    Text("Legal split: \(snap) source ticks").font(.caption2).foregroundStyle(.secondary)
                }
            }
            HStack(spacing:4) {
                Button("−1") { nudge(-1) }.frame(minHeight:44).disabled(cursor==0)
                    .accessibilityLabel("Move source cursor back one tick")
                Button("+1") { nudge(1) }.frame(minHeight:44).disabled(cursor==draft.sourceDuration)
                    .accessibilityLabel("Move source cursor forward one tick")
            }.buttonStyle(.bordered)
            Menu {
                ForEach(VelocityRate.allCases,id:\.self) { value in
                    Button(String(format:"%.2f×",value.multiplier)) {
                        notice=draft.setRate(value,at:selected) ? nil : "Rate cannot preserve source grid"
                    }
                }
            } label: {
                Label(String(format:"%.2f×",actualRate),systemImage:"chevron.down")
                    .font(.headline.monospacedDigit()).foregroundStyle(VisionChrome.accent)
                    .frame(minHeight:44)
            }.accessibilityLabel("Section playback rate")
            HStack {
                Button { choose(selected-1) } label:{ Image(systemName:"chevron.left").frame(width:44,height:44) }
                    .disabled(selected==0).accessibilityLabel("Previous section")
                Button { choose(selected+1) } label:{ Image(systemName:"chevron.right").frame(width:44,height:44) }
                    .disabled(selected>=draft.sections.count-1).accessibilityLabel("Next section")
            }.buttonStyle(.plain)
            if let notice { Text(notice).font(.caption).foregroundStyle(.orange) }
        }
    }

    private var graph: some View {
        GeometryReader { proxy in
            Canvas { context,size in
                let horizontal=max(1,size.width-12),vertical=max(1,size.height-12)
                func x(_ value:Int64)->CGFloat {
                    6+CGFloat(Double(value)/Double(draft.sourceDuration))*horizontal
                }
                func y(_ rate:Double)->CGFloat { 6+CGFloat((2-log2(rate))/4)*vertical }
                var guide=Path()
                for rate in [0.25,1.0,4.0] {
                    guide.move(to:.init(x:6,y:y(rate)));guide.addLine(to:.init(x:size.width-6,y:y(rate)))
                }
                context.stroke(guide,with:.color(VisionChrome.border),lineWidth:1)
                var start:Int64=0
                var trace=Path()
                for (i,piece) in draft.sections.enumerated() {
                    let rate=Double(piece.sourceTicks)/Double(piece.timelineTicks)
                    let a=CGPoint(x:x(start),y:y(rate)),b=CGPoint(x:x(start+piece.sourceTicks),y:y(rate))
                    if i==0 { trace.move(to:a) } else { trace.addLine(to:a) }
                    trace.addLine(to:b)
                    if i==selected {
                        var active=Path();active.move(to:a);active.addLine(to:b)
                        context.stroke(active,with:.color(.white),lineWidth:3)
                    }
                    start+=piece.sourceTicks
                }
                context.stroke(trace,with:.color(VisionChrome.accent),lineWidth:2)
                var marker=Path();marker.move(to:.init(x:x(cursor),y:4))
                marker.addLine(to:.init(x:x(cursor),y:size.height-4))
                context.stroke(marker,with:.color(.white),lineWidth:1)
            }.contentShape(Rectangle()).gesture(DragGesture(minimumDistance:0).onChanged { v in
                let f=Double((v.location.x-6)/max(1,proxy.size.width-12))
                if let tick=VisionVelocityCursor.offset(fraction:f,duration:draft.sourceDuration) {
                    cursor=tick;notice=nil
                }
            })
            .accessibilityLabel("Exact velocity section graph")
            .accessibilityIdentifier("vision.velocity.graph")
            .accessibilityValue("\(cursor) source ticks, \(projection?.outputOffset ?? 0) output ticks")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: nudge(60)
                case .decrement: nudge(-60)
                @unknown default: break
                }
            }
        }
    }

    private func nudge(_ delta:Int64) {
        if let next=VisionVelocityCursor.nudged(cursor,by:delta,duration:draft.sourceDuration) {
            cursor=next;notice=nil
        }
    }

    private func choose(_ index:Int) {
        guard let start=draft.sourceStart(of:index) else { return }
        cursor=start+draft.sections[index].sourceTicks/2;notice=nil
    }
    private func seconds(_ ticks:Int64)->String {
        String(format:"%.2fs",Double(ticks)/Double(Project.timescale))
    }
    private func rateLabel(_ piece:VelocityPiece)->String {
        String(format:"%.2f×",Double(piece.sourceTicks)/Double(piece.timelineTicks))
    }
}
