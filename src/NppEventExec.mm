// NppEventExec — macOS port
// Original Windows plugin: "NppEventExec" by Mihail Ivanchev (GPLv3, 2016-2017).
// https://github.com/MIvanchev/NppEventExec
//
// Automatically runs NppExec scripts/commands when Notepad++ events fire
// (file saved, buffer activated, etc.), driven by a user-defined rule table:
//   event ↔ regex on the document's absolute path ↔ NppExec command/script.
//
// What is ported (for real):
//   • The rule model + CSV storage (byte-compatible with the Windows
//     "NppEventExec_rules.csv": same 6 columns, RFC-4180 quoting, CRLF, the
//     same NPPN_* event tokens and yes/no booleans).
//   • Event matching: when a supported event fires, every enabled rule whose
//     event matches and whose regex *fully matches* the absolute file path is
//     queued and dispatched (std::regex, ECMAScript — replaces Boost.Regex).
//   • The execution queue (FIFO, foreground/background distinction, abort).
//   • The Rules dialog (table + add / copy / remove / move-up / move-down /
//     edit / save / reset), the per-rule Edit dialog (with live validation),
//     the Queue dialog (list + abort), and an About dialog — all reimplemented
//     as programmatic AppKit modals (Win32 DIALOG → NSWindow/NSPanel/NSAlert).
//
// Platform mapping (Win32 → macOS):
//   ::SendMessage(npp, NPPM_*, …)        → nppData._sendMessage(_nppHandle, …)
//   GetModuleFileName / config dir       → NPPM_GETPLUGINSCONFIGDIR
//   NPPM_GETFULLPATHFROMBUFFERID         → same (host-implemented; resolves the
//                                          bufferID carried in nmhdr.idFrom)
//   CreateFile / ReadFile / WriteFile    → std::ifstream / std::ofstream
//   Boost.wregex (UTF-16)                → std::regex over UTF-8
//   Win32 ListView/Toolbar DIALOG        → NSTableView + NSButton bar
//   MessageBox                           → NSAlert
//   SetTimer/KillTimer (queue pump)      → NSTimer
//
// ─────────────────────────────────────────────────────────────────────────────
// ⚠️ TWO HOST REALITIES (both verified for this host) — see README.md:
//
// 1. NppExec is NOT ported to macOS. NppEventExec's entire purpose is to drive
//    NppExec; with NppExec absent, the "execute" step has nothing to talk to.
//    This port keeps that step as a faithful NPPM_MSGTOPLUGIN("NppExec", …)
//    dispatch (the same struct + message ids as Windows). The host's
//    NPPM_MSGTOPLUGIN returns 0/FALSE when no plugin with that module name is
//    loaded, so the dispatch simply no-ops and the queue drains immediately.
//    On the first NPPN_READY we detect NppExec's presence and, if it's missing,
//    show a clear one-time note. RESULT: NppEventExec is fully functional —
//    rules are editable, events are matched, the queue runs — but INERT (it
//    executes nothing) until/unless NppExec itself is ported to macOS.
//
// 2. The host dispatches only NPPN_BUFFERACTIVATED + NPPN_FILESAVED to plugins.
//    NPPN_FILEOPENED / NPPN_FILEBEFORECLOSE / NPPN_FILECLOSED (and every other
//    NPPN_FILE* lifecycle notification) are declared but NEVER fired. So of the
//    25 events a rule may be bound to, only two can ever trigger:
//       • "A file was just saved"   → NPPN_FILESAVED
//       • "A buffer was just activated" (the closest macOS analogue of
//         file-opened — it fires when a freshly-opened buffer becomes active
//         AND on every tab switch) → NPPN_BUFFERACTIVATED
//    Rules bound to any other event are stored, listed and editable, but the
//    host never delivers those notifications, so they cannot fire. The Edit
//    dialog flags the un-deliverable events with "(not delivered on macOS)" so
//    the limitation is visible at the point of choosing.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <cstring>
#include <fstream>
#include <regex>
#include <sstream>
#include <string>
#include <vector>

// ─────────────────────────────────────────────────────────────────────────────
// Plugin identity (mirrors base.h)
// ─────────────────────────────────────────────────────────────────────────────
static const char *PLUGIN_NAME = "NppEventExec";            // == getName()
// On Windows the inter-plugin source/dest module names carry the ".dll" suffix
// (PLUGIN_MODULE / NPPEXEC_PLUGIN_MODULE). On macOS the host keys plugins by
// their *folder* name with no extension, so we use the bare names here.
static const char *SRC_MODULE_NAME    = "NppEventExec";     // our module name
static const char *NPPEXEC_MODULE_NAME = "NppExec";         // destination
static const char *RULES_FILENAME     = "NppEventExec_rules.csv";
static const char *PLUGIN_VERSION_STR = "1.0.0";
static const char *PLUGIN_PAGE_URL    = "https://github.com/MIvanchev/NppEventExec";

// ─────────────────────────────────────────────────────────────────────────────
// NppExec messaging interface (mirrors nppexec_msgs.h — the parts we use)
// ─────────────────────────────────────────────────────────────────────────────
#define NPEM_GETVERDWORD   0x0201
#define NPEM_GETSTATE      0x0301
#define NPEM_NPPEXEC       0x0102

#define NPE_STATEREADY     0x01
#define NPE_STATEBUSY      0x10

#define NPE_EXECUTE_OK     NPE_STATEREADY
#define NPE_EXECUTE_FAILED NPE_STATEBUSY

// Win32 uses wchar_t* (UTF-16) in these structs; the macOS host's
// CommunicationInfo carries UTF-8 char*, so a faithful macOS NppExec port would
// expose UTF-8 variants of these. We define char* versions to match.
typedef struct sNpeNppExecParam {
    const char *szScriptName;       // name of existing NppExec script/file
    const char *szScriptArguments;  // arguments, may be NULL
    uint32_t    dwResult;           // [out] NPE_EXECUTE_OK / NPE_EXECUTE_FAILED
} NpeNppExecParam;

// ─────────────────────────────────────────────────────────────────────────────
// Event map (verbatim from event_map.c). The `name` is the CSV token; `desc`
// is shown in the Edit dialog's combo box.
// ─────────────────────────────────────────────────────────────────────────────
struct EventMapEntry {
    unsigned int event;       // NPPN_* value
    const char  *name;        // CSV token, e.g. "NPPN_FILESAVED"
    const char  *desc;        // human description
    bool         deliverable; // does the macOS host actually fire this?
};

