import Foundation

public enum Direction: Equatable, Sendable {
    case next, prev
}

/// Which display a display command goes to.
public enum DisplayTarget: Equatable, Sendable {
    /// `next|prev`: the display order (`display-order`, then left to right), wrapping around.
    case cycle(Direction)
    /// `left|right|up|down`: the nearest display on that side, nothing at the edge.
    case side(Side)
    /// `1`, `2`, `main`, `secondary`, `built-in`, `ext 2`, part of the model name.
    case spec(DisplaySpec)

    public init(parsing s: String) {
        switch s {
        case "next": self = .cycle(.next)
        case "prev": self = .cycle(.prev)
        default: self = Side(rawValue: s).map(DisplayTarget.side) ?? .spec(DisplaySpec(parsing: s))
        }
    }
}

public enum Command: Equatable, Sendable {
    public enum LayoutChange: Equatable, Sendable {
        case set(LayoutKind), toggle, toggleOrientation
        /// Back to the config's layout and tile sizes for the focused workspace under the active project.
        case reset
        /// Write the focused workspace's layout and tile sizes into the config, under the active project.
        case save
    }
    public enum ProjectTarget: Equatable, Sendable { case named(String), none, cycle(Direction), backAndForth }
    public enum WorkspaceTarget: Equatable, Sendable {
        case named(String), cycle(Direction), backAndForth

        /// `next|prev` (the workspaces of the focused display), `back` (the previous workspace), or a name.
        public init(parsing s: String) {
            switch s {
            case "next": self = .cycle(.next)
            case "prev": self = .cycle(.prev)
            case "back": self = .backAndForth
            default: self = .named(s)
            }
        }
    }

    case project(ProjectTarget)
    case workspace(WorkspaceTarget)
    case moveToWorkspace(WorkspaceTarget, follow: Bool)
    /// Move the focused window to the workspace shown on another display.
    case moveToDisplay(DisplayTarget, follow: Bool)
    case moveWorkspaceToDisplay(DisplayTarget)
    case focusDisplay(DisplayTarget)
    case focusWindow(Direction)
    /// Cycle the windows of the focused window's app in the active project and unlinked ones, any workspace.
    case focusApp(Direction)
    /// Back in the focus history, revealing the window's project and workspace; repeated, further back.
    case focusBack
    /// Swap the focused window with its neighbour in the workspace order.
    case moveWindow(Direction)
    case layout(LayoutChange)
    /// Grow (+) or shrink (-) the focused tile by this many points.
    case resize(Double)
    /// Make all tiles of the focused workspace the same size.
    case balance
    /// Show the window's project and workspace and focus it (for windows picked in the menu).
    case reveal
    /// Link the focused window to a project; nil = the active project. `follow`: switch to that project too.
    case link(String?, follow: Bool)
    /// `follow`: switch to no project too, so the window stays in view.
    case unlink(follow: Bool)
    case toggleFloat
    /// Focus the active project's window of the app, or launch it.
    case launch(app: String)
    case mode(String)
    case reloadConfig
    case exec(String)

    public struct ParseError: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    /// Parses `cmd1; cmd2`. `exec` takes the rest of the script verbatim.
    public static func parseScript(_ script: String) throws -> [Command] {
        var result: [Command] = []
        var rest = Substring(script)
        while true {
            rest = rest.drop(while: { $0 == " " || $0 == ";" })
            if rest.isEmpty { break }
            if rest.hasPrefix("exec ") {
                result.append(.exec(String(rest.dropFirst(5)).trimmingCharacters(in: .whitespaces)))
                break
            }
            let end = rest.firstIndex(of: ";") ?? rest.endIndex
            result.append(try parse(String(rest[..<end])))
            rest = rest[end...]
        }
        return result
    }

