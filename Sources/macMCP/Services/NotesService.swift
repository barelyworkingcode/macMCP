import Foundation

/// Apple Notes, **read-only**, through JXA (`osascript -l JavaScript`).
///
/// Notes has no framework API a third-party process can use, so like Mail this
/// drives the app with Apple Events. Unlike Mail it exposes five tools and no
/// writes at all: no generated script here assigns a property, makes, moves,
/// deletes or shows anything (`testGeneratedScriptsContainNoWriteVerbs` pins
/// that), and every tool is annotated `readOnlyHint: true, openWorldHint: false`
/// -- Notes' iCloud/IMAP replication is the background sync `MailService.register`
/// declines to count as open world.
///
/// ## Scope
///
/// `notes_accounts` and `notes_folders` (see `ContextSchema.swift`) are
/// declared and **enforced in the same change**, on the `ScopedRows` seam the
/// calendar and reminder services use. A folder is the `(account, folder path)`
/// pair `Account/Folder` or `Account/Parent/Child`; the account half is its
/// container, the rest is its leaf, and a note is reachable only through a
/// folder the scope admits.
///
/// The enforcement runs in Swift, in front of the second script:
///
/// 1. one script lists every account and folder (ids and paths only -- no note
///    content), so the scope can be decided against what this Mac holds;
/// 2. the scope is reconciled against the caller's `folder` argument, and the
///    **ids of the admitted folders** are handed to the script that reads
///    notes, which therefore never touches a note outside them;
/// 3. `notes_get` is the exception, because a note id resolves globally the
///    way Mail's `byId` does: the note's folder is read back off the note and
///    checked against the scope *before* anything of it is returned, and an
///    out-of-scope note is refused without saying where it is.
///
/// ## What is deliberately not here
///
/// * No attachments, no images, no drawings -- text only.
/// * Password-protected notes are listed (`locked: true`) but their body is
///   never read: Notes cannot give it without the user's password and a
///   script that tried would raise a dialog on the Mac.
/// * Body search is opt-in (`search_body`) and bounded, because reading every
///   body is the expensive thing -- the same reason `mail_search` has
///   `body_scan_limit`.
enum NotesService {
    static let bundleID = "com.apple.Notes"

    /// One spawn may not run longer than this.
    static let spawnCeiling: TimeInterval = 60
    /// The whole call may not run longer than this (listing script + read script).
    static let callBudget: TimeInterval = 90
    /// When the automation grant is not simply in place, a spawn is still made
    /// (it settles what the probe only predicts) but is worth about as long as
    /// someone looking at a consent prompt takes to click Allow.
    static let doubtWindow: TimeInterval = 20

    static let defaultListLimit = 50
    static let maxListLimit = 500
    static let defaultMaxChars = 20_000
    static let maxMaxChars = 200_000
    /// How many bytes of a note body a search snippet carries around a match.
    static let snippetRadius = 80

    // MARK: - Scope

    /// The words every notes refusal is written in.
    static let scopeFields = ScopedRows.Fields(
        containerField: "notes_accounts",
        containerNoun: "notes account",
        leafField: "notes_folders",
        leafNoun: "notes folder",
        argument: "folder",
        listTool: "notes_list_folders"
    )

    /// A folder as Notes reports it. `path` is the folder's path **inside its
    /// account** (`Work/Projects`); the scope value is `account/path`.
    struct FolderRow: Equatable {
        let id: String
        let account: String
        let path: String

        var scopeRow: ScopePath.Row { ScopePath.Row(container: account, leaf: path) }
    }

    static func scopeRows(_ folders: [FolderRow]) -> [ScopePath.Row] { folders.map(\.scopeRow) }

    private static func confinement(_ scope: ResourceScope, rows: [ScopePath.Row]) -> ScopedRows.RowScope {
        ScopedRows.allowed(
            rows: rows,
            containers: scope.access("notes_accounts"),
            leaves: scope.access("notes_folders"),
            fields: scopeFields
        )
    }

