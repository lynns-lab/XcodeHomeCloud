import SwiftUI

/// Recent runner activity, with the newest sample on the right.
struct RunnerResourceGraphs: View {
    let history: RunnerMetricHistory
    var compact = false

    var body: some View {
        if compact {
            HStack(alignment: .bottom, spacing: 20) { graphs }
        } else {
            Section("Activity") {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { graphs }
                    VStack(spacing: 12) { graphs }
                }
            }
        }
    }

    @ViewBuilder private var graphs: some View {
        ResourceGraph(kind: .cpu, samples: history.samples, compact: compact)
        ResourceGraph(kind: .memory, samples: history.samples, compact: compact)
    }
}

private struct ResourceGraph: View {
    enum Kind { case cpu, memory }
    let kind: Kind
    let samples: [RunnerMetricSample]
    let compact: Bool

    private var title: String { kind == .cpu ? "CPU Load" : "Memory Pressure" }
    private var accessibleValue: String {
        guard let latest = samples.last else { return "Waiting for samples" }
        if kind == .cpu, let cpu = latest.cpu {
            return "User \(cpu.user.formatted(.percent.precision(.fractionLength(0)))), system \(cpu.system.formatted(.percent.precision(.fractionLength(0))))"
        }
        if kind == .memory, let memory = latest.memory {
            switch memory.pressure {
            case 1: return "Normal"
            case 2: return "Warning"
            case 4: return "Critical"
            default: return "Unknown pressure level"
            }
        }
        return "Unavailable"
    }

    private func pressureColor(_ level: Int32) -> Color {
        switch level {
        case 1: .green
        case 2: .orange
        case 4: .red
        default: .secondary
        }
    }

    private var currentValue: String {
        if kind == .cpu, let cpu = samples.last?.cpu {
            return (cpu.user + cpu.system).formatted(.percent.precision(.fractionLength(0)))
        }
        return samples.last?.memory != nil && kind == .memory ? accessibleValue : "—"
    }

    var body: some View {
        if compact {
            VStack(spacing: 3) {
                HStack {
                    Text(kind == .cpu ? "CPU load" : "Memory pressure")
                        .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    Spacer(minLength: 3)
                    Text(currentValue)
                        .font(kind == .cpu ? .title3 : .body).fontWeight(.semibold).monospacedDigit()
                        .foregroundStyle(kind == .cpu ? .primary : pressureColor(samples.last?.memory?.pressure ?? 0))
                }
                .frame(minHeight: 20)
                graph.frame(height: 46)
            }
            .accessibilityElement(children: .combine)
        } else {
            VStack(spacing: 4) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Divider().padding(.horizontal, 8)
                graph.frame(height: 64)
            }
            .padding(4)
            .frame(minWidth: 136, maxWidth: .infinity)
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(.separator) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(accessibleValue)
            .help(kind == .cpu ? "Cyan is user CPU and red is system CPU." : "Green is normal, orange is warning, and red is critical.")
        }
    }

    private var graph: some View {
        Canvas { context, size in
            if compact {
                for y in [size.height / 2, size.height - 0.5] {
                    context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 0.5)), with: .color(.secondary.opacity(0.4)))
                }
            }
            guard let last = samples.last else { return }
            // Cards always span two minutes. Detail graphs advance at least three points per second.
            let width = compact ? size.width - 3 : size.width
            let pointsPerSecond = max(compact ? 0 : 3, width / RunnerMetricHistory.duration)
            func x(_ time: TimeInterval) -> CGFloat {
                width + (time - last.plotTime) * pointsPerSecond
            }
            var areas: [Color: Path] = [:]
            func area(from left: CGPoint, to right: CGPoint, color: Color, opacity: Double) {
                var line = Path()
                line.move(to: left)
                line.addLine(to: right)
                var fill = line
                fill.addLine(to: CGPoint(x: right.x, y: size.height))
                fill.addLine(to: CGPoint(x: left.x, y: size.height))
                fill.closeSubpath()
                if compact {
                    // Fill adjacent segments together to avoid seams between translucent gradients.
                    areas[color, default: Path()].addPath(fill)
                } else {
                    context.fill(fill, with: .color(color.opacity(opacity)), style: FillStyle(antialiased: false))
                }
                context.stroke(line, with: .color(color), lineWidth: compact ? 1.5 : 1)
                if compact, right.x == width {
                    context.fill(Path(ellipseIn: CGRect(x: right.x - 3, y: right.y - 3, width: 6, height: 6)), with: .color(color))
                }
            }
            for (index, sample) in samples.enumerated() {
                let previous = index > 0 ? samples[index - 1] : sample
                // After sleep or a disconnected read, leave the unobserved interval empty.
                let left = sample.plotTime - previous.plotTime <= 15 ? previous : sample
                let end = x(sample.plotTime)
                guard end >= 0 else { continue }
                let start = min(x(left.plotTime), end - 1)
                switch kind {
                case .cpu:
                    guard let cpu = sample.cpu else { continue }
                    let prior = left.cpu ?? cpu
                    let leftX = left.cpu == nil ? end - 1 : start
                    let bottom = size.height
                    let systemLeft = bottom * (1 - prior.system)
                    let systemRight = bottom * (1 - cpu.system)
                    // Activity Monitor overlays the system area on the filled total CPU load.
                    area(from: CGPoint(x: leftX, y: systemLeft - bottom * prior.user),
                         to: CGPoint(x: end, y: systemRight - bottom * cpu.user),
                         color: Color(nsColor: .systemCyan), opacity: 0.3)
                    if !compact {
                        area(from: CGPoint(x: leftX, y: systemLeft), to: CGPoint(x: end, y: systemRight),
                             color: Color(nsColor: .systemRed), opacity: 0.3)
                    }
                case .memory:
                    guard let memory = sample.memory else { continue }
                    let color = pressureColor(memory.pressure)
                    let leftX = left.memory == nil ? end - 1 : start
                    area(from: CGPoint(x: leftX, y: size.height * (1 - (left.memory ?? memory).load)),
                         to: CGPoint(x: end, y: size.height * (1 - memory.load)),
                         color: color, opacity: 0.48)
                }
            }
            for (color, area) in areas {
                let colors = Gradient(colors: [color.opacity(0.4), color.opacity(0.03)])
                context.fill(area, with: .linearGradient(colors, startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            }
        }
        .clipped()
    }
}