    public static func parse(_ text: String) throws -> Command {
        let words = text.split(separator: " ").map(String.init)
        guard let name = words.first else { throw ParseError(description: "empty command") }
        let args = Array(words.dropFirst())
        func one() throws -> String {
            guard args.count == 1 else { throw ParseError(description: "'\(name)' takes exactly one argument") }
            return args[0]
        }
        func none() throws {
            if !args.isEmpty { throw ParseError(description: "'\(name)' takes no arguments") }
        }
        /// The rest of the command: a display name may have spaces (`ext 2`).
        func displayTarget() throws -> DisplayTarget {
            guard !args.isEmpty else { throw ParseError(description: "usage: \(name) <display>") }
            return DisplayTarget(parsing: args.joined(separator: " "))
        }
        func direction() throws -> Direction {
            switch try one() {
            case "next": return .next
            case "prev": return .prev
            case let a: throw ParseError(description: "'\(name)': expected next|prev, got '\(a)'")
            }
        }
        switch name {
        case "project":
            switch try one() {
            case "--none": return .project(.none)
            case "next": return .project(.cycle(.next))
            case "prev": return .project(.cycle(.prev))
            case let p: return .project(.named(p))
            }
        case "project-back-and-forth": try none(); return .project(.backAndForth)
        case "workspace": return .workspace(WorkspaceTarget(parsing: try one()))
        case "workspace-back-and-forth": try none(); return .workspace(.backAndForth)
        case "move-to-workspace":
            let follow = args.contains("--follow")
            let rest = args.filter { $0 != "--follow" }
            guard rest.count == 1 else { throw ParseError(description: "usage: move-to-workspace [--follow] <name>|next|prev|back") }
            return .moveToWorkspace(WorkspaceTarget(parsing: rest[0]), follow: follow)
        case "move-to-display":
            let follow = args.contains("--follow")
            let rest = args.filter { $0 != "--follow" }
            guard !rest.isEmpty else { throw ParseError(description: "usage: move-to-display [--follow] <display>") }
            return .moveToDisplay(DisplayTarget(parsing: rest.joined(separator: " ")), follow: follow)
        case "move-workspace-to-display": return .moveWorkspaceToDisplay(try displayTarget())
        case "focus-display": return .focusDisplay(try displayTarget())
        case "focus": return .focusWindow(try direction())
        case "focus-app": return .focusApp(try direction())
        case "focus-back": try none(); return .focusBack
        case "move": return .moveWindow(try direction())
        case "layout":
            switch try one() {
            case "tiles": return .layout(.set(.tiles))
            case "maximized": return .layout(.set(.maximized))
            case "toggle": return .layout(.toggle)
            case "toggle-orientation": return .layout(.toggleOrientation)
            case "reset": return .layout(.reset)
            case "save": return .layout(.save)
            case let a:
                throw ParseError(description: "layout: expected tiles|maximized|toggle|toggle-orientation|reset|save, got '\(a)'")
            }
        case "resize":
            let a = try one()
            guard a.hasPrefix("+") || a.hasPrefix("-"), let n = Double(a) else {
                throw ParseError(description: "resize: expected +N or -N points, got '\(a)'")
            }
            return .resize(n)
        case "balance": try none(); return .balance
        case "link":
            let follow = args.contains("--follow")
            let rest = args.filter { $0 != "--follow" }
            guard rest.count == 1 else { throw ParseError(description: "usage: link [--follow] <project>|--active") }
            return .link(rest[0] == "--active" ? nil : rest[0], follow: follow)
        case "unlink":
            guard args.allSatisfy({ $0 == "--follow" }), args.count <= 1 else {
                throw ParseError(description: "usage: unlink [--follow]")
            }
            return .unlink(follow: !args.isEmpty)
        case "reveal": try none(); return .reveal
        case "float": try none(); return .toggleFloat
        case "launch": return .launch(app: try one())
        case "mode": return .mode(try one())
        case "reload-config": try none(); return .reloadConfig
        default: throw ParseError(description: "unknown command '\(name)'")
        }
    }
}
