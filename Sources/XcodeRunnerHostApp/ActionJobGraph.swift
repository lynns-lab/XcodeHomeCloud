import Foundation

struct ActionJobGraph: Codable, Equatable, Sendable {
    struct Job: Codable, Equatable, Sendable {
        let id: String
        /// An empty list means no run job yet. A missing list means the match is uncertain.
        let jobIDs: [ActionJob.ID]?
        let needs: [String]
        var name: String?
        var environment: String?
    }

    let jobs: [Job]
    let reason: String?
    var fileName: String?

    static func unavailable(_ reason: String) -> Self {
        Self(jobs: [], reason: reason)
    }

    static func childJobs(for call: WorkflowJobDefinition, in definitions: [WorkflowJobDefinition],
                          jobs: [ActionJob]) -> [ActionJob] {
        let prefix = call.displayName + " / "
        // A skipped caller can coexist with an independent job whose name contains the same prefix.
        if jobs.contains(where: { $0.name == call.displayName && $0.conclusion == "skipped" }) { return [] }
        let candidates = jobs.filter { $0.name.hasPrefix(prefix) }
        var names = Set(candidates.map(\.name))
        guard let longest = names.map({ $0.utf8.count }).max() else { return [] }
        for other in definitions where other.qualifiedID != call.qualifiedID {
            if let exact = other.names(matching: names, upTo: longest) {
                names.subtract(exact)
                if candidates.contains(where: { $0.conclusion == "skipped" && $0.name == other.displayName }) {
                    names.remove(other.displayName)
                }
            } else {
                names = names.filter { !other.couldProduce($0) }
            }
            if names.isEmpty { return [] }
        }
        return candidates.compactMap { job in
            guard names.contains(job.name) else { return nil }
            return ActionJob(id: job.id, name: String(job.name.dropFirst(prefix.count)), status: job.status,
                             conclusion: job.conclusion, htmlUrl: nil, steps: nil)
        }
    }

    static func matches(_ children: [WorkflowJobDefinition], jobs: [ActionJob]) -> Bool {
        // A name can confirm which workflow ran even when several of its jobs share that name.
        let names = Set(jobs.map(\.name))
        let longest = names.map { $0.utf8.count }.max() ?? 0
        return children.contains { child in
            if child.reusable { return names.contains { $0.hasPrefix(child.displayName + " / ") } }
            if child.canMatch, jobs.contains(where: { $0.conclusion == "skipped" && $0.name == child.displayName }) {
                return true
            }
            return child.names(matching: names, upTo: longest)?.isEmpty == false
        }
    }

    static func resolve(definitions: [WorkflowJobDefinition], jobs: [ActionJob]) -> Self {
        let byName = Dictionary(grouping: jobs, by: \.name)
        let observed = Set(byName.keys)
        let longest = observed.map { $0.utf8.count }.max() ?? 0
        var candidates: [String: String] = [:]
        var ambiguous: Set<String> = []
        var uncertain: Set<String> = []
        for definition in definitions {
            let id = definition.qualifiedID
            let name = definition.displayName
            // GitHub can skip a job before expanding its name or adding the default matrix suffix.
            let skipped = definition.canMatch && byName[name]?.first?.conclusion == "skipped"
            var names: Set<String>
            if let exact = definition.names(matching: observed, upTo: longest) {
                names = exact
            } else {
                uncertain.insert(id)
                // An unexpanded expression can rule out another match, never establish one.
                for other in byName.keys where !(skipped && other == name) && definition.couldProduce(other) {
                    ambiguous.insert(other)
                }
                names = []
            }
            if skipped { names.insert(name) }
            for candidate in names {
                if let previous = candidates.updateValue(id, forKey: candidate) {
                    uncertain.insert(previous)
                    ambiguous.insert(candidate)
                }
            }
        }

        var matches: [String: [ActionJob.ID]] = [:]
        let byID = Dictionary(grouping: jobs, by: \.id)
        for job in jobs {
            guard let id = candidates[job.name] else { continue }
            if ambiguous.contains(job.name) || byID[job.id]?.count != 1 || byName[job.name]?.count != 1 {
                uncertain.insert(id)
            } else {
                matches[id, default: []].append(job.id)
            }
        }
        let nodes = definitions.map {
            let id = $0.qualifiedID
            return Job(id: id, jobIDs: matches[id] ?? (uncertain.contains(id) ? nil : []), needs: $0.needs,
                       name: $0.displayName == id ? nil : $0.displayName, environment: $0.environment)
        }
        let partial = nodes.contains { $0.jobIDs == nil } || matches.values.reduce(0) { $0 + $1.count } != jobs.count
        return Self(jobs: nodes, reason: partial ? "The coordinator couldn’t match every job name uniquely." : nil)
    }
}

private extension WorkflowJobDefinition {
    var canMatch: Bool {
        if case .unsupported = matrix { return false }
        return !reusable
    }

    func couldProduce(_ other: String) -> Bool {
        let template = displayName
        if let expression = template.range(of: "${{") {
            guard other.hasPrefix(template[..<expression.lowerBound]) else { return false }
            guard !reusable, let end = template.range(of: "}}", options: .backwards) else { return true }
            return other.hasSuffix(template[end.upperBound...])
        }
        return other == template || other.hasPrefix(template + " (") || (reusable && other.hasPrefix(template + " / "))
    }

    func names(matching observed: Set<String>, upTo limit: Int) -> Set<String>? {
        guard canMatch else { return nil }
        guard case .axes(let axes) = matrix else {
            let literal = displayName
            return literal.contains("${{") ? nil : observed.intersection([literal])
        }

        // Substitute only simple references. Never interpret a value as another expression.
        let keys = Dictionary(uniqueKeysWithValues: axes.enumerated().map { ("matrix." + $0.element.key, $0.offset) })
        var parts: [(literal: Substring, axis: Int)] = []
        var tail = name?[...] ?? ""
        while let start = tail.range(of: "${{") {
            guard let end = tail[start.upperBound...].range(of: "}}") else { return nil }
            let reference = tail[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespaces).lowercased()
            guard let axis = keys[reference] else { return nil }
            parts.append((tail[..<start.lowerBound], axis))
            tail = tail[end.upperBound...]
        }
        var names: Set<String> = []
        let count = axes.reduce(1) { $0 * $1.values.count }
        combinations: for index in 0..<count {
            var position = index
            let values = axes.map { axis in
                defer { position /= axis.values.count }
                return axis.values[position % axis.values.count]
            }
            var expanded = namePrefix
            if name == nil {
                expanded += "\(id) (\(values.joined(separator: ", ")))"
            } else {
                for part in parts {
                    expanded += part.literal
                    expanded += values[part.axis]
                    if expanded.utf8.count > limit { continue combinations }
                }
                expanded += tail
            }
            if observed.contains(expanded) { names.insert(expanded) }
        }
        return names
    }
}
