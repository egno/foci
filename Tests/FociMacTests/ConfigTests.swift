import FociCore
import Foundation
import Testing

@testable import FociMac

@MainActor
struct ConfigTests {
    @Test func defaultConfigParsesValidatesAndUsesKnownKeys() throws {
        let c = try TOMLConfigSource.parse(DefaultConfig.text)
        #expect(c.validate() == [])
        #expect(c.startAtLogin)
        // Projects without apps (windows linked by hand); the apps are commented examples.
        #expect(c.projects.map(\.name) == ["Pet", "Work"])
        #expect(c.projects.allSatisfy { $0.apps.isEmpty })
        #expect(c.projects.map(\.key) == ["p", "w"])
        #expect(c.apps.isEmpty)
        #expect(c.browser == nil)
        #expect(c.modes["launch"] == nil)
        #expect(c.workspaces["x"] == .secondary)
        for (mode, bindings) in c.modes {
            for combo in bindings.keys {
                #expect(Hotkeys.keyCodes[combo.key] != nil || KeyCombo.tapKeys.contains(combo.key), "\(mode): \(combo)")
            }
        }
    }

    @Test func defaultConfigExamplesWorkUncommented() throws {
        #expect(DefaultConfig.text.contains(DefaultConfig.commented(DefaultConfig.examples)))
        let c = try TOMLConfigSource.parse("browser = 'chrome'\n" + DefaultConfig.examples)
        #expect(c.validate() == [])
        #expect(c.apps["chrome"]?.newWindows == .activeProject)
        #expect(c.apps["chrome"]?.openURL == #"open -a "Google Chrome" {url}"#)
        #expect(c.modes["launch"]?.count == 4)

        // Uncommented in place, the whole default config is a working setup too.
        let uncommented = DefaultConfig.text
            .replacingOccurrences(of: "# browser = 'chrome'", with: "browser = 'chrome'")
            .replacingOccurrences(of: "# slash = 'mode launch'", with: "slash = 'mode launch'")
            .replacingOccurrences(of: "# o = 'mode launch'", with: "o = 'mode launch'")
            .replacingOccurrences(of: DefaultConfig.commented(DefaultConfig.examples), with: DefaultConfig.examples)
            .replacingOccurrences(of: "# apps = [", with: "apps = [")
        let full = try TOMLConfigSource.parse(uncommented)
        #expect(full.validate() == [])
        #expect(full.apps.count == 6)
        #expect(full.projects.map(\.name) == ["Pet", "Work"])
        #expect(full.project("Pet")?.ref("vscode")?.autostart == false)
        #expect(full.project("Work")?.ref("vscode")?.open == ["~/src/work"])
        #expect(full.modes["control"]?[KeyCombo(parsing: "slash")!] == "mode launch")
        #expect(full.modes["cmd"]?[KeyCombo(parsing: "o")!] == "mode launch")
        // Foci reports an unknown mode only when its key is pressed.
        for (mode, bindings) in full.modes {
            for (combo, script) in bindings where script.hasPrefix("mode ") {
                let target = String(script.dropFirst(5))
                #expect(target == "main" || full.modes[target] != nil, "\(mode) \(combo): unknown mode '\(target)'")
            }
        }
    }

    @Test func missingConfigIsCreatedFromTheDefaultOne() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "foci-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        // The directory doesn't exist yet either, like ~/.config/foci on a new Mac.
        let source = TOMLConfigSource(url: dir.appending(path: "foci/config.toml"))
        #expect(try source.installDefaultIfMissing())
        #expect(try String(contentsOf: source.url, encoding: .utf8) == DefaultConfig.text)
        #expect(try source.load().validate() == [])