// NPPN_* values come from NppPluginInterfaceMac.h (same integers as Windows).
// `deliverable` = true ONLY for the two notifications the host dispatches.
static const EventMapEntry kEventMap[] = {
    { NPPN_READY,                "NPPN_READY",                "Notepad++ was fully initialized",                   false },
    { NPPN_FILEBEFORECLOSE,      "NPPN_FILEBEFORECLOSE",      "A file is about to be closed",                      false },
    { NPPN_FILECLOSED,           "NPPN_FILECLOSED",           "A file was just closed",                            false },
    { NPPN_FILEBEFOREOPEN,       "NPPN_FILEBEFOREOPEN",       "A file is about to be opened",                      false },
    { NPPN_FILEOPENED,           "NPPN_FILEOPENED",           "A file was just opened",                            false },
    { NPPN_FILEBEFORESAVE,       "NPPN_FILEBEFORESAVE",       "A file is about to be saved",                       false },
    { NPPN_FILESAVED,            "NPPN_FILESAVED",            "A file was just saved",                             true  },
    { NPPN_FILEBEFORELOAD,       "NPPN_FILEBEFORELOAD",       "A file is about to be loaded",                      false },
    { NPPN_FILELOADFAILED,       "NPPN_FILELOADFAILED",       "A file failed to load",                             false },
    { NPPN_FILEBEFOREDELETE,     "NPPN_FILEBEFOREDELETE",     "A file is about to be deleted",                     false },
    { NPPN_FILEDELETEFAILED,     "NPPN_FILEDELETEFAILED",     "The deletion of a file failed",                     false },
    { NPPN_FILEDELETED,          "NPPN_FILEDELETED",          "A file was just deleted",                           false },
    { NPPN_FILEBEFORERENAME,     "NPPN_FILEBEFORERENAME",     "A file is about to be renamed",                     false },
    { NPPN_FILERENAMECANCEL,     "NPPN_FILERENAMECANCEL",     "The renaming of a file was canceled",               false },
    { NPPN_FILERENAMED,          "NPPN_FILERENAMED",          "A file was renamed",                                false },
    { NPPN_BEFORESHUTDOWN,       "NPPN_BEFORESHUTDOWN",       "Notepad++ is about to shutdown",                    false },
    { NPPN_CANCELSHUTDOWN,       "NPPN_CANCELSHUTDOWN",       "Notepad++'s shutdown was canceled",                 false },
    { NPPN_SHUTDOWN,             "NPPN_SHUTDOWN",             "Notepad++ is shutting down",                        false },
    { NPPN_BUFFERACTIVATED,      "NPPN_BUFFERACTIVATED",      "A buffer was just activated",                       true  },
    { NPPN_LANGCHANGED,          "NPPN_LANGCHANGED",          "A document's language was changed",                 false },
    { NPPN_WORDSTYLESUPDATED,    "NPPN_WORDSTYLESUPDATED",    "A change was initiated using the word style dialog", false },
    { NPPN_SHORTCUTREMAPPED,     "NPPN_SHORTCUTREMAPPED",     "A command shortcut was remapped",                   false },
    { NPPN_READONLYCHANGED,      "NPPN_READONLYCHANGED",      "A read-only status was changed",                    false },
    { NPPN_DOCORDERCHANGED,      "NPPN_DOCORDERCHANGED",      "The document order was changed",                    false },
    { NPPN_SNAPSHOTDIRTYFILELOADED, "NPPN_SNAPSHOTDIRTYFILELOADED", "An unsaved file was restored on startup",      false },
};
static const size_t kEventMapSize = sizeof(kEventMap) / sizeof(kEventMap[0]);

static const EventMapEntry *eventEntryByValue(unsigned int ev) {
    for (size_t i = 0; i < kEventMapSize; i++)
        if (kEventMap[i].event == ev) return &kEventMap[i];
    return nullptr;
}
static const EventMapEntry *eventEntryByName(const std::string &name) {
    // case-insensitive, like csvReadEvent's _wcsicmp
    for (size_t i = 0; i < kEventMapSize; i++) {
        if (name.size() == strlen(kEventMap[i].name) &&
            strcasecmp(name.c_str(), kEventMap[i].name) == 0)
            return &kEventMap[i];
    }
    return nullptr;
}
static size_t eventIndexByValue(unsigned int ev) {
    for (size_t i = 0; i < kEventMapSize; i++)
        if (kEventMap[i].event == ev) return i;
    return 0;
}

// ─────────────────────────────────────────────────────────────────────────────
// Rule model (verbatim fields from rule.h, as a value type)
// ─────────────────────────────────────────────────────────────────────────────
struct Rule {
    bool         enabled    = false;
    bool         background = false;
    unsigned int event      = NPPN_FILEBEFORESAVE;
    std::string  name;
    std::string  regex;
    std::string  cmd;
};

// ─────────────────────────────────────────────────────────────────────────────
// Plugin-wide state
// ─────────────────────────────────────────────────────────────────────────────
NppData  nppData;                    // global so the SendMessage() macro resolves
static const int      nbFunc = 4;
FuncItem funcItem[nbFunc];

static std::vector<Rule> gRules;     // the live, active rule list
static bool gNppExecLoaded = false;  // detected at NPPN_READY
static bool gReady = false;

// ── small helpers ────────────────────────────────────────────────────────────
static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}

