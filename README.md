# NppEventExec (macOS port)

A macOS port of [NppEventExec](https://github.com/MIvanchev/NppEventExec) by
Mihail Ivanchev — a Notepad++ plugin that **automatically runs
[NppExec](https://github.com/d0vgan/NppExec) scripts/commands when Notepad++
events fire** (a file is saved, a buffer is activated, …), driven by a
user-defined rule table:

> *event ↔ regular expression on the document's absolute path ↔ NppExec command/script*

This port targets **Nextpad++** (the macOS port of Notepad++). The rule engine,
the CSV rule storage, the event matching and the execution queue are all ported
for real; the dialogs (Rules, Edit, Queue, About) are reimplemented as native
AppKit modals.

---

## ⚠️ Two things to know before you use it

### 1. It is functional but **inert** — NppExec is not (yet) ported to macOS

NppEventExec's whole job is to *drive NppExec*. With NppExec absent, the
"execute" step has nothing to talk to. So this port:

* **Ports the engine for real.** Rules are saved, listed and edited; file
  events are matched against your rules' regexes; matching rules are queued and
  the queue runs.
* **Keeps the execute step faithful.** When a rule fires it issues exactly the
  same inter-plugin call the Windows version uses —
  `NPPM_MSGTOPLUGIN("NppExec", NPEM_NPPEXEC, …)` with the same parameter struct
  (`szScriptName` = your command, `szScriptArguments` = `"<bufferID>" "<path>"`).
  The host returns `0/FALSE` for that call when no plugin named `NppExec` is
  loaded, so the call simply **no-ops** and the queued entry drains immediately.
* **Tells you once.** On startup the plugin checks for NppExec (via
  `NPEM_GETVERDWORD`). If it's missing you get a single, clearly-worded note;
  it won't nag again.

**Bottom line:** your rules are real and editable today; the plugin will begin
executing them automatically the moment a macOS NppExec exists — no changes
needed here.

### 2. Only **two** of the rule events can ever fire on this host

A rule may be bound to any of the 25 Notepad++ events (the full list is kept so
the rules file stays byte-compatible with Windows). But the macOS host only
dispatches **two** file-lifecycle notifications to plugins:

| Rule event (CSV token)   | Fires on macOS? | Why                                                                 |
|--------------------------|:---------------:|---------------------------------------------------------------------|
| `NPPN_FILESAVED`         | ✅ **yes**      | The host dispatches it after a save.                                 |
| `NPPN_BUFFERACTIVATED`   | ✅ **yes**      | Dispatched when a freshly-opened buffer becomes active **and** on every tab switch — the closest macOS analogue of "file opened". |
| `NPPN_FILEOPENED`        | ❌ no           | Declared by the host but **never fired** → use `NPPN_BUFFERACTIVATED`. |
| `NPPN_FILEBEFORECLOSE`   | ❌ no           | Declared but never fired.                                           |
| `NPPN_FILECLOSED`        | ❌ no           | Declared but never fired.                                           |
| `NPPN_FILEBEFOREOPEN` / `NPPN_FILEBEFORELOAD` / `NPPN_FILELOADFAILED` | ❌ no | Not dispatched to plugins. |
| `NPPN_FILEBEFORESAVE`    | ❌ no           | Not dispatched (only the *post*-save `NPPN_FILESAVED` is).          |
| `NPPN_FILE*DELETE*` / `NPPN_FILE*RENAME*` | ❌ no | Not dispatched to plugins.                                          |
| `NPPN_READY` / `NPPN_SHUTDOWN` / `NPPN_BEFORESHUTDOWN` / `NPPN_CANCELSHUTDOWN` | ❌ no | Delivered to the plugin, but excluded as rule triggers (they carry no document / would fire for every file). |
| `NPPN_LANGCHANGED` / `NPPN_WORDSTYLESUPDATED` / `NPPN_SHORTCUTREMAPPED` / `NPPN_READONLYCHANGED` / `NPPN_DOCORDERCHANGED` / `NPPN_SNAPSHOTDIRTYFILELOADED` | ❌ no | Not dispatched to plugins on this host. |

Rules bound to a non-deliverable event are **stored, listed and editable**, but
the host never delivers that notification, so they can't trigger. The Edit
dialog marks every non-deliverable event with **"(not delivered on macOS)"** so
the limitation is visible right where you pick the event.

---

## Usage

`Plugins → NppEventExec →`

* **Edit rules…** — the rule management dialog: a table of rules with
  **Move up / Move down / Add / Copy / Remove / Edit…**, plus **Reset / Save /
  Close**. Edits live in a working copy; **Save** writes them to disk and makes
  them active. The Enabled? and Background? columns are inline checkboxes;
  double-click a row (or **Edit…**) to change the rest.
* **Execution queue…** — shows the queued/running executions with **Abort**
  (you can't abort the entry NppExec is actively running). Auto-opens (blocking)
  when a *foreground* rule fires, exactly like Windows.
* **About…**

### Rule attributes

| Attribute     | Meaning |
|---------------|---------|
| Enabled?      | If off, the rule is ignored. |
| Event         | The Notepad++ event the rule reacts to (see the table above for what actually fires on macOS). |
| Name          | A label for the rule. Cannot be empty or start/end with whitespace. |
| Regex         | The rule fires only if this expression **fully matches** the document's absolute path (ECMAScript syntax via `std::regex`). |
| Command       | The NppExec command name, or the absolute path of an NppExec script file, to execute. Cannot be empty or start with whitespace. |
| Background?   | If on, the rule runs without blocking the UI. If off (foreground), the Queue dialog blocks until it finishes. |

The two ARGV values passed to the (future) NppExec script are unchanged from the
original: `$(ARGV[1])` = buffer ID, `$(ARGV[2])` = absolute path.

---

## Rule file — Windows-compatible

Rules are stored under the host's plugin-config directory
(`NPPM_GETPLUGINSCONFIGDIR`) as **`NppEventExec_rules.csv`**, in the **same
format** as the original Windows plugin so the file is interchangeable:

* 6 columns, in this exact order:
  `Event,Enabled?,Name,Regex,Command,Background?`
* A header row, then one row per rule.
* RFC-4180 quoting: the three string fields (Name, Regex, Command) are written
  quoted, with a literal `"` escaped as `""`; the Event token and the two
  booleans are written unquoted. Records end with `CRLF`.
* `Event` is the `NPPN_*` token (e.g. `NPPN_FILESAVED`).
* Booleans are written `yes`/`no`; on read they also accept (case-insensitive)
  `1`/`on`/`true` and `0`/`off`/`no`/`false`.

A sample is in [`resources/NppEventExec_rules.sample.csv`](resources/NppEventExec_rules.sample.csv).

---

## What changed from the Windows source

| Windows | macOS |
|---------|-------|
| `::SendMessage(npp, NPPM_*, …)` | `nppData._sendMessage(_nppHandle, …)` |
| `NPPM_GETFULLPATHFROMBUFFERID` (resolve path from the bufferID in `nmhdr.idFrom`) | same — host-implemented |
| `Boost.wregex` (UTF-16, `regex_match`) | `std::regex` ECMAScript over UTF-8 (`regex_match`) |
| Win32 `CreateFile`/`ReadFile`/`WriteFile` + custom UTF-8 CSV codec | `std::ifstream`/`std::ofstream` + an RFC-4180 parser/writer |
| Win32 `DIALOG` templates + ListView + vertical toolbar | programmatic AppKit (`NSWindow` + `NSTableView` + button bar) |
| `MessageBox` | `NSAlert` |
| `SetTimer`/`KillTimer` queue pump | `NSTimer` |
| `NPPM_MSGTOPLUGIN(L"NppExec.dll", …)` | `NPPM_MSGTOPLUGIN("NppExec", …)` (the host keys plugins by folder name, no `.dll`) |

The icon-set credit and the original upstream README are preserved
([`README.upstream.md`](README.upstream.md)); the Win32 toolbar bitmaps are kept
under `resources/` for reference (the macOS dialogs use a plain text button bar).

## Building

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
```

Produces a universal (`arm64` + `x86_64`) `NppEventExec.dylib`. Install it to
`~/Library/Application Support/Nextpad++/plugins/NppEventExec/NppEventExec.dylib`
(the bundled CMake `install` target does this).

## License

GNU General Public License v3 — see [`LICENSE`](LICENSE). Original plugin
© 2016–2017 Mihail Ivanchev.
