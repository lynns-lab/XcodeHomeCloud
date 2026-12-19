import SwiftUI

private typealias Target = ActionJobLayout.Target

private struct JobAnchors: PreferenceKey {
    static var defaultValue: [Target: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [Target: Anchor<CGRect>], nextValue: () -> [Target: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ActionJobGraphView<Header: View>: View {
    let layout: ActionJobLayout
    let details: ActionDetails
    @ViewBuilder let header: Header
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: Target?
    @State private var hovered: Target?
    @State private var frames: [Target: CGRect] = [:]
    @State private var contentHeight: CGFloat?

    private let width: CGFloat = 204
    private let gap: CGFloat = 48

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView([.horizontal, .vertical]) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 6) { header }
                        .padding(.horizontal, 14)
                        .padding(.top, 10)
                        .containerRelativeFrame(.horizontal, alignment: .leading)
                        .visualEffect { content, geometry in
                            // Keep the run and its notices in view when scrolling across columns.
                            content.offset(x: -geometry.frame(in: .scrollView).minX)
                        }
                    graph
                        .padding(.horizontal, 14)
                        .padding(.bottom, 14)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .defaultScrollAnchor(.topLeading, for: .alignment)
            .onChange(of: details.graphSelection, initial: true) { _, selection in
                if let selection { proxy.scrollTo(Target.job(selection.jobID)) }
            }
            .onChange(of: focus) {
                if let focus { proxy.scrollTo(focus) }
            }
        }
        .frame(minHeight: 120, idealHeight: contentHeight, maxHeight: contentHeight ?? .infinity)
    }