    // MARK: - context/enumerate

    static func enumerateAccounts() -> ScopeEnumeration {
        let (folders, accounts, error) = listFolders(call: NotesCall())
        if let error { return ([], error) }
        let names = accounts + folders.map(\.account)
        return (ScopePath.containerEntries(fromContainers: names), nil)
    }

    static func enumerateFolders(accountFilter: [String]?) -> ScopeEnumeration {
        let (folders, _, error) = listFolders(call: NotesCall())
        if let error { return ([], error) }
        return (ScopePath.entries(fromRows: scopeRows(folders), containerFilter: accountFilter), nil)
    }

    // MARK: - Pure helpers (tested without Notes)

    /// Renders a Swift string as the body of a single-quoted JS string literal,
    /// every non-printable-ASCII UTF-16 unit as `\uXXXX`. Same contract as the
    /// Mail service's private escaper, which this does not reach into.
    static func jsString(_ s: String) -> String {
        var out = String()
        out.reserveCapacity(s.utf16.count)
        for unit in s.utf16 {
            switch unit {
            case 0x5C: out += "\\\\"
            case 0x27: out += "\\'"
            case 0x22: out += "\\\""
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x20...0x7E: out.append(Character(UnicodeScalar(unit)!))
            default: out += String(format: "\\u%04X", unit)
            }
        }
        return out
    }

    /// A caller-supplied count, **read as adversarial input**: a model can write
    /// any JSON number, and a string, a whole double and `NaN` all parse. Never
    /// converts without clamping, so it cannot trap the process.
    static func boundedInt(_ value: JSONValue?, default def: Int, min lo: Int, max hi: Int) -> Int {
        let raw: Double
        switch value {
        case .int(let i): raw = Double(i)
        case .double(let d): raw = d
        case .string(let s): raw = Double(s.trimmingCharacters(in: .whitespaces)) ?? Double(def)
        default: raw = Double(def)
        }
        guard raw.isFinite else { return def }
        if raw <= Double(lo) { return lo }
        if raw >= Double(hi) { return hi }
        return Int(raw)
    }

    /// `modified_since`: an ISO 8601 timestamp with an offset or `Z`, or a bare
    /// `YYYY-MM-DD` (read as UTC midnight). nil for anything else.
    static func parseSince(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let full = ISO8601DateFormatter()
        full.formatOptions = [.withInternetDateTime]
        if let d = full.date(from: trimmed) { return d }
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = full.date(from: trimmed) { return d }
        // The formatter reads a prefix and ignores the rest, so "2026-03-15
        // 09:00" would silently become midnight: shape-check first.
        guard trimmed.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
        let dateOnly = ISO8601DateFormatter()
        dateOnly.formatOptions = [.withFullDate]
        dateOnly.timeZone = TimeZone(identifier: "UTC")
        return dateOnly.date(from: trimmed)
    }

    /// A short excerpt of `text` around the first case-insensitive occurrence
    /// of `query`, or nil if it does not occur.
    static func snippet(of text: String, matching query: String, radius: Int = snippetRadius) -> String? {
        guard !query.isEmpty,
              let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return nil
        }
        let start = text.index(range.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(range.upperBound, offsetBy: radius, limitedBy: text.endIndex) ?? text.endIndex
        var out = String(text[start..<end])
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        if start > text.startIndex { out = "…" + out }
        if end < text.endIndex { out += "…" }
        return out
    }

    /// `text` cut to at most `maxChars` characters, with whether it was cut.
    static func truncate(_ text: String, maxChars: Int) -> (text: String, truncated: Bool) {
        guard text.count > maxChars else { return (text, false) }
        return (String(text.prefix(maxChars)), true)
    }