        // An existing config is never overwritten.
        try "gap = 4\n".write(to: source.url, atomically: true, encoding: .utf8)
        #expect(try !source.installDefaultIfMissing())
        #expect(try source.load().gap == 4)
    }

    @Test func unwritableConfigLocationThrows() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "foci-file-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try "".write(to: file, atomically: true, encoding: .utf8)
        // A file where the config directory should be.
        #expect(throws: (any Error).self) {
            try TOMLConfigSource(url: file.appending(path: "config.toml")).installDefaultIfMissing()
        }
    }

    @Test func parsesAllForms() throws {
        let c = try TOMLConfigSource.parse(
            """
            gap = 8
            default-layout = 'tiles'
            display-order = ['main', 'LG']
            [workspaces]
            w = { display = 'LG' }
            c = { layout = 'maximized', orientation = 'vertical' }
            x = '2'
            [apps.cursor]
            bundle-id = 'com.cursor'
            args = '--user-data-dir {project}'
            launch = 'cursor {open}'
            floating = true
            [[projects]]
            name = 'work'
            apps = ['cursor', { app = 'cursor', autostart = false, workspace = 'c', open = ['~/a', '/b'] }]
            [mode.main.binding]
            alt-1 = ['project work', 'workspace w']
            """)
        #expect(c.gap == 8)
        #expect(c.displayOrder == ["main", "LG"])
        #expect(c.workspaces == ["w": .name("LG"), "c": .main, "x": .index(2)])
        #expect(c.defaultLayout == Layout(.tiles))
        #expect(c.workspaceLayouts == ["c": Layout(.maximized, orientation: .vertical)])
        #expect(c.apps["cursor"]?.floating == true)
        #expect(c.projects[0].apps[1] == ProjectAppRef(app: "cursor", autostart: false, workspace: "c", open: ["~/a", "/b"]))
        #expect(c.modes["main"]?[KeyCombo(modifiers: [.alt], key: "1")] == "project work; workspace w")
    }

    @Test func rejectsTyposAndBadCommands() {
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("[apps.x]\nbundle_id = 'a'") }
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("[mode.main.binding]\nalt-1 = 'teleport'") }
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("[apps.x]\ntitle = '(unclosed'") }
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("gap = ") }
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("default-layout = 'bsp'") }
    }

    /// These crash toml++ inside TOMLKit if they reach it.
    @Test func tableHeadersWithoutAKeyAreErrorsNotCrashes() throws {
        for bad in ["[[[ not toml", "gap = 1\n[=]", "[#]", "[[ .a]]", "[ \n", "["] {
            #expect(throws: ConfigError.self, "\(bad)") { try TOMLConfigSource.checkTableHeaders(bad) }
        }
        #expect(throws: ConfigError("line 3: expected a key in the table header")) {
            try TOMLConfigSource.checkTableHeaders("a = 1\n\n  [[[x]]]")
        }
        // A '[' in a value is not a header.
        for good in [
            "[apps.x]\n[[projects]]\n[ \"a b\" ]\n['c']\n[]", "leader = [\n  [1, 2],\n  [{ a = 1 }],\n]\n[t]",
            "s = '''\n[#\n'''", "s = \"\"\"\n[=\"\"\"\"\n[t]", "s = \"a\\\"[\"\n# [=\n[t]",
        ] {
            #expect(throws: Never.self, "\(good)") { try TOMLConfigSource.checkTableHeaders(good) }
        }
    }

    @Test func browserMustHaveGlobalOpenURL() throws {
        let c = try TOMLConfigSource.parse("browser = 'ff'\n[apps.ff]\nopen-url = 'open -a Firefox {url}'")
        #expect(c.validate() == ["browser: app 'ff' has no global-open-url command"])
        #expect(try TOMLConfigSource.parse("browser = 'ff'").validate() == ["browser: unknown app 'ff'"])
    }

    @Test func keyHintOptionsAndLabels() throws {
        let c = try TOMLConfigSource.parse(
            """
            key-hints-delay = 500
            [mode.main.binding]
            f20 = 'mode control'
            [mode.control]
            label = 'Foci'
            [mode.control.binding]
            w = { run = 'workspace w; mode main', label = 'web' }
            b = { run = ['balance', 'mode main'] }
            """)
        #expect(c.keyHints)
        #expect(c.keyHintsDelay == 0.5)
        #expect(c.modeLabels == ["control": "Foci"])
        #expect(c.modes["control"]?[KeyCombo(modifiers: [], key: "b")] == "balance; mode main")
        #expect(c.bindingLabels["control"] == [KeyCombo(modifiers: [], key: "w"): "web"])
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("[mode.main.binding]\nx = { label = 'a' }") }
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("[mode.main]\nlabel = 1") }
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("key-hints-delay = -1") }
        #expect(try TOMLConfigSource.parse("key-hints = false").keyHints == false)
    }

    @Test func leaderStandsForEachLeaderKey() throws {
        let c = try TOMLConfigSource.parse(
            """
            leader = ['right-cmd', 'f20']
            [mode.main.binding]
            leader = 'mode control'
            [mode.control.binding]
            leader = { run = 'workspace-back-and-forth', label = 'last workspace', repeat = true }
            """)
        let keys = [KeyCombo(parsing: "right-cmd")!, KeyCombo(parsing: "f20")!]
        #expect(c.leaderKeys == keys)
        #expect(c.modes["main"] == [keys[0]: "mode control", keys[1]: "mode control"])
        #expect(c.bindingLabels["control"] == [keys[0]: "last workspace", keys[1]: "last workspace"])
        #expect(c.repeatKeys["control"] == Set(keys))
        #expect(try TOMLConfigSource.parse("leader = 'f20'").leaderKeys == [keys[1]])
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("[mode.main.binding]\nleader = 'mode x'") }
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("leader = ['leader']") }
        #expect(throws: ConfigError.self) {
            try TOMLConfigSource.parse("leader = 'f20'\n[mode.main.binding]\nleader = 'mode x'\nf20 = 'mode y'")
        }
        #expect(KeyHintPanel.keyLabel(.leader) == "Leader")
        #expect(KeyHintPanel.keyLabel(KeyCombo(parsing: "shift-backslash")!) == "|")
        #expect(KeyHintPanel.keyLabel(KeyHint(combo: KeyCombo(parsing: "a")!, label: "workspace", isGroup: false, range: "a-z")) == "a-z")
        #expect(KeyHintPanel.keyLabel(KeyCombo(parsing: "shift-w")!) == "⇧W")
    }

    @Test func workspaceTemplateBindsEveryLetterAndOneCharacterWorkspace() throws {
        let c = try TOMLConfigSource.parse(
            """
            [workspaces]
            1 = 'main'
            web = 'main'
            [mode.control.binding]
            '{workspace}' = 'workspace {workspace}'
            'shift-{workspace}' = { run = 'move-to-workspace --follow {workspace}', label = 'go to {workspace}' }
            x = 'focus next'
            """)
        func k(_ s: String) -> KeyCombo { KeyCombo(parsing: s)! }
        let control = c.modes["control"]!
        #expect(control.count == 27 * 2)
        #expect(control[k("a")] == "workspace a")
        #expect(control[k("1")] == "workspace 1")
        #expect(control[k("x")] == "focus next")
        #expect(control[k("shift-x")] == "move-to-workspace --follow x")
        #expect(control[k("web")] == nil)
        #expect(c.bindingLabels["control"]?[k("shift-x")] == "go to x")
    }

    @Test func projectTemplateBindsEachProjectKey() throws {
        let c = try TOMLConfigSource.parse(
            """
            [[projects]]
            name = 'work'
            [[projects]]
            name = 'pet'
            [[projects]]
            name = 'web'
            key = 'g'
            [mode.project.binding]
            '{project}' = 'project {project}'
            n = 'project --none'
            [mode.link-go.binding]
            '{project}' = { run = 'link --follow {project}', label = 'go with window to {project}' }
            """)
        func k(_ s: String) -> KeyCombo { KeyCombo(parsing: s)! }
        #expect(c.modes["project"] == [k("w"): "project work", k("p"): "project pet", k("g"): "project web", k("n"): "project --none"])
        #expect(c.modes["link-go"]?[k("g")] == "link --follow web")
        #expect(c.bindingLabels["link-go"]?[k("p")] == "go with window to pet")
        #expect(c.keyHints(for: "project").map { "\($0.range ?? $0.combo.description) \($0.label)" }
            == ["g p w project", "n project --none"])
        #expect(c.keyHints(for: "link-go").map { "\($0.range ?? $0.combo.description) \($0.label)" }
            == ["g p w go with window to"])
    }

    @Test func projectKeysMustNotClash() {
        let projects = "[[projects]]\nname = 'work'\n[[projects]]\nname = 'nova'\n"
        #expect(throws: ConfigError.self) {
            try TOMLConfigSource.parse(projects + "[mode.p.binding]\n'{project}' = 'project {project}'\nn = 'project --none'")
        }
        #expect(throws: ConfigError.self) {
            try TOMLConfigSource.parse(projects + "[[projects]]\nname = 'wiki'\n[mode.p.binding]\n'{project}' = 'project {project}'")
        }
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("[[projects]]\nname = 'x'\nkey = ''") }
    }

    @Test func repeatKeysAndTimeouts() throws {
        let c = try TOMLConfigSource.parse(
            """
            leader-timeout = 0
            repeat-timeout = 800
            [mode.control.binding]
            j = { run = 'focus next', repeat = true }
            k = { run = 'focus prev', repeat = false }
            """)
        #expect(c.leaderTimeout == 0)
        #expect(c.repeatTimeout == 0.8)
        #expect(c.repeatKeys["control"] == [KeyCombo(modifiers: [], key: "j")])
        let d = try TOMLConfigSource.parse("")
        #expect(d.leaderTimeout == 5 && d.repeatTimeout == 1 && d.keyHintsDelay == 0.3)
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("repeat-timeout = 0") }
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("leader-timeout = -1") }
        #expect(throws: ConfigError.self) {
            try TOMLConfigSource.parse("[mode.control.binding]\nj = { run = 'focus next', repeat = 1 }")
        }
    }

    @Test func modifierTaps() {
        var t = TapDetector()
        #expect(t.modifier("right-cmd", down: true, at: 0) == nil)
        #expect(t.modifier("right-cmd", down: false, at: 0.1) == "right-cmd")
        // Held too long.
        _ = t.modifier("right-cmd", down: true, at: 1)
        #expect(t.modifier("right-cmd", down: false, at: 2) == nil)
        // A shortcut: ⌘C.
        _ = t.modifier("right-cmd", down: true, at: 3)
        t.interrupt()
        #expect(t.modifier("right-cmd", down: false, at: 3.1) == nil)
        // A chord of modifiers.
        _ = t.modifier("right-cmd", down: true, at: 4)
        _ = t.modifier("left-shift", down: true, at: 4.05)
        #expect(t.modifier("left-shift", down: false, at: 4.1) == nil)
        #expect(t.modifier("right-cmd", down: false, at: 4.15) == nil)
        #expect(KeyHintPanel.keyLabel(KeyCombo(parsing: "right-cmd")!) == "⌘›")
    }

    @Test func heldKeys() throws {
        let space = 49, j = 38
        let hold = KeyCombo(parsing: "hold-space")!, plain = KeyCombo(parsing: "space")!
        var h = HoldDetector()
        h.keys = [space: (hold, nil)]
        // Held past the delay: acts; the rest of the press is swallowed, other keys pass.
        #expect(h.key(space, down: true, plain: true, repeating: false) == .wait(hold))
        #expect(h.key(space, down: true, plain: true, repeating: true) == .swallow)
        let acted = h.held(h.pressID)
        #expect(acted)
        #expect(h.key(j, down: true, plain: true, repeating: false) == .pass)
        #expect(h.key(space, down: true, plain: true, repeating: true) == .swallow)
        #expect(h.key(space, down: false, plain: true, repeating: false) == .swallow)
        // Tapped: typed; the late delay does nothing.
        #expect(h.key(space, down: true, plain: true, repeating: false) == .wait(hold))
        let id = h.pressID
        #expect(h.key(space, down: false, plain: true, repeating: false) == .tapped(nil))
        let late = h.held(id)
        #expect(!late)
        // Typing fast: space, then j before space is up.
        _ = h.key(space, down: true, plain: true, repeating: false)
        #expect(h.key(j, down: true, plain: true, repeating: false) == .typing(space))
        let typed = h.held(h.pressID)
        #expect(!typed)
        #expect(h.key(space, down: false, plain: true, repeating: false) == .pass)
        // With a modifier (⌘Space): not ours.
        #expect(h.key(space, down: true, plain: false, repeating: false) == .pass)
        // A mode that binds space too: a tap runs it.
        h.keys = [space: (hold, plain)]
        _ = h.key(space, down: true, plain: true, repeating: false)
        #expect(h.key(space, down: false, plain: true, repeating: false) == .tapped(plain))
        #expect(KeyHintPanel.keyLabel(hold) == "Hold Space")

        let c = try TOMLConfigSource.parse("hold-delay = 300\nleader = ['hold-space']\n[mode.main.binding]\nleader = 'mode control'")
        #expect(c.holdDelay == 0.3)
        #expect(c.modes["main"] == [hold: "mode control"])
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("hold-delay = 0") }
        #expect(try TOMLConfigSource.parse("focus-history = 3").focusHistory == 3)
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("focus-history = 0") }
    }

    @Test func menuBarStyle() throws {
        #expect(try TOMLConfigSource.parse("").menuBarStyle == .i3)
        #expect(try TOMLConfigSource.parse("menu-bar-style = 'text'").menuBarStyle == .text)
        #expect(throws: ConfigError.self) { try TOMLConfigSource.parse("menu-bar-style = 'fancy'") }
        #expect(MenuBarLabel.symbol("W", "square") == "w.square")
        #expect(MenuBarLabel.symbol("12", "square") == "12.square")
        #expect(MenuBarLabel.symbol("web", "square") == nil)
        #expect(MenuBarLabel.symbol("51", "square") == nil)
    }

    @Test func keyLabelsUseMacSymbols() {
        #expect(KeyHintPanel.keyLabel(KeyCombo(parsing: "shift-ctrl-a")!) == "⌃⇧A")
        #expect(KeyHintPanel.keyLabel(KeyCombo(parsing: "minus")!) == "-")
        #expect(KeyHintPanel.keyLabel(KeyCombo(parsing: "alt-left")!) == "⌥←")
        #expect(KeyHintPanel.keyLabel(KeyCombo(parsing: "f20")!) == "F20")
    }
}

