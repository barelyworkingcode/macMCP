import Foundation
import SQLite3
import XCTest
@testable import macmcp

/// The three Voice Memos tools against a synthetic `CloudRecordings.db` (WAL
/// mode, with one row still only in the `-wal` file) and synthetic `.m4a`
/// files, one carrying a `tsrp` transcript box behind a 64-bit `mdat` header
/// inside a to-end-of-file (`size == 0`) `moov`.
final class VoiceMemosServiceTests: XCTestCase {
    private var savedDir = ""
    private var dir: URL!
    private var store: URL!
    private var writer: OpaquePointer?
    private var transcribed = Data()

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedDir = VoiceMemosService.recordingsDir
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmcp-voicememos-\(UUID().uuidString)")
        store = dir.appendingPathComponent("Recordings")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)

        let json = #"{"attributedString":{"attributeTable":[{"timeRange":[0,0.5]},{"timeRange":[0.5,1]}],"runs":["Hello",0," world.",1]},"locale":{"identifier":"en_US","current":0}}"#
        let audio = Data(repeating: 0xAB, count: 64)
        try (box("ftyp", Data("M4A ".utf8) + Data(count: 4)) + box("mdat", audio)
            + box("moov", box("trak", box("udta", Data()))))
            .write(to: store.appendingPathComponent("plain.m4a"))
        transcribed = box("ftyp", Data("M4A ".utf8) + Data(count: 4)) + largeBox("mdat", audio)
            + toEndBox("moov", box("trak", box("udta", box("tsrp", Data(json.utf8)))))
        try transcribed.write(to: store.appendingPathComponent("spoken.m4a"))
        // Valid transcript JSON, but past the 10 MiB cap once padded.
        let oversized = Data(repeating: 0x20, count: VoiceMemosService.maxTranscriptBytes) + Data(json.utf8)
        try (box("ftyp", Data("M4A ".utf8) + Data(count: 4))
            + box("moov", box("udta", box("tsrp", oversized))))
            .write(to: store.appendingPathComponent("broken.m4a"))

        XCTAssertEqual(sqlite3_open(store.appendingPathComponent("CloudRecordings.db").path, &writer), SQLITE_OK)
        exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE ZFOLDER (Z_PK INTEGER PRIMARY KEY, ZENCRYPTEDNAME TEXT);
            CREATE TABLE ZCLOUDRECORDING (
                Z_PK INTEGER PRIMARY KEY, ZDATE REAL, ZDURATION REAL, ZCUSTOMLABEL TEXT,
                ZENCRYPTEDTITLE TEXT, ZPATH TEXT, ZFOLDER INTEGER, ZEVICTIONDATE REAL
            );
            INSERT INTO ZFOLDER VALUES (1, 'Work');
            INSERT INTO ZCLOUDRECORDING VALUES (1, \(seconds("2026-11-20")), 12.5, 'Groceries', NULL, 'plain.m4a', NULL, NULL);
            INSERT INTO ZCLOUDRECORDING VALUES (2, \(seconds("2026-12-02")), 182.4, NULL, 'Standup notes', 'spoken.m4a', 1, NULL);
            INSERT INTO ZCLOUDRECORDING VALUES (3, \(seconds("2026-11-25")), 60, NULL, 'Standup retro', 'plain.m4a', 1, NULL);
            INSERT INTO ZCLOUDRECORDING VALUES (4, \(seconds("2026-12-05")), 5, NULL, 'Deleted', 'plain.m4a', NULL, \(seconds("2026-12-06")));
            INSERT INTO ZCLOUDRECORDING VALUES (6, \(seconds("2026-12-04")), 90, NULL, 'Standup sync', 'plain.m4a', 1, NULL);
            INSERT INTO ZCLOUDRECORDING VALUES (7, \(seconds("2026-12-03")), 40, NULL, 'Lunch', 'plain.m4a', 1, NULL);
            INSERT INTO ZCLOUDRECORDING VALUES (8, \(seconds("2026-12-06")), 20, NULL, 'Standup at home', 'plain.m4a', NULL, NULL);
            INSERT INTO ZCLOUDRECORDING VALUES (9, \(seconds("2026-11-01")), 3, NULL, 'Broken', 'broken.m4a', NULL, NULL);
            PRAGMA wal_checkpoint(TRUNCATE);
            PRAGMA wal_autocheckpoint=0;
            INSERT INTO ZCLOUDRECORDING VALUES (5, \(seconds("2026-12-10")), 30, NULL, 'Idea', 'plain.m4a', NULL, NULL);
            """)
        VoiceMemosService.recordingsDir = store.path
    }

    override func tearDownWithError() throws {
        VoiceMemosService.recordingsDir = savedDir
        sqlite3_close(writer)
        try? FileManager.default.removeItem(at: dir)
        try super.tearDownWithError()
    }

    func testListNewestFirstFiltersAndSeesWALRows() throws {
        let all = try call("voicememos_list", [:])["recordings"] as? [[String: Any]]
        // 5 is only in the -wal file; 4 is in Recently Deleted.
        XCTAssertEqual(all?.compactMap { $0["recording_id"] as? Int }, [5, 8, 6, 7, 2, 3, 1, 9])
        XCTAssertEqual(all?[4]["title"] as? String, "Standup notes")
        XCTAssertEqual(all?[4]["folder"] as? String, "Work")
        XCTAssertEqual(all?[4]["duration_seconds"] as? Double, 182.4)
        XCTAssertEqual(all?[4]["date"] as? String, "2026-12-02T00:00:00Z")

        // Each filter alone excludes a row the others admit: query drops 7,
        // folder drops 8, since drops 3; limit then cuts the two matches to one.
        var filters: JSONObject = [
            "query": .string("standup"), "folder": .string("work"), "since": .string("2026-12-01")
        ]
        let filtered = try call("voicememos_list", filters)["recordings"] as? [[String: Any]]
        XCTAssertEqual(filtered?.compactMap { $0["recording_id"] as? Int }, [6, 2])
        filters["limit"] = .int(1)
        let limited = try call("voicememos_list", filters)["recordings"] as? [[String: Any]]
        XCTAssertEqual(limited?.compactMap { $0["recording_id"] as? Int }, [6])
    }

    func testTranscriptEmbeddedAndAbsent() throws {
        let spoken = try call("voicememos_get_transcript", ["recording_id": .int(2)])
        let transcript = spoken["transcript"] as? [String: Any]
        XCTAssertEqual(transcript?["text"] as? String, "Hello world.")
        XCTAssertEqual(transcript?["locale"] as? String, "en_US")

        let plain = try call("voicememos_get_transcript", ["recording_id": .int(1)])
        XCTAssertTrue(plain["transcript"] is NSNull)
        XCTAssertEqual(plain["note"] as? String, "this recording has no embedded transcript")

        let broken = try call("voicememos_get_transcript", ["recording_id": .int(9)])
        XCTAssertTrue(broken["transcript"] is NSNull)
        XCTAssertEqual(broken["note"] as? String, "embedded transcript could not be read")
    }

    func testExportCopiesIntoFileDirsAndRefusesOutside() throws {
        let out = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let realOut = out.resolvingSymlinksInPath().path
        let meta: JSONObject = ["project_id": .string("prof_test"), "file_dirs": .array([.string(realOut)])]

        let destination = "\(realOut)/memo.m4a"
        let saved = try call("voicememos_export", [
            "recording_id": .int(2), "destination": .string(destination)
        ], meta: meta)
        XCTAssertEqual(saved["bytes_saved"] as? Int, transcribed.count)
        XCTAssertEqual(FileManager.default.contents(atPath: destination), transcribed)

        let outside = dir.appendingPathComponent("outside.m4a").path
        let refused = registry().call(
            name: "voicememos_export",
            arguments: ["recording_id": .int(2), "destination": .string(outside)],
            meta: meta
        )
        XCTAssertEqual(refused.meta?["scope_violation"], .bool(true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside))

        // A mediated call carrying no file_dirs may not export at all.
        let noDirs = registry().call(
            name: "voicememos_export",
            arguments: ["recording_id": .int(2), "destination": .string(destination)],
            meta: ["project_id": .string("prof_test")]
        )
        XCTAssertEqual(noDirs.isError, true)

        // Even unscoped, the store is never a destination: not directly, and
        // not through a link that resolves into it.
        let dbPath = store.appendingPathComponent("CloudRecordings.db").path
        let dbBefore = FileManager.default.contents(atPath: dbPath)
        let link = out.appendingPathComponent("store-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: store.path)
        for target in [link.appendingPathComponent("spoken.m4a").path, dbPath] {
            let intoStore = registry().call(
                name: "voicememos_export",
                arguments: ["recording_id": .int(1), "destination": .string(target)]
            )
            XCTAssertEqual(intoStore.isError, true, target)
        }
        XCTAssertEqual(FileManager.default.contents(atPath: dbPath), dbBefore)
        XCTAssertEqual(FileManager.default.contents(atPath: store.appendingPathComponent("spoken.m4a").path), transcribed)
    }

    // MARK: - Fixture helpers

    private func registry() -> ToolRegistry {
        let registry = ToolRegistry()
        VoiceMemosService.register(registry)
        return registry
    }

    private func call(_ name: String, _ arguments: JSONObject, meta: JSONObject? = nil) throws -> [String: Any] {
        let result = registry().call(name: name, arguments: arguments, meta: meta)
        let text = result.content.first?.text ?? ""
        XCTAssertNotEqual(result.isError, true, text)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    private func exec(_ sql: String) {
        XCTAssertEqual(sqlite3_exec(writer, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(writer)))
    }

    /// Core Data's unit: seconds since 2001-01-01.
    private func seconds(_ day: String) -> Double {
        MessagesService.parseSince(day)!.timeIntervalSinceReferenceDate
    }

    private func box(_ type: String, _ payload: Data) -> Data {
        bigEndian(UInt32(8 + payload.count)) + Data(type.utf8) + payload
    }

    /// A box with a 64-bit size (`size == 1`), as a long recording's `mdat` has.
    private func largeBox(_ type: String, _ payload: Data) -> Data {
        bigEndian(UInt32(1)) + Data(type.utf8) + bigEndian(UInt64(16 + payload.count)) + payload
    }

    /// A box with size 0, which runs to the end of the file.
    private func toEndBox(_ type: String, _ payload: Data) -> Data {
        bigEndian(UInt32(0)) + Data(type.utf8) + payload
    }

    private func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }
}
