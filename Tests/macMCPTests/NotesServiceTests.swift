import XCTest
import Contacts
@testable import macmcp

/// Hermetic tests for the read-only Notes service.
///
/// Same two patterns the Mail tests use: the generated JavaScript is run for
/// real through `JXA.run` with `Notes` bound to a stub object graph (no
/// `Application(...)` is ever called, so no Apple Event leaves the process and
/// no TCC prompt can appear), and everything byte-level or decision-level is a
/// pure function. Nothing here talks to Notes.app, the network or the user's
/// data.
final class NotesServiceTests: XCTestCase {
    // MARK: - Stub of Notes' scripting graph

    /// `spec` is `{accounts: [{name, folders: [{id, name, folders?, notes?}]}]}`
    /// with `notes: [{id, name, mod, cre, locked, text}]`. Returns a JS
    /// expression evaluating to something `prelude`'s walk can drive.
    private func stub(_ spec: String) -> String {
        """
        (function () {
          var spec = \(spec);
          var byNoteId = {};
          function mkNote(n, folderObj) {
            var o = {
              class: function () { return 'note'; },
              id: function () { return n.id; },
              name: function () { return n.name; },
              modificationDate: function () { return new Date(n.mod); },
              creationDate: function () { return new Date(n.cre || n.mod); },
              passwordProtected: function () { return !!n.locked; },
              plaintext: function () { if (n.locked) throw new Error('locked'); return n.text || ''; },
              body: function () { return '<div>' + (n.text || '') + '</div>'; },
              container: function () { return folderObj; }
            };
            byNoteId[n.id] = o;
            return o;
          }
          function mkFolder(f, container) {
            var o = {
              class: function () { return 'folder'; },
              id: function () { return f.id; },
              name: function () { return f.name; },
              container: function () { return container; }
            };
            var notes = (f.notes || []).map(function (n) { return mkNote(n, o); });
            o.notes = {
              id: function () { return (f.notes || []).map(function (n) { return n.id; }); },
              name: function () { return (f.notes || []).map(function (n) { return n.name; }); },
              modificationDate: function () { return (f.notes || []).map(function (n) { return new Date(n.mod); }); },
              creationDate: function () { return (f.notes || []).map(function (n) { return new Date(n.cre || n.mod); }); },
              passwordProtected: function () { return (f.notes || []).map(function (n) { return !!n.locked; }); },
              plaintext: function () { return (f.notes || []).map(function (n) { return n.locked ? '' : (n.text || ''); }); }
            };
            var kids = (f.folders || []).map(function (k) { return mkFolder(k, o); });
            o.folders = function () { return kids; };
            return o;
          }
          var accounts = spec.accounts.map(function (a) {
            var acct = {
              class: function () { return 'account'; },
              name: function () { return a.name; }
            };
            var tops = (a.folders || []).map(function (f) { return mkFolder(f, acct); });
            acct.folders = function () { return tops; };
            return acct;
          });
          return {
            accounts: function () { return accounts; },
            notes: { byId: function (id) {
              var n = byNoteId[id];
              if (!n) throw new Error('Invalid index');
              return n;
            } }
          };
        })()
        """
    }

    private let library = """
    {accounts: [
      {name: 'iCloud', folders: [
        {id: 'f1', name: 'Notes', notes: [
          {id: 'n1', name: 'Groceries', mod: '2026-03-01T10:00:00Z', text: 'milk and eggs'},
          {id: 'n2', name: 'Taxes', mod: '2026-03-05T10:00:00Z', locked: true},
          {id: 'n3', name: 'Ideas', mod: '2026-02-01T10:00:00Z', text: 'Buy a Boat someday'}
        ]},
        {id: 'f2', name: 'Work', folders: [
          {id: 'f3', name: 'Projects', notes: [
            {id: 'n4', name: 'Plan', mod: '2026-03-03T10:00:00Z', text: 'ship the boat report'}
          ]}
        ]}
      ]},
      {name: 'On My Mac', folders: [
        {id: 'f4', name: 'Notes', notes: [
          {id: 'n5', name: 'Private', mod: '2026-03-04T10:00:00Z', text: 'secret boat plans'}
        ]}
      ]}
    ]}
    """