struct PathTests {
    @Test func fociHomeMovesEveryFile() {
        let env = ["FOCI_HOME": "/tmp/foci-test"]
        #expect(FociPaths.config(env).path == "/tmp/foci-test/config.toml")
        #expect(FociPaths.support(env).appending(path: "state.json").path == "/tmp/foci-test/state.json")
        #expect(FociPaths.support(env).appending(path: "foci.sock").path == "/tmp/foci-test/foci.sock")
    }

    @Test func defaultsWithoutFociHome() {
        for env in [[:], ["FOCI_HOME": ""]] {
            #expect(FociPaths.home(env) == nil)
            #expect(FociPaths.config(env).path.hasSuffix("/.config/foci/config.toml"))
            #expect(FociPaths.support(env).path.hasSuffix("/Application Support/Foci"))
        }
    }
}

@MainActor
struct ProjectLayoutConfigTests {
    @Test func projectLayoutsTakeWhatTheyLeaveOutFromTheWorkspaceAndTheDefault() throws {
        let c = try TOMLConfigSource.parse(
            """
            default-layout = 'tiles'
            [workspaces]
            w = { display = 'main', orientation = 'vertical' }
            [[projects]]
            name = 'Work'
            [projects.layouts]
            w = { weights = [2, 1] }
            c = 'maximized'
            x = { layout = 'maximized', orientation = 'horizontal', weights = [1.5, 0.5] }
            [[projects]]
            name = 'Pet'
            """)
        let work = try #require(c.project("Work"))
        #expect(work.layouts["w"] == Layout(.tiles, orientation: .vertical, weights: [2, 1]))
        #expect(work.layouts["c"] == Layout(.maximized))
        #expect(work.layouts["x"] == Layout(.maximized, orientation: .horizontal, weights: [1.5, 0.5]))
        #expect(c.project("Pet")?.layouts == [:])
        #expect(c.layout(of: "w", project: "Work") == work.layouts["w"])
        #expect(c.layout(of: "w", project: "Pet") == Layout(.tiles, orientation: .vertical))
        #expect(c.layout(of: "w", project: nil) == Layout(.tiles, orientation: .vertical))
        #expect(c.layout(of: "q", project: "Work") == Layout(.tiles))
    }