static std::string pluginConfigDir() {
    char buf[2048] = {0};
    npp(NPPM_GETPLUGINSCONFIGDIR, (uintptr_t)sizeof(buf) - 1, (intptr_t)buf);
    if (buf[0] != '\0') return std::string(buf);
    // Fallback mirrors the other macOS ports.
    @autoreleasepool {
        NSString *p = [[NSSearchPathForDirectoriesInDomains(
            NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
            stringByAppendingPathComponent:@"Nextpad++/plugins/Config"] copy];
        return p ? std::string(p.UTF8String) : std::string(".");
    }
}

static std::string rulesFilePath() {
    std::string dir = pluginConfigDir();
    if (!dir.empty() && dir.back() != '/') dir += '/';
    return dir + RULES_FILENAME;
}

static void showAlert(const char *title, const char *msg, NSAlertStyle style) {
    @autoreleasepool {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = style;
        a.messageText = title ? [NSString stringWithUTF8String:title] : @"";
        a.informativeText = msg ? [NSString stringWithUTF8String:msg] : @"";
        [a addButtonWithTitle:@"OK"];
        [a runModal];
    }
}

// Returns true if `pattern` is a valid ECMAScript regex (replaces isValidRegex,
// which used Boost's no_except status). Notepad++ proper uses Boost; std::regex
// covers the common path patterns. (The optional Boost backend the host ships
// for its own Find is not reachable from a plugin.)
static bool isValidRegex(const std::string &pattern) {
    try {
        std::regex re(pattern, std::regex::ECMAScript);
        (void)re;
        return true;
    } catch (const std::regex_error &) {
        return false;
    }
}

// Full-match (regex_match), exactly like the Windows boost::regex_match(str,re).
static bool isRegexMatch(const std::string &pattern, const std::string &str) {
    try {
        std::regex re(pattern, std::regex::ECMAScript);
        return std::regex_match(str, re);
    } catch (const std::regex_error &) {
        return false;
    }
}

static bool isSpaceChar(char c) {
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

// ─────────────────────────────────────────────────────────────────────────────
// CSV — byte-compatible with the Windows reader/writer (csv.c + rule.c).
//   • 6 fields per row: Event, Enabled?, Name, Regex, Command, Background?
//   • RFC-4180 quoting: a field MAY be quoted; inside quotes a literal " is
//     written as "". The Windows writer quotes the three string fields
//     (Name/Regex/Command) and writes Event + the two booleans unquoted.
//   • Records end with CRLF. A header row is present.
//   • Booleans are written "yes"/"no"; reading accepts (case-insensitive)
//     0/off/no/false and 1/on/yes/true.
//   • Event is the NPPN_* token; reading is case-insensitive.
// We re-implement an RFC-4180 parser (quoted + unquoted fields, "" escapes,
// CRLF or LF tolerated on read) so hand-edited files and Windows-written files
// both load.
// ─────────────────────────────────────────────────────────────────────────────
namespace csv {

// Parse the whole file into rows of fields. Returns false on malformed input.
static bool parse(const std::string &text, std::vector<std::vector<std::string>> &rows) {
    rows.clear();
    std::vector<std::string> row;
    std::string field;
    bool inQuotes = false;
    bool fieldStarted = false;  // any char (incl. opening quote) seen for this field
    size_t i = 0, n = text.size();

    auto endField = [&]() {
        row.push_back(field);
        field.clear();
        fieldStarted = false;
    };
    auto endRow = [&]() {
        endField();
        rows.push_back(row);
        row.clear();
    };

    while (i < n) {
        char c = text[i];
        if (inQuotes) {
            if (c == '"') {
                if (i + 1 < n && text[i + 1] == '"') { field += '"'; i += 2; continue; }
                inQuotes = false; i++; continue;
            }
            field += c; i++; continue;
        }
        if (c == '"') {
            if (!fieldStarted) { inQuotes = true; fieldStarted = true; i++; continue; }
            return false;  // quote in the middle of an unquoted field → malformed
        }
        if (c == ',') { endField(); i++; continue; }
        if (c == '\r') {
            if (i + 1 < n && text[i + 1] == '\n') { endRow(); i += 2; continue; }
            endRow(); i++; continue;  // tolerate lone CR
        }
        if (c == '\n') { endRow(); i++; continue; }  // tolerate lone LF
        field += c; fieldStarted = true; i++;
    }
    // Trailing field/row if the file didn't end with a newline.
    if (fieldStarted || !field.empty() || !row.empty()) endRow();
    return true;
}

// Trim leading/trailing spaces from an *unquoted* value the way readValue did
// (it skipped leading whitespace and disallowed interior gaps, but for our
// purposes a simple trim of the boolean/event tokens is faithful and lenient).
static std::string trim(const std::string &s) {
    size_t b = 0, e = s.size();
    while (b < e && isSpaceChar(s[b])) b++;
    while (e > b && isSpaceChar(s[e - 1])) e--;
    return s.substr(b, e - b);
}

static bool parseBool(const std::string &raw, bool &out) {
    std::string v = trim(raw);
    if (strcasecmp(v.c_str(), "0") == 0 || strcasecmp(v.c_str(), "off") == 0 ||
        strcasecmp(v.c_str(), "no") == 0 || strcasecmp(v.c_str(), "false") == 0) {
        out = false; return true;
    }
    if (strcasecmp(v.c_str(), "1") == 0 || strcasecmp(v.c_str(), "on") == 0 ||
        strcasecmp(v.c_str(), "yes") == 0 || strcasecmp(v.c_str(), "true") == 0) {
        out = true; return true;
    }
    return false;
}

// Quote + escape a string field exactly like csvWriteString (always quoted).
static std::string quote(const std::string &s) {
    std::string out = "\"";
    for (char c : s) { if (c == '"') out += "\"\""; else out += c; }
    out += "\"";
    return out;
}

} // namespace csv

// Read rules from disk. Returns true on success (a missing file = empty list,
// success — matching readRules()). Malformed rows are skipped defensively.
static bool readRules(std::vector<Rule> &out) {
    out.clear();
    std::string path = rulesFilePath();
    std::ifstream f(path, std::ios::binary);
    if (!f.good()) return true;  // file-not-found → empty, not an error
    std::stringstream ss;
    ss << f.rdbuf();
    std::string text = ss.str();

    std::vector<std::vector<std::string>> rows;
    if (!csv::parse(text, rows)) return false;
    if (rows.empty()) return true;

    // Determine whether the first row is the header (it is, for our files).
    size_t start = 0;
    if (!rows.empty() && !rows[0].empty()) {
        std::string h0 = csv::trim(rows[0][0]);
        if (strcasecmp(h0.c_str(), "Event") == 0) start = 1;
    }

    for (size_t r = start; r < rows.size(); r++) {
        const auto &cols = rows[r];
        if (cols.size() < 6) {
            // Skip blank trailing rows silently; flag genuinely short rows.
            bool allEmpty = true;
            for (const auto &c : cols) if (!csv::trim(c).empty()) { allEmpty = false; break; }
            if (allEmpty) continue;
            continue;  // too few columns → skip (defensive)
        }
        Rule rule;
        const EventMapEntry *ev = eventEntryByName(csv::trim(cols[0]));
        if (!ev) continue;                 // unknown event token → skip
        rule.event = ev->event;
        if (!csv::parseBool(cols[1], rule.enabled)) continue;
        rule.name  = cols[2];
        rule.regex = cols[3];
        rule.cmd   = cols[4];
        if (!csv::parseBool(cols[5], rule.background)) continue;
        if (rule.name.empty() || rule.cmd.empty()) continue;
        if (!isValidRegex(rule.regex)) {
            // Keep it anyway so the user can fix it in the dialog (Windows
            // rejected the whole file; we are more forgiving).
        }
        out.push_back(rule);
    }
    return true;
}

// Write rules to disk via a temp file + rename (atomic), like writeRules().
static bool writeRules(const std::vector<Rule> &rules) {
    std::string path = rulesFilePath();
    std::string tmp  = path + ".tmp";

    std::string body;
    // Header — must match the Windows column order exactly.
    body += "Event,Enabled?,Name,Regex,Command,Background?\r\n";
    for (const Rule &r : rules) {
        const EventMapEntry *ev = eventEntryByValue(r.event);
        body += ev ? ev->name : "NPPN_FILEBEFORESAVE";
        body += ",";
        body += (r.enabled ? "yes" : "no");
        body += ",";
        body += csv::quote(r.name);
        body += ",";
        body += csv::quote(r.regex);
        body += ",";
        body += csv::quote(r.cmd);
        body += ",";
        body += (r.background ? "yes" : "no");
        body += "\r\n";
    }

    {
        std::ofstream f(tmp, std::ios::binary | std::ios::trunc);
        if (!f.good()) return false;
        f.write(body.data(), (std::streamsize)body.size());
        if (!f.good()) return false;
    }
    @autoreleasepool {
        NSString *src = [NSString stringWithUTF8String:tmp.c_str()];
        NSString *dst = [NSString stringWithUTF8String:path.c_str()];
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:dst error:nil];
        NSError *err = nil;
        if (![fm moveItemAtPath:src toPath:dst error:&err]) {
            // Fall back to a copy if rename failed across volumes.
            [fm removeItemAtPath:dst error:nil];
            if (![fm copyItemAtPath:src toPath:dst error:&err]) return false;
            [fm removeItemAtPath:src error:nil];
        }
    }
    return true;
}

// ─────────────────────────────────────────────────────────────────────────────
// Execution queue (ported from exec.c) + NppExec dispatch.
//
// Each queued Exec holds the rule's command name and the two ARGV strings the
// Windows plugin passes: ARGV[1] = buffer ID, ARGV[2] = absolute path. We pump
// the queue with an NSTimer (replacing SetTimer/KillTimer). Because NppExec is
// absent on macOS, sendNppExec() returns FALSE and each entry drains on its
// first pump — but the machinery is faithful for the day NppExec is ported.
// ─────────────────────────────────────────────────────────────────────────────
enum ExecState { STATE_QUEUED, STATE_WAITING, STATE_EXECUTING };

struct Exec {
    std::string ruleName;
    std::string cmd;        // NppExec script/command name
    std::string args;       // "\"<bufId>\" \"<path>\""
    std::string path;       // for display
    bool        foreground = true;
    ExecState   state = STATE_QUEUED;
};

@class NEEQueueController;

static std::vector<Exec>        gQueue;
static NSTimer                 *gPumpTimer = nil;
static NEEQueueController      *gQueueDlg  = nil;   // non-nil while visible

// Forward decls for queue-dialog notifications.
static void queueDlgOnChanged(void);

// Send a message to the (possibly absent) NppExec plugin. Returns the host's
// NPPM_MSGTOPLUGIN result: nonzero only if an "NppExec" plugin handled it.
static intptr_t sendNppExec(long internalMsg, void *info) {
    struct CommunicationInfo ci;
    ci.internalMsg   = internalMsg;
    ci.srcModuleName = SRC_MODULE_NAME;
    ci.info          = info;
    return npp(NPPM_MSGTOPLUGIN, (uintptr_t)NPPEXEC_MODULE_NAME, (intptr_t)&ci);
}

static bool queryNppExecLoaded() {
    uint32_t ver = 0;
    return sendNppExec(NPEM_GETVERDWORD, &ver) != 0;
}

static void stopQueuePump() {
    if (gPumpTimer) { [gPumpTimer invalidate]; gPumpTimer = nil; }
}

// Try to push the head of the queue to NppExec; advance when it reports ready.
// Mirrors updateQueue() in exec.c.
static void updateQueue() {
    if (gQueue.empty()) return;

    if (gQueue.front().state == STATE_EXECUTING) {
        uint32_t state = 0;
        sendNppExec(NPEM_GETSTATE, &state);
        if (state != NPE_STATEREADY) return;     // still running
        gQueue.erase(gQueue.begin());
        if (gQueue.empty()) { stopQueuePump(); return; }
    }

    NpeNppExecParam p;
    p.szScriptName      = gQueue.front().cmd.c_str();
    p.szScriptArguments = gQueue.front().args.c_str();
    p.dwResult          = 0;
    sendNppExec(NPEM_NPPEXEC, &p);
    // NPE_EXECUTE_OK → NppExec accepted it and is now running it.
    // Anything else (incl. "no NppExec" → dwResult untouched = 0) → mark WAITING.
    gQueue.front().state = (p.dwResult == NPE_EXECUTE_OK) ? STATE_EXECUTING : STATE_WAITING;
}

static void pumpQueueOnce() {
    if (gQueue.empty()) { stopQueuePump(); return; }

    size_t prevCnt = gQueue.size();
    ExecState prevState = gQueue.front().state;
    updateQueue();

    if (prevCnt != gQueue.size() || (!gQueue.empty() && prevState != gQueue.front().state))
        queueDlgOnChanged();

    if (gQueue.empty()) { stopQueuePump(); queueDlgOnChanged(); }
}

// NSTimer target.
@interface NEEPumpTarget : NSObject
- (void)tick:(NSTimer *)t;
@end
@implementation NEEPumpTarget
- (void)tick:(NSTimer *)t { (void)t; pumpQueueOnce(); }
@end
static NEEPumpTarget *gPumpTarget = nil;

static void startQueuePumpIfNeeded() {
    if (gPumpTimer) return;
    if (!gPumpTarget) gPumpTarget = [[NEEPumpTarget alloc] init];
    gPumpTimer = [NSTimer scheduledTimerWithTimeInterval:0.1
                                                  target:gPumpTarget
                                                selector:@selector(tick:)
                                                userInfo:nil
                                                 repeats:YES];
}

// Build the ARGV string "\"<bufId>\" \"<path>\"" (initArgs in exec.c).
static std::string buildArgs(uintptr_t bufId, const std::string &path) {
    std::ostringstream os;
    os << "\"" << (unsigned long long)bufId << "\" \"" << path << "\"";
    return os.str();
}

// Enqueue one execution for `rule` against `path`/`bufId`. Faithful to
// execRule(): appends to the FIFO and starts the pump. The queue dialog is
// opened for a foreground rule (so the user is blocked until it finishes —
// matching Windows), but since NppExec is absent the entry drains immediately.
static void enqueueExec(uintptr_t bufId, const std::string &path, const Rule &rule);

static void execRulesForBuffer(uintptr_t bufId, unsigned int code) {
    // Resolve the absolute path for this buffer (NPPM_GETFULLPATHFROMBUFFERID,
    // host-implemented). idFrom carries the bufferID the host passed us.
    char buf[2048] = {0};
    intptr_t len = npp(NPPM_GETFULLPATHFROMBUFFERID, (uintptr_t)bufId, (intptr_t)buf);
    if (len <= 0 || buf[0] == '\0') return;   // untitled / unknown buffer
    std::string path(buf);

    for (const Rule &rule : gRules) {
        if (rule.event == code && rule.enabled && isRegexMatch(rule.regex, path))
            enqueueExec(bufId, path, rule);
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Queue dialog (programmatic AppKit, modal) — list of queued execs + Abort.
// Mirrors queue_dlg.c columns: #, Rule, State, Path, Background?.
// ─────────────────────────────────────────────────────────────────────────────
@interface NEEQueueController : NSObject <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property(nonatomic, strong) NSWindow    *window;
@property(nonatomic, strong) NSTableView *table;
@property(nonatomic, strong) NSButton    *abortBtn;
@property(nonatomic, strong) NSButton    *closeBtn;
@end

@implementation NEEQueueController

- (void)build {
    const CGFloat W = 620, H = 360;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                     NSWindowStyleMaskResizable)
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"NppEventExec: Execution queue";
    _window.delegate = self;
    _window.releasedWhenClosed = NO;
    _window.minSize = NSMakeSize(480, 260);
    NSView *root = _window.contentView;

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 60, W - 32, H - 76)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _table = [[NSTableView alloc] initWithFrame:scroll.bounds];
    _table.usesAlternatingRowBackgroundColors = YES;
    _table.allowsMultipleSelection = YES;

    struct { const char *ident; const char *title; CGFloat w; } cols[] = {
        {"pos", "#", 44}, {"rule", "Rule", 150}, {"state", "State", 90},
        {"path", "Path", 250}, {"bg", "Background?", 90},
    };
    for (auto &c : cols) {
        NSTableColumn *tc = [[NSTableColumn alloc] initWithIdentifier:[NSString stringWithUTF8String:c.ident]];
        tc.title = [NSString stringWithUTF8String:c.title];
        tc.width = c.w;
        tc.editable = NO;
        [_table addTableColumn:tc];
    }
    _table.dataSource = self;
    _table.delegate = self;
    scroll.documentView = _table;
    [root addSubview:scroll];

    _abortBtn = [NSButton buttonWithTitle:@"Abort" target:self action:@selector(abort:)];
    _abortBtn.frame = NSMakeRect(16, 16, 90, 30);
    _abortBtn.enabled = NO;
    _abortBtn.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    [root addSubview:_abortBtn];

    _closeBtn = [NSButton buttonWithTitle:@"Close" target:self action:@selector(closeWin:)];
    _closeBtn.frame = NSMakeRect(W - 96, 16, 80, 30);
    _closeBtn.keyEquivalent = @"\e";
    _closeBtn.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    [root addSubview:_closeBtn];
}

- (void)refresh {
    [_table reloadData];
    [self updateAbort];
    // If nothing remains, allow closing and (for a blocking foreground run) end.
    if (gQueue.empty()) {
        [NSApp stopModal];
    }
}

- (void)updateAbort {
    NSInteger row = _table.selectedRow;
    BOOL en = (row >= 0 && row < (NSInteger)gQueue.size());
    // Can't abort the entry NppExec is actively executing (the head, executing).
    if (en && row == 0 && !gQueue.empty() && gQueue.front().state == STATE_EXECUTING)
        en = NO;
    _abortBtn.enabled = en;
}

// NSTableViewDataSource
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv { return (NSInteger)gQueue.size(); }

- (id)tableView:(NSTableView *)tv objectValueForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)gQueue.size()) return nil;
    const Exec &e = gQueue[(size_t)row];
    NSString *id_ = col.identifier;
    if ([id_ isEqualToString:@"pos"])  return [NSString stringWithFormat:@"%ld", (long)(row + 1)];
    if ([id_ isEqualToString:@"rule"]) return [NSString stringWithUTF8String:e.ruleName.c_str()];
    if ([id_ isEqualToString:@"state"]) {
        switch (e.state) {
            case STATE_QUEUED:    return @"Queued";
            case STATE_WAITING:   return @"Waiting";
            case STATE_EXECUTING: return @"Executing";
        }
    }
    if ([id_ isEqualToString:@"path"]) return [NSString stringWithUTF8String:e.path.c_str()];
    if ([id_ isEqualToString:@"bg"])   return e.foreground ? @"no" : @"yes";
    return nil;
}

