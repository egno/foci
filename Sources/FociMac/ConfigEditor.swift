import FociCore
import Foundation

/// Edits `config.toml` as text, so comments, order and the user's formatting stay. Nothing is written unless the
/// edited text parses to exactly the old config plus the change.
@MainActor
enum ConfigEditor {
    /// `text` with the layout of `workspace` under `project` set, in `[projects.layouts]` of the project's
    /// `[[projects]]` (an existing `layouts = { ... }` is rewritten instead).
    static func settingLayout(_ layout: Layout, project: String, workspace: String, in text: String) throws -> String {
        let config = try TOMLConfigSource.parse(text)
        guard let index = config.projects.firstIndex(where: { $0.name == project }) else {
            throw ConfigError("project '\(project)' is not in the config")
        }
        let base = config.workspaceLayouts[workspace] ?? config.defaultLayout
        let cr = text.contains("\r\n") ? "\r" : ""
        var lines = text.components(separatedBy: "\n")

        let starts = lines.indices.filter { header(lines[$0]).map { $0.path == "projects" && $0.isArray } ?? false }
        guard starts.count == config.projects.count else { throw ConfigError("can't find project '\(project)'") }
        let start = starts[index]
        // The project's lines: up to the next table that isn't one of its own sub-tables.
        let end = (start + 1..<lines.count).first {
            guard let h = header(lines[$0]) else { return false }
            return h.path == "projects" || !h.path.hasPrefix("projects.")
        } ?? lines.count
        // Its own keys come before its first sub-table.
        let ownEnd = (start + 1..<end).first { header(lines[$0]) != nil } ?? end

        let value = inlineTable(layout, base: base)
        let key = bareOrQuoted(workspace)
        let entry = "\(key) = \(value)\(cr)"

        if let section = (start + 1..<end).first(where: { header(lines[$0])?.path == "projects.layouts" }) {
            // [projects.layouts]: the workspace's entry is replaced, or one is added after the section's last.
            let sectionEnd = (section + 1..<end).first { header(lines[$0]) != nil } ?? end
            let entries = statements(lines, section + 1..<sectionEnd)
            if let e = entries.first(where: { $0.key == workspace }) {
                lines.replaceSubrange(e.first...e.last, with: [entry])
            } else {
                lines.insert(entry, at: (entries.last?.last ?? section) + 1)
            }
        } else if let e = statements(lines, start + 1..<ownEnd).first(where: { $0.key == "layouts" }) {
            // layouts = { ... }: written again, from the parsed layouts with this one set.
            var all = config.projects[index].layouts
            all[workspace] = layout
            let items = all.sorted { $0.key < $1.key }.map { ws, l in
                "\(bareOrQuoted(ws)) = \(inlineTable(l, base: config.workspaceLayouts[ws] ?? config.defaultLayout))"
            }
            lines.replaceSubrange(e.first...e.last, with: ["layouts = { \(items.joined(separator: ", ")) }\(cr)"])
        } else if config.projects[index].layouts.isEmpty {
            // A new section after the project's last key, set apart by blank lines.
            let last = statements(lines, start + 1..<ownEnd).last?.last ?? start
            var block = [cr, "[projects.layouts]\(cr)", entry]
            if last + 1 < lines.count, !lines[last + 1].trimmingCharacters(in: .whitespaces).isEmpty { block.append(cr) }
            lines.insert(contentsOf: block, at: last + 1)
        } else {
            throw ConfigError(
                "layouts of project '\(project)' are written in a form 'layout save' doesn't edit: "
                    + "use [projects.layouts] or layouts = { ... }, or edit the config by hand")
        }

        let edited = lines.joined(separator: "\n")
        var expected = config
        expected.projects[index].layouts[workspace] = layout
        guard let parsed = try? TOMLConfigSource.parse(edited), parsed == expected else {
            throw ConfigError("can't set the layout of project '\(project)' in the config automatically; edit it by hand")
        }
        return edited
    }

    /// `{ layout = 'tiles', orientation = 'vertical', weights = [1.5, 0.5] }`: only what differs from `base`, which a
    /// project's layout inherits from. `'tiles'` when only the kind does.
    static func inlineTable(_ layout: Layout, base: Layout) -> String {
        var parts = ["layout = '\(layout.kind.rawValue)'"]
        if layout.orientation != base.orientation { parts.append("orientation = '\(layout.orientation.rawValue)'") }
        if layout.weights != base.weights {
            parts.append("weights = [\(layout.weights.map { String($0) }.joined(separator: ", "))]")
        }
        return parts.count == 1 ? "'\(layout.kind.rawValue)'" : "{ \(parts.joined(separator: ", ")) }"
    }

    static func bareOrQuoted(_ key: String) -> String {
        if !key.isEmpty, key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) {
            return key
        }
        return "\"" + key.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// `[a.b]` or `[[a.b]]` on a line of its own (a comment may follow): the dotted path without spaces.
    static func header(_ line: String) -> (path: String, isArray: Bool)? {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.hasPrefix("[") else { return nil }
        let isArray = t.hasPrefix("[[")
        let inner = t.dropFirst(isArray ? 2 : 1)
        guard let close = inner.range(of: isArray ? "]]" : "]") else { return nil }
        let rest = inner[close.upperBound...].trimmingCharacters(in: .whitespaces)
        guard rest.isEmpty || rest.hasPrefix("#") else { return nil }
        return (inner[..<close.lowerBound].filter { !$0.isWhitespace }, isArray)
    }

    /// The `key = value` statements in `lines[range]`, the key unquoted. A value may span lines (an array), so a
    /// statement ends where its brackets and strings are closed.
    static func statements(_ lines: [String], _ range: Range<Int>) -> [(key: String, first: Int, last: Int)] {
        var result: [(key: String, first: Int, last: Int)] = []
        var depth = 0
        var multi: String?  // inside a multi-line string: its closing quotes
        var first = 0
        var key = ""
        for i in range {
            if depth == 0, multi == nil {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                guard !t.hasPrefix("#"), header(lines[i]) == nil, let eq = t.firstIndex(of: "=") else { continue }
                key = t[..<eq].trimmingCharacters(in: .whitespaces)
                if key.count >= 2, let q = key.first, q == "\"" || q == "'", key.last == q {
                    key = String(key.dropFirst().dropLast())
                }
                first = i
            }
            let chars = Array(lines[i])
            var j = 0
            scan: while j < chars.count {
                if let close = multi {
                    if chars[j...].starts(with: Array(close)) { multi = nil; j += 3 } else { j += 1 }
                    continue
                }
                switch chars[j] {
                case "#": break scan
                case "[", "{": depth += 1
                case "]", "}": depth -= 1
                case let q where q == "\"" || q == "'":
                    if chars[j...].starts(with: [q, q, q]) {
                        multi = String(repeating: q, count: 3)
                        j += 3
                        continue
                    }
                    j += 1
                    while j < chars.count, chars[j] != q {
                        j += q == "\"" && chars[j] == "\\" ? 2 : 1
                    }
                default: break
                }
                j += 1
            }
            if depth == 0, multi == nil { result.append((key, first, i)) }
        }
        return result
    }
}
