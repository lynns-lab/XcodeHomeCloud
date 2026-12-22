import SwiftUI

private typealias Target = ActionJobLayout.Target

private extension ActionJobLayout.Card {
    var inset: CGFloat { rows.count > 1 ? 16 : 0 }
}

extension ActionJobLayout.Target {
    func accessibilityValue(needs: [String]) -> String {
        var parts: [String] = []
        if case .placeholder(_, .unmatched) = self { parts.append("Jobs not matched.") }
        if !needs.isEmpty { parts.append("Needs \(needs.formatted()).") }
        return parts.joined(separator: " ")
    }
}

private struct JobAnchors: PreferenceKey {
    static var defaultValue: [Target: Anchor<CGRect>] { [:] }

    static func reduce(value: inout [Target: Anchor<CGRect>], nextValue: () -> [Target: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ActionJobGraphView: View {
    let layout: ActionJobLayout
    let details: ActionDetails
    let macs: [ActionRunner]
    let workflow: String?
    let event: String
    @State private var viewport = ActionJobLayout.Viewport()

    var body: some View {
        GraphSurface(canvas: JobCanvas(layout: layout, details: details, macs: macs, viewport: $viewport))
            .frame(maxWidth: .infinity)
            .frame(height: viewport.height)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { viewport.width = $0 }
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    if let workflow { Text(workflow).font(.headline) }
                    Text("on: \(event)").font(.caption).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.background, in: .rect(cornerRadius: 6))
                .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: 8) {
                    Button("Fit to Window", systemImage: "viewfinder") { viewport.fit() }
                        .help("Fit to Window")
                        .disabled(viewport.isFitted)
                    ControlGroup {
                        Button("Zoom Out", systemImage: "minus") { viewport.zoom(to: viewport.scale - 0.25) }
                            .help("Zoom Out")
                            .disabled(viewport.scale == viewport.minimumScale)
                        Button("Zoom In", systemImage: "plus") { viewport.zoom(to: viewport.scale + 0.25) }
                            .help("Zoom In")
                            .disabled(viewport.scale == 1)
                    }
                    .fixedSize()
                }
                .buttonStyle(.bordered)
                .labelStyle(.iconOnly)
                .padding(6)
            }
    }
}

/// Keep wheel events local to the diagram, including events over a job button.
private struct GraphSurface: NSViewRepresentable {
    let canvas: JobCanvas

    final class Host: NSHostingView<JobCanvas> {
        private var pendingReveal: Task<Void, Never>?

        override func scrollWheel(with event: NSEvent) {
            pendingReveal?.cancel()
            rootView.viewport.scroll(with: event, at: convert(event.locationInWindow, from: nil))
            guard event.hasPreciseScrollingDeltas else { return }
            let phase = event.phase.union(event.momentumPhase)
            guard phase.isEmpty || phase.contains(.ended) || phase.contains(.cancelled) else { return }
            let viewport = rootView.viewport
            guard !viewport.hasVisibleJob else { return }
            // AppKit can send the finger lift before the first momentum event.
            let origin = viewport.origin
            let scale = viewport.scale
            pendingReveal = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                guard let self, rootView.viewport.origin == origin, rootView.viewport.scale == scale,
                      !rootView.viewport.hasVisibleJob else { return }
                rootView.viewport.keepJobVisible(near: nil)
            }
        }
    }

    func makeNSView(context: Context) -> Host {
        let host = Host(rootView: canvas)
        host.sizingOptions = []
        host.clipsToBounds = true
        return host
    }

    func updateNSView(_ host: Host, context: Context) {
        host.rootView = canvas
    }
}

extension ActionJobLayout.Viewport {
    mutating func scroll(with event: NSEvent, at point: CGPoint) {
        if event.hasPreciseScrollingDeltas {
            scroll(by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
        } else {
            zoom(to: scale + event.scrollingDeltaY * 0.25, at: point)
        }
    }
}

private struct JobCanvas: View {
    let layout: ActionJobLayout
    let details: ActionDetails
    let macs: [ActionRunner]
    @Binding var viewport: ActionJobLayout.Viewport
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: Target?
    @State private var hovered: Target?
    @GestureState private var translation: CGSize = .zero
    @GestureState private var pinch: MagnifyGesture.Value?

    private let width: CGFloat = 260
    private let gap: CGFloat = 56
    private let portY: CGFloat = 23

    private var display: ActionJobLayout.Viewport {
        var result = viewport
        if let pinch { result.zoom(to: result.scale * pinch.magnification, at: pinch.startLocation) }
        result.pan(by: translation)
        return result
    }

