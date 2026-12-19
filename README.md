# Foci

A small macOS window manager for working on one project at a time, keyboard first.

![Foci with the default config: the leader key menu, workspaces w and t, tiles, switching from project Work to Pet and back](docs/demo.gif)

- **Projects.** A window is either *linked* to one project or *unlinked*. Switching projects shows the target
  project's windows where they were and hides other projects' windows on all displays. Each project gets back
  the workspace it last showed on each display, the focused workspace and the window in front. Unlinked windows
  are never touched by project switching.
- **Workspaces**, AeroSpace style. Every letter is a workspace. Each one lives on one display, and each display
  shows one workspace at a time. Workspace names are shared by all projects: `w` is "web" in every project and
  shows only the active project's browser windows (plus unlinked ones). Displays are followed as they come and
  go: a reconnected display shows its last workspace again, and the focused workspace follows its windows off a
  disconnected one. Displays are called `built-in` (the laptop's screen) and `ext 1`…`ext N` (the others, from the
  left), in the menu, the CLI and the config; the model name (`dell`) works too. They are numbered from the left
  (then top to bottom), or in the order of `display-order = ['built-in', 'ext 2', 'ext 1']` (unlisted ones follow),
  the same order everywhere: the menu bar, `focus-display 2`, `next|prev`, `x = '2'` in
  `[workspaces]`. Display commands take `next|prev` (wrapping), `left|right|up|down` (the nearest display on that
  side), a number, `main`, a name (`ext 2`) or part of the model name.