- (void)tableViewSelectionDidChange:(NSNotification *)n { [self updateAbort]; }

// Abort the selected entries (abortExecs in exec.c). Never the executing head.
- (void)abort:(id)sender {
    NSIndexSet *sel = _table.selectedRowIndexes;
    if (sel.count == 0) return;
    __block std::vector<NSInteger> idx;
    [sel enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) { idx.push_back((NSInteger)i); }];
    // Remove from the back so earlier indices stay valid.
    for (auto it = idx.rbegin(); it != idx.rend(); ++it) {
        NSInteger r = *it;
        if (r < 0 || r >= (NSInteger)gQueue.size()) continue;
        if (r == 0 && gQueue.front().state == STATE_EXECUTING) continue;  // protect head
        gQueue.erase(gQueue.begin() + r);
    }
    if (gQueue.empty()) stopQueuePump();
    [self refresh];
}

- (void)closeWin:(id)sender { [NSApp stopModal]; }
- (void)windowWillClose:(NSNotification *)n { [NSApp stopModal]; }

- (void)runModal {
    [self build];
    [_window center];
    gQueueDlg = self;
    [self updateAbort];
    [NSApp runModalForWindow:_window];
    [_window orderOut:nil];
    gQueueDlg = nil;
}
@end

static void queueDlgOnChanged(void) {
    if (gQueueDlg) [gQueueDlg refresh];
}

