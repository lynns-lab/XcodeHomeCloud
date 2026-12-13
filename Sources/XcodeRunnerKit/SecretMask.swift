import Foundation

/// Match on the original bytes. A match may overlap another one or span several output chunks.
package struct SecretMask {
    private let patterns: Set<Data>
    private let lookahead: Int
    private var tail = Data()
    private var hiddenPrefix = 0

    package init(_ values: [String]) {
        patterns = Set(values.flatMap { $0.split(whereSeparator: \.isNewline).map { Data($0.utf8) } })
        lookahead = max(0, (patterns.map(\.count).max() ?? 0) - 1)
    }

    package mutating func consume(_ chunk: Data, finishing: Bool = false) -> Data {
        guard !patterns.isEmpty else { return chunk }
        tail.append(chunk)
        let end = finishing ? tail.endIndex : tail.endIndex - lookahead
        guard end > tail.startIndex else { return Data() }

        var matches: [Range<Int>] = []
        for pattern in patterns {
            var start = tail.startIndex
            while start < end, let match = tail.range(of: pattern, in: start..<tail.endIndex), match.lowerBound < end {
                matches.append(match)
                start = match.lowerBound + 1
            }
        }
        var result = Data()
        var cursor = tail.startIndex + hiddenPrefix
        for match in matches.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if match.lowerBound >= cursor {
                result.append(tail[cursor..<match.lowerBound])
                result.append(contentsOf: "***".utf8)
            }
            cursor = max(cursor, match.upperBound)
        }
        if cursor < end { result.append(tail[cursor..<end]) }
        hiddenPrefix = max(0, cursor - end)
        tail.removeSubrange(..<end)
        return result
    }
}
