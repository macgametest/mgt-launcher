import Foundation

/// `NAME=value` assignments in entered text. Only the first `=` of each splits it; `;` belongs to the value
/// (MULLION_CONFIG, DXVK_CONFIG). One line with one assignment keeps everything after `=` as the value; several are
/// told apart by new lines or spaces, and a value with spaces must then be quoted. `export ` in front is dropped, and
/// quotes around a whole value are removed. Spaces around `=` are allowed (then one assignment per line), and so are
/// quotes or backticks around the whole text. Foundation only: a test compiles this file alone.
enum EnvironmentAssignments {
    struct Assignment: Equatable {
        var name: String
        var value: String
    }

    static func parse(_ text: String) -> [Assignment] {
        let whole = unwrap(text)
        // A space beside an `=`: line by line, as a value's end cannot be told from the next name otherwise.
        let spaced = #"(?m)^\h*(?:export\h+)?[A-Za-z_][A-Za-z0-9_]*(?:\h+=(?!=)|=\h+\S)"#
        guard whole.range(of: spaced, options: .regularExpression) != nil else { return parseTight(whole) }
        return whole.split(whereSeparator: \.isNewline).flatMap { line -> [Assignment] in
            let line = line.trimmingCharacters(in: .whitespaces)
            if let one = match(#"^(?:export\h+)?([A-Za-z_][A-Za-z0-9_]*)\h+=(?!=)\h*(.*)$"#, in: line).first {
                return [Assignment(name: one.name, value: unquote(one.value.trimmingCharacters(in: .whitespaces)))]
            }
            return parseTight(line)
        }
    }

    /// The text is an assignment from its first character on, not a value with an `=` somewhere in it.
    static func startsWithOne(_ text: String) -> Bool {
        unwrap(text).range(of: #"^(?:export\h+)?[A-Za-z_][A-Za-z0-9_]*\h*=(?!=)"#, options: .regularExpression) != nil
    }

    /// Assignments with no space before their `=`.
    private static func parseTight(_ text: String) -> [Assignment] {
        let many = match(#"(?:^|\s)(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=((?:"[^"]*"|'[^']*'|[^\s"'])*)"#, in: text)
        if !text.contains("\n"), many.count <= 1,
           let one = match(#"^(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$"#, in: text).first {
            return [Assignment(name: one.name, value: unquote(one.value.trimmingCharacters(in: .whitespaces)))]
        }
        return many.map { Assignment(name: $0.name, value: unquote($0.value)) }
    }

    private static func match(_ pattern: String, in text: String) -> [Assignment] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { found in
            guard let name = Range(found.range(at: 1), in: text), let value = Range(found.range(at: 2), in: text) else { return nil }
            return Assignment(name: String(text[name]), value: String(text[value]))
        }
    }

    /// The text without spaces and one pair of quotes or backticks around all of it.
    private static func unwrap(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for (open, close) in [("`", "`"), ("\"", "\""), ("'", "'"), ("“", "”"), ("‘", "’")]
        where trimmed.count >= 2 && trimmed.hasPrefix(open) && trimmed.hasSuffix(close) {
            let inner = trimmed.dropFirst().dropLast()
            if !inner.contains(open), !inner.contains(close) { return inner.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        return trimmed
    }

    private static func unquote(_ value: String) -> String {
        for quote in ["\"", "'"] where value.count >= 2 && value.hasPrefix(quote) && value.hasSuffix(quote) {
            let inner = value.dropFirst().dropLast()
            if !inner.contains(Character(quote)) { return String(inner) }
        }
        return value
    }
}

/// The NAME and value fields that add a variable, and further assignments of one paste that wait for their turn.
struct VariableEntry: Equatable {
    var name = ""
    var value = ""
    private(set) var waiting: [EnvironmentAssignments.Assignment] = []

    enum Result: Equatable {
        case add(EnvironmentAssignments.Assignment)
        case refused(String)
        /// Both fields are empty.
        case nothing
    }

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    /// Text with `=` in the name field: the first assignment goes into the two fields, further ones wait.
    @discardableResult
    mutating func splitName() -> Bool {
        name.contains("=") && fill(EnvironmentAssignments.parse(name))
    }

    /// A whole assignment in the value field is split the same way while the name field is empty. With the same name
    /// already there, a paste (more than one character at once) keeps only its value. Values themselves may hold `=`
    /// (MULLION_CONFIG=dxgi.customVendorId=10de), so nothing else is touched. `before`: the field's text until now.
    @discardableResult
    mutating func splitValue(before: String) -> Bool {
        guard EnvironmentAssignments.startsWithOne(value) else { return false }
        let found = EnvironmentAssignments.parse(value)
        if trimmedName.isEmpty { return fill(found) }
        guard found.count == 1, found[0].name == trimmedName, Self.inserted(before, value) > 1 else { return false }
        value = found[0].value
        return true
    }

    /// Return or Add: what to add (text that still holds a whole assignment is split first), then the fields get the
    /// next waiting assignment or are emptied. Refused, they stay as they are.
    mutating func take() -> Result {
        if trimmedName.isEmpty {
            if value.trimmingCharacters(in: .whitespaces).isEmpty { return .nothing }
            guard splitValue(before: value) else { return .refused("Enter a name first, or the whole text as NAME=value.") }
        } else if name.contains("="), !splitName() {
            return .refused("Not a variable name: use only letters, digits and _ before the first =, and don't start with a digit.")
        }
        let taken = EnvironmentAssignments.Assignment(name: trimmedName, value: value)
        let next = waiting.isEmpty ? nil : waiting.removeFirst()
        name = next?.name ?? ""
        value = next?.value ?? ""
        return .add(taken)
    }

    private mutating func fill(_ found: [EnvironmentAssignments.Assignment]) -> Bool {
        guard let first = found.first else { return false }
        name = first.name
        value = first.value
        waiting = Array(found.dropFirst())
        return true
    }

    /// How many characters the change from `old` to `new` put in: one when typing, more for a paste.
    private static func inserted(_ old: String, _ new: String) -> Int {
        let a = Array(old), b = Array(new)
        var head = 0, tail = 0
        while head < min(a.count, b.count), a[head] == b[head] { head += 1 }
        while tail < min(a.count, b.count) - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        return b.count - head - tail
    }
}
