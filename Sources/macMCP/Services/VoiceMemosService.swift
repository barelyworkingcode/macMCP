import Foundation
import SQLite3

/// Read-only access to Apple Voice Memos: the recordings list from the app's
/// Core Data store, the transcript Apple embeds in each `.m4a`, and a copy of
/// the audio into a directory the client may write to.
///
/// Like the Messages reads, this is direct SQLite on another app's store and
/// needs Full Disk Access. The store is opened `SQLITE_OPEN_READONLY` and
/// never `immutable=1`: the app keeps it in WAL mode, and an immutable open
/// ignores the `-wal` file, which is where the newest recordings sit until a
/// checkpoint.
enum VoiceMemosService {
    /// Not private, and a `var`: the test suite points this at a directory it
    /// builds itself, because no test may read the user's own recordings.
    static var recordingsDir: String = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings"
    }()

    /// Core Data stores dates as seconds since 2001-01-01.
    private static let appleEpochOffset: Double = 978307200

    private static let iso8601: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private struct Recording {
        let id: Int64
        let date: Double
        let duration: Double
        let title: String
        let path: String
        let folder: String?
    }

    private struct Failure: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private static func openDB() -> OpaquePointer? {
        var db: OpaquePointer?
        let path = (recordingsDir as NSString).appendingPathComponent("CloudRecordings.db")
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
            if let db { sqlite3_close(db) }
            return nil
        }
        return db
    }

    private static let openFailure = "failed to open Voice Memos database — needs Full Disk Access"

    private static func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        sqlite3_column_text(stmt, index).map { String(cString: $0) }
    }

    /// Recordings newest first, with `id` set to one recording or nil for all.
    /// A recording in Recently Deleted carries an eviction date and is left out.
    private static func recordings(
        db: OpaquePointer, since: Double, id: Int64?
    ) -> Result<[Recording], Failure> {
        let sql = """
            SELECT r.Z_PK, r.ZDATE, r.ZDURATION,
                   COALESCE(NULLIF(r.ZENCRYPTEDTITLE, ''), NULLIF(r.ZCUSTOMLABEL, ''), ''),
                   r.ZPATH, f.ZENCRYPTEDNAME
            FROM ZCLOUDRECORDING r LEFT JOIN ZFOLDER f ON f.Z_PK = r.ZFOLDER
            WHERE r.ZEVICTIONDATE IS NULL AND r.ZDATE >= ?1 AND (?2 IS NULL OR r.Z_PK = ?2)
            ORDER BY r.ZDATE DESC
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return .failure(Failure("failed to prepare query: \(String(cString: sqlite3_errmsg(db)))"))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_double(stmt, 1, since)
        if let id { sqlite3_bind_int64(stmt, 2, id) } else { sqlite3_bind_null(stmt, 2) }

        var out: [Recording] = []
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            out.append(Recording(
                id: sqlite3_column_int64(stmt, 0),
                date: sqlite3_column_double(stmt, 1),
                duration: sqlite3_column_double(stmt, 2),
                title: columnText(stmt, 3) ?? "",
                path: columnText(stmt, 4) ?? "",
                folder: columnText(stmt, 5)
            ))
            rc = sqlite3_step(stmt)
        }
        guard rc == SQLITE_DONE else {
            return .failure(Failure("failed to query Voice Memos database: \(String(cString: sqlite3_errmsg(db)))"))
        }
        return .success(out)
    }

    /// The one recording a `recording_id` names, or the error to return.
    private static func recording(_ args: JSONObject?) -> Result<Recording, Failure> {
        guard let id = args?["recording_id"]?.intValue else {
            return .failure(Failure("recording_id is required"))
        }
        guard let db = openDB() else { return .failure(Failure(openFailure)) }
        defer { sqlite3_close(db) }
        switch recordings(db: db, since: -Double.greatestFiniteMagnitude, id: Int64(id)) {
        case .failure(let failure): return .failure(failure)
        case .success(let rows):
            guard let row = rows.first else { return .failure(Failure("no recording with id \(id)")) }
            return .success(row)
        }
    }

    /// Whether `path`, with every symlink resolved, is `recordingsDir` or
    /// inside it.
    private static func insideStore(_ path: String) -> Bool {
        if case .inside = ResourceScope.bound(path, within: [recordingsDir]) { return true }
        return false
    }

    /// Recordings sit directly in `recordingsDir`. Only the last component of
    /// `ZPATH` is used, and the resolved file must still be inside the store,
    /// so neither a stored path nor a symlink in the store reaches elsewhere.
    private static func audioData(_ row: Recording) -> Result<Data, Failure> {
        let path = (recordingsDir as NSString)
            .appendingPathComponent((row.path as NSString).lastPathComponent)
        guard !row.path.isEmpty, path != recordingsDir, insideStore(path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
        else {
            return .failure(Failure("recording \(row.id)'s audio file is not on this Mac (it may be in iCloud only)"))
        }
        return .success(data)
    }

    // MARK: - Transcript

    /// The payload of the first `tsrp` box under `moov`, `moov/udta` or
    /// `moov/trak/udta`. Box sizes are read as 32-bit, 64-bit (`size == 1`)
    /// or to-the-end (`size == 0`); a size that does not fit ends the walk.
    /// A `tsrp` box over `maxTranscriptBytes` comes back empty, which no JSON
    /// parse accepts, so it is reported as unreadable without being copied.
    static func tsrpPayload(in data: Data) -> Data? {
        let containers: Set<String> = ["moov", "trak", "udta"]
        var ranges: [Range<Int>] = [data.startIndex..<data.endIndex]
        while let range = ranges.popLast() {
            var offset = range.lowerBound
            while offset + 8 <= range.upperBound {
                var size = Int(readUInt(data, at: offset, bytes: 4))
                let type = String(decoding: data[(offset + 4)..<(offset + 8)], as: UTF8.self)
                var header = 8
                if size == 1 {
                    guard offset + 16 <= range.upperBound else { break }
                    let large = readUInt(data, at: offset + 8, bytes: 8)
                    guard large <= UInt64(Int.max) else { break }
                    size = Int(large)
                    header = 16
                } else if size == 0 {
                    size = range.upperBound - offset
                }
                guard size >= header, size <= range.upperBound - offset else { break }
                let body = (offset + header)..<(offset + size)
                if type == "tsrp" { return body.count > maxTranscriptBytes ? Data() : data.subdata(in: body) }
                if containers.contains(type) { ranges.append(body) }
                offset += size
            }
        }
        return nil
    }

    static let maxTranscriptBytes = 10 * 1024 * 1024

    private static func readUInt(_ data: Data, at offset: Int, bytes: Int) -> UInt64 {
        data[offset..<(offset + bytes)].reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// Apple's transcript JSON: `attributedString.runs` alternates text with
    /// indices into `attributeTable`; the text is the strings joined.
    static func transcript(fromTsrp payload: Data) -> (text: String, locale: String?)? {
        guard let root = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let attributed = root["attributedString"] as? [String: Any],
              let runs = attributed["runs"] as? [Any]
        else { return nil }
        let text = runs.compactMap { $0 as? String }.joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let locale = (root["locale"] as? [String: Any])?["identifier"] as? String
        return (text, locale)
    }

    // MARK: - Handlers

    private static func list(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        let limit = Int(MessagesService.boundedLimit(args, key: "limit", default: 50))
        var since = -Double.greatestFiniteMagnitude
        if let raw = args?["since"]?.stringValue, !raw.isEmpty {
            guard let date = MessagesService.parseSince(raw) else {
                return errorResult("since \"\(raw)\" is not an ISO 8601 date (2026-03-15 or 2026-03-15T09:00:00Z)")
            }
            since = date.timeIntervalSince1970 - appleEpochOffset
        }
        let query = args?["query"]?.stringValue ?? ""
        let folder = args?["folder"]?.stringValue ?? ""

        guard let db = openDB() else { return errorResult(openFailure) }
        defer { sqlite3_close(db) }
        let rows: [Recording]
        switch recordings(db: db, since: since, id: nil) {
        case .failure(let failure): return errorResult(failure.message)
        case .success(let all): rows = all
        }

        var out: [[String: Any]] = []
        for row in rows {
            if out.count >= limit { break }
            if !query.isEmpty, !row.title.localizedCaseInsensitiveContains(query) { continue }
            if !folder.isEmpty, row.folder?.caseInsensitiveCompare(folder) != .orderedSame { continue }
            out.append([
                "recording_id": Int(row.id),
                "title": row.title,
                "date": iso8601.string(from: Date(timeIntervalSince1970: row.date + appleEpochOffset)),
                "duration_seconds": row.duration,
                "folder": row.folder.map { $0 as Any } ?? NSNull()
            ])
        }
        return jsonResult(["recordings": out])
    }

    private static func getTranscript(_ ctx: MCPCallContext) -> MCPCallResult {
        let row: Recording
        switch recording(ctx.arguments) {
        case .failure(let failure): return errorResult(failure.message)
        case .success(let found): row = found
        }
        let data: Data
        switch audioData(row) {
        case .failure(let failure): return errorResult(failure.message)
        case .success(let bytes): data = bytes
        }
        guard let payload = tsrpPayload(in: data) else {
            return jsonResult([
                "recording_id": Int(row.id), "transcript": NSNull(),
                "note": "this recording has no embedded transcript"
            ])
        }
        guard let transcript = transcript(fromTsrp: payload) else {
            return jsonResult([
                "recording_id": Int(row.id), "transcript": NSNull(),
                "note": "embedded transcript could not be read"
            ])
        }
        return jsonResult([
            "recording_id": Int(row.id),
            "transcript": [
                "text": transcript.text,
                "locale": transcript.locale.map { $0 as Any } ?? NSNull()
            ] as [String: Any]
        ])
    }

    /// `destination` is required and the tool has no other use, so it is named
    /// in `file_dirs`'s `applies_to` -- the `messages_save_attachment` shape.
    private static func export(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        guard let destinationArg = args?["destination"]?.stringValue, !destinationArg.isEmpty else {
            return errorResult("destination is required")
        }
        let destination: String
        switch HostFileScope.resolve(
            destinationArg, scope: ResourceScope.parse(ctx.meta), use: .write, what: "voice memo"
        ) {
        case .use(let resolved): destination = resolved
        case .refuse(let message): return scopeViolationResult(message)
        case .error(let message): return errorResult(message)
        }
        guard destination.hasPrefix("/") else {
            return errorResult("destination must be an absolute path")
        }
        // Resolved through symlinks, so neither the path nor a link at it can
        // land on the database, its -wal/-shm, or a recording. The `.atomic`
        // write below renames over `destination`, replacing a link there
        // rather than writing through it.
        if insideStore(destination) {
            return errorResult("destination \"\(destinationArg)\" is inside the Voice Memos store; voicememos_export never writes there")
        }

        let row: Recording
        switch recording(args) {
        case .failure(let failure): return errorResult(failure.message)
        case .success(let found): row = found
        }
        let data: Data
        switch audioData(row) {
        case .failure(let failure): return errorResult(failure.message)
        case .success(let bytes): data = bytes
        }
        do {
            try data.write(to: URL(fileURLWithPath: destination), options: .atomic)
        } catch {
            return errorResult("failed to write \(destination): \(error.localizedDescription)")
        }
        return jsonResult([
            "recording_id": Int(row.id),
            "bytes_saved": data.count,
            "destination": destination
        ])
    }

    // MARK: - Registration

    static func register(_ registry: ToolRegistry) {
        let cat = "Voice Memos"

        registry.register(
            MCPTool(
                name: "voicememos_list",
                description: "List Voice Memos recordings, newest first. Requires Full Disk Access (reads "
                    + "Voice Memos' local database). Each entry has recording_id, title, date, "
                    + "duration_seconds and folder (null when in no folder). Recently deleted recordings "
                    + "are left out.",
                inputSchema: schema(
                    properties: [
                        "query": stringProp("Text matched case-insensitively against the title"),
                        "folder": stringProp("Only recordings in this folder (name, case-insensitive)"),
                        "since": stringProp("Only recordings from this ISO 8601 date, with or without a time (2026-03-15 or 2026-03-15T09:00:00Z)"),
                        "limit": intProp("Maximum number of recordings to return (default 50)")
                    ]
                ),
                annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
            ),
            category: cat,
            handler: list
        )

        registry.register(
            MCPTool(
                name: "voicememos_get_transcript",
                description: "Get the transcript Apple embedded in a Voice Memos recording, as plain text "
                    + "with its locale. transcript is null, with a note, when the recording carries none.",
                inputSchema: schema(
                    properties: [
                        "recording_id": intProp("recording_id from voicememos_list")
                    ],
                    required: ["recording_id"]
                ),
                annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
            ),
            category: cat,
            handler: getTranscript
        )

        // Not open world: a file on this Mac copied to another file on this Mac.
        registry.register(
            MCPTool(
                name: "voicememos_export",
                description: "Copy a Voice Memos recording's .m4a audio to disk, by the recording_id "
                    + "voicememos_list reported. Writes one file at destination, replacing any file "
                    + "already there. Refuses a destination inside the Voice Memos store.",
                inputSchema: schema(
                    properties: [
                        "recording_id": intProp("recording_id from voicememos_list"),
                        "destination": stringProp("Absolute path of the file to write, including its filename (not a directory). The parent directory must exist. Under a resource scope, must fall inside the client's file_dirs")
                    ],
                    required: ["recording_id", "destination"]
                ),
                annotations: MCPAnnotations(readOnlyHint: false, openWorldHint: false)
            ),
            category: cat,
            handler: export
        )
    }
}