    var body: some View {
        let transform = display
        GeometryReader { geometry in
            graph
                .fixedSize()
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { viewport.content = $0 }
                .scaleEffect(transform.scale, anchor: .topLeading)
                .offset(x: transform.origin.x, y: transform.origin.y)
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                .contentShape(.rect)
                .clipped()
                .pointerStyle(translation == .zero ? .grabIdle : .grabActive)
                .highPriorityGesture(DragGesture(minimumDistance: 5)
                    .updating($translation) { value, state, _ in state = value.translation }
                    .onEnded { viewport.pan(by: $0.translation) })
                .simultaneousGesture(MagnifyGesture()
                    .updating($pinch) { value, state, _ in state = value }
                    .onEnded { viewport.zoom(to: viewport.scale * $0.magnification, at: $0.startLocation) })
                .focusable()
                .onMoveCommand { direction in
                    switch direction {
                    case .left: viewport.pan(by: CGSize(width: 100, height: 0))
                    case .right: viewport.pan(by: CGSize(width: -100, height: 0))
                    case .up: viewport.pan(by: CGSize(width: 0, height: 30))
                    case .down: viewport.pan(by: CGSize(width: 0, height: -30))
                    @unknown default: break
                    }
                }
                .onChange(of: focus) {
                    if let focus, let frame = viewport.frames[focus] { viewport.reveal(frame) }
                }
        }
    }

    // Keep every port on the column boundary, including single jobs next to parallel groups.
    private func columnWidth(_ column: [ActionJobLayout.Card]) -> CGFloat {
        width + 2 * (column.map(\.inset).max() ?? 0)
    }