    @Test func workspacesTakeWeightsToo() throws {
        let c = try TOMLConfigSource.parse("[workspaces]\nw = { layout = 'tiles', weights = [3, 1] }")
        #expect(c.workspaceLayouts["w"] == Layout(.tiles, weights: [3, 1]))
    }

    @Test func badProjectLayoutsAreErrors() {
        for bad in [
            "layouts = 'tiles'", "[projects.layouts]\nw = 'bsp'", "[projects.layouts]\nw = 3",
            "[projects.layouts]\nw = { weights = [1, 0] }", "[projects.layouts]\nw = { weights = 2 }",
            "[projects.layouts]\nw = { weights = ['a'] }", "[projects.layouts]\nw = { size = 2 }",
            "[projects.layouts]\nw = { orientation = 'diagonal' }",
        ] {
            #expect(throws: ConfigError.self, "\(bad)") {
                try TOMLConfigSource.parse("[[projects]]\nname = 'Work'\n" + bad)
            }
        }
    }
}

@MainActor
struct ConfigEditorTests {
    let tiles = Layout(.tiles, weights: [2, 1])

    func edit(_ text: String, ws: String = "w", project: String = "Work", layout: Layout? = nil) throws -> String {
        try ConfigEditor.settingLayout(layout ?? tiles, project: project, workspace: ws, in: text)
    }