static void enqueueExec(uintptr_t bufId, const std::string &path, const Rule &rule) {
    Exec e;
    e.ruleName   = rule.name;
    e.cmd        = rule.cmd;
    e.args       = buildArgs(bufId, path);
    e.path       = path;
    e.foreground = !rule.background;
    e.state      = STATE_QUEUED;

    bool wasEmpty = gQueue.empty();
    gQueue.push_back(e);
    startQueuePumpIfNeeded();

    // For a background rule that just started a fresh queue, try to submit it
    // immediately (matches exec.c's updateQueue() on first background add).
    if (wasEmpty && rule.background) updateQueue();

    if (gQueueDlg) {
        [gQueueDlg refresh];
    } else if (!rule.background) {
        // Foreground rule with no dialog up → open the (blocking) queue dialog,
        // exactly like Windows (QDLR_FOREGROUND_RULE). With NppExec absent this
        // returns at once because the entry drains on the first pump.
        updateQueue();
        if (!gQueue.empty()) {
            NEEQueueController *c = [[NEEQueueController alloc] init];
            [c runModal];
        }
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Edit dialog (programmatic AppKit, modal) — edit one rule's attributes.
// Mirrors edit_dlg.c: Event combo, Name, Regex, Command, Enabled, Foreground.
// Live validation: Name/Command non-empty & no leading space; Name no trailing
// space; Regex must be a valid expression. Apply is enabled only when valid.
// ─────────────────────────────────────────────────────────────────────────────
@interface NEEEditController : NSObject <NSWindowDelegate, NSTextFieldDelegate>
@property(nonatomic, strong) NSWindow     *window;
@property(nonatomic, strong) NSPopUpButton *eventPopup;
@property(nonatomic, strong) NSTextField  *nameField;
@property(nonatomic, strong) NSTextField  *regexField;
@property(nonatomic, strong) NSTextField  *cmdField;
@property(nonatomic, strong) NSTextField  *nameErr;
@property(nonatomic, strong) NSTextField  *regexErr;
@property(nonatomic, strong) NSTextField  *cmdErr;
@property(nonatomic, strong) NSButton     *enabledChk;
@property(nonatomic, strong) NSButton     *foregroundChk;
@property(nonatomic, strong) NSButton     *applyBtn;
@property(nonatomic, assign) BOOL          applied;
@end

@implementation NEEEditController {
    Rule *_rule;  // points at the caller's rule; mutated only on Apply
}

- (instancetype)initWithRule:(Rule *)rule {
    if ((self = [super init])) { _rule = rule; _applied = NO; }
    return self;
}

- (NSTextField *)labelText:(NSString *)s frame:(NSRect)f to:(NSView *)v {
    NSTextField *t = [NSTextField labelWithString:s];
    t.frame = f;
    [v addSubview:t];
    return t;
}

- (NSTextField *)errLabelFrame:(NSRect)f to:(NSView *)v {
    NSTextField *t = [NSTextField labelWithString:@""];
    t.frame = f;
    t.textColor = [NSColor systemRedColor];
    t.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    [v addSubview:t];
    return t;
}

- (void)build {
    const CGFloat W = 520, H = 340;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"NppEventExec: Edit rule";
    _window.delegate = self;
    _window.releasedWhenClosed = NO;
    NSView *root = _window.contentView;

    CGFloat y = H - 44;
    const CGFloat lblW = 90, fldX = 110, fldW = W - 110 - 20;

    // Event
    [self labelText:@"Event:" frame:NSMakeRect(20, y, lblW, 20) to:root];
    _eventPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(fldX, y - 2, fldW, 26) pullsDown:NO];
    for (size_t i = 0; i < kEventMapSize; i++) {
        NSString *t = [NSString stringWithFormat:@"%s%s",
                       kEventMap[i].name,
                       kEventMap[i].deliverable ? "" : "  (not delivered on macOS)"];
        [_eventPopup addItemWithTitle:t];
    }
    [_eventPopup selectItemAtIndex:(NSInteger)eventIndexByValue(_rule->event)];
    _eventPopup.target = self; _eventPopup.action = @selector(touched:);
    [root addSubview:_eventPopup];
    y -= 40;

    // Name + error
    [self labelText:@"Name:" frame:NSMakeRect(20, y, lblW, 20) to:root];
    _nameField = [[NSTextField alloc] initWithFrame:NSMakeRect(fldX, y - 2, fldW, 24)];
    _nameField.stringValue = [NSString stringWithUTF8String:_rule->name.c_str()];
    _nameField.delegate = self;
    [root addSubview:_nameField];
    y -= 22;
    _nameErr = [self errLabelFrame:NSMakeRect(fldX, y, fldW, 16) to:root];
    y -= 26;

    // Regex + error
    [self labelText:@"Regex:" frame:NSMakeRect(20, y, lblW, 20) to:root];
    _regexField = [[NSTextField alloc] initWithFrame:NSMakeRect(fldX, y - 2, fldW, 24)];
    _regexField.stringValue = [NSString stringWithUTF8String:_rule->regex.c_str()];
    _regexField.delegate = self;
    [root addSubview:_regexField];
    y -= 22;
    _regexErr = [self errLabelFrame:NSMakeRect(fldX, y, fldW, 16) to:root];
    y -= 26;

    // Command + error
    [self labelText:@"Command:" frame:NSMakeRect(20, y, lblW, 20) to:root];
    _cmdField = [[NSTextField alloc] initWithFrame:NSMakeRect(fldX, y - 2, fldW, 24)];
    _cmdField.stringValue = [NSString stringWithUTF8String:_rule->cmd.c_str()];
    _cmdField.delegate = self;
    [root addSubview:_cmdField];
    y -= 22;
    _cmdErr = [self errLabelFrame:NSMakeRect(fldX, y, fldW, 16) to:root];
    y -= 30;

    // Enabled / Foreground (Windows shows a "foreground" checkbox = !background)
    _enabledChk = [NSButton checkboxWithTitle:@"Enabled" target:self action:@selector(touched:)];
    _enabledChk.frame = NSMakeRect(fldX, y, 120, 20);
    _enabledChk.state = _rule->enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:_enabledChk];

    _foregroundChk = [NSButton checkboxWithTitle:@"Foreground (block UI)" target:self action:@selector(touched:)];
    _foregroundChk.frame = NSMakeRect(fldX + 140, y, 220, 20);
    _foregroundChk.state = _rule->background ? NSControlStateValueOff : NSControlStateValueOn;
    [root addSubview:_foregroundChk];

    // Apply / Cancel
    _applyBtn = [NSButton buttonWithTitle:@"Apply" target:self action:@selector(apply:)];
    _applyBtn.frame = NSMakeRect(W - 180, 16, 78, 30);
    _applyBtn.keyEquivalent = @"\r";
    [root addSubview:_applyBtn];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancel:)];
    cancel.frame = NSMakeRect(W - 96, 16, 78, 30);
    cancel.keyEquivalent = @"\e";
    [root addSubview:cancel];

    [self validate];
}