    private func decode(_ json: String) throws -> [String: Any] {
        let data = try XCTUnwrap(json.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Generated scripts run against the stub

    func testFoldersScriptListsEveryFolderWithItsAccountAndNestedPath() throws {
        let out = try decode(try JXA.run(NotesService.foldersScript(app: stub(library))))
        XCTAssertEqual(out["accounts"] as? [String], ["iCloud", "On My Mac"])
        let rows = try XCTUnwrap(out["folders"] as? [[String: String]])
        let pairs = rows.map { "\($0["account"]!)|\($0["path"]!)|\($0["id"]!)" }
        XCTAssertEqual(Set(pairs), [
            "iCloud|Notes|f1", "iCloud|Work|f2", "iCloud|Work/Projects|f3", "On My Mac|Notes|f4"
        ])
        XCTAssertEqual(pairs.count, 4, "no folder is listed twice")
        // Two accounts each holding `Notes` are two rows, told apart by account.
        XCTAssertEqual(rows.filter { $0["path"] == "Notes" }.count, 2)
    }

    func testListReadsOnlyTheAdmittedFoldersNewestFirst() throws {
        let script = NotesService.notesScript(
            app: stub(library), folderIDs: ["f1", "f3"], sinceEpochMs: nil,
            query: nil, searchBody: false, limit: 50)
        let out = try decode(try JXA.run(script))
        let notes = try XCTUnwrap(out["notes"] as? [[String: Any]])
        XCTAssertEqual(notes.map { $0["id"] as? String }, ["n2", "n4", "n1", "n3"])
        XCTAssertFalse(notes.contains { $0["id"] as? String == "n5" }, "f4 was not admitted")
        XCTAssertEqual(out["total"] as? Int, 4)
        XCTAssertEqual(out["folders_read"] as? Int, 2)
        let nested = try XCTUnwrap(notes.first { $0["id"] as? String == "n4" })
        XCTAssertEqual(nested["folder"] as? String, "Work/Projects")
        XCTAssertEqual(nested["account"] as? String, "iCloud")
        XCTAssertEqual(notes.first { $0["id"] as? String == "n2" }?["locked"] as? Bool, true)
        // A listing carries no body.
        XCTAssertNil(notes.first?["text"])
    }

    func testListLimitAndModifiedSince() throws {
        let since = ISO8601DateFormatter().date(from: "2026-03-02T00:00:00Z")!.timeIntervalSince1970 * 1000
        let script = NotesService.notesScript(
            app: stub(library), folderIDs: ["f1", "f3"], sinceEpochMs: since,
            query: nil, searchBody: false, limit: 1)
        let out = try decode(try JXA.run(script))
        XCTAssertEqual(out["total"] as? Int, 2, "n2 (Mar 5) and n4 (Mar 3); n1 and n3 are before the cut-off")
        XCTAssertEqual(out["returned"] as? Int, 1)
        XCTAssertEqual((out["notes"] as? [[String: Any]])?.first?["id"] as? String, "n2")
    }

    func testTitleSearchIsCaseInsensitiveAndBodiesAreNotReadByDefault() throws {
        let script = NotesService.notesScript(
            app: stub(library), folderIDs: ["f1", "f3", "f4"], sinceEpochMs: nil,
            query: "GROCER", searchBody: false, limit: 50)
        let out = try decode(try JXA.run(script))
        let notes = try XCTUnwrap(out["notes"] as? [[String: Any]])
        XCTAssertEqual(notes.map { $0["id"] as? String }, ["n1"])
        XCTAssertEqual(out["bodies_read"] as? Int, 0)

        // "boat" is only in bodies: not found without search_body.
        let titleOnly = try decode(try JXA.run(NotesService.notesScript(
            app: stub(library), folderIDs: ["f1", "f3", "f4"], sinceEpochMs: nil,
            query: "boat", searchBody: false, limit: 50)))
        XCTAssertEqual(titleOnly["total"] as? Int, 0)
    }

    func testBodySearchReturnsSnippetsAndNeverReadsALockedBody() throws {
        let script = NotesService.notesScript(
            app: stub(library), folderIDs: ["f1", "f3"], sinceEpochMs: nil,
            query: "boat", searchBody: true, limit: 50)
        let out = try decode(try JXA.run(script))
        let notes = try XCTUnwrap(out["notes"] as? [[String: Any]])
        XCTAssertEqual(Set(notes.compactMap { $0["id"] as? String }), ["n3", "n4"])
        for n in notes {
            XCTAssertTrue((n["snippet"] as? String ?? "").lowercased().contains("boat"))
        }
        XCTAssertEqual(out["scan_complete"] as? Bool, true)

        // A locked note whose *title* matches is returned; its body never is.
        let locked = try decode(try JXA.run(NotesService.notesScript(
            app: stub(library), folderIDs: ["f1"], sinceEpochMs: nil,
            query: "taxes", searchBody: true, limit: 50)))
        let hit = try XCTUnwrap((locked["notes"] as? [[String: Any]])?.first)
        XCTAssertEqual(hit["locked"] as? Bool, true)
        XCTAssertTrue(hit["snippet"] is NSNull || hit["snippet"] == nil)
    }

    func testGetReturnsTheNoteWithItsOwnFolderAndWithholdsALockedBody() throws {
        let ok = try decode(try JXA.run(NotesService.getScript(app: stub(library), id: "n4", html: false)))
        XCTAssertEqual(ok["found"] as? Bool, true)
        XCTAssertEqual(ok["account"] as? String, "iCloud")
        XCTAssertEqual(ok["folder"] as? String, "Work/Projects")
        XCTAssertEqual(ok["text"] as? String, "ship the boat report")
        XCTAssertTrue(ok["html"] is NSNull || ok["html"] == nil)

        let html = try decode(try JXA.run(NotesService.getScript(app: stub(library), id: "n4", html: true)))
        XCTAssertEqual(html["html"] as? String, "<div>ship the boat report</div>")

        let locked = try decode(try JXA.run(NotesService.getScript(app: stub(library), id: "n2", html: false)))
        XCTAssertEqual(locked["locked"] as? Bool, true)
        XCTAssertTrue(locked["text"] is NSNull || locked["text"] == nil, "a locked body is never read")

        let missing = try decode(try JXA.run(NotesService.getScript(app: stub(library), id: "nope", html: false)))
        XCTAssertEqual(missing["found"] as? Bool, false)
    }

    func testAnIdWithQuotesCannotBreakOutOfTheScript() throws {
        let hostile = "x'); throw new Error('pwned'); ('"
        let out = try decode(try JXA.run(NotesService.getScript(app: stub(library), id: hostile, html: false)))
        XCTAssertEqual(out["found"] as? Bool, false)
        let q = try decode(try JXA.run(NotesService.notesScript(
            app: stub(library), folderIDs: ["f1"], sinceEpochMs: nil,
            query: hostile, searchBody: true, limit: 5)))
        XCTAssertEqual(q["total"] as? Int, 0)
    }

    /// Read-only is a property of the generated code, not just of the
    /// annotation: no script may carry a verb that changes Notes.
    func testGeneratedScriptsContainNoWriteVerbs() {
        let scripts = [
            NotesService.foldersScript(),
            NotesService.notesScript(folderIDs: ["a"], sinceEpochMs: nil, query: "q", searchBody: true, limit: 5),
            NotesService.getScript(id: "a", html: true)
        ]
        let forbidden = ["make(", "make ", "delete(", "delete ", ".move(", "show(", "open(", "activate(",
                         "doShellScript", "currentApplication", "Application('System", "set("]
        for script in scripts {
            for verb in forbidden {
                XCTAssertFalse(script.contains(verb), "script contains `\(verb)`")
            }
            // Exactly one place binds an application, and it is Notes.
            XCTAssertEqual(script.components(separatedBy: "Application(").count - 1, 1)
            XCTAssertTrue(script.contains("Application('Notes')"))
        }
    }

    // MARK: - Pure helpers

    func testJSStringEscapesQuotesBackslashesAndNonASCII() {
        XCTAssertEqual(NotesService.jsString("a'b\"c\\d\n"), "a\\'b\\\"c\\\\d\\n")
        XCTAssertEqual(NotesService.jsString("é\u{2028}"), "\\u00E9\\u2028")
        XCTAssertEqual(NotesService.jsString("שלום"), "\\u05E9\\u05DC\\u05D5\\u05DD")
    }

    func testBoundedIntNeverTraps() {
        func b(_ v: JSONValue?) -> Int { NotesService.boundedInt(v, default: 50, min: 1, max: 500) }
        XCTAssertEqual(b(nil), 50)
        XCTAssertEqual(b(.int(10)), 10)
        XCTAssertEqual(b(.int(Int.max)), 500)
        XCTAssertEqual(b(.int(Int.min)), 1)
        XCTAssertEqual(b(.int(-5)), 1)
        XCTAssertEqual(b(.double(25.9)), 25)
        XCTAssertEqual(b(.double(.nan)), 50)
        XCTAssertEqual(b(.double(.infinity)), 50)
        XCTAssertEqual(b(.double(1e300)), 500)
        XCTAssertEqual(b(.string("30")), 30)
        XCTAssertEqual(b(.string("nan")), 50)
        XCTAssertEqual(b(.string("inf")), 50)
        XCTAssertEqual(b(.string("banana")), 50)
        XCTAssertEqual(b(.bool(true)), 50)
    }

    func testParseSince() {
        XCTAssertEqual(NotesService.parseSince("2026-03-15T09:00:00Z")?.timeIntervalSince1970, 1_773_565_200)
        XCTAssertEqual(NotesService.parseSince("2026-03-15T09:00:00-07:00")?.timeIntervalSince1970, 1_773_590_400)
        XCTAssertEqual(NotesService.parseSince("2026-03-15")?.timeIntervalSince1970, 1_773_532_800)
        XCTAssertNil(NotesService.parseSince("yesterday"))
        XCTAssertNil(NotesService.parseSince("2026-03-15 09:00"))
        XCTAssertNil(NotesService.parseSince(""))
    }

    func testSnippetAndTruncate() {
        let text = String(repeating: "a", count: 200) + " NEEDLE " + String(repeating: "b", count: 200)
        let s = NotesService.snippet(of: text, matching: "needle")
        XCTAssertNotNil(s)
        XCTAssertTrue(s!.contains("NEEDLE"))
        XCTAssertTrue(s!.hasPrefix("…") && s!.hasSuffix("…"))
        XCTAssertLessThan(s!.count, 200)
        XCTAssertNil(NotesService.snippet(of: "nothing here", matching: "needle"))
        XCTAssertNil(NotesService.snippet(of: "x", matching: ""))
        XCTAssertEqual(NotesService.truncate("hello", maxChars: 10).truncated, false)
        let cut = NotesService.truncate("hello world", maxChars: 5)
        XCTAssertEqual(cut.text, "hello")
        XCTAssertTrue(cut.truncated)
    }

    func testParseFolderRowsRejectsGarbageAndSkipsIncompleteRows() {
        XCTAssertNil(NotesService.parseFolderRows(Data("nope".utf8)))
        let json = #"{"accounts":["iCloud"],"folders":[{"id":"f1","account":"iCloud","path":"Notes"},{"id":"","account":"x","path":"y"},{"account":"x"}]}"#
        let parsed = NotesService.parseFolderRows(Data(json.utf8))
        XCTAssertEqual(parsed?.folders, [NotesService.FolderRow(id: "f1", account: "iCloud", path: "Notes")])
        XCTAssertEqual(parsed?.accounts, ["iCloud"])
    }

    // MARK: - Scope: decisions on literal rows (no Notes)

    private let folders = [
        NotesService.FolderRow(id: "f1", account: "iCloud", path: "Notes"),
        NotesService.FolderRow(id: "f2", account: "iCloud", path: "Work"),
        NotesService.FolderRow(id: "f3", account: "iCloud", path: "Work/Projects"),
        NotesService.FolderRow(id: "f4", account: "On My Mac", path: "Notes")
    ]

    private func gate(_ meta: JSONObject?) -> (NotesService.Gate?, MCPCallResult?) {
        let rows = NotesService.scopeRows(folders)
        let scope = ResourceScope.parse(meta)
        let admitted: [Int]?
        switch ScopedRows.allowed(
            rows: rows,
            containers: scope.access("notes_accounts"),
            leaves: scope.access("notes_folders"),
            fields: NotesService.scopeFields
        ) {
        case .unscoped: admitted = nil
        case .confined(let i): admitted = i
        case .refused(let m): return (nil, scopeViolationResult(m))
        case .misconfigured(let m): return (nil, errorResult(m))
        }
        return (NotesService.Gate(call: NotesService.NotesCall(), folders: folders, accounts: ["iCloud", "On My Mac"],
                                  rows: rows, admitted: admitted), nil)
    }

    private func scoped(accounts: [String], folders: [String]) -> JSONObject {
        [
            "project_id": .string("p"),
            "notes_accounts": .array(accounts.map { .string($0) }),
            "notes_folders": .array(folders.map { .string($0) })
        ]
    }

    func testAnUnmediatedCallReachesEveryFolder() throws {
        let (g, _) = gate(nil)
        XCTAssertEqual(try XCTUnwrap(g).admittedFolders.count, 4)
    }

    func testAScopeAdmitsOnlyTheCrossProduct() throws {
        // Account iCloud + folder list naming one iCloud and one On My Mac path:
        // the On My Mac folder is outside the accounts, so it is not reached.
        let (g, _) = gate(scoped(accounts: ["iCloud"], folders: ["iCloud/Work/Projects", "On My Mac/Notes"]))
        XCTAssertEqual(try XCTUnwrap(g).admittedFolders.map(\.id), ["f3"])
    }

    func testANestedFolderIsNotImpliedByItsParent() throws {
        let (g, _) = gate(scoped(accounts: ["iCloud"], folders: ["iCloud/Work"]))
        XCTAssertEqual(try XCTUnwrap(g).admittedFolders.map(\.id), ["f2"])
    }

    func testAnExplicitFolderOutsideTheScopeIsAViolationNotAMiss() throws {
        let (g, _) = gate(scoped(accounts: ["iCloud", "On My Mac"], folders: ["iCloud/Notes"]))
        let gate = try XCTUnwrap(g)
        let (found, none) = NotesService.targetFolders(gate, argument: "iCloud/Work")
        XCTAssertTrue(found.isEmpty)
        XCTAssertEqual(none?.meta?["scope_violation"], .bool(true))
        let (missing, miss) = NotesService.targetFolders(gate, argument: "iCloud/Nowhere")
        XCTAssertTrue(missing.isEmpty)
        XCTAssertEqual(miss?.isError, true)
        XCTAssertNil(miss?.meta, "a name on nothing is a plain miss, not a probe")
    }

    func testABareNameIsResolvedInsideTheScopeFirst() throws {
        // Both accounts hold `Notes`; only iCloud's is reachable, so the bare
        // name is not ambiguous.
        let (g, _) = gate(scoped(accounts: ["iCloud", "On My Mac"], folders: ["iCloud/Notes"]))
        let (found, failure) = NotesService.targetFolders(try XCTUnwrap(g), argument: "Notes")
        XCTAssertNil(failure)
        XCTAssertEqual(found.map(\.id), ["f1"])
        // Unscoped, the bare name names two folders and is refused.
        let (open, _) = gate(nil)
        let (two, ambiguous) = NotesService.targetFolders(try XCTUnwrap(open), argument: "Notes")
        XCTAssertTrue(two.isEmpty)
        XCTAssertEqual(ambiguous?.isError, true)
    }

    func testANoteIsAdmittedOnlyByItsFullPath() throws {
        let (g, _) = gate(scoped(accounts: ["iCloud", "On My Mac"], folders: ["iCloud/Notes"]))
        let g1 = try XCTUnwrap(g)
        let allowed = try XCTUnwrap(g1.admitted)
        XCTAssertTrue(ScopedRows.admits(container: "iCloud", leaf: "Notes", allowed: allowed, rows: g1.rows))
        // Same leaf name in another account: not admitted.
        XCTAssertFalse(ScopedRows.admits(container: "On My Mac", leaf: "Notes", allowed: allowed, rows: g1.rows))
        XCTAssertFalse(ScopedRows.admits(container: "iCloud", leaf: "Work/Projects", allowed: allowed, rows: g1.rows))
    }

    func testDuplicatePathsAreMisconfiguredNotWidened() {
        let dup = [
            NotesService.FolderRow(id: "a", account: "iCloud", path: "Notes"),
            NotesService.FolderRow(id: "b", account: "iCloud", path: "Notes")
        ]
        let scope = ResourceScope.parse(scoped(accounts: ["iCloud"], folders: ["iCloud/Notes"]))
        let result = ScopedRows.allowed(
            rows: NotesService.scopeRows(dup),
            containers: scope.access("notes_accounts"),
            leaves: scope.access("notes_folders"),
            fields: NotesService.scopeFields
        )
        guard case .misconfigured = result else { return XCTFail("expected misconfigured, got \(result)") }
    }

    // MARK: - Scope: the declaration and its wiring

    private let notesTools = ["notes_list_accounts", "notes_list_folders", "notes_list", "notes_get", "notes_search"]

    private func registry() -> ToolRegistry {
        let r = ToolRegistry()
        NotesService.register(r)
        return r
    }

    private func isScopeViolation(_ r: MCPCallResult) -> Bool {
        r.isError == true && r.meta?["scope_violation"] == .bool(true)
    }

    func testTheFieldsAreDeclaredAsSpecified() throws {
        for (name, dependsOn) in [("notes_accounts", nil), ("notes_folders", "notes_accounts")] as [(String, String?)] {
            let f = try XCTUnwrap(macmcpContextSchema[name]?.objectValue, name)
            XCTAssertEqual(f["type"]?.stringValue, "array", name)
            XCTAssertEqual(f["scope"]?.stringValue, "restrict", name)
            XCTAssertEqual(f["source"]?.stringValue, "operator", name)
            XCTAssertEqual(f["applies_to"]?.stringsValue, ["notes_*"], name)
            XCTAssertEqual(f["enumerable"]?.boolValue, true, name)
            XCTAssertEqual(f["depends_on"]?.stringsValue, dependsOn.map { [$0] }, name)
            XCTAssertFalse((f["description"]?.stringValue ?? "").isEmpty, name)
        }
    }

    func testEveryNotesToolIsGovernedByBothFieldsAndNothingElse() {
        for tool in notesTools {
            XCTAssertEqual(restrictFieldsGoverning(tool: tool), ["notes_accounts", "notes_folders"], tool)
        }
        XCTAssertFalse(restrictFieldsGoverning(tool: "mail_search").contains("notes_folders"))
        XCTAssertFalse(restrictFieldsGoverning(tool: "reminders_list").contains("notes_folders"))
    }

    func testEveryNotesToolRefusesAMediatedCallWithNoScopeBeforeTouchingNotes() {
        let reg = registry()
        let args: [String: JSONObject] = [
            "notes_list_accounts": [:], "notes_list_folders": [:], "notes_list": [:],
            "notes_get": ["id": .string("x")], "notes_search": ["query": .string("q")]
        ]
        for tool in notesTools {
            let r = reg.call(name: tool, arguments: args[tool], meta: ["project_id": .string("p")])
            XCTAssertTrue(isScopeViolation(r), tool)
            XCTAssertTrue(r.content.map(\.text).joined().contains("notes_accounts"), tool)
        }
    }

    func testAHalfScopeIsRefusedAndNamesTheMissingField() {
        let reg = registry()
        let half: JSONObject = ["project_id": .string("p"), "notes_accounts": .array([.string("iCloud")])]
        let r = reg.call(name: "notes_list", arguments: nil, meta: half)
        XCTAssertTrue(isScopeViolation(r))
        XCTAssertTrue(r.content.map(\.text).joined().contains("notes_folders"))
    }

    func testOtherServicesScopesDoNotAdmitANotesCall() {
        let reg = registry()
        let others: JSONObject = [
            "project_id": .string("p"),
            "mail_accounts": .array([.string("Bob")]), "mail_mailboxes": .array([.string("INBOX")]),
            "reminder_accounts": .array([.string("iCloud")]), "reminder_lists": .array([.string("iCloud/X")])
        ]
        XCTAssertTrue(isScopeViolation(reg.call(name: "notes_list", arguments: nil, meta: others)))
    }

    func testAScopeCarryingBothFieldsPassesThePresenceCheck() {
        let scope = ResourceScope.parse(scoped(accounts: ["iCloud"], folders: ["iCloud/Notes"]))
        for tool in notesTools { XCTAssertNil(scope.presenceRefusal(tool: tool), tool) }
        for tool in notesTools { XCTAssertNil(ResourceScope.none.presenceRefusal(tool: tool), tool) }
    }

    func testMalformedArgumentsAreRefusedWithoutSpawning() {
        let reg = registry()
        XCTAssertEqual(reg.call(name: "notes_get", arguments: [:]).isError, true)
        XCTAssertEqual(reg.call(name: "notes_search", arguments: [:]).isError, true)
        XCTAssertEqual(reg.call(name: "notes_get", arguments: ["id": .string("x"), "format": .string("pdf")]).isError, true)
    }

    // MARK: - Registration

    func testToolsAreReadOnlyAndClosedWorldOnTheWire() throws {
        let reg = registry()
        let tools = reg.allTools()
        XCTAssertEqual(tools.map(\.name).sorted(), notesTools.sorted())
        for tool in tools {
            XCTAssertEqual(tool.annotations?.readOnlyHint, true, tool.name)
            XCTAssertEqual(tool.annotations?.openWorldHint, false, tool.name)
            XCTAssertEqual(tool.category, "Notes", tool.name)
        }
    }

    func testPermissionsCheckDescriptionNamesNotes() throws {
        let reg = ToolRegistry()
        PermissionsService.register(reg)
        let tool = try XCTUnwrap(reg.allTools().first { $0.name == "permissions_check" })
        XCTAssertTrue(tool.description.contains("Notes"))
        XCTAssertEqual(NotesService.bundleID, "com.apple.Notes")
    }

    // MARK: - Contact birthday (CNContactBirthdayKey)

    func testBirthdayStringWithAndWithoutAYear() {
        XCTAssertEqual(ContactsService.birthdayString(DateComponents(year: 1976, month: 10, day: 20)), "1976-10-20")
        XCTAssertEqual(ContactsService.birthdayString(DateComponents(month: 2, day: 9)), "--02-09")
        XCTAssertEqual(ContactsService.birthdayString(DateComponents(year: 1604, month: 3, day: 1)), "--03-01",
                       "Apple's placeholder year is not a real year")
        XCTAssertEqual(ContactsService.birthdayString(DateComponents(year: 0, month: 12, day: 31)), "--12-31")
    }

    func testBirthdayStringRejectsIncompleteOrImpossibleDates() {
        XCTAssertNil(ContactsService.birthdayString(nil))
        XCTAssertNil(ContactsService.birthdayString(DateComponents(year: 1990)))
        XCTAssertNil(ContactsService.birthdayString(DateComponents(month: 5)))
        XCTAssertNil(ContactsService.birthdayString(DateComponents(month: 13, day: 1)))
        XCTAssertNil(ContactsService.birthdayString(DateComponents(month: 1, day: 32)))
        XCTAssertNil(ContactsService.birthdayString(DateComponents(month: 0, day: 0)))
    }

    func testContactToolDescriptionsAdvertiseTheBirthday() throws {
        let reg = ToolRegistry()
        ContactsService.register(reg)
        for name in ["contacts_get", "contacts_list"] {
            let tool = try XCTUnwrap(reg.allTools().first { $0.name == name })
            XCTAssertTrue(tool.description.contains("birthday"), name)
            XCTAssertEqual(tool.annotations?.readOnlyHint, true, name)
        }
    }
}