    @Test func aNewSectionGoesAfterTheProjectsKeysAndEverythingElseStays() throws {
        let original = DefaultConfig.text
        let edited = try edit(original)
        let c = try TOMLConfigSource.parse(edited)
        #expect(c.project("Work")?.layouts["w"] == tiles)
        #expect(c.project("Pet")?.layouts == [:])
        // Comments, order and formatting are as they were: only the section is new.
        let before = original.components(separatedBy: "\n")
        let after = edited.components(separatedBy: "\n")
        #expect(after.filter { !before.contains($0) } == ["[projects.layouts]", "w = { layout = 'tiles', weights = [2.0, 1.0] }"])
        var rest = after
        rest.removeAll { $0 == "[projects.layouts]" || $0.hasPrefix("w = { layout = 'tiles'") }
        #expect(rest.filter { !$0.isEmpty } == before.filter { !$0.isEmpty })
        let at = try #require(after.firstIndex(of: "[projects.layouts]"))
        #expect(after[at - 2] == "name = 'Work'")
    }

    @Test func otherWorkspacesAreAddedAndTheSameOneIsReplaced() throws {
        var text = try edit(DefaultConfig.text)
        text = try edit(text, ws: "c", layout: Layout(.maximized))
        text = try edit(text, ws: "w", layout: Layout(.tiles, orientation: .vertical))
        let c = try TOMLConfigSource.parse(text)
        #expect(c.project("Work")?.layouts == ["c": Layout(.maximized), "w": Layout(.tiles, orientation: .vertical)])
        let lines = text.components(separatedBy: "\n")
        #expect(lines.filter { $0 == "[projects.layouts]" }.count == 1)
        #expect(lines.filter { $0.hasPrefix("w = 'tiles'") || $0.hasPrefix("w = { layout") }.count == 1)
    }