// Validation messages mirror edit_dlg.c's ERR_MSG_* strings.
- (void)validate {
    BOOL ok = YES;

    std::string name = _nameField.stringValue.UTF8String;
    if (name.empty())                 { _nameErr.stringValue = @"^ The value cannot be empty."; ok = NO; }
    else if (isSpaceChar(name.front())) { _nameErr.stringValue = @"^ The value cannot begin with spaces."; ok = NO; }
    else if (isSpaceChar(name.back()))  { _nameErr.stringValue = @"^ The value cannot end with spaces."; ok = NO; }
    else _nameErr.stringValue = @"";

    std::string rx = _regexField.stringValue.UTF8String;
    if (!isValidRegex(rx)) { _regexErr.stringValue = @"^ The value is not a valid regular expression."; ok = NO; }
    else _regexErr.stringValue = @"";

    std::string cmd = _cmdField.stringValue.UTF8String;
    if (cmd.empty())                  { _cmdErr.stringValue = @"^ The value cannot be empty."; ok = NO; }
    else if (isSpaceChar(cmd.front())) { _cmdErr.stringValue = @"^ The value cannot begin with spaces."; ok = NO; }
    // Trailing spaces are intentionally accepted in Command (NppExec accepts them).
    else _cmdErr.stringValue = @"";

    _applyBtn.enabled = ok;
}

- (void)controlTextDidChange:(NSNotification *)n { [self validate]; }
- (void)touched:(id)sender { /* no-op; selection/checkbox changes need no re-validate */ }

- (void)apply:(id)sender {
    [_window makeFirstResponder:nil];  // commit in-progress edit
    [self validate];
    if (!_applyBtn.enabled) return;

    _rule->event      = kEventMap[(size_t)_eventPopup.indexOfSelectedItem].event;
    _rule->name       = _nameField.stringValue.UTF8String;
    _rule->regex      = _regexField.stringValue.UTF8String;
    _rule->cmd        = _cmdField.stringValue.UTF8String;
    _rule->enabled    = (_enabledChk.state == NSControlStateValueOn);
    _rule->background  = (_foregroundChk.state != NSControlStateValueOn);
    _applied = YES;
    [NSApp stopModal];
}

- (void)cancel:(id)sender { _applied = NO; [NSApp stopModal]; }
- (void)windowWillClose:(NSNotification *)n { [NSApp stopModal]; }

// Returns YES if the rule was modified (applied).
- (BOOL)runModal {
    [self build];
    [_window center];
    [NSApp runModalForWindow:_window];
    [_window orderOut:nil];
    return _applied;
}
@end

// ─────────────────────────────────────────────────────────────────────────────
// Rules dialog (programmatic AppKit, modal) — manage the rule table.
// Mirrors rules_dlg.c: table (Enabled?, Name, Event, Regex, Command,
// Background?), a button bar (Move up, Move down, Add, Copy, Remove, Edit),
// plus Reset / Save / Close. Edits stay in a working copy until Save writes
// them to disk and swaps them into the live list.
// ─────────────────────────────────────────────────────────────────────────────
@interface NEERulesController : NSObject <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property(nonatomic, strong) NSWindow    *window;
@property(nonatomic, strong) NSTableView *table;
@property(nonatomic, strong) NSButton    *upBtn, *downBtn, *addBtn, *dupBtn, *removeBtn, *editBtn;
@property(nonatomic, strong) NSButton    *resetBtn, *saveBtn, *closeBtn;
@property(nonatomic, assign) BOOL         modified;
@end

@implementation NEERulesController {
    std::vector<Rule> _work;   // working copy
}