    static func parseFolderRows(_ data: Data) -> (folders: [FolderRow], accounts: [String])? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = obj["folders"] as? [[String: Any]] else { return nil }
        let accounts = (obj["accounts"] as? [String]) ?? []
        let folders: [FolderRow] = rows.compactMap { row in
            guard let id = row["id"] as? String, let account = row["account"] as? String,
                  let path = row["path"] as? String, !id.isEmpty else { return nil }
            return FolderRow(id: id, account: account, path: path)
        }
        return (folders, accounts)
    }

    // MARK: - Generated scripts
    //
    // `app` is the JS expression the script binds Notes to. Production passes
    // `Application('Notes')`; the tests pass a stub, so no Apple Event leaves
    // the process (the `JXA.run` pattern Mail's tests use).

    static let notesApplication = "Application('Notes')"

    /// Shared JS: the folder walk and a path-of-a-folder function that reads the
    /// container chain, so a path is Notes' own rather than a label invented
    /// here. Reads names and ids only.
    private static func prelude(app: String) -> String {
        """
        var N = \(app);
        function cls(o) { try { return String(o.class()); } catch (e) { return ''; } }
        function pathOf(f) {
          var parts = [], c = f, account = '';
          for (var i = 0; i < 32; i++) {
            var k = cls(c);
            if (k === 'account') { try { account = String(c.name()); } catch (e) {} break; }
            try { parts.unshift(String(c.name())); } catch (e) { break; }
            try { c = c.container(); } catch (e) { break; }
          }
          return { account: account, path: parts.join('/') };
        }
        function walk(visit) {
          var seen = {}, accts = [];
          try { accts = N.accounts(); } catch (e) { throw new Error('could not read the Notes accounts: ' + e); }
          var names = [];
          function rec(folder, acctName) {
            var id;
            try { id = String(folder.id()); } catch (e) { return; }
            if (seen[id]) return;
            seen[id] = true;
            visit(folder, id, acctName);
            var kids = [];
            try { kids = folder.folders(); } catch (e) {}
            for (var j = 0; j < kids.length; j++) rec(kids[j], acctName);
          }
          for (var a = 0; a < accts.length; a++) {
            var an = '';
            try { an = String(accts[a].name()); } catch (e) {}
            names.push(an);
            var top = [];
            try { top = accts[a].folders(); } catch (e) {}
            for (var t = 0; t < top.length; t++) rec(top[t], an);
          }
          return names;
        }
        """
    }

    /// Accounts and folders: ids and names only, no note content.
    static func foldersScript(app: String = notesApplication) -> String {
        """
        (function () {
        \(prelude(app: app))
        var out = [];
        var names = walk(function (folder, id, acctName) {
          var p = pathOf(folder);
          out.push({ id: id, account: p.account || acctName, path: p.path });
        });
        return JSON.stringify({ accounts: names, folders: out });
        })()
        """
    }

    /// Lists, or searches, the notes in the given folders. `folderIDs` are the
    /// folders the scope admitted; nothing else is read.
    ///
    /// Every column is a bulk fetch (`f.notes.name()` is one Apple Event per
    /// folder per column), never `f.notes[i].prop()` in a loop -- the Mail
    /// service's measured rule, and the same cost model applies.
    static func notesScript(
        app: String = notesApplication,
        folderIDs: [String],
        sinceEpochMs: Double?,
        query: String?,
        searchBody: Bool,
        limit: Int
    ) -> String {
        let ids = folderIDs.map { "'\(jsString($0))'" }.joined(separator: ",")
        let since = sinceEpochMs.map { String(format: "%.0f", $0) } ?? "null"
        let q = query.map { "'\(jsString($0))'" } ?? "null"
        return """
        (function () {
        \(prelude(app: app))
        var wanted = {}; [\(ids)].forEach(function (i) { wanted[i] = true; });
        var since = \(since), query = \(q), searchBody = \(searchBody ? "true" : "false"), limit = \(limit);
        var needle = query === null ? null : query.toLowerCase();
        var rows = [], bodyUnread = [], foldersRead = 0, bodiesRead = 0, bodyScanComplete = true;
        function col(f, name) { try { return f.notes[name](); } catch (e) { return null; } }
        function iso(d) { try { return d ? new Date(d).toISOString() : null; } catch (e) { return null; } }
        walk(function (folder, id, acctName) {
          if (!wanted[id]) return;
          var p = pathOf(folder);
          var ids = col(folder, 'id');
          if (ids === null) { bodyScanComplete = false; return; }
          foldersRead++;
          var names = col(folder, 'name') || [];
          var mod = col(folder, 'modificationDate') || [];
          var cre = col(folder, 'creationDate') || [];
          var lock = col(folder, 'passwordProtected') || [];
          var bodies = null;
          if (searchBody && needle !== null) {
            bodies = col(folder, 'plaintext');
            if (bodies === null) { bodyScanComplete = false; bodyUnread.push((p.account || acctName) + '/' + p.path); }
          }
          for (var i = 0; i < ids.length; i++) {
            var m = mod[i] ? new Date(mod[i]).getTime() : 0;
            if (since !== null && m < since) continue;
            var title = names[i] === undefined || names[i] === null ? '' : String(names[i]);
            var locked = lock[i] === true;
            var snippet = null, hit = true;
            if (needle !== null) {
              hit = title.toLowerCase().indexOf(needle) >= 0;
              if (!hit && bodies !== null && !locked && bodies[i] !== undefined && bodies[i] !== null) {
                bodiesRead++;
                var b = String(bodies[i]), at = b.toLowerCase().indexOf(needle);
                if (at >= 0) { hit = true; snippet = b.substring(Math.max(0, at - \(snippetRadius)), at + needle.length + \(snippetRadius)).replace(/[\\r\\n]+/g, ' '); }
              }
            }
            if (!hit) continue;
            rows.push({ id: String(ids[i]), title: title, account: p.account || acctName, folder: p.path,
                        modified: iso(mod[i]), created: iso(cre[i]), locked: locked, snippet: snippet, _m: m });
          }
        });
        rows.sort(function (a, b) { return b._m - a._m; });
        var total = rows.length;
        rows = rows.slice(0, limit).map(function (r) {
          return { id: r.id, title: r.title, account: r.account, folder: r.folder, modified: r.modified,
                   created: r.created, locked: r.locked, snippet: r.snippet };
        });
        return JSON.stringify({ total: total, returned: rows.length, folders_read: foldersRead,
          bodies_read: bodiesRead, scan_complete: bodyScanComplete, body_unread_folders: bodyUnread, notes: rows });
        })()
        """
    }

    /// One note by id. `byId` resolves globally, so the answer carries the
    /// note's own account and folder for the caller to check against the scope
    /// -- and the body is read **only for a note that is not locked**.
    static func getScript(app: String = notesApplication, id: String, html: Bool) -> String {
        """
        (function () {
        \(prelude(app: app))
        var want = '\(jsString(id))';
        var n;
        try { n = N.notes.byId(want); n.id(); } catch (e) { return JSON.stringify({ found: false }); }
        var gotId = String(n.id());
        if (gotId !== want) return JSON.stringify({ found: false });
        var where_ = { account: '', path: '' };
        try { where_ = pathOf(n.container()); } catch (e) {}
        function iso(f) { try { var d = n[f](); return d ? new Date(d).toISOString() : null; } catch (e) { return null; } }
        var locked = false;
        try { locked = n.passwordProtected() === true; } catch (e) {}
        var title = ''; try { title = String(n.name()); } catch (e) {}
        var text = null, htmlBody = null;
        if (!locked) {
          try { text = String(n.plaintext()); } catch (e) {}
          \(html ? "try { htmlBody = String(n.body()); } catch (e) {}" : "")
        }
        return JSON.stringify({ found: true, id: gotId, title: title, account: where_.account, folder: where_.path,
          created: iso('creationDate'), modified: iso('modificationDate'), locked: locked, text: text, html: htmlBody });
        })()
        """
    }

    // MARK: - Running a script

    /// One call's clock, and what is already known about the automation grant.
    final class NotesCall {
        let started = Date()
        var remaining: TimeInterval { max(0, NotesService.callBudget - Date().timeIntervalSince(started)) }
        private var memo: AutomationStatus?
        func automation() -> AutomationStatus {
            if let memo { return memo }
            let s = PermissionsService.automationStatus(bundleID: NotesService.bundleID)
            memo = s
            return s
        }
    }

    static func automationDeniedMessage() -> String {
        "Notes was never asked: permission to send Apple Events to Notes is denied, so the request could not leave this process. Re-grant it in System Settings > Privacy & Security > Automation — in Relay, Settings > MCP Servers > macMCP > Reset Permissions — then try again."
    }

    static func timeoutMessage(_ seconds: TimeInterval, inDoubt: Bool) -> String {
        if inDoubt {
            return "Notes did not answer within \(Int(seconds))s and the Automation grant for Notes is not confirmed — a consent prompt may be waiting on the Mac. Answer it (or re-grant in Relay > Settings > MCP Servers > macMCP > Reset Permissions) and try again."
        }
        return "Notes did not answer within \(Int(seconds))s. Name a `folder` or lower `limit` to read less, and try again."
    }

    private static func wait(for process: Process, until deadline: Date) -> Bool {
        var interval = 0.001
        while process.isRunning {
            if Date() >= deadline { return true }
            Thread.sleep(forTimeInterval: interval)
            interval = min(interval * 2, 0.05)
        }
        return false
    }

    /// Runs a script as a file (not `-e`, so no ARG_MAX ceiling), stdout and
    /// stderr to temp files, under a hard deadline. Returns stdout bytes or a
    /// caller-facing error sentence.
    static func run(_ script: String, call: NotesCall) -> (output: Data, error: String?) {
        let automation = call.automation()
        if automation == .denied { return (Data(), automationDeniedMessage()) }
        let inDoubt = MailService.automationIsInDoubt(automation)
        let remaining = call.remaining
        if remaining <= 0 { return (Data(), timeoutMessage(callBudget, inDoubt: inDoubt)) }
        var allowance = min(spawnCeiling, remaining)
        if inDoubt { allowance = min(allowance, doubtWindow) }

        let tmp = FileManager.default.temporaryDirectory
        let stem = "macmcp-notes-\(UUID().uuidString)"
        let scriptURL = tmp.appendingPathComponent(stem + ".js")
        let outURL = tmp.appendingPathComponent(stem + ".out")
        let errURL = tmp.appendingPathComponent(stem + ".err")
        defer {
            try? FileManager.default.removeItem(at: scriptURL)
            try? FileManager.default.removeItem(at: outURL)
            try? FileManager.default.removeItem(at: errURL)
        }
        do { try Data(script.utf8).write(to: scriptURL, options: .atomic) } catch {
            return (Data(), "failed to write the script for osascript: \(error.localizedDescription)")
        }
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        guard let outHandle = try? FileHandle(forWritingTo: outURL),
              let errHandle = try? FileHandle(forWritingTo: errURL) else {
            return (Data(), "failed to open temp files for osascript output")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", scriptURL.path]
        process.standardOutput = outHandle
        process.standardError = errHandle
        do { try process.run() } catch {
            try? outHandle.close(); try? errHandle.close()
            return (Data(), "failed to run osascript: \(error.localizedDescription)")
        }
        let timedOut = wait(for: process, until: Date().addingTimeInterval(allowance))
        if timedOut {
            process.terminate()
            if wait(for: process, until: Date().addingTimeInterval(2)) { kill(process.processIdentifier, SIGKILL) }
        }
        process.waitUntilExit()
        try? outHandle.close(); try? errHandle.close()
        let output = (try? Data(contentsOf: outURL)) ?? Data()
        let stderr = MailService.stripScriptPath(
            MailService.decodeStderr((try? Data(contentsOf: errURL)) ?? Data()),
            scriptPath: scriptURL.path
        )
        if timedOut { return (Data(), timeoutMessage(allowance, inDoubt: inDoubt)) }
        if process.terminationStatus != 0 {
            let code = MailService.osaStatus(stderr)?.code
            if code == -1743 { return (Data(), automationDeniedMessage()) }
            if code == -1712 { return (Data(), timeoutMessage(allowance, inDoubt: false)) }
            if let thrown = MailService.scriptErrorMessage(stderr) { return (Data(), thrown) }
            return (Data(), stderr.isEmpty ? "osascript exited with status \(process.terminationStatus)" : stderr)
        }
        return (output, nil)
    }

    static func listFolders(call: NotesCall) -> (folders: [FolderRow], accounts: [String], error: String?) {
        let (data, error) = run(foldersScript(), call: call)
        if let error { return ([], [], error) }
        guard let parsed = parseFolderRows(data) else {
            return ([], [], "could not read the folder list Notes returned")
        }
        return (parsed.folders, parsed.accounts, nil)
    }

    // MARK: - The gate every tool goes through

    struct Gate {
        let call: NotesCall
        let folders: [FolderRow]
        let accounts: [String]
        let rows: [ScopePath.Row]
        /// nil = every folder (unmediated call); otherwise indices into `folders`.
        let admitted: [Int]?
        var admittedFolders: [FolderRow] { admitted.map { $0.map { folders[$0] } } ?? folders }
    }

    /// Presence check, TCC-bounded listing, scope reconciliation -- in that
    /// order. The presence check is a question about this call's authority and
    /// does not depend on whether Notes would have answered, so it comes first
    /// and nothing is spawned for a refused call.
    static func gate(_ ctx: MCPCallContext) -> (gate: Gate?, result: MCPCallResult?) {
        let scope = ResourceScope.parse(ctx.meta)
        if let refusal = scope.presenceRefusal(tool: ctx.toolName) {
            return (nil, scopeViolationResult(refusal))
        }
        let call = NotesCall()
        let (folders, accounts, error) = listFolders(call: call)
        if let error { return (nil, errorResult(error)) }
        let rows = scopeRows(folders)
        let admitted: [Int]?
        switch confinement(scope, rows: rows) {
        case .unscoped: admitted = nil
        case .confined(let indices): admitted = indices
        case .refused(let message): return (nil, scopeViolationResult(message))
        case .misconfigured(let message): return (nil, errorResult(message))
        }
        return (Gate(call: call, folders: folders, accounts: accounts, rows: rows, admitted: admitted), nil)
    }

    /// The folders a call reads: the `folder` argument resolved inside the
    /// scope, or every admitted folder when it is omitted.
    static func targetFolders(_ gate: Gate, argument: String?) -> (folders: [FolderRow], result: MCPCallResult?) {
        guard let argument, !argument.isEmpty else { return (gate.admittedFolders, nil) }
        switch ScopedRows.resolve(argument, rows: gate.rows, allowed: gate.admitted, fields: scopeFields) {
        case .rows(let indices): return (indices.map { gate.folders[$0] }, nil)
        case .outOfScope(let message): return ([], scopeViolationResult(message))
        case .notFound(let message), .ambiguous(let message), .needsChoice(let message):
            return ([], errorResult(message))
        }
    }

    // MARK: - Handlers

    private static func listAccounts(_ ctx: MCPCallContext) -> MCPCallResult {
        let (g, refused) = gate(ctx)
        guard let g else { return refused! }
        var names: [String] = []
        var seen: Set<String> = []
        // An account is reported when the scope reaches a folder in it; a
        // mediated client is not told about accounts it cannot read.
        let sources: [String] = g.admitted == nil
            ? g.accounts + g.folders.map(\.account)
            : g.admittedFolders.map(\.account)
        for name in sources {
            let key = ResourceScope.fold(name)
            if seen.insert(key).inserted { names.append(name) }
        }
        return jsonResult(names.map { name -> [String: Any] in
            let count = g.admittedFolders.filter { ResourceScope.fold($0.account) == ResourceScope.fold(name) }.count
            return ["account": name, "folders": count]
        })
    }

    private static func listFoldersTool(_ ctx: MCPCallContext) -> MCPCallResult {
        let (g, refused) = gate(ctx)
        guard let g else { return refused! }
        let rows = g.admittedFolders.map { f -> [String: Any] in
            ["id": f.id, "account": f.account, "folder": f.path, "path": f.scopeRow.path]
        }
        return jsonResult(rows)
    }

    private static func readNotes(
        _ ctx: MCPCallContext, query: String?, searchBody: Bool
    ) -> MCPCallResult {
        let args = ctx.arguments
        let (g, refused) = gate(ctx)
        guard let g else { return refused! }
        let (targets, failure) = targetFolders(g, argument: args?["folder"]?.stringValue)
        if let failure { return failure }

        var sinceMs: Double? = nil
        if let sinceText = args?["modified_since"]?.stringValue, !sinceText.isEmpty {
            guard let date = parseSince(sinceText) else {
                return errorResult("modified_since must be an ISO 8601 timestamp with a UTC offset or Z (e.g. 2026-03-15T09:00:00Z) or a date (2026-03-15, read as UTC midnight)")
            }
            sinceMs = date.timeIntervalSince1970 * 1000
        }
        let limit = boundedInt(args?["limit"], default: defaultListLimit, min: 1, max: maxListLimit)
        if targets.isEmpty {
            return jsonResult(["total": 0, "returned": 0, "notes": [Any](),
                               "note": "this client may reach no notes folder, so no note was read"])
        }
        let script = notesScript(
            folderIDs: targets.map(\.id), sinceEpochMs: sinceMs,
            query: query, searchBody: searchBody, limit: limit
        )
        let (data, error) = run(script, call: g.call)
        if let error { return errorResult(error) }
        guard var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return errorResult("could not read the note list Notes returned")
        }
        if let complete = obj["scan_complete"] as? Bool, !complete {
            obj["note"] = "some folders could not be read in full, so counts are a floor"
        }
        return jsonResult(obj)
    }

    private static func listNotes(_ ctx: MCPCallContext) -> MCPCallResult {
        readNotes(ctx, query: nil, searchBody: false)
    }

    private static func searchNotes(_ ctx: MCPCallContext) -> MCPCallResult {
        guard let query = ctx.arguments?["query"]?.stringValue, !query.isEmpty else {
            return errorResult("missing required parameter: query")
        }
        return readNotes(ctx, query: query, searchBody: ctx.arguments?["search_body"]?.boolValue ?? false)
    }

    private static func getNote(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        guard let id = args?["id"]?.coercedStringValue, !id.isEmpty else {
            return errorResult("missing required parameter: id")
        }
        let format = args?["format"]?.stringValue ?? "text"
        guard ["text", "html"].contains(format) else {
            return errorResult("format must be \"text\" or \"html\"")
        }
        let maxChars = boundedInt(args?["max_chars"], default: defaultMaxChars, min: 1, max: maxMaxChars)
        let (g, refused) = gate(ctx)
        guard let g else { return refused! }

        let (data, error) = run(getScript(id: id, html: format == "html"), call: g.call)
        if let error { return errorResult(error) }
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return errorResult("could not read the note Notes returned")
        }
        guard obj["found"] as? Bool == true else { return errorResult("note not found with id: \(id)") }

        // A note id resolves globally, so where the note *is* is read back off
        // it and checked before any of it is returned. A note that exists but
        // is out of reach is a refusal that never says where it is.
        let account = obj["account"] as? String ?? ""
        let folder = obj["folder"] as? String ?? ""
        if let admitted = g.admitted {
            guard !account.isEmpty,
                  ScopedRows.admits(container: account, leaf: folder, allowed: admitted, rows: g.rows) else {
                return scopeViolationResult("note \(id) is outside the notes folders this client may reach.")
            }
        }
        var result: [String: Any] = [
            "id": obj["id"] as? String ?? id,
            "title": obj["title"] as? String ?? "",
            "account": account,
            "folder": folder,
            "locked": obj["locked"] as? Bool ?? false,
        ]
        if let c = obj["created"] as? String { result["created"] = c }
        if let m = obj["modified"] as? String { result["modified"] = m }
        if result["locked"] as? Bool == true {
            result["note"] = "this note is password-protected; its body is never read"
            return jsonResult(result)
        }
        let key = format == "html" ? "html" : "text"
        if let body = obj[key] as? String {
            let cut = truncate(body, maxChars: maxChars)
            result["body"] = cut.text
            result["format"] = format
            result["truncated"] = cut.truncated
            result["total_chars"] = body.count
        } else {
            result["note"] = "Notes did not return a body for this note"
        }
        return jsonResult(result)
    }

    // MARK: - Registration

    /// Five tools, all read-only, none open world: Notes' own local store,
    /// replicated to the user's account in the background -- the replication
    /// `MailService.register` declines to count.
    static func register(_ registry: ToolRegistry) {
        let cat = "Notes"
        let folderArg = "Notes folder to read, named as Account/Folder exactly as notes_list_folders reports its `path` — for example 'iCloud/Recipes'. A bare folder name works only when a single folder carries it; two carriers is refused with both named. Omit to read every folder this client may reach."

        registry.register(MCPTool(
            name: "notes_list_accounts",
            description: "List the Apple Notes accounts (iCloud, On My Mac, Exchange, …) this client may reach, with how many folders are reachable in each. Read-only.",
            inputSchema: emptySchema(),
            annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
        ), category: cat, handler: listAccounts)

        registry.register(MCPTool(
            name: "notes_list_folders",
            description: "List the Apple Notes folders this client may reach: id, account, folder (path inside the account) and path (Account/Folder, the value notes_list's `folder` takes). Read-only.",
            inputSchema: emptySchema(),
            annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
        ), category: cat, handler: listFoldersTool)

        registry.register(MCPTool(
            name: "notes_list",
            description: "List notes, newest-modified first: id, title, account, folder, created, modified, locked. No body — use notes_get for that. Read-only.",
            inputSchema: schema(properties: [
                "folder": stringProp(folderArg),
                "modified_since": stringProp("Only notes modified at or after this time: ISO 8601 with a UTC offset or Z, or a date (read as UTC midnight)."),
                "limit": intProp("Maximum notes returned, default \(defaultListLimit), at most \(maxListLimit). `total` always reports how many matched.")
            ]),
            annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
        ), category: cat, handler: listNotes)

        registry.register(MCPTool(
            name: "notes_get",
            description: "Get one note by id (from notes_list or notes_search): title, account, folder, dates and body as plain text, or HTML with format \"html\". A password-protected note is reported with locked: true and its body is never read. Text only — attachments and drawings are not returned. Read-only.",
            inputSchema: schema(properties: [
                "id": stringOrIntProp("Note id from notes_list or notes_search"),
                "format": enumProp("Body format, default text", values: ["text", "html"]),
                "max_chars": intProp("Body is cut to this many characters, default \(defaultMaxChars), at most \(maxMaxChars); `truncated` says whether it was.")
            ], required: ["id"]),
            annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
        ), category: cat, handler: getNote)

        registry.register(MCPTool(
            name: "notes_search",
            description: "Search notes by title (case-insensitive substring). With search_body true the note text is searched too and a snippet is returned; that reads every body in scope and is slow on a large library, so name a `folder` where you can. Locked notes are matched by title only. Read-only.",
            inputSchema: schema(properties: [
                "query": stringProp("Text to find"),
                "search_body": boolProp("Also search note bodies (slower). Default false."),
                "folder": stringProp(folderArg),
                "modified_since": stringProp("Only notes modified at or after this time: ISO 8601 with a UTC offset or Z, or a date (read as UTC midnight)."),
                "limit": intProp("Maximum notes returned, default \(defaultListLimit), at most \(maxListLimit). `total` always reports how many matched.")
            ], required: ["query"]),
            annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
        ), category: cat, handler: searchNotes)
    }
}