    @Test func onlyWhatDiffersFromTheWorkspaceIsWritten() throws {
        let text = "[workspaces]\nw = { display = 'main', layout = 'tiles', orientation = 'vertical' }\n[[projects]]\nname = 'Work'\n"
        let same = try edit(text, layout: Layout(.tiles, orientation: .vertical))
        #expect(same.contains("\nw = 'tiles'\n"))
        let other = try edit(text, layout: Layout(.tiles, orientation: .auto, weights: [1.5, 0.5]))
        #expect(other.contains("w = { layout = 'tiles', orientation = 'auto', weights = [1.5, 0.5] }"))
        // A project's layout without sizes under a workspace that has some: written as equal sizes.
        let sized = "[workspaces]\nw = { layout = 'tiles', weights = [3, 1] }\n[[projects]]\nname = 'Work'\n"
        let balanced = try edit(sized, layout: Layout(.tiles))
        #expect(balanced.contains("weights = []"))
        #expect(try TOMLConfigSource.parse(balanced).project("Work")?.layouts["w"] == Layout(.tiles))
    }

    @Test func aValueOverSeveralLinesIsNotSplit() throws {
        let text = """
            [[projects]]
            name = 'Work'
            apps = [
              'chrome', # web
              { app = 'kitty', autostart = false },
            ]

            [[projects]]
            name = 'Pet'
            """
        let edited = try edit(text)
        let lines = edited.components(separatedBy: "\n")
        let close = try #require(lines.firstIndex(of: "]"))
        #expect(lines[close + 2] == "[projects.layouts]")
        #expect(try TOMLConfigSource.parse(edited).project("Work")?.layouts["w"] == tiles)
        // The second project is untouched.
        #expect(try TOMLConfigSource.parse(try edit(text, project: "Pet")).project("Work")?.layouts == [:])
        #expect(lines.last == "name = 'Pet'")
    }