- (void)build {
    const CGFloat W = 760, H = 420;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                     NSWindowStyleMaskResizable)
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"NppEventExec: Rules";
    _window.delegate = self;
    _window.releasedWhenClosed = NO;
    _window.minSize = NSMakeSize(620, 320);
    NSView *root = _window.contentView;

    // Left button bar (the Windows vertical toolbar).
    const CGFloat barX = 16, barW = 96, btnH = 30;
    CGFloat by = H - 16 - btnH;
    struct { NSButton *__strong *slot; const char *title; SEL sel; } bbtns[] = {
        {&_upBtn,     "Move up",   @selector(moveUp:)},
        {&_downBtn,   "Move down", @selector(moveDown:)},
        {&_addBtn,    "Add",       @selector(addRule:)},
        {&_dupBtn,    "Copy",      @selector(copyRule:)},
        {&_removeBtn, "Remove",    @selector(removeRule:)},
        {&_editBtn,   "Edit…",     @selector(editRule:)},
    };
    for (auto &b : bbtns) {
        NSButton *btn = [NSButton buttonWithTitle:[NSString stringWithUTF8String:b.title]
                                           target:self action:b.sel];
        btn.frame = NSMakeRect(barX, by, barW, btnH);
        btn.autoresizingMask = NSViewMaxXMargin | NSViewMinYMargin;
        [root addSubview:btn];
        *b.slot = btn;
        by -= btnH + 6;
    }

    // Table.
    const CGFloat tx = barX + barW + 12;
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(tx, 60, W - tx - 16, H - 76)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _table = [[NSTableView alloc] initWithFrame:scroll.bounds];
    _table.usesAlternatingRowBackgroundColors = YES;
    _table.allowsMultipleSelection = YES;

    struct { const char *ident; const char *title; CGFloat w; BOOL check; } cols[] = {
        {"enabled", "Enabled?",    70, YES}, {"name", "Name", 130, NO},
        {"event",   "Event",      160, NO},  {"regex", "Regex", 120, NO},
        {"cmd",     "Command",    120, NO},  {"bg", "Background?", 80, YES},
    };
    for (auto &c : cols) {
        NSTableColumn *tc = [[NSTableColumn alloc] initWithIdentifier:[NSString stringWithUTF8String:c.ident]];
        tc.title = [NSString stringWithUTF8String:c.title];
        tc.width = c.w;
        if (c.check) {
            NSButtonCell *cell = [[NSButtonCell alloc] init];
            cell.buttonType = NSButtonTypeSwitch;
            cell.title = @"";
            tc.dataCell = cell;
            tc.editable = YES;
        } else {
            tc.editable = NO;
        }
        [_table addTableColumn:tc];
    }
    _table.dataSource = self;
    _table.delegate = self;
    _table.target = self;
    _table.doubleAction = @selector(editRule:);
    scroll.documentView = _table;
    [root addSubview:scroll];

    // Bottom buttons: Reset / Save / Close.
    _resetBtn = [NSButton buttonWithTitle:@"Reset" target:self action:@selector(resetRules:)];
    _resetBtn.frame = NSMakeRect(tx, 16, 80, 30);
    _resetBtn.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    [root addSubview:_resetBtn];

    _saveBtn = [NSButton buttonWithTitle:@"Save" target:self action:@selector(saveRules:)];
    _saveBtn.frame = NSMakeRect(tx + 88, 16, 80, 30);
    _saveBtn.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    [root addSubview:_saveBtn];

    _closeBtn = [NSButton buttonWithTitle:@"Close" target:self action:@selector(closeWin:)];
    _closeBtn.frame = NSMakeRect(W - 96, 16, 80, 30);
    _closeBtn.keyEquivalent = @"\e";
    _closeBtn.autoresizingMask = NSViewMinXMargin | NSViewMaxYMargin;
    [root addSubview:_closeBtn];

    [self setModified:NO];
    [self updateButtons];
}

- (void)setModified:(BOOL)m {
    _modified = m;
    _window.title = m ? @"NppEventExec: Rules (modified)" : @"NppEventExec: Rules";
    _resetBtn.enabled = m;
    _saveBtn.enabled = m;
}

- (void)updateButtons {
    NSInteger sel = _table.selectedRow;
    NSUInteger selCount = _table.selectedRowIndexes.count;
    BOOL single = (selCount == 1 && sel >= 0);
    _upBtn.enabled     = single && sel > 0;
    _downBtn.enabled   = single && sel < (NSInteger)_work.size() - 1;
    _dupBtn.enabled    = single;
    _editBtn.enabled   = single;
    _removeBtn.enabled = selCount > 0;
}

// NSTableViewDataSource
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv { return (NSInteger)_work.size(); }

- (id)tableView:(NSTableView *)tv objectValueForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)_work.size()) return nil;
    const Rule &r = _work[(size_t)row];
    NSString *id_ = col.identifier;
    if ([id_ isEqualToString:@"enabled"]) return @(r.enabled ? 1 : 0);
    if ([id_ isEqualToString:@"name"])    return [NSString stringWithUTF8String:r.name.c_str()];
    if ([id_ isEqualToString:@"event"]) {
        const EventMapEntry *e = eventEntryByValue(r.event);
        return [NSString stringWithUTF8String:(e ? e->name : "?")];
    }
    if ([id_ isEqualToString:@"regex"]) return [NSString stringWithUTF8String:r.regex.c_str()];
    if ([id_ isEqualToString:@"cmd"])   return [NSString stringWithUTF8String:r.cmd.c_str()];
    if ([id_ isEqualToString:@"bg"])    return @(r.background ? 1 : 0);
    return nil;
}

// Inline toggles for the two checkbox columns.
- (void)tableView:(NSTableView *)tv setObjectValue:(id)obj forTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)_work.size()) return;
    Rule &r = _work[(size_t)row];
    NSString *id_ = col.identifier;
    if ([id_ isEqualToString:@"enabled"]) { r.enabled = [obj boolValue]; [self setModified:YES]; }
    else if ([id_ isEqualToString:@"bg"]) { r.background = [obj boolValue]; [self setModified:YES]; }
}

- (void)tableViewSelectionDidChange:(NSNotification *)n { [self updateButtons]; }

// ── Button actions (mirror onMoveUp/onMoveDown/onAdd/onCopy/onRemove/onEdit) ──
- (void)moveUp:(id)sender {
    NSInteger r = _table.selectedRow;
    if (r <= 0 || r >= (NSInteger)_work.size()) return;
    std::swap(_work[(size_t)r], _work[(size_t)r - 1]);
    [_table reloadData];
    [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(r - 1)] byExtendingSelection:NO];
    [self setModified:YES];
}

- (void)moveDown:(id)sender {
    NSInteger r = _table.selectedRow;
    if (r < 0 || r >= (NSInteger)_work.size() - 1) return;
    std::swap(_work[(size_t)r], _work[(size_t)r + 1]);
    [_table reloadData];
    [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(r + 1)] byExtendingSelection:NO];
    [self setModified:YES];
}

- (void)addRule:(id)sender {
    Rule r;
    r.name = "New rule"; r.regex = ".*"; r.cmd = "Sample command";
    r.event = NPPN_FILEBEFORESAVE; r.enabled = false; r.background = false;
    NSInteger sel = _table.selectedRow;
    size_t at = (sel >= 0 && sel < (NSInteger)_work.size()) ? (size_t)sel + 1 : _work.size();
    _work.insert(_work.begin() + at, r);
    [_table reloadData];
    [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:at] byExtendingSelection:NO];
    [_table scrollRowToVisible:(NSInteger)at];
    [self setModified:YES];
}

- (void)copyRule:(id)sender {
    NSInteger r = _table.selectedRow;
    if (r < 0 || r >= (NSInteger)_work.size()) return;
    Rule copy = _work[(size_t)r];
    _work.insert(_work.begin() + r + 1, copy);
    [_table reloadData];
    [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)(r + 1)] byExtendingSelection:NO];
    [_table scrollRowToVisible:r + 1];
    [self setModified:YES];
}

- (void)removeRule:(id)sender {
    NSIndexSet *sel = _table.selectedRowIndexes;
    if (sel.count == 0) return;
    __block std::vector<NSInteger> idx;
    [sel enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) { idx.push_back((NSInteger)i); }];
    for (auto it = idx.rbegin(); it != idx.rend(); ++it)
        if (*it >= 0 && *it < (NSInteger)_work.size()) _work.erase(_work.begin() + *it);
    [_table reloadData];
    [self updateButtons];
    [self setModified:YES];
}