    private var graph: some View {
        let highlighted = hovered.map { layout.connected(to: $0) }
        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: gap) {
                ForEach(layout.columns.enumerated(), id: \.offset) { _, column in
                    VStack(spacing: 12) {
                        ForEach(column) { box in
                            group(box)
                                .onHover { hover(box.id, inside: $0) }
                                .onDisappear { hover(box.id, inside: false) }
                                .opacity(highlighted?.contains(box.id) == false ? 0.4 : 1)
                        }
                    }
                    .frame(width: width)
                }
            }
            if !layout.unmatched.isEmpty {
                Text("Other").font(.headline).foregroundStyle(.secondary)
                VStack(spacing: 12) {
                    ForEach(layout.unmatched) { job in
                        let id = Target.job(job.id)
                        jobButton(job, in: id, needs: [])
                            .onHover { hover(id, inside: $0) }
                            .opacity(highlighted?.contains(id) == false ? 0.4 : 1)
                    }
                }
            }
        }
        .padding(.top, 24)
        .backgroundPreferenceValue(JobAnchors.self) { anchors in
            GeometryReader { geometry in
                let bounds = anchors.mapValues { geometry[$0] }
                Canvas { context, _ in
                    for (index, edge) in layout.edges.enumerated() {
                        guard let from = bounds[edge.from], let to = bounds[edge.to] else { continue }
                        let active = hovered.map(edge.touches) ?? false
                        let color = active ? Color.accentColor : Color.secondary.opacity(hovered == nil ? 0.75 : 0.2)
                        draw(in: &context, from: from, to: to, lane: CGFloat(index % 3) * 5 + 5,
                             color: color, lineWidth: active ? 2.5 : 1.5)
                    }
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
                .onChange(of: bounds, initial: true) { frames = bounds }
            }
        }
    }

    private func hover(_ id: Target, inside: Bool) {
        if inside { hovered = id }
        else if hovered == id { hovered = nil }
    }

    @ViewBuilder private func group(_ box: ActionJobLayout.Box) -> some View {
        switch box.id {
        case .placeholder(let name, let state):
            jobBox(box.id, in: box.id, selected: false, needs: box.needs) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: state == .notStarted ? "circle.dashed" : "questionmark.diamond")
                            .accessibilityHidden(true)
                        Text(name).font(.headline).truncationMode(.middle)
                    }
                    Text(state.rawValue).font(.caption)
                }
                .lineLimit(1)
                .foregroundStyle(.secondary)
            }
            .accessibilityLabel("\(name), \(state.rawValue)")
            .help(state == .notStarted ? name :
                "The manager couldn’t match workflow job “\(name)” to jobs in this run. Unmatched jobs appear under Other.")
        case .matrix(let name):
            let expanded = details.expandedMatrices.contains(name)
            let selected = !expanded && box.contains(details.selectedJobID)
            let summary = box.summary
            VStack(spacing: 6) {
                jobBox(box.id, in: box.id, selected: selected, needs: box.needs) {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        details.activate(box.id)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            box.statusJob?.actionStatus.labelStyle(.iconOnly)
                            Text(name).font(.headline).lineLimit(1).truncationMode(.middle)
                            Text("(\(box.jobs.count))").foregroundStyle(.secondary).fixedSize()
                            Spacer(minLength: 0)
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.caption.bold()).accessibilityHidden(true)
                        }
                        Text(summary).font(.caption).lineLimit(2)
                    }
                }
                .help("\(name) (\(box.jobs.count))\n\(summary)")
                .accessibilityLabel("\(name), \(box.jobs.count) jobs, \(summary), \(expanded ? "expanded" : "collapsed")")
                .accessibilityHint(expanded ? "Collapse jobs." : "Expand jobs.")
                if expanded {
                    ForEach(box.jobs) { job in
                        jobButton(job, in: box.id, needs: box.needs)
                    }
                }
            }
        case .job:
            if let job = box.jobs.first {
                jobButton(job, in: box.id, needs: box.needs)
            }
        }
    }

    private func jobButton(_ job: ActionJob, in group: Target, needs: [String]) -> some View {
        jobBox(.job(job.id), in: group, selected: job.id == details.selectedJobID, needs: needs) {
            details.activate(.job(job.id))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    job.actionStatus.labelStyle(.iconOnly).accessibilityHidden(true)
                    Text(job.name).font(.headline).truncationMode(.middle)
                        .accessibilityLabel("\(job.name), \(job.actionStatus.title)")
                }
                HStack(spacing: 8) {
                    ActionDuration(progress: job).layoutPriority(1)
                    if let runner = job.runnerName {
                        Text(runner).foregroundStyle(.secondary).font(.caption).truncationMode(.middle)
                            .accessibilityLabel("Runner \(runner)").help(runner)
                    }
                }
            }
            .lineLimit(1)
        }
        .help(job.name)
    }

    private func jobBox<Label: View>(_ id: Target, in group: Target, selected: Bool, needs: [String],
                                     action: (() -> Void)? = nil, @ViewBuilder label: () -> Label) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        let content = label()
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(width: width, alignment: .leading)
            .frame(minHeight: 54)
            .background {
                shape.fill(.background)
                if selected { shape.fill(Color.accentColor.opacity(0.12)) }
            }
            .overlay {
                shape.strokeBorder(selected || hovered == group ? Color.accentColor : .secondary.opacity(0.45),
                                   style: StrokeStyle(lineWidth: selected ? 2 : 1, dash: action == nil ? [5, 3] : []))
            }
            .contentShape(shape)
            .accessibilityElement(children: .combine)
        return Group {
            if let action {
                Button(action: action) { content }.buttonStyle(.plain)
            } else {
                content
            }
        }
        .focusable()
        .focused($focus, equals: id)
        .onKeyPress(keys: [.return, .space], phases: .down) { _ in
            guard let action else { return .ignored }
            action()
            return .handled
        }
        .onMoveCommand { direction in
            if let next = layout.neighbor(of: id, in: group, moving: direction, frames: frames) { focus = next }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue("Needs \(needs.formatted()).", isEnabled: !needs.isEmpty)
        .anchorPreference(key: JobAnchors.self, value: .bounds) { [id: $0] }
        .id(id)
    }

    private func draw(in context: inout GraphicsContext, from: CGRect, to: CGRect, lane: CGFloat,
                      color: Color, lineWidth: CGFloat) {
        let start = CGPoint(x: from.maxX, y: from.midY)
        let end = CGPoint(x: to.minX, y: to.midY)
        var path = Path()
        path.move(to: start)
        if end.x - start.x > width {
            // Leave and enter through the gutters. Only the horizontal segment crosses other columns.
            let left = start.x + gap / 2
            let right = end.x - gap / 2
            path.addCurve(to: CGPoint(x: left, y: lane + 12),
                          control1: CGPoint(x: left, y: start.y), control2: CGPoint(x: left, y: start.y))
            path.addQuadCurve(to: CGPoint(x: left + 12, y: lane), control: CGPoint(x: left, y: lane))
            path.addLine(to: CGPoint(x: right - 12, y: lane))
            path.addQuadCurve(to: CGPoint(x: right, y: lane + 12), control: CGPoint(x: right, y: lane))
            path.addCurve(to: end, control1: CGPoint(x: right, y: end.y), control2: CGPoint(x: right, y: end.y))
        } else {
            path.addCurve(to: end, control1: CGPoint(x: start.x + gap / 2, y: start.y),
                          control2: CGPoint(x: end.x - gap / 2, y: end.y))
        }
        context.stroke(path, with: .color(color), lineWidth: lineWidth)
        var arrow = Path()
        arrow.move(to: end)
        arrow.addLine(to: CGPoint(x: end.x - 7, y: end.y - 4))
        arrow.addLine(to: CGPoint(x: end.x - 7, y: end.y + 4))
        arrow.closeSubpath()
        context.fill(arrow, with: .color(color))
    }
}

extension ActionJobLayout {
    func neighbor(of target: Target, in group: Target, moving direction: MoveCommandDirection,
                  frames: [Target: CGRect]) -> Target? {
        guard let origin = frames[target] else { return nil }
        let candidates: [Target]
        switch direction {
        case .up, .down:
            candidates = frames.compactMap { id, frame in
                guard frame.midX == origin.midX else { return nil }
                return (direction == .up ? frame.midY < origin.midY : frame.midY > origin.midY) ? id : nil
            }
        case .left: candidates = edges.compactMap { $0.to == group ? $0.from : nil }
        case .right: candidates = edges.compactMap { $0.from == group ? $0.to : nil }
        @unknown default: return nil
        }
        func distance(_ id: Target) -> CGFloat {
            guard let frame = frames[id] else { return .infinity }
            return hypot(frame.midX - origin.midX, frame.midY - origin.midY)
        }
        return candidates.min { distance($0) < distance($1) }
    }
}