- **Maximized by default, tiles on demand.** Each workspace is `maximized` (windows fill the display as an
  accordion, like AeroSpace's: the edges of the windows behind the focused one show at its left and right, also on portrait displays,
  `accordion-padding` points, 30; `focus next|prev` cycles) or `tiles` (side by side on landscape, stacked on portrait; `move`, `resize`, `balance`). The layout is
  remembered per project and workspace, and can be written down in the config: `layout save` puts the focused
  workspace's layout and tile sizes into `[projects.layouts]` of the active project in `config.toml` (as text: your
  comments and formatting stay), and `layout reset` drops what you changed since and goes back to the config's.
  `float` takes a window out of the layout.

  ```toml
  [[projects]]
  name = 'Work'

  [projects.layouts]
  w = { layout = 'tiles', weights = [2, 1] }   # two tiles, the first twice as wide
  c = 'maximized'
  x = { layout = 'tiles', orientation = 'vertical' }
  ```

  A project's layout takes what it leaves out from the workspace's (`[workspaces]`) and `default-layout`.
  `weights` are the sizes of the tiles in order (1 for missing ones). A window you resized (or balanced) keeps its
  size until `layout reset`. Foci never saves without checking: the edited file must parse to the old config plus
  the one layout, else nothing is written. Layouts in other forms (`[projects.layouts.w]`, dotted keys) are read,
  but `layout save` won't edit them. The layout menu (leader `'`, or `; l`) has `s` save and `r` reset (in new configs;
  add them to `[mode.layout.binding]` in an existing one).
- **Linking.** Rules over bundle ID, process arguments (`--user-data-dir`, `--instance-group`) and window title
  link windows automatically and re-link them after app restarts. `link <project>` / `unlink` override the rules
  by hand.
- **URL router.** Make Foci the default browser and a link opens in the browser of the project it was clicked
  in: the project's first app with `open-url`, in its last focused window. The opener is the app that sent the
  link, or the nearest parent process with windows (a terminal running `open`, `gh --web`). Links from unlinked
  windows go to the active project. Outside any project, `browser` opens them in an unlinked window.
- **Leader key and submenus**, like AstroNvim. The leader (`leader = ['right-cmd', 'f20', 'ctrl-esc']`: right ⌘
  tapped alone, or a key; `hold-space`: space held for `hold-delay` ms (250), typed as usual when tapped or
  when the next key comes first) opens a menu of single plain keys. The example config's bindings are a
  grammar, leader `;` VERB KIND TARGET, with no arrows or digits:

  | | Key | |
  |---|---|---|
  | VERB | `f` | focus |
  | | `m` | move the focused window there, stay |
  | | `t` | take the focused window there: move it and follow |
  | | `s` | send the focused workspace |
  | KIND | `w` | window order |
  | | `s` | workspace |
  | | `d` | display |
  | | `p` | project |
  | | `a` | window of the same app |
  | TARGET | a letter | workspace, project key |
  | | `,` `.` | previous, next (they repeat, except moving a window to a workspace or display without following it) |
  | | `enter` | the last one |
  | | `n` | no project |

  So `; f s c` focuses workspace `c`, `; m s c` moves the window there, `; t p w` links it to project Work and
  switches to it, `; m p n` unlinks it, `; m w .` swaps it with the next window, `; s d .` sends the workspace
  to the next display. `; l` layout, `; c` config (`r` reload, `e` edit). `; o` launch is commented out, with the
  `[mode.launch]` example.

  The most used sequences have shortcuts, copies of grammar sequences. The leader menu is the workspace menu
  (`; f s`) and the leader twice the project menu (`; f p`); in both, `-` switches to moving the window and `=`
  to taking it along:

  | After the leader | Does | Grammar |
  |---|---|---|
  | `a`–`z`, `enter` | workspace, last workspace | `; f s` |
  | `-` + target | move the window to a workspace | `; m s` |
  | `=` + target | take the window to a workspace | `; t s` |
  | `,` `.` | previous, next window | `; f w` |
  | `space` | last window (`focus-back`) | `; f w enter` |
  | `~` `\|` | previous, next display | `; f d` |
  | `` ` `` `tab` | previous, next window of the focused app | `; f a` |
  | leader | +project: a project's key, `enter` or `space` last project, `,` `.`, `n` no project; `-` link the window, `=` link and follow | `; f p` |
  | `'` | +layout: `t` tiles, `m` maximized, `enter` toggle, `o` orientation, `b` balance, `,` `.` narrower, wider, `f` float, `s` save, `r` reset | `; l` |
  | `/` | +launch: the active project's window of an app, keyed by its workspace. Commented out: uncomment `slash` and the `[mode.launch]` example | `; o` |

  In binding keys `leader` stands for all the leader keys, `{workspace}` for every letter
  (`'{workspace}' = 'workspace {workspace}'`) and `{project}` for each project's key: the first letter of its
  name, or `key = '...'` in its `[[projects]]` (`'{project}' = 'project {project}'`). Modes other than `main` are one-shot: a key acts and Foci returns
  to `main`, unless the key enters another mode or the mode is `sticky = true`. In every submenu `esc` closes and
  `backspace` goes up one level. A submenu also closes after `leader-timeout` ms (5000) and on a click. While a
  submenu is open, keys it doesn't bind are dropped: no app or system hotkey (⌘Space for Spotlight) sees them.
  In a password field (or a terminal with Secure Keyboard Entry) macOS hides keys
  from every hotkey; while a submenu is open Foci takes the key window with an invisible panel, so the menu's
  keys are not typed into the field. The app stays in front, and gets the key window back when the menu closes.
- **Repeat keys**, like Emacs's repeat-mode: after a key with `repeat = true` acts (focus, move, resize), only
  the repeat keys of its mode stay bound for `repeat-timeout` ms (1000), so `leader . . .`. Any other key
  goes to the app.
- **Key hints**, like which-key: if no key is pressed for `key-hints-delay` ms (300), a popup at the bottom
  of the focused display lists the next keys, titled with the path (`Foci › Move window to workspace`). Submenus show as
  `+label`. Keys that do the same with their own key show as one row: `a-z → workspace`. Name things with
  `[mode.<name>] label = '...'` and `key = { run = '...', label = '...' }`.
