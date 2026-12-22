import Foundation

struct WorkflowJobDefinition: Sendable {
    let id: String
    let name: String?
    var needs: [String]
    let matrix: Matrix
    let reusable: Bool
    let localWorkflow: String?
    let environment: String?
    var idPrefix = ""
    var namePrefix = ""

    var qualifiedID: String { idPrefix + id }
    var displayName: String { namePrefix + (name ?? id) }

    enum Matrix: Sendable {
        struct Axis: Sendable {
            let key: String
            let values: [String]
        }
        case none
        case axes([Axis])
        case unsupported
    }
}

/// Reads job metadata and dependencies without interpreting steps or expressions.
enum WorkflowJobDefinitions {
    struct Unsupported: Error {}

    static func read(_ workflow: String) throws -> [WorkflowJobDefinition] {
        var lines = workflow.split(whereSeparator: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" })
            .compactMap(Line.init)[...]
        if lines.first?.indent == 0, lines.first?.text == "---" { lines = lines.dropFirst() }
        if lines.last?.indent == 0, lines.last?.text == "..." { lines = lines.dropLast() }
        let root = try fields(lines)
        guard let jobs = root.first(where: { $0.key == "jobs" }), jobs.value.isEmpty else { throw Unsupported() }
        let definitions = try fields(jobs.children).map { job -> WorkflowJobDefinition in
            guard job.value.isEmpty else { throw Unsupported() }
            let properties = try fields(job.children)
            var name: String?
            var needs: [String] = []
            var matrix = WorkflowJobDefinition.Matrix.none
            var reusable = false
            var localWorkflow: String?
            var environment: String?
            for field in properties {
                switch field.key.lowercased() {
                case "name":
                    guard field.children.isEmpty else { throw Unsupported() }
                    name = try scalar(field.value, stringOnly: true)
                case "needs":
                    needs = try field.strings(allowSingle: true)
                    guard needs.allSatisfy(validID), Set(needs).count == needs.count else { throw Unsupported() }
                case "strategy":
                    matrix = try readMatrix(field)
                case "uses":
                    reusable = true
                    if let path = try? scalar(field.value), path.hasPrefix("./") {
                        localWorkflow = String(path.dropFirst(2))
                    }
                case "environment":
                    let value = field.value.isEmpty
                        ? try? fields(field.children).first(where: { $0.key == "name" })?.value
                        : field.value
                    if let value, let literal = try? scalar(value, stringOnly: true), !literal.contains("${{") {
                        environment = literal
                    }
                default:
                    break
                }
            }
            return WorkflowJobDefinition(id: job.key, name: name, needs: needs, matrix: matrix, reusable: reusable,
                                         localWorkflow: localWorkflow, environment: environment)
        }
        try validate(definitions)
        return definitions
    }

    /// A call starts at every root of the called workflow and finishes after all its leaves.
    static func expand(_ definitions: inout [WorkflowJobDefinition], at index: Int, with children: [WorkflowJobDefinition]) {
        let call = definitions[index]
        let prefix = call.qualifiedID + "/"
        let parents = Set(children.flatMap(\.needs))
        let leaves = children.filter { !parents.contains($0.id) }.map { prefix + $0.id }
        for i in definitions.indices where definitions[i].needs.contains(call.qualifiedID) {
            definitions[i].needs = definitions[i].needs.flatMap { $0 == call.qualifiedID ? leaves : [$0] }
        }
        let nested = children.map { child in
            var job = child
            job.idPrefix = prefix
            job.namePrefix = call.displayName + " / "
            job.needs = child.needs.isEmpty ? call.needs : child.needs.map { prefix + $0 }
            return job
        }
        // Keep the calling workflow on the first row when it runs alongside a called workflow.
        definitions.remove(at: index)
        definitions.append(contentsOf: nested)
    }

    private static func validID(_ id: String) -> Bool {
        id.wholeMatch(of: /[a-zA-Z_][a-zA-Z_0-9-]*/) != nil
    }

    // Walk from the roots without recursing on a chain supplied by a pull request.
    private static func validate(_ jobs: [WorkflowJobDefinition]) throws {
        var remaining = Dictionary(uniqueKeysWithValues: jobs.map { ($0.id, $0.needs.count) })
        var dependents: [String: [String]] = [:]
        for job in jobs {
            for id in job.needs { dependents[id, default: []].append(job.id) }
        }
        var ready = jobs.filter { $0.needs.isEmpty }.map(\.id)
        while let id = ready.popLast() {
            remaining[id] = nil
            for next in dependents[id] ?? [] {
                remaining[next, default: 0] -= 1
                if remaining[next] == 0 { ready.append(next) }
            }
        }
        // A missing prerequisite and a cycle both leave jobs that can never become ready.
        guard remaining.isEmpty else { throw Unsupported() }
    }

    private static func readMatrix(_ strategy: Field) throws -> WorkflowJobDefinition.Matrix {
        guard strategy.value.isEmpty else { return .unsupported }
        guard let matrix = try fields(strategy.children).first(where: { $0.key.lowercased() == "matrix" }) else { return .none }
        guard matrix.value.isEmpty else { return .unsupported }
        var axes: [WorkflowJobDefinition.Matrix.Axis] = []
        var combinations = 1
        for field in try fields(matrix.children) {
            let key = field.key.lowercased()
            guard key != "include", key != "exclude",
                  let values = try? field.strings(allowSingle: false), !values.isEmpty,
                  !values.contains(where: { $0.contains("${{") }),
                  // GitHub expands a matrix into at most 256 jobs.
                  values.count <= 256 / combinations else { return .unsupported }
            combinations *= values.count
            axes.append(.init(key: key, values: values))
        }
        return .axes(axes)
    }

    private struct Line {
        let indent: Int
        let text: Substring

        init?(_ line: Substring) {
            let content = line.drop(while: { $0 == " " })
            guard !content.isEmpty, content.first != "#" else { return nil }
            indent = line.utf8.count - content.utf8.count
            text = content
        }

        var item: Bool { text == "-" || text.hasPrefix("- ") }
    }

    private struct Field {
        let key: String
        let value: Substring
        let children: ArraySlice<Line>

        func strings(allowSingle: Bool) throws -> [String] {
            if value.isEmpty {
                guard let indent = children.first?.indent else { throw Unsupported() }
                return try children.map {
                    guard $0.indent == indent, $0.item else { throw Unsupported() }
                    return try scalar($0.text.dropFirst().droppingSpaces, stringOnly: !allowSingle)
                }
            }
            guard children.isEmpty else { throw Unsupported() }
            guard value.first == "[" else {
                guard allowSingle else { throw Unsupported() }
                return [try scalar(value)]
            }
            var rest = value.dropFirst().droppingSpaces
            var values: [String] = []
            while rest.first != "]" {
                values.append(try takeScalar(&rest, inArray: true, stringOnly: !allowSingle))
                if rest.first == "]" { break }
                guard rest.first == "," else { throw Unsupported() }
                rest = rest.dropFirst().droppingSpaces
            }
            try finish(rest.dropFirst())
            return values
        }
    }

    private static func fields(_ block: ArraySlice<Line>) throws -> [Field] {
        guard let indent = block.first?.indent else { throw Unsupported() }
        var fields: [Field] = []
        var seen: Set<String> = []
        var lines = block
        while let line = lines.popFirst() {
            guard line.indent == indent, !line.item, let colon = line.text.firstIndex(of: ":") else { throw Unsupported() }
            let rawKey = line.text[..<colon]
            guard !rawKey.contains("#") else { throw Unsupported() }
            let key = try scalar(rawKey)
            guard validID(key), seen.insert(key.lowercased()).inserted else { throw Unsupported() }
            let tail = line.text[line.text.index(after: colon)...]
            guard tail.isEmpty || tail.first?.isSpace == true else { throw Unsupported() }
            var value = tail.droppingSpaces
            if value.first == "#" { value = value.prefix(0) }
            if let first = value.first, "&*!".contains(first) { throw Unsupported() }

            // A nested block (including a literal or folded scalar) ends at the next sibling.
            // A sequence may also start at its parent's indentation, e.g. steps followed by "- uses:".
            let end = lines.firstIndex { $0.indent < indent || ($0.indent == indent && !$0.item) } ?? lines.endIndex
            let children = lines[..<end]
            if let first = value.first {
                if first == "'" || first == "\"" {
                    guard children.isEmpty else { throw Unsupported() }
                    _ = try scalar(value)
                } else if first != "|" && first != ">" && !children.isEmpty {
                    // A continuation of a plain or flow value could hide another mapping.
                    throw Unsupported()
                }
            }
            fields.append(Field(key: key, value: value, children: children))
            lines = lines[end...]
        }
        return fields
    }

    private static func scalar(_ text: Substring, stringOnly: Bool = false) throws -> String {
        var rest = text
        let value = try takeScalar(&rest, inArray: false, stringOnly: stringOnly)
        try finish(rest)
        return value
    }

    private static func finish(_ rest: Substring) throws {
        let trailing = rest.droppingSpaces
        guard trailing.isEmpty || (rest.first?.isSpace == true && trailing.first == "#") else { throw Unsupported() }
    }

    private static func takeScalar(_ rest: inout Substring, inArray: Bool, stringOnly: Bool) throws -> String {
        guard let first = rest.first else { throw Unsupported() }
        let value: String
        if first == "'" || first == "\"" {
            let original = rest
            rest.removeFirst()
            while true {
                guard let character = rest.popFirst() else { throw Unsupported() }
                if first == "\"", character == "\\" {
                    guard rest.popFirst() != nil else { throw Unsupported() }
                } else if character == first {
                    if first == "'", rest.first == "'" { rest.removeFirst() }
                    else { break }
                }
            }
            let quoted = original[..<rest.startIndex]
            if first == "'" {
                value = quoted.dropFirst().dropLast().replacingOccurrences(of: "''", with: "'")
            } else {
                guard let decoded = try? JSONDecoder().decode(String.self, from: Data(quoted.utf8)) else { throw Unsupported() }
                value = decoded
            }
        } else {
            guard !"&*!|>{}[]#%@`".contains(first), !rest.hasPrefix("- "), !rest.hasPrefix("? ") else { throw Unsupported() }
            let original = rest
            var end = original.startIndex
            var space = false
            while let character = rest.first {
                if inArray && (character == "," || character == "]") { break }
                if character == "#" && space { break }
                if inArray && "[{}".contains(character) { throw Unsupported() }
                rest.removeFirst()
                space = character.isSpace
                if !space { end = rest.startIndex }
            }
            value = String(original[..<end])
            guard !value.isEmpty, !value.contains(": "), !value.contains(":\t"), !value.hasSuffix(":") else { throw Unsupported() }
            if stringOnly && (Double(value) != nil || ["true", "false", "null", "~"].contains(value.lowercased())) {
                throw Unsupported()
            }
            if rest.first == "#" { rest = rest.prefix(0) }
        }
        if inArray { rest = rest.droppingSpaces }
        return value
    }
}

private extension Character {
    var isSpace: Bool { self == " " || self == "\t" }
}

private extension Substring {
    var droppingSpaces: Substring { drop(while: \.isSpace) }
}