    private var graph: some View {
        let port = hovered.map { layout.port(for: $0) }
        let highlighted = port.map { layout.connected(to: $0) }
        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: gap) {
                ForEach(layout.columns.enumerated(), id: \.offset) { _, column in
                    VStack(spacing: 32) {
                        ForEach(column) { card in
                            jobCard(card, active: port == card.port)
                                .opacity(highlighted?.contains(card.port) == false ? 0.5 : 1)
                        }
                    }
                    .frame(width: columnWidth(column))
                    .alignmentGuide(.top) { _ in column.first?.inset ?? 0 }
                }
            }
            if !layout.unmatched.isEmpty {
                Text("Other").font(.headline).foregroundStyle(.secondary)
                VStack(spacing: 32) {
                    ForEach(layout.unmatched) { job in
                        let id = Target.job(job.id)
                        jobButton(job, in: id, needs: [])
                            .onHover { hover(id, inside: $0) }
                            .onDisappear { hover(id, inside: false) }
                            .opacity(highlighted?.contains(id) == false ? 0.5 : 1)
                    }
                }
                // Vertical arrow keys follow the centers of the first column's rows.
                .frame(width: columnWidth(layout.columns.first ?? []))
            }
        }
        .padding(.vertical, 32)
        .overlayPreferenceValue(JobAnchors.self) { anchors in
            GeometryReader { geometry in
                let bounds = anchors.mapValues { geometry[$0] }
                Canvas { context, _ in
                    drawConnections(in: &context, frames: bounds, hoveredPort: port)
                }
                .accessibilityHidden(true)
                .allowsHitTesting(false)
                .onChange(of: bounds, initial: true) { viewport.frames = bounds }
                .onChange(of: visibleSelection(in: bounds)) { _, selection in
                    if let selection, let frame = bounds[.job(selection.jobID)], !viewport.isFitted {
                        viewport.reveal(frame)
                    }
                }
            }
        }
    }

    // Wait for the selected row in its current group. Reflowing another group must not pan the graph.
    private func visibleSelection(in bounds: [Target: CGRect]) -> ActionDetails.GraphSelection? {
        guard let selection = details.graphSelection, bounds[.job(selection.jobID)] != nil else { return nil }
        if let matrix = selection.matrixID, bounds[.matrix(matrix)] == nil { return nil }
        return selection
    }

    private func hover(_ id: Target, inside: Bool) {
        if inside { hovered = id }
        else if hovered == id { hovered = nil }
    }

    private func jobCard(_ card: ActionJobLayout.Card, active: Bool) -> some View {
        VStack(spacing: 10) {
            ForEach(card.rows) { box in
                group(box)
                    .onHover { hover(box.id, inside: $0) }
                    .onDisappear { hover(box.id, inside: false) }
            }
        }
        .padding(card.inset)
        .background {
            if card.rows.count > 1 {
                let shape = RoundedRectangle(cornerRadius: 10)
                shape.fill(.quaternary.opacity(0.5))
                shape.strokeBorder(.secondary.opacity(active ? 0.7 : 0.35))
            }
        }
    }

    @ViewBuilder private func group(_ box: ActionJobLayout.Box) -> some View {
        switch box.id {
        case .placeholder(let id, let state):
            let name = box.name ?? id
            jobBox(box.id, in: box.id, selected: false, needs: box.needs) {
                Label(name, systemImage: state == .notStarted ? "circle" : "questionmark.diamond")
                    .font(.headline).lineLimit(1)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(state == .notStarted ? "\(name), not started" : name)
            }
            .help(name)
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
                            if let job = box.statusJob { status(job) }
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
                        jobButton(job, in: box.id, needs: box.needs, environment: box.environment)
                    }
                }
            }
        case .job:
            if let job = box.jobs.first {
                jobButton(job, in: box.id, needs: box.needs, environment: box.environment)
            }
        }
    }

    @ViewBuilder private func status(_ job: ActionJob) -> some View {
        if job.state == .running {
            Label(job.actionStatus.title, systemImage: "record.circle")
                .labelStyle(.iconOnly).foregroundStyle(.orange)
        } else {
            job.actionStatus.labelStyle(.iconOnly)
        }
    }

    private func jobButton(_ job: ActionJob, in group: Target, needs: [String], environment: String? = nil) -> some View {
        jobBox(.job(job.id), in: group, selected: job.id == details.selectedJobID, needs: needs) {
            details.activate(.job(job.id))
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    status(job).accessibilityHidden(true)
                    jobName(job.name).font(.headline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityLabel("\(job.name), \(job.actionStatus.title)")
                    ActionDuration(progress: job).font(.callout).foregroundStyle(.secondary).fixedSize()
                }
                .frame(minHeight: 20)
                if let runner = job.runnerName, let mac = ActionRunner.mac(for: runner, in: macs) {
                    Text(mac).foregroundStyle(.secondary).font(.caption).truncationMode(.middle)
                        .accessibilityLabel("Runner \(mac)")
                }
                if job.state == .running {
                    if let environment {
                        Text("Deploying to \(environment)").font(.callout).foregroundStyle(.secondary)
                    } else if let step = job.steps?.first(where: { $0.state == .running }) {
                        Text(step.name).font(.callout).foregroundStyle(.secondary)
                    }
                    if let steps = job.steps, !steps.isEmpty {
                        JobStepProgress(steps: steps)
                    }
                }
            }
            .lineLimit(1)
        }
        .help(job.name)
        .contextMenu { ActionJobCommands(job: job, details: details) }
    }

    @ViewBuilder private func jobName(_ name: String) -> some View {
        if let separator = name.range(of: " / ", options: .backwards) {
            ViewThatFits(in: .horizontal) {
                Text(name)
                HStack(spacing: 0) {
                    Text(name[..<separator.lowerBound]).frame(minWidth: 22, alignment: .leading)
                    Text(verbatim: "/ \(name[separator.upperBound...])").truncationMode(.middle).layoutPriority(1)
                }
            }
        } else {
            Text(name)
        }
    }

    private func jobBox<Label: View>(_ id: Target, in group: Target, selected: Bool, needs: [String],
                                     action: (() -> Void)? = nil, @ViewBuilder label: () -> Label) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        let value = id.accessibilityValue(needs: needs)
        let content = label()
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(minHeight: portY * 2)
            .background {
                shape.fill(Color(nsColor: .controlBackgroundColor))
                if selected { shape.fill(Color.accentColor.opacity(0.12)) }
            }
            .overlay {
                shape.strokeBorder(selected ? Color.accentColor : .secondary.opacity(hovered == group ? 0.7 : 0.35),
                                   lineWidth: selected ? 2 : 1)
            }
            .contentShape(shape)
            .accessibilityElement(children: .combine)
        return Group {
            if let action {
                Button(action: action) { content }
                    .buttonStyle(.plain)
                    .pointerStyle(translation == .zero ? .link : .grabActive)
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
            if let next = layout.neighbor(of: id, in: group, moving: direction, frames: viewport.frames) { focus = next }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(value, isEnabled: !value.isEmpty)
        .anchorPreference(key: JobAnchors.self, value: .bounds) { [id: $0] }
        .id(id)
    }

    private func drawConnections(in context: inout GraphicsContext, frames: [Target: CGRect], hoveredPort: Target?) {
        // Connect at the height of the first row, on the outer border of a parallel group.
        var portFrames: [Target: CGRect] = [:]
        var lanes: [Target: CGFloat] = [:]
        for column in layout.columns {
            let spacing = min(8, (gap - 24) / CGFloat(column.count))
            for (row, card) in column.enumerated() {
                portFrames[card.port] = frames[card.port]?.insetBy(dx: -card.inset, dy: 0)
                lanes[card.port] = (CGFloat(row) - CGFloat(column.count - 1) / 2) * spacing
            }
        }
        var cards = Path()
        cards.addRects(Array(portFrames.values))
        var background = context
        background.clip(to: cards, options: .inverse)
        var routes: [Target: Int] = [:]
        for edge in layout.connections where routes[edge.from] == nil {
            if let from = portFrames[edge.from], let to = portFrames[edge.to], to.minX - from.maxX > width {
                routes[edge.from] = routes.count
            }
        }
        let spacing = min(6, 20 / CGFloat(max(1, routes.count)))
        for active in [false, true] {
            var lines = Path()
            var ports = Path()
            var dots = Path()
            for edge in layout.connections where (hoveredPort.map(edge.touches) ?? false) == active {
                guard let from = portFrames[edge.from], let to = portFrames[edge.to] else { continue }
                let start = CGPoint(x: from.maxX, y: from.minY + portY)
                let end = CGPoint(x: to.minX, y: to.minY + portY)
                let route = routes[edge.from].map { 6 + CGFloat($0) * spacing }
                connect(from: start, to: end, lane: lanes[edge.from] ?? 0, route: route, in: &lines)
                for point in [start, end] {
                    let rect = CGRect(x: point.x - 7, y: point.y - 7, width: 14, height: 14)
                    ports.addEllipse(in: rect)
                    dots.addEllipse(in: rect.insetBy(dx: 3, dy: 3))
                }
            }
            let color = active ? Color.accentColor : Color.secondary.opacity(hovered == nil ? 0.6 : 0.35)
            background.stroke(lines, with: .color(color), lineWidth: active ? 3 : 2)
            context.fill(ports, with: .color(Color(nsColor: .controlBackgroundColor)))
            context.fill(dots, with: .color(color))
        }
    }

    private func connect(from start: CGPoint, to end: CGPoint, lane: CGFloat, route: CGFloat?, in path: inout Path) {
        path.move(to: start)
        if let route, end.x - start.x > width {
            // Separate a direct dependency from a chain through the intervening cards.
            let left = CGPoint(x: start.x + gap / 2, y: route)
            let right = CGPoint(x: end.x - gap / 2, y: route)
            let exit = CGPoint(x: right.x, y: end.y)
            path.addArc(tangent1End: CGPoint(x: left.x, y: start.y), tangent2End: left, radius: 14)
            path.addArc(tangent1End: left, tangent2End: right, radius: 14)
            path.addArc(tangent1End: right, tangent2End: exit, radius: 14)
            path.addArc(tangent1End: exit, tangent2End: end, radius: 14)
        } else if start.y != end.y {
            let radius = min(24, gap / 2 - abs(lane), abs(end.y - start.y) / 2)
            let bend = CGPoint(x: end.x - gap / 2 + lane, y: end.y)
            path.addArc(tangent1End: CGPoint(x: bend.x, y: start.y), tangent2End: bend, radius: radius)
            path.addArc(tangent1End: bend, tangent2End: end, radius: radius)
        }
        path.addLine(to: end)
    }
}

private struct JobStepProgress: View {
    let steps: [ActionJob.Step]

    var body: some View {
        let completed = steps.count { $0.status == "completed" }
        Canvas { context, size in
            let stride = size.width / CGFloat(steps.count)
            for (index, step) in steps.enumerated() {
                let rect = CGRect(x: CGFloat(index) * stride, y: 0, width: stride, height: size.height)
                    .insetBy(dx: min(1, stride / 8), dy: 0)
                let color = step.status == "completed" ? Color.accentColor : Color.secondary.opacity(0.2)
                context.fill(Path(rect), with: .color(color))
            }
        }
        .frame(height: 5)
        .clipShape(.capsule)
        .accessibilityLabel("Step progress")
        .accessibilityValue("\(completed) of \(steps.count) steps complete")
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
                guard (frame.minX...frame.maxX).contains(origin.midX) else { return nil }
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