- **Menu bar**, like AeroSpace's experimental UI: the project, the workspace shown on each display (left to right) as a
  lettered square (focused one filled), hidden workspaces with windows dimmed, and the mode while in a
  submenu. `menu-bar-style = 'i3' | 'squares' | 'text'`. The menu lists projects, one submenu of workspaces per
  display, the layout of the focused workspace and the windows. ⌘-drag the item where you want it; the place sticks
  across launches.
- **Autostart.** When you switch to a workspace and the active project has no window of an app that belongs
  there, Foci launches it (per app, configurable). `launch <app>` does the same on demand, or focuses the window
  if there is one. A project's `open` items (`{ app = 'vscode', open = ['~/src/work'] }`) are substituted, quoted,
  into the app's `{open}`.

Hidden windows are parked off-screen in a bottom corner of their display, one window at a time (like AeroSpace):
the corner that doesn't reach into another display. The middle one of three displays in a row has no such corner,
so its windows park in the free outer corner of a neighbour.
This lets windows of one process (one Chrome) belong to different projects. On quit Foci puts every window
back on screen.

## Install

With [Homebrew](https://brew.sh) (macOS 14+, Apple silicon and Intel):

```sh
brew install --cask egno/tap/foci
open /Applications/Foci.app
```

The cask also links the `foci` CLI into Homebrew's `bin`. `brew upgrade` updates Foci; `brew uninstall --zap foci`
removes the config and the state too.

Or download `Foci-<version>.dmg` from [Releases](https://github.com/egno/foci/releases) (macOS 14+, Apple silicon and
Intel), open it and drag `Foci.app` onto Applications (or unzip `Foci-<version>.zip`). The app isn't notarized, so
macOS blocks it at first; clear the quarantine flag once and open it (the Homebrew cask does this for you):

```sh
xattr -dr com.apple.quarantine /Applications/Foci.app
open /Applications/Foci.app
ln -sf /Applications/Foci.app/Contents/MacOS/foci ~/.local/bin/foci   # optional: the CLI
```

Foci asks for the Accessibility permission on first start: turn Foci on in System Settings → Privacy & Security →
Accessibility, and it starts by itself. Until then the menu bar shows `Foci ⚠ Accessibility`; its menu opens the
settings. Releases are signed with one certificate, so the permission survives updates. Up to 1.0.3 they were signed
ad hoc, one signature per build: updating from those to 1.0.4 asks once more. If the switch is on but doesn't apply,
click **Reset Permission and Ask Again** in Foci's menu (or run `tccutil reset Accessibility dev.foci.Foci`) and turn
it on again. Start Foci from Finder, Spotlight or `open -a Foci`; `foci` without arguments in a terminal does the same.

## Build & run

Requires macOS 14+, Swift 6.

```sh
scripts/make-signing-cert.sh   # once: a stable signature keeps the Accessibility permission across rebuilds
scripts/make-signing-cert.sh "Foci Release"   # once, to release: the same for every release
make test
make install                   # builds build/Foci.app, installs to ~/Applications, starts it
make log                       # follow the log
make release                   # build/Foci-<version>.dmg and .zip for a GitHub release (universal, signed with "Foci Release")
```

The version of a build is the one saved in `Resources/Info.plist`, or the git tag's when they differ
(`scripts/version.sh`): `1.0.4` on the tagged commit, `1.0.4-2-g1a2b3c4` two commits later, `1.0.4-dirty` with
uncommitted changes. The menu's "Version …" item and `foci version` show it; for a build past a release the item
opens the list of releases. `make release` always uses the saved version.

With `start-at-login = true` (the default config) Foci registers itself as a login item; macOS may ask you to allow
it in System Settings → General → Login Items.

To route links, pick Foci in System Settings → Desktop & Dock → Default web browser.

On start, when there is no config yet, Foci writes the example config to `~/.config/foci/config.toml` (even
before it gets the Accessibility permission, which it asks for on first start): workspaces, key bindings and the projects `Pet` and `Work`
(no apps: link windows by hand), with apps and the launch menu as commented-out examples (Chrome, kitty, VS Code,
Firefox) to uncomment and adapt. The config is reloaded on save; problems appear in the menu bar menu (⚠).
State (links, active project and workspaces) is kept in `~/Library/Application Support/Foci/state.json`.
For tests, `FOCI_HOME=<dir>` moves the config (`config.toml`), the state and the CLI socket into `<dir>`.

Don't run Foci and another tiling window manager (AeroSpace, yabai) at the same time.

## CLI

`make install` links `~/.local/bin/foci` to the app binary. With arguments it talks to the running app over
`~/Library/Application Support/Foci/foci.sock`:

```sh
foci project work                     # any command script, same syntax as key bindings
foci 'workspace w; layout tiles'
foci run --window 12055 'link pet'   # target a window by ID instead of the focused one
foci open https://example.com        # open a link in this terminal's project browser (BROWSER='foci open')
foci status [--json]
foci list-windows [--json] [--project work | --unlinked | --active] [--workspace w] [--visible] [--pid 123]
foci list-workspaces [--json]          # displays left to right, as numbered
foci list-projects [--json]
foci subscribe                       # one JSON status line per change, e.g. for sketchybar
foci version                         # the running app's version and its repository (also --version)
```

Exit codes: 0 ok, 1 command failed, 2 usage error, 3 app not running.

## Code layout

| Target | Contents |
|---|---|
| `FociCore` | Domain and application logic, no AppKit: model, config types, commands, link rules (`Linker`), layout (`Planner`), `Engine`, ports (`WindowSystem`, `Launcher`, `StateStore`, `ConfigSource`). |
| `FociMac` | Adapters: Accessibility (`AXWindowSystem`), Carbon hotkeys, TOML config, JSON state, shell launcher, menu bar, `FociApp` (wiring). |
| `foci` | Executable: single-instance lock, starts `FociApp`. |

Core tests run the engine against in-memory fakes (`Tests/FociCoreTests/Fakes.swift`); `Tests/FociMacTests` checks
the TOML config. `Tests/E2E` holds end-to-end scenarios against real windows (`SCENARIOS.md` is the spec, `make e2e`
runs them with a fixture app and its own `FOCI_HOME`; it stops your Foci meanwhile).

## Roadmap

1. **M1:** projects, workspaces on 2 displays, maximized layout, link rules + manual linking, autostart,
   hotkey modes, menu bar, state persistence.
2. **M2:** tiling layout per project+workspace, move, resize, balance.
3. **M3:** `foci` CLI over a Unix socket, `subscribe` for status bars.
4. **M4:** URL router: open links in the opener project's browser window.
5. **M5:** leader key with submenus, key hints, repeat keys; displays connected and disconnected at runtime.
6. **M6 (0.2.0):** three and more displays: `built-in` / `ext N` names, `display-order`, display commands by number,
   side or name, parking in a free corner; releases as a DMG and a Homebrew cask.

## Releasing

1. Set `CFBundleShortVersionString` (and bump `CFBundleVersion`) in `Resources/Info.plist`.
2. `make release` builds `build/Foci-<version>.dmg` and `.zip`: universal, signed with the self-signed "Foci Release"
   certificate (`scripts/make-signing-cert.sh "Foci Release"`, once; keep its key: a new one makes everybody grant the
   Accessibility permission again), not notarized.
3. Tag `v<version>`, push the tag and attach both files to a GitHub release.
4. `make cask TAP=~/proj/homebrew-tap` updates `Casks/foci.rb` in [egno/homebrew-tap](https://github.com/egno/homebrew-tap)
   with the version and the DMG's checksum; commit and push the tap.

## For LLMs

[llms.txt](llms.txt) tells an LLM or a coding agent how to install, configure and use Foci.

## License

[MIT](LICENSE)