    @Test func anExistingSectionGetsTheEntryAfterItsLastOne() throws {
        let text = """
            [[projects]]
            name = 'Work'

            [projects.layouts]
            # sizes
            c = 'maximized'

            [[projects]]
            name = 'Pet'
            """
        let edited = try edit(text)
        #expect(edited.contains("c = 'maximized'\nw = { layout"))
        #expect(try TOMLConfigSource.parse(edited).project("Work")?.layouts.count == 2)
    }

    @Test func anInlineLayoutsLineIsWrittenAgain() throws {
        let text = "[[projects]]\nname = 'Work'\nlayouts = { c = 'maximized' } # mine\n\n[[projects]]\nname = 'Pet'\n"
        let edited = try edit(text)
        #expect(edited.contains("layouts = { c = 'maximized', w = { layout = 'tiles', weights = [2.0, 1.0] } }\n"))
        #expect(try TOMLConfigSource.parse(edited).project("Work")?.layouts.count == 2)
    }

    @Test func quotedKeysAndWindowsLineEndings() throws {
        let text = "[[projects]]\r\nname = 'Work'\r\n"
        let edited = try edit(text, ws: "display 1", layout: Layout(.tiles))
        #expect(edited.contains("\"display 1\" = 'tiles'\r\n"))
        #expect(!edited.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
        #expect(try TOMLConfigSource.parse(edited).project("Work")?.layouts["display 1"] == Layout(.tiles))
    }

    @Test func whatItCantEditSafelyIsAnErrorAndNotAGuess() throws {
        #expect(throws: ConfigError.self) { try edit("[[projects]]\nname = 'Work'\n", project: "Nope") }
        let dotted = "[[projects]]\nname = 'Work'\n[projects.layouts.c]\nlayout = 'tiles'\n"
        #expect(throws: ConfigError.self) { try edit(dotted) }
        #expect(throws: ConfigError.self) { try edit("gap = ", project: "Work") }
    }

    @Test func savingWritesTheFileThroughASymlink() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "foci-save-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appending(path: "dotfiles-config.toml")
        let link = dir.appending(path: "config.toml")
        try "# mine\n[[projects]]\nname = 'Work'\n".write(to: real, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let source = TOMLConfigSource(url: link)
        try source.saveLayout(tiles, project: "Work", workspace: "w")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: link.path)) == real.path)
        #expect(try String(contentsOf: real, encoding: .utf8).hasPrefix("# mine\n"))
        #expect(try source.load().project("Work")?.layouts["w"] == tiles)
    }
}