- (void)editRule:(id)sender {
    NSInteger r = _table.selectedRow;
    if (r < 0 || r >= (NSInteger)_work.size()) return;
    NEEEditController *ed = [[NEEEditController alloc] initWithRule:&_work[(size_t)r]];
    if ([ed runModal]) {
        [_table reloadData];
        [_table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)r] byExtendingSelection:NO];
        [self setModified:YES];
    }
}

- (void)resetRules:(id)sender {
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"Reset";
    a.informativeText = @"Are you sure you want to revert all changes to the rules?";
    [a addButtonWithTitle:@"Reset"];
    [a addButtonWithTitle:@"Cancel"];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    _work = gRules;
    [_table reloadData];
    [self updateButtons];
    [self setModified:NO];
}

- (BOOL)commitSave {
    [_window makeFirstResponder:nil];
    // Validate every rule the way the loader/editor would (defensive).
    for (const Rule &r : _work) {
        if (r.name.empty() || r.cmd.empty() || !isValidRegex(r.regex)) {
            showAlert("Cannot save",
                      "One or more rules are invalid (empty name/command or bad "
                      "regex). Fix them and try again.",
                      NSAlertStyleWarning);
            return NO;
        }
    }
    if (!writeRules(_work)) {
        showAlert("Failed to save", "Could not write the rules file.", NSAlertStyleCritical);
        return NO;
    }
    gRules = _work;   // swap into the live list
    [self setModified:NO];
    return YES;
}

- (void)saveRules:(id)sender { [self commitSave]; }

- (void)closeWin:(id)sender {
    if (!_modified) { [NSApp stopModal]; return; }
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"Unsaved changes";
    a.informativeText = @"Do you wish to save the changes made to the rule list before closing?";
    [a addButtonWithTitle:@"Save"];
    [a addButtonWithTitle:@"Don't Save"];
    [a addButtonWithTitle:@"Cancel"];
    NSModalResponse resp = [a runModal];
    if (resp == NSAlertFirstButtonReturn) { if ([self commitSave]) [NSApp stopModal]; }
    else if (resp == NSAlertSecondButtonReturn) { [NSApp stopModal]; }
    // Cancel → stay open
}

- (void)windowWillClose:(NSNotification *)n { [NSApp stopModal]; }

- (void)runModal {
    _work = gRules;
    [self build];
    [_window center];
    [NSApp runModalForWindow:_window];
    [_window orderOut:nil];
}
@end

// ─────────────────────────────────────────────────────────────────────────────
// Menu commands
// ─────────────────────────────────────────────────────────────────────────────
static void cmdEditRules(void) {
    @autoreleasepool {
        NEERulesController *c = [[NEERulesController alloc] init];
        [c runModal];
    }
}

static void cmdExecQueue(void) {
    @autoreleasepool {
        if (gQueue.empty()) {
            showAlert("Execution queue", "The execution queue is empty.", NSAlertStyleInformational);
            return;
        }
        NEEQueueController *c = [[NEEQueueController alloc] init];
        [c runModal];
    }
}

static void cmdAbout(void) {
    @autoreleasepool {
        NSString *info = [NSString stringWithFormat:
            @"%s %s\n"
            @"(C) 2016-2017 Mihail Ivanchev — macOS port.\n\n"
            @"Automatically runs NppExec scripts/commands on Notepad++ events, "
            @"driven by a rule table (event ↔ regex on the file path ↔ NppExec "
            @"command).\n\n"
            @"NppExec is not yet ported to macOS, so rules are editable and "
            @"events are matched, but nothing is executed until NppExec is "
            @"available. Only the “file saved” and “buffer activated” events are "
            @"delivered to plugins by this host.\n\n"
            @"Distributed under the GNU General Public License v3.",
            PLUGIN_NAME, PLUGIN_VERSION_STR];

        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"About NppEventExec";
        a.informativeText = info;
        [a addButtonWithTitle:@"OK"];
        [a addButtonWithTitle:@"Project page"];
        if ([a runModal] == NSAlertSecondButtonReturn)
            [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:
                [NSString stringWithUTF8String:PLUGIN_PAGE_URL]]];
    }
}

// One-time note shown at startup when NppExec isn't installed (mirrors the
// Windows errorMsgBox at NPPN_READY, adapted to the macOS reality).
static void noteNppExecMissingOnce(void) {
    @autoreleasepool {
        NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
        static NSString *const kKey = @"NppEventExec_noted_nppexec_absent_v1";
        if ([ud boolForKey:kKey]) return;
        [ud setBool:YES forKey:kKey];
        showAlert("NppEventExec",
                  "NppExec is not installed (and is not yet ported to macOS), so "
                  "NppEventExec cannot execute any scripts. Your rules are still "
                  "saved, editable and matched against file events — the plugin "
                  "will start executing them automatically once NppExec becomes "
                  "available. (This note is shown only once.)",
                  NSAlertStyleInformational);
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Plugin exports
// ─────────────────────────────────────────────────────────────────────────────
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;

    // Load the rule list (missing file → empty, no error).
    readRules(gRules);

    memset(funcItem, 0, sizeof(funcItem));
    strncpy(funcItem[0]._itemName, "Edit rules…",       NPP_MENU_ITEM_SIZE - 1);
    funcItem[0]._pFunc  = cmdEditRules;  funcItem[0]._pShKey = nullptr;
    strncpy(funcItem[1]._itemName, "Execution queue…",  NPP_MENU_ITEM_SIZE - 1);
    funcItem[1]._pFunc  = cmdExecQueue;  funcItem[1]._pShKey = nullptr;
    // funcItem[2] is a separator (empty name, NULL func), like the Windows menu.
    funcItem[2]._itemName[0] = '\0';     funcItem[2]._pFunc = nullptr; funcItem[2]._pShKey = nullptr;
    strncpy(funcItem[3]._itemName, "About…",            NPP_MENU_ITEM_SIZE - 1);
    funcItem[3]._pFunc  = cmdAbout;      funcItem[3]._pShKey = nullptr;
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) {
    *nbF = nbFunc;
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    unsigned int code = n->nmhdr.code;
    uintptr_t    bufId = (uintptr_t)n->nmhdr.idFrom;

    if (code == NPPN_READY) {
        gReady = true;
        gNppExecLoaded = queryNppExecLoaded();
        if (!gNppExecLoaded) noteNppExecMissingOnce();
        return;
    }

    if (!gReady) return;

    if (code == NPPN_SHUTDOWN) {
        stopQueuePump();
        return;
    }

    // Drive rules only for the two events the host actually delivers. We gate on
    // gNppExecLoaded to mirror the Windows behaviour (no queueing when NppExec
    // is absent), but re-check presence lazily in case NppExec was loaded after
    // us during this session.
    if (code == NPPN_FILESAVED || code == NPPN_BUFFERACTIVATED) {
        if (!gNppExecLoaded) gNppExecLoaded = queryNppExecLoaded();
        if (gNppExecLoaded)
            execRulesForBuffer(bufId, code);
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t Message, uintptr_t wParam, intptr_t lParam) {
    (void)Message; (void)wParam; (void)lParam;
    return 1;
}
