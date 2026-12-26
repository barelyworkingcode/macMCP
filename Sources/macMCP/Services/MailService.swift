import Foundation

/// The wall-clock budget one `tools/call` gets, plus the facts about the
/// environment that hold for the whole of it.
///
/// **Why a call needs one.** Until this existed the only deadline in the
/// service was on a single `osascript` spawn, and spawns compose. A scan runs
/// one per account, `mail_search` runs two of those passes and then a body
/// pass, and every one of them was handed the full 120s independently. Read
/// off the code, the worst cases were `mail_get_emails` 406s at two accounts
/// and 1398s at ten, `mail_get_email` 421s, `mail_move` 372s,
/// `mail_create_draft` 308s, and `mail_search` with `search_body` about 1408s
/// — 23.5 minutes. `main.swift` is a single synchronous `readLine()` loop, so
/// nothing else is served for the duration: a client that gave up long ago
/// leaves the server grinding with every other tool queued behind it.
///
/// So the budget belongs to the **call**. Every `runJXAData` beneath a handler
/// is given `min(remaining, its own per-script ceiling)`, and running out
/// degrades the way a scan already degrades — the accounts that were read come
/// back, the rest are named as unread and `scan_complete` goes false — rather
/// than turning into an error that throws away work already done.
///
/// **And why it is caller-visible.** Every default here was measured on a quiet
/// machine, and Mail's Apple Event throughput is not isolated: the same script
/// took 2.16s alone and 17.58s while another client was driving Mail, an 8.1x
/// swing. A budget tuned on the quiet number fires on healthy calls under load,
/// which is why the defaults carry a contention allowance and why
/// `timeout_seconds` exists on every mail tool for the caller who knows their
/// machine is the slow case.
final class MailCall {
    /// The smallest slice worth spawning a process for.
    ///
    /// A spawn costs ~150ms before the script runs at all, and the cheapest
    /// real Mail script there is — `mail.accounts()` — measured ~0.3s, which
    /// the 8.1x contention swing takes to ~2.4s. Below this a spawn is more
    /// likely to be killed than answered, and killing it costs the 2s SIGKILL
    /// backstop on top. So a step that cannot be given this much is not started;
    /// it is reported as unread instead, which is an answer.
    static let minimumSlice: TimeInterval = 2

    /// How long the **first** spawn of a call gets when macOS has already said
    /// the automation grant is not simply in place.
    ///
    /// The probe is taken before anything runs, so a `.pendingConsent`,
    /// `.checkBlocked` or `.denied` answer is known in advance — but it is a
    /// prediction, and the thing it predicts (that no Apple Event will get
    /// through) is exactly the thing a spawn settles for certain. So the spawn
    /// still happens: it either succeeds, which means the prediction was stale
    /// and nothing was lost, or it establishes the diagnosis in about the time
    /// a person who is looking at the consent prompt takes to click Allow.
    /// Twenty seconds is that long. What must not happen is paying it again per
    /// account — see `refusal`.
    static let automationDoubtWindow: TimeInterval = 20

    /// Bounds on a caller-supplied `timeout_seconds`.
    ///
    /// The floor is one `minimumSlice` plus the SIGKILL backstop and a spawn:
    /// anything less cannot complete a single step, so accepting it would be
    /// accepting a request to fail. The ceiling is deliberately well under the
    /// worst cases this type was written to remove — a caller who genuinely
    /// wants a 200-body search can ask for ten minutes, and asking is the
    /// point: it is then a decision rather than an accident of how many
    /// accounts are configured.
    static let minCallerBudget: TimeInterval = 5
    static let maxCallerBudget: TimeInterval = 600

    /// The budget this call was given, in seconds. Kept for the wording: a
    /// caller told "the budget ran out" needs to know what it was.
    let budget: TimeInterval
    let deadline: Date

    private let probe: () -> AutomationStatus
    private var takenAutomation: AutomationStatus?

    /// A reason, established by a spawn that already ran, why no further Apple
    /// Event in this call can succeed.
    ///
    /// Latched rather than re-derived because the thing it describes is a
    /// property of the process and the moment, not of the script: once one
    /// spawn has demonstrated that consent is outstanding or the grant is
    /// refused, running the next account's script cannot do anything except
    /// spend its slice finding out the same thing. A full-scope `mail_search`
    /// is seven or more spawns, and without this it paid the wait on every one
    /// of them before telling the caller to go and approve a prompt.
    private(set) var refusal: String?

    /// The resource scope the caller's `_meta` carried, parsed once for the
    /// whole call. `.none` -- no scope in play -- for every call built
    /// without one, which is every call in the suite today and every call
    /// macMCP has ever served in production: nothing yet injects `_meta`
    /// resource-scope fields. Nothing in this file reads it yet; it rides
    /// here because `MailCall` is already the per-call state threaded to
    /// every enforcement seam (`resolveTargets`, `fmInScope`,
    /// `mailboxInAccountJXA`, `senderJXA`, ...), so a following change that
    /// enforces it needs no new plumbing to reach it from a handler.
    let scope: MailScope

    init(
        budget: TimeInterval,
        probe: @escaping () -> AutomationStatus = {
            PermissionsService.automationStatus(bundleID: MailService.mailBundleID)
        },
        scope: MailScope = .none
    ) {
        self.budget = budget
        self.deadline = Date().addingTimeInterval(budget)
        self.probe = probe
        self.scope = scope
    }

    /// Builds the budget for one call, honouring `timeout_seconds` when the
    /// caller set it, and parses `meta` (a `tools/call` request's `_meta`,
    /// via `MCPCallContext.meta`) into the scope this call carries.
    /// `meta: nil` is the default so every existing call site -- and every
    /// test building a `MailCall` or calling `forArguments` directly --
    /// keeps compiling and behaving exactly as before.
    static func forArguments(_ args: JSONObject?, default fallback: TimeInterval, meta: JSONObject? = nil) -> MailCall {
        let scope = MailScope.parse(meta)
        guard let asked = args?["timeout_seconds"]?.intValue else { return MailCall(budget: fallback, scope: scope) }
        return MailCall(budget: min(max(TimeInterval(asked), minCallerBudget), maxCallerBudget), scope: scope)
    }

    /// The automation grant, read at most once for the whole call.
    ///
    /// It used to be read once per spawn. That is a process-wide fact, not a
    /// per-spawn one, and reading it is not always free: the check blocks while
    /// a consent prompt is on screen (12s in one measurement, 73s in another),
    /// so it is bounded at 2s — and a seven-spawn search paid that bound seven
    /// times over.
    func automation() -> AutomationStatus {
        if let takenAutomation { return takenAutomation }
        let status = probe()
        takenAutomation = status
        return status
    }

    /// Seconds left, floored at zero.
    var remaining: TimeInterval { max(0, deadline.timeIntervalSinceNow) }

    /// Whether there is any point starting another step.
    var isExhausted: Bool { refusal != nil || remaining < MailCall.minimumSlice }

    /// What one script may have of the budget, given its own ceiling.
    func slice(_ ceiling: TimeInterval) -> TimeInterval { min(ceiling, remaining) }

    func latch(_ message: String) { if refusal == nil { refusal = message } }

    /// Why a step was not run. `refusal` first: a call that stopped because
    /// Mail could not be reached should not report it as slowness.
    func skipReason(scopable: Bool) -> String {
        if let refusal { return refusal }
        var message = "the call\u{2019}s \(Int(budget))s time budget ran out before this could be read"
        message += scopable
            ? ". Narrow the scope (a specific account or mailbox, or a smaller limit), or pass a larger timeout_seconds (max \(Int(MailCall.maxCallerBudget)))."
            : ". Pass a larger timeout_seconds (max \(Int(MailCall.maxCallerBudget))) and try again."
        return message
    }
}

enum MailService {
    /// Wall-clock ceiling for a single osascript invocation. Mail can wedge for
    /// minutes on an expensive Apple Event, and an unbounded wait would hang the
    /// whole server, so every run gets a deadline and a SIGKILL backstop.
    ///
    /// Not private: it is a default argument of `runJXAData`, which the tests
    /// drive directly.
    static let defaultTimeout: TimeInterval = 120

    /// The bundle every mail_* tool sends Apple Events to. Not private, for the
    /// same reason as above.
    static let mailBundleID = "com.apple.mail"

    /// How long each tool's whole call may take, before the caller overrides it
    /// with `timeout_seconds`.
    ///
    /// **How these numbers were arrived at.** Each is the tool's measured
    /// steady-state worst case on the fixture, multiplied by a contention
    /// allowance of 8 (Mail served the same script in 2.16s alone and 17.58s
    /// while another client was driving it — an 8.1x swing, which is the reason
    /// a budget sized on the quiet number would fire on healthy calls), then
    /// rounded up. Nothing here is above 300s: `main.swift` serves one request
    /// at a time, so a call that runs longer than a few minutes has stopped
    /// being useful to anyone by the time it answers, and a caller who really
    /// does want a 200-body search can say so with `timeout_seconds`.
    ///
    /// They replace no bound at all. What each of these tools could take before,
    /// read off the per-spawn deadlines that compose beneath them, was
    /// `mail_get_emails` 406s at two accounts and 1398s at ten, `mail_get_email`
    /// 421s, `mail_move` 372s, `mail_create_draft` 308s, and `mail_search` with
    /// `search_body` about 1408s.
    ///
    /// Not private: the schema text quotes them, and a test pins that the two
    /// agree.
    enum Budget {
        /// One `mail.accounts()` call, measured at ~0.3s.
        static let listAccounts: TimeInterval = 45
        /// One bulk mailbox build per account; ~0.5s for the fixture's 33.
        static let listMailboxes: TimeInterval = 60
        /// A full-scope scan of both accounts and every mailbox measured 4.2s.
        static let getEmails: TimeInterval = 120
        /// A metadata read plus a full source fetch. The fetch is the long pole:
        /// a message still arriving spends up to 10s of `delay()` and 21
        /// `source()` reads waiting for the rest of it, ~33s on a 70 MB message.
        static let getEmail: TimeInterval = 300
        /// Two metadata passes plus a capped body pass. `mailbox: "all"` with
        /// `search_body: 5` measured 9.0s; the default `body_scan_limit` of 25
        /// is ~39s at Mail's ~1.2s per body.
        static let search: TimeInterval = 300
        /// Compose, guard, send, close and sweep: ~4s.
        static let send: TimeInterval = 120
        /// The same, plus a 1.5s wait for the account to file the draft, the
        /// find-back, and a source fetch for `body_check`.
        static let createDraft: TimeInterval = 180
        /// A source fetch, and the completion wait inside it, on a message that
        /// can be tens of megabytes.
        static let getSource: TimeInterval = 300
        static let saveAttachment: TimeInterval = 300
        /// Resolving a destination is dozens of Apple Events and the read-back
        /// is up to 12 attempts over the destination's id column: ~10s on a
        /// 12,000-message INBOX.
        static let move: TimeInterval = 120
        /// A find plus a resolve-and-verify against one fixed destination
        /// (no target_mailbox/target_account resolution ambiguity to search
        /// through), so this is cheaper than a general move: ~90% of `move`.
        static let moveToJunk: TimeInterval = 100
        /// One find and one property write: ~1s.
        static let markRead: TimeInterval = 60
        /// Deletes rows from macMCP's own local SQLite cache and sends no
        /// Apple Event at all. Documented anyway, per `timeoutProp`'s own
        /// rationale for uniformity: every mail_* tool takes this argument,
        /// so a caller does not have to know in advance which ones need it.
        static let scanCache: TimeInterval = 30
    }

    /// The `timeout_seconds` argument, worded with this tool's own default.
    ///
    /// Every mail tool takes it, and uniformly rather than only on the tools
    /// whose scope varies most, because which tool is the slow one depends on
    /// the machine rather than on the schema: the 8.1x contention swing applies
    /// to `mail_mark_read` exactly as it does to a full-scope search.
    /// `mutating` changes what running out is promised to mean. A read that
    /// runs out returns what it read; a tool that changes something cannot
    /// promise that, because the budget can fire after Mail has already acted
    /// and before the result comes back. Saying so is the difference between a
    /// caller retrying safely and a caller sending twice.
    static func timeoutProp(_ fallback: TimeInterval, mutating: Bool = false) -> JSONValue {
        let outcome = mutating
            ? "Running out is reported as an error, and because it can fire after Mail has already acted, check the mailbox before retrying rather than assuming nothing happened."
            : "Running out is not an error: whatever was read is returned, and the coverage fields say what was not."
        return intProp("Wall-clock budget in seconds for this whole call, shared by every step it takes (default: \(Int(fallback)), minimum \(Int(MailCall.minCallerBudget)), maximum \(Int(MailCall.maxCallerBudget))). \(outcome) Raise it when Mail is busy — another client driving Mail has been measured to slow the same request by 8x")
    }

    /// The one sentence for a refused Apple Events grant.
    ///
    /// Shared by the two places that can establish it, which is the whole
    /// point of its being a function. The wording used to live only inside
    /// `jxaTimeoutMessage`'s `.denied` branch, and that branch is reached only
    /// when a script blows its deadline -- which a denial does not produce. A
    /// denied grant makes `osascript` exit immediately with -1743, so the
    /// carefully worded advice could never fire, and what the caller actually
    /// got was the raw `execution error: Not authorized to send Apple events to
    /// Mail. (-1743)`.
    static func automationDeniedMessage() -> String {
        "Mail was never asked: permission to send Apple Events to Mail is denied, so the request could not leave this process. Re-grant it in System Settings > Privacy & Security > Automation — in Relay, Settings > MCP Servers > macMCP > Reset Permissions — then try again."
    }

    /// Builds the error returned when a script blows its deadline.
    ///
    /// Every overrun used to be attributed to Mail being slow and answered with
    /// the same "narrow the scope" advice. Two things were wrong with that. A
    /// blocked-on-consent `osascript` looks identical to a wedged Apple Event
    /// from the outside, and the one action that fixes it -- answer the prompt
    /// -- went unmentioned. And the advice is not expressible in every tool's
    /// schema: `mail_list_accounts` takes no arguments at all, so a caller
    /// following it has nothing to change and will retry forever.
    ///
    /// So the automation grant is checked before blaming Mail, and the scope
    /// advice is only offered to tools that actually have scope. Whatever
    /// `osascript` wrote to stderr is kept either way -- it is the only other
    /// evidence there is, and the timeout path used to discard it.
    ///
    /// The `.pendingConsent` wording says "if it is still there" rather than
    /// asserting the prompt is unanswered. This message is now reached after a
    /// short window (`MailCall.automationDoubtWindow`) rather than after two
    /// minutes, so the case where somebody clicked Allow at second 19 and the
    /// script then needed longer than the window is a real one -- and telling
    /// them to approve a prompt they just approved would be a confidently wrong
    /// answer of exactly the kind this service exists not to give. Trying again
    /// is the right advice in both readings.
    static func jxaTimeoutMessage(
        timeout: TimeInterval,
        automation: AutomationStatus,
        scopable: Bool,
        stderr: String
    ) -> String {
        let seconds = Int(timeout)
        var message: String
        switch automation {
        case .pendingConsent:
            message = "Mail was never asked, or has not answered yet: when this call started macOS was still waiting for permission to send Apple Events to Mail, and the request sat behind that prompt until it was cancelled after \(seconds)s. Approve the prompt on screen if it is still there, or grant automation of Mail in System Settings > Privacy & Security > Automation, then try again."
        case .denied:
            message = automationDeniedMessage()
        case .checkBlocked:
            message = "Mail did not respond within \(seconds)s, and macOS would not say whether this process may control Mail either — that check only blocks while a consent prompt is waiting to be answered. Look for a permission prompt on screen and approve it; if there is none, grant automation of Mail in System Settings > Privacy & Security > Automation. Then try again."
        case .targetNotRunning:
            message = "Mail did not respond within \(seconds)s and is not running, so the request was most likely waiting for it to launch, or for permission to control it. Start Mail, approve any permission prompt on screen, then try again."
        case .granted, .unknown:
            message = "Mail did not respond within \(seconds)s — the request was cancelled."
            message += scopable
                ? " Narrow the scope (a specific account or mailbox, or a smaller limit) and try again."
                : " This tool takes no scope arguments, so there is nothing to narrow: check that Mail is running and responsive, then try again."
        }
        if !stderr.isEmpty {
            message += " osascript wrote: \(stderr)"
        }
        return message
    }

    /// Whether a pre-run automation answer is grounds for cutting the first
    /// spawn short and for latching a refusal if it fails.
    ///
    /// `.targetNotRunning` is deliberately not in the list: it is not a
    /// permission problem, sending the event is what launches Mail, and a cold
    /// launch can legitimately outlast the window.
    static func automationIsInDoubt(_ status: AutomationStatus) -> Bool {
        switch status {
        case .pendingConsent, .checkBlocked, .denied: return true
        case .granted, .targetNotRunning, .unknown: return false
        }
    }

    /// Reads osascript's stderr, which is not guaranteed to be UTF-8.
    ///
    /// It used to be `try? String(contentsOf:encoding:.utf8)`, so a byte
    /// sequence that is not valid UTF-8 -- a mailbox or account name echoed
    /// back through a locale that is not this process's, say -- collapsed the
    /// whole of stderr to `""`. That costs more than the text: `osaStatus("")`
    /// is nil, so `scriptErrorMessage` declines, the -1712 and -1728 branches
    /// are never taken, and the caller is handed "osascript exited with status
    /// 1" with the OSStatus this file's own comments call "the evidence"
    /// thrown away. Latin-1 cannot fail, so falling back to it keeps every byte
    /// -- mojibake in the prose is worth incomparably more than a lost error
    /// code -- exactly as `MIME.decodeString` already does for message bytes.
    ///
    /// Not private: this is a decode with a fallback, and the fallback is the
    /// part that only fires on input a test has to construct.
    static func decodeStderr(_ data: Data) -> String {
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Removes the script's own path from the front of an osascript error.
    ///
    /// The script is handed to osascript as a **file** rather than as an `-e`
    /// argument (see `runJXAData`), and osascript prefixes the error line with
    /// the path it read:
    ///
    ///     /var/.../macmcp-jxa-<uuid>.js: execution error: Error: Error: … (-2700)
    ///
    /// `scriptErrorMessage` requires the text to *begin* with `execution
    /// error: `, so leaving the prefix in place would silently stop every
    /// thrown sentence from being unwrapped -- the whole of #10's fix, undone
    /// by a change of argument style. Stripping is exact rather than
    /// pattern-based: the path is a fresh UUID under the temp directory, so
    /// nothing a caller can pass in is able to impersonate it.
    ///
    /// Not private: this is the seam where a switch of argument style meets a
    /// message-unwrapping rule, and the two only interact on stderr.
    static func stripScriptPath(_ stderr: String, scriptPath: String) -> String {
        guard !scriptPath.isEmpty else { return stderr }
        return stderr.replacingOccurrences(of: scriptPath + ": ", with: "")
    }

    /// How much of the clock one `osascript` spawn may have.
    ///
    /// The whole of the deadline layer is which of three bounds wins, so it is
    /// worth being able to ask that without spawning anything:
    ///
    /// * **the script's own ceiling** -- what this particular piece of work is
    ///   worth waiting for, which is what the service had and all it had;
    /// * **what is left of the call's budget**, which is the bound that was
    ///   missing. Per-spawn deadlines compose: one per account, twice over for
    ///   a body search, each given the full 120s independently, which is how
    ///   `mail_search` reached a 23.5-minute worst case on a server that
    ///   answers one request at a time;
    /// * **the doubt window**, when macOS has already said the automation grant
    ///   is not simply in place. A spawn is still worth making -- it settles
    ///   for certain what the probe only predicts -- but it is worth about as
    ///   long as somebody looking at a consent prompt takes to click Allow,
    ///   not two minutes.
    ///
    /// `nil` for `callRemaining` means the run is not part of a larger call,
    /// which is what a test or a helper outside a handler gets.
    static func spawnAllowance(
        scriptCeiling: TimeInterval,
        callRemaining: TimeInterval?,
        automationInDoubt: Bool
    ) -> TimeInterval {
        var allowance = scriptCeiling
        if let callRemaining { allowance = min(allowance, callRemaining) }
        if automationInDoubt { allowance = min(allowance, MailCall.automationDoubtWindow) }
        return allowance
    }

    /// Waits for `process`, or gives up at `deadline`. Returns true if it is
    /// still running.
    ///
    /// Polls, because the alternative -- `waitUntilExit()` on another thread,
    /// or a termination handler -- means blocking this one on a semaphore while
    /// `NSApplication`'s main RunLoop is what delivers half the completions in
    /// this process. But it polls on a curve rather than in flat 50ms ticks:
    /// a flat tick added up to 50ms of pure sleep to *every* spawn, and a scan
    /// spawns one process per account per pass. Starting at a millisecond costs
    /// a fast script almost nothing, and backing off keeps a two-minute wait
    /// from being two million wakeups.
    private static func wait(for process: Process, until deadline: Date) -> Bool {
        var interval = firstPollInterval
        while process.isRunning {
            let left = deadline.timeIntervalSinceNow
            if left <= 0 { break }
            Thread.sleep(forTimeInterval: min(interval, left))
            interval = nextPollInterval(after: interval)
        }
        return process.isRunning
    }

    /// The poll curve, as data rather than as a loop, so the property that
    /// matters -- that a script finishing quickly is not held for a fixed
    /// quantum -- can be asserted without spawning anything and without
    /// measuring a machine that may be busy. Deliberately not `private`:
    /// `MailScriptPlumbingTests` reads both.
    static let firstPollInterval = 0.001
    static let maxPollInterval = 0.05

    static func nextPollInterval(after interval: TimeInterval) -> TimeInterval {
        min(interval * 1.5, maxPollInterval)
    }

    /// How long the curve sleeps before it has waited `elapsed` -- i.e. the tax
    /// a script that finishes at `elapsed` actually pays.
    static func pollOvershoot(finishingAfter elapsed: TimeInterval) -> TimeInterval {
        var waited = 0.0
        var interval = firstPollInterval
        while waited < elapsed {
            waited += interval
            interval = nextPollInterval(after: interval)
        }
        return waited - elapsed
    }

    /// Runs a JXA script under a hard deadline, returning trimmed stdout.
    ///
    /// `scopable` says whether the calling tool has an argument the caller could
    /// narrow — an account, a mailbox, a limit. It is only used to decide what
    /// to suggest on a timeout, and it is false for the tools whose schemas
    /// offer nothing to narrow.
    private static func runJXA(
        _ script: String,
        retries: Int = 2,
        timeout: TimeInterval = defaultTimeout,
        scopable: Bool = true,
        call: MailCall? = nil
    ) -> (output: String, error: String?) {
        let (data, error) = runJXAData(script, retries: retries, timeout: timeout, scopable: scopable, call: call)
        let output = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (output, error)
    }

    /// Runs a JXA script under a hard deadline, returning stdout as raw bytes.
    ///
    /// Message sources run to megabytes and are handed straight to the MIME
    /// reader, so they must not be round-tripped through a trimmed `String`.
    ///
    /// **stdout, stderr and the script itself all go through temp files.**
    /// Output does because a scan of a large mailbox easily exceeds the 64 KB
    /// pipe buffer, and reading a pipe only after `waitUntilExit()` deadlocks
    /// once the child fills it. The *script* does for the mirror-image reason:
    /// it used to be an `-e` argument, which puts it under `ARG_MAX`, and
    /// `escapeJSString` renders every non-ASCII UTF-16 unit as six ASCII bytes
    /// -- so the ceiling was about 1 MB of ASCII but only ~175 KB of Hebrew.
    /// A `mail_create_draft` with 300,000 em dashes came back as "failed to run
    /// osascript: The operation couldn't be completed. Argument list too long",
    /// which names an implementation detail rather than the body, and no schema
    /// documented a limit. A file has no such ceiling: the same script as a
    /// 1.8 MB file runs in 40ms. The one thing it changes is that osascript
    /// prefixes its error line with the file's path, which `stripScriptPath`
    /// undoes before anything reads it.
    ///
    /// `call` is the whole call's budget and its memo of the automation grant.
    /// Passing nil means "this run is the whole call", which is what the tests
    /// do and what a helper called outside a handler gets.
    ///
    /// `automationProbe` exists for the tests. When the automation grant is
    /// taken is the property that keeps a consent-blocked run from hanging, and
    /// it is not observable from the outside: a test has to be able to see the
    /// probe fire and to see what the script had done by then.
    static func runJXAData(
        _ script: String,
        retries: Int = 2,
        timeout: TimeInterval = defaultTimeout,
        scopable: Bool = true,
        call: MailCall? = nil,
        automationProbe: (() -> AutomationStatus)? = nil
    ) -> (output: Data, error: String?) {
        // Something earlier in this call already established that no Apple
        // Event can get through. Spawning again cannot learn anything new; it
        // can only spend the rest of the budget re-learning it.
        if let refusal = call?.refusal { return (Data(), refusal) }

        // Ask TCC where the automation grant stands *before* running anything.
        // Asking afterwards, on the error path, is too late: while a consent
        // prompt is on screen the check itself blocks -- 12s in one measurement,
        // and still blocked 20s after the script that raised the prompt had been
        // killed -- so the answer has to be taken while nothing is waiting on
        // the user. It costs about 10ms then, against a spawn that costs an
        // order of magnitude more, and it is the difference between reporting
        // "Mail was slow" and reporting the thing that is actually wrong.
        //
        // It is read once per *call*, not once per spawn: it describes this
        // process, which does not change between two accounts of the same scan,
        // and its 2s bound was being paid seven times over by a full-scope
        // search.
        let automation: AutomationStatus
        if let automationProbe {
            automation = automationProbe()
        } else if let call {
            automation = call.automation()
        } else {
            automation = PermissionsService.automationStatus(bundleID: mailBundleID)
        }
        let inDoubt = automationIsInDoubt(automation)

        for attempt in 0...retries {
            if let call, call.isExhausted { return (Data(), call.skipReason(scopable: scopable)) }
            let effective = spawnAllowance(
                scriptCeiling: timeout,
                callRemaining: call?.remaining,
                automationInDoubt: inDoubt
            )

            let tmpDir = FileManager.default.temporaryDirectory
            let stem = "macmcp-jxa-\(UUID().uuidString)"
            let scriptURL = tmpDir.appendingPathComponent(stem + ".js")
            let outURL = tmpDir.appendingPathComponent(stem + ".out")
            let errURL = tmpDir.appendingPathComponent(stem + ".err")
            defer {
                try? FileManager.default.removeItem(at: scriptURL)
                try? FileManager.default.removeItem(at: outURL)
                try? FileManager.default.removeItem(at: errURL)
            }

            // `escapeJSString` has already reduced the script to printable
            // ASCII, so what encoding this is written in cannot matter -- but
            // it is written as UTF-8 explicitly rather than left to a default,
            // for the same reason the escaping exists.
            do {
                try Data(script.utf8).write(to: scriptURL, options: .atomic)
            } catch {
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

            do {
                try process.run()
            } catch {
                try? outHandle.close()
                try? errHandle.close()
                return (Data(), "failed to run osascript: \(error.localizedDescription)")
            }

            let timedOut = wait(for: process, until: Date().addingTimeInterval(effective))
            if timedOut {
                process.terminate()
                if wait(for: process, until: Date().addingTimeInterval(2)) {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            process.waitUntilExit()
            try? outHandle.close()
            try? errHandle.close()

            let output = (try? Data(contentsOf: outURL)) ?? Data()
            let errOutput = stripScriptPath(
                decodeStderr((try? Data(contentsOf: errURL)) ?? Data()),
                scriptPath: scriptURL.path
            )

            if timedOut {
                let message = jxaTimeoutMessage(
                    timeout: effective,
                    automation: automation,
                    scopable: scopable,
                    stderr: errOutput
                )
                // A spawn has now demonstrated what the probe predicted. Every
                // other script in this call would demonstrate it again, one
                // slice at a time, so the rest of the call is refused with this
                // sentence instead of spending the budget on it.
                if inDoubt { call?.latch(message) }
                return (Data(), message)
            }

            if process.terminationStatus != 0 {
                // Which failure this was is decided by the OSStatus osascript
                // appends, read at the position osascript writes it. Testing
                // the whole of stderr for "-1712" let any string a caller
                // controls impersonate one: a mailbox named `Q (-1712) box`
                // came back as "Mail timed out evaluating the request (-1712)"
                // while the script had thrown `no mailbox named "Q (-1712) box"`
                // -- a -2700 reported as a -1712, with the sentence that said
                // what was wrong thrown away.
                let code = osaStatus(errOutput)?.code

                // -1743 is TCC refusing the Apple Event outright, which is what
                // a denied automation grant looks like from here: osascript
                // exits at once rather than timing out. It used to fall through
                // to the raw-stderr return, so `Not authorized to send Apple
                // events to Mail. (-1743)` reached the caller verbatim while
                // the sentence written for exactly this case sat in a branch
                // only a timeout could reach.
                if code == -1743 {
                    let message = automationDeniedMessage()
                    call?.latch(message)
                    return (Data(), message)
                }

                // -1712 is an Apple Event timeout inside Mail itself. Retrying
                // just spends the same wait again, so surface it instead.
                if code == -1712 {
                    return (Data(), "Mail timed out evaluating the request (-1712). Narrow the scope and try again.")
                }
                if attempt < retries && code == -1728 {
                    Thread.sleep(forTimeInterval: 0.5)
                    continue
                }
                // A script that threw is reporting something the caller can act
                // on, in a sentence the script chose. Hand back that sentence
                // rather than osascript's wrapper around it.
                if let thrown = scriptErrorMessage(errOutput) { return (output, thrown) }
                return (output, errOutput.isEmpty ? "osascript exited with status \(process.terminationStatus)" : errOutput)
            }
            return (output, nil)
        }
        return (Data(), "max retries exceeded")
    }

    /// How a handler script's stdout was understood.
    enum ScriptPayload: Equatable {
        /// A JSON object the handler can read fields out of.
        case object([String: Any])
        /// The script reported a failure. The associated value is the message,
        /// already unwrapped, so it reads like every other mail tool's error
        /// rather than like a JSON blob.
        case failure(String)
        /// Not JSON at all -- a bare string result such as `'done'`.
        case text(String)

        static func == (lhs: ScriptPayload, rhs: ScriptPayload) -> Bool {
            switch (lhs, rhs) {
            case let (.failure(a), .failure(b)): return a == b
            case let (.text(a), .text(b)): return a == b
            case let (.object(a), .object(b)):
                return NSDictionary(dictionary: a).isEqual(to: b)
            default: return false
            }
        }
    }

    /// Classifies a handler script's stdout.
    ///
    /// mail_mark_read and mail_move used to detect a failure with
    /// `output.contains("\"error\"")` and then hand the whole JSON string to the
    /// caller, so a missing message came back as `{"error":"message not found
    /// with id: 99999999"}` while every sibling returned the sentence on its
    /// own. The substring test was also a content check rather than a structural
    /// one: a successful result that happened to contain the characters `"error"`
    /// anywhere -- in a mailbox name, say -- would have been reported as a
    /// failure. Both go away by parsing the thing and reading the field.
    static func scriptPayload(_ output: String) -> ScriptPayload {
        guard let data = output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .text(output)
        }
        if let message = object["error"] as? String { return .failure(message) }
        return .object(object)
    }

    /// Recovers the sentence a script threw from what osascript wrote to stderr,
    /// or nil when stderr is not a thrown script error.
    ///
    /// A generated script has two ways to report a failure. Returning
    /// `{error: '...'}` goes through `scriptPayload` and reaches the caller as
    /// prose. Throwing does not: osascript exits non-zero, and the message came
    /// back wrapped in its own error text --
    ///
    ///     execution error: Error: account "Alice" has no mailbox named "Receipts" (-2700)
    ///
    /// -- doubled `Error:` and an OSStatus included. That is the shape #10 was
    /// filed about, and it survived in every path that refuses by throwing:
    /// `mail_move`'s missing destination mailbox (added by the fix for #4), and
    /// `account not found` from `mail_move`, `mail_mark_read`, `mail_get_email`
    /// and `mail_get_source`. Unwrapping here rather than in each script fixes
    /// the ones that exist and the ones written later, and leaves the scripts
    /// free to throw, which is the natural thing to do from inside an IIFE.
    ///
    /// Only `-2700` is unwrapped: that is the code osascript uses for "the
    /// script threw", so the text after it is the script's own. Every other
    /// code -- `-1712` from Mail, `-1728` for an unresolvable reference, a
    /// syntax error's `0:7: syntax error:` -- is macMCP's problem or Mail's,
    /// and the raw text with its number is the evidence for whoever debugs it.
    ///
    /// The `Error:` that osascript prefixes is always dropped. A second one,
    /// which is the JavaScript `Error` class naming itself, is dropped too;
    /// `TypeError:` and friends are kept, because a thrown `TypeError` is a bug
    /// in the script rather than a message for the caller and the class name is
    /// the useful part of it.
    static func scriptErrorMessage(_ stderr: String) -> String? {
        let prefix = "execution error: "
        guard let status = osaStatus(stderr), status.code == -2700,
              status.text.hasPrefix(prefix) else { return nil }
        var message = String(status.text.dropFirst(prefix.count))
        guard message.hasPrefix("Error: ") else { return nil }
        message = String(message.dropFirst("Error: ".count))
        // `throw new Error('')` reaches stderr as `execution error: Error: Error
        // (-2700)` -- the class naming itself with nothing after it. Unwrapping
        // that hands the caller the word "Error", which says less than the raw
        // line does, so the raw line is kept.
        if message == "Error" { return nil }
        if message.hasPrefix("Error: ") { message = String(message.dropFirst("Error: ".count)) }
        message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? nil : message
    }

    /// Splits the OSStatus off the end of an osascript error, returning the text
    /// before it and the code.
    ///
    /// osascript puts the code in exactly one place: the end of the error, as
    /// ` (-NNNN)`. Everything before that is the message, and a message can
    /// contain anything a caller passed in -- a mailbox name, an account name --
    /// including something that looks like a code. Matching a code anywhere in
    /// stderr therefore lets the caller's own text decide how their error is
    /// reported, which is how `mail_move` on a mailbox named `Q (-1712) box`
    /// came back as a Mail timeout instead of "no mailbox named …".
    ///
    /// Only negative codes are recognised: that is what osascript emits, and it
    /// keeps an ordinary parenthesised number at the end of a sentence from
    /// being read as a status.
    static func osaStatus(_ stderr: String) -> (text: String, code: Int)? {
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(")"),
              let opening = trimmed.range(of: " (-", options: .backwards) else { return nil }
        let digits = trimmed[opening.upperBound..<trimmed.index(before: trimmed.endIndex)]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let magnitude = Int(digits) else { return nil }
        return (String(trimmed[trimmed.startIndex..<opening.lowerBound]), -magnitude)
    }

    /// Renders a Swift string as the body of a single-quoted JS string literal.
    ///
    /// Everything outside printable ASCII becomes `\uXXXX`. The reason it was
    /// written was the `-e` argument: that is decoded using the process locale,
    /// and the MCP server is launched by a host that need not set one, so an em
    /// dash or a Hebrew transliteration passed through as raw UTF-8 came out
    /// mangled. The script is a **file** now, and a script file is decoded as
    /// UTF-8 whatever the locale says — verified with `env -i` and with
    /// `LC_ALL=C`, both of which read raw UTF-8 correctly — so that particular
    /// hazard is gone.
    ///
    /// The escaping stays, and not only out of caution: U+2028 and U+2029
    /// terminate a JS string literal even though they are not newlines to
    /// Swift, quotes and backslashes have to be escaped whatever the encoding,
    /// and keeping the whole script in printable ASCII means nothing about how
    /// osascript reads a file can change what the script says.
    private static func escapeJSString(_ s: String) -> String {
        var out = String()
        out.reserveCapacity(s.utf16.count)
        for unit in s.utf16 {
            switch unit {
            case 0x5C: out += "\\\\"      // backslash
            case 0x27: out += "\\'"       // single quote
            case 0x22: out += "\\\""      // double quote, so either literal style is safe
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x09: out += "\\t"
            case 0x20...0x7E: out.append(Character(UnicodeScalar(unit)!))
            default: out += String(format: "\\u%04X", unit)
            }
        }
        return out
    }

    // MARK: - Resource scope (ADR-011)

    /// The result for an error that came back from a script, or from a helper
    /// that may be relaying one.
    ///
    /// Every scope refusal raised inside generated JavaScript carries
    /// `MailScopeRefusal.sentinel` on the front of its sentence; this is the
    /// one place it comes back off, and the only place `_meta.scope_violation`
    /// is set for a refusal macMCP did not make in Swift. A message that never
    /// carried one comes through byte-identical, which is every message
    /// written before this existed.
    static func mailError(_ message: String) -> MCPCallResult {
        let split = MailScopeRefusal.split(message)
        return split.violation ? scopeViolationResult(split.message) : errorResult(split.message)
    }

    /// `MailScope.fold` transliterated, and the JavaScript half of the one
    /// boundary every scope comparison is made at.
    ///
    /// **The two halves used to fold differently, and the difference was
    /// invisible.** Swift's `==` on `String` compares by canonical
    /// equivalence, so an account or mailbox name spelled NFC and the same
    /// name spelled NFD are one string at the Swift front door; JavaScript's
    /// `===` compares UTF-16 code units, so in every generated script they are
    /// two. A scope naming an accented or Hebrew mailbox in the spelling the
    /// operator typed, against a Mail reporting the other, therefore passed
    /// `MailScope.names` and was rejected by `scanScriptJXA`,
    /// `listMailboxesScriptJXA`, `findMessageJXA`, `mailboxInAccountJXA` and
    /// `senderJXA` alike: a **correct** scope reached nothing, silently, with
    /// no violation logged because none had occurred. It fails closed, so it
    /// is a correctness bug rather than a hole -- but a confinement that
    /// cannot express the names the machine holds is one an operator cannot
    /// use, and it hits exactly the names the fixture exercises.
    ///
    /// `normalize('NFC')` exists in the JavaScriptCore `osascript -l
    /// JavaScript` runs (verified: `"e\u{301}".normalize('NFC') ===
    /// "\u{e9}"`). It is applied again after the case fold because
    /// lowercasing is not guaranteed to preserve the form, which is what
    /// `MailScope.fold` does on the other side.
    ///
    /// Not private: every generated comparison emits it, and a test can only
    /// pin that the two halves agree by running one.
    static let scopeFoldJXA = """
    function scopeFold(v) {
        return Array.from(('' + v).normalize('NFC'))
            .map(function(c) { return c.toLowerCase(); })
            .join('')
            .normalize('NFC');
    }
    """

    /// Matches a mailbox `(acctName, boxPath)` against `SCOPE_MAILBOXES` rules
    /// emitted by `scopeMailboxRulesJXA`. Plain rules (`a === null`) match any
    /// account; account-qualified rules (`a !== null`) match only that account.
    /// When `mail_accounts` is wildcard (`"*"`), `scopeParseMailboxRules`
    /// resolves `Account/Mailbox` prefixes against Mail's live account names.
    /// If the live account catalog cannot be read (`acctNames === null`), any
    /// entry containing `/` that needs disambiguation fails closed (is omitted)
    /// rather than widening into a plain grant.
    static let scopeMailboxAllowsJXA = """
    function scopeParseMailboxRules(rawEntries, acctNames) {
        var accts = null;
        if (acctNames !== null) {
            accts = Object.create(null);
            for (var i = 0; i < acctNames.length; i++) accts[scopeFold(acctNames[i])] = 1;
        }
        var rules = [];
        for (var j = 0; j < rawEntries.length; j++) {
            var e = '' + rawEntries[j];
            var sl = e.indexOf('/');
            if (sl > 0 && sl < e.length - 1) {
                if (accts === null) continue;
                var head = scopeFold(e.slice(0, sl));
                if (accts[head]) {
                    rules.push({a: head, m: scopeFold(e.slice(sl + 1))});
                    continue;
                }
            }
            rules.push({a: null, m: scopeFold(e)});
        }
        return rules;
    }
    function scopeLiveAccountNames() {
        var names = ['On My Mac'];
        try {
            var ns = mail.accounts.name();
            if (ns == null) return null;
            for (var i = 0; i < ns.length; i++) names.push('' + ns[i]);
        } catch (e) { return null; }
        return names;
    }
    function scopeMailboxAllows(rules, acctName, boxPath) {
        if (rules === null) return true;
        var a = scopeFold(acctName), m = scopeFold(boxPath);
        for (var i = 0; i < rules.length; i++) {
            if (rules[i].m === m && (rules[i].a === null || rules[i].a === a)) return true;
        }
        return false;
    }
    """

    /// A JS expression evaluating to folded `{a, m}` mailbox scope rules, or
    /// `null` for "no scope in play". When `scopeAccounts` is a concrete list,
    /// splitting happens once in Swift via `MailScope.parseMailboxRules`; when
    /// `scopeAccounts` is `nil` (`mail_accounts: ["*"]`), the emitted expression
    /// resolves prefixes against Mail's live account names.
    static func scopeMailboxRulesJXA(_ values: [String]?, scopeAccounts: [String]?) -> String {
        guard let values else { return "null" }
        guard let scopeAccounts else {
            let raw = "[" + values.map { "'\(escapeJSString($0))'" }.joined(separator: ", ") + "]"
            return "scopeParseMailboxRules(\(raw), scopeLiveAccountNames())"
        }
        let rules = MailScope.parseMailboxRules(values, allowedAccounts: scopeAccounts)
        return "[" + rules.map { rule in
            let acct = rule.account.map { "'\(escapeJSString(MailScope.fold($0)))'" } ?? "null"
            let mbox = "'\(escapeJSString(MailScope.fold(rule.mailbox)))'"
            return "{a:\(acct),m:\(mbox)}"
        }.joined(separator: ", ") + "]"
    }

    /// A JS array literal of folded strings, or `null` for "no scope in
    /// play". Every scope comparison inside a generated script is against one
    /// of these, and each is folded once here rather than per element per
    /// message.
    ///
    /// An **empty** array is a real value meaning "nothing is allowed" (see
    /// `allowedList`), and is deliberately not the same as `null`.
    static func scopeArrayJXA(_ values: [String]?) -> String {
        guard let values else { return "null" }
        return "[" + values.map { "'\(escapeJSString(MailScope.fold($0)))'" }.joined(separator: ", ") + "]"
    }

    /// The allowed lists a generated script needs.
    ///
    /// `nil` means **no restriction**, and only `.unscoped` produces it. A
    /// field a mediated call carries no value for produces the **empty list**,
    /// which every generated comparison reads as "nothing is allowed".
    ///
    /// That distinction is the whole of this function and it is a
    /// belt-and-braces one. `.refuse` should never reach a script at all --
    /// `presenceRefusal` turns it into a refusal in Swift, before anything is
    /// generated and long before an Apple Event. But it *did*: mapping
    /// `.refuse` to `nil` alongside `.unscoped` meant a handler that forgot
    /// the presence check emitted `SCOPE_MAILBOXES = null`, which reads as "no
    /// restriction", and `mail_list_mailboxes` listed every mailbox on the
    /// machine to a client whose profile named none. One missing check at one
    /// call site should not be able to widen a confinement into its opposite,
    /// so the two states that mean "this field grants nothing" and "this field
    /// is not in play" no longer spell the same thing on the way into a
    /// script. An empty list yields an empty scan, which is the fail-closed
    /// answer; the presence check is what turns it into a sentence that
    /// explains itself.
    static func allowedList(_ access: MailScope.Access) -> [String]? {
        switch access {
        case .unscoped: return nil
        case .refuse: return []
        case .allowed(let list): return list
        // "*" carries the same "no restriction" meaning `.unscoped` does at
        // this seam -- `SCOPE_MAILBOXES = null` -- and for the same reason:
        // there is nothing to resolve, so nothing is resolved.
        case .unrestricted: return nil
        // Confirmed-empty carries the same "matches nothing" meaning
        // `.refuse` does at this seam, and only at this seam: by the time a
        // script is generated at all, `presenceRefusal` and `accountTargets`
        // / `mailboxTargets` have already decided this call proceeds. What
        // reaches Apple Events is `SCOPE_MAILBOXES = []`, which is exactly
        // what an explicitly-nothing scope should scan.
        case .confirmedEmpty: return []
        }
    }

    /// The `mailbox` argument a **scan** should run with.
    ///
    /// "An absent or default-valued scope-relevant argument resolves to the
    /// scope, not to everything" is ADR-011's first reconciliation rule, and a
    /// tool's own default is not a choice the caller made. So a scoped
    /// `mail_get_emails` with no `mailbox` reads every mailbox the client may
    /// reach rather than an `INBOX` that may not be one of them -- otherwise a
    /// profile confined to `Archive` would answer its own default call with
    /// nothing, and read as an empty mailbox. Unscoped, the tool's default is
    /// exactly what it always was.
    ///
    /// `all` is the scan's own wildcard, which `scanScriptJXA` already
    /// intersects with the scope, so it needs no translation here.
    static func scopedMailboxArgument(_ requested: String?, default fallback: String, call: MailCall) -> String {
        if let requested { return requested }
        switch call.scope.mailboxesAccess {
        // A scope is in play and has an answer for "every mailbox it may
        // reach" -- `.allowed` names them, `.unrestricted` and
        // `.confirmedEmpty` both resolve to "the scope, whatever it is" via
        // `mailboxTargets` (the scan wildcard is what asks for that; the
        // actual restriction is still applied downstream). Only `.unscoped`
        // and `.refuse` fall through to the tool's own default -- `.refuse`
        // never reaches here in practice (the presence check already
        // stopped the call), kept only so this switch stays exhaustive.
        case .allowed, .unrestricted, .confirmedEmpty:
            return "all"
        case .unscoped, .refuse:
            return fallback
        }
    }

    /// The reconciliation rule applied to the two scope-relevant arguments the
    /// **by-id** tools take, returning the refusal or `nil` to proceed.
    ///
    /// For those tools `account` and `mailbox` are only hints about where to
    /// look first -- a numeric id resolves globally and the authoritative
    /// check is `fmScopeAllows`, post-hoc off the message. They are still
    /// checked here, because an explicit argument outside the scope must be an
    /// error and not a silent narrowing: without this, `mail_get_email
    /// {account: "Alice"}` from a Bob-scoped client answers "message not
    /// found", which is a sentence about the message rather than about the
    /// boundary and teaches the agent nothing.
    ///
    /// `mailbox` is read raw rather than after a tool's `?? "INBOX"`, because
    /// a default is not a choice the caller made: an omitted `mailbox`
    /// resolves to the scope, and only a value the caller actually wrote can
    /// be outside it.
    ///
    /// `mailboxKeys` is a list because `mail_move` writes its two ends as
    /// `source_mailbox` and `target_mailbox`.
    static func scopeRefusal(
        for ctx: MCPCallContext,
        call: MailCall,
        accountKeys: [String] = ["account"],
        mailboxKeys: [String] = ["mailbox"]
    ) -> MCPCallResult? {
        if let refusal = presenceRefusal(tool: ctx.toolName, call: call) { return refusal }
        let args = ctx.arguments
        for key in accountKeys {
            if case .refuse(let message) = call.scope.accountTargets(requested: args?[key]?.stringValue) {
                return scopeViolationResult(message)
            }
        }
        for key in mailboxKeys {
            let accountForKey: String?
            if key == "target_mailbox", accountKeys.contains("target_account") {
                accountForKey = args?["target_account"]?.stringValue ?? args?["account"]?.stringValue
            } else if accountKeys.contains("account") {
                accountForKey = args?["account"]?.stringValue
            } else {
                accountForKey = nil
            }
            if case .refuse(let message) = call.scope.mailboxTargets(requested: args?[key]?.stringValue, account: accountForKey) {
                return scopeViolationResult(message)
            }
        }
        return nil
    }

    /// ADR-011 decision 4's presence requirement, as an `MCPCallResult`.
    ///
    /// The rule -- for every `scope: "restrict"` field whose `applies_to`
    /// selects this tool, a mediated call must carry a non-empty value or the
    /// call refuses, and `source: "project_path"` fields are excluded because
    /// macMCP confines their *parameter* rather than the tool -- lives in
    /// `ResourceScope.presenceRefusal`, which every scoping service shares.
    /// What is mail's here is only the shape of the answer: a refusal is a
    /// scope violation, so it carries the `_meta` marker relay's alerting
    /// selects on rather than being an ordinary error.
    static func presenceRefusal(tool: String, call: MailCall) -> MCPCallResult? {
        call.scope.presenceRefusal(tool: tool).map(scopeViolationResult)
    }

    /// Which mailboxes a generated collection snippet should gather.
    /// What the scan, `mail_get_emails` and `mail_get_email` all call Mail's
    /// app-level mailboxes -- the ones that belong to no account.
    ///
    /// The scan has always labelled their rows `On My Mac:<mailbox>`, so a
    /// caller was handed rows from a mailbox that `mail_list_mailboxes` did not
    /// name and that no `account` argument would reach: `resolveTargets` passed
    /// the string straight through and the scope lookup threw `account not
    /// found`. It is now a name every mail tool accepts (#54), which is what
    /// relay's resource scoping needs -- it cannot scope what the enumeration
    /// does not name.
    static let localAccountName = "On My Mac"

    /// Whether an `account` argument names the local boxes rather than an
    /// account Mail holds. Case-insensitive, like every other account match here.
    static func isLocalAccount(_ account: String) -> Bool {
        account.lowercased() == localAccountName.lowercased()
    }

    private enum BoxScope {
        /// Every mailbox of the named account. The JXA throws when it is missing.
        case account(String)
        /// Mail's app-level "On My Mac" mailboxes only.
        case local
        /// Every account's mailboxes plus the local On-My-Mac boxes.
        case everything
    }

    /// JXA that builds `var <varName> = [{mbox, acctName, name, path}]` for
    /// `scope`. Note: Mail returns account.mailboxes() already flattened (nested
    /// folders included), so no recursion is needed -- but the names it reports
    /// are **leaf** names, which is why every entry also carries a path.
    /// JavaScript that gives a Mail collection's elements an identity, and binds
    /// each element by that identity.
    ///
    /// Two separate problems, one helper.
    ///
    /// **A leaf name does not identify a mailbox.** Mail flattens an account's
    /// mailbox tree and reports leaf names, so `Projects/Archive` beside a
    /// top-level `Archive` gives an account **two** mailboxes called `Archive`,
    /// and one account can hold two `Trash`es and two `Drafts`es. Anything that
    /// resolves, labels or excludes a mailbox by that name is guessing between
    /// them -- which is how a `mail_move` to `"Trash"` filed a message into a
    /// user's project folder and reported `verified: true`.
    ///
    /// What identifies it is the **path**: the leaf names of its containers,
    /// outermost first, joined with `/`. Three things make that the right
    /// choice rather than merely a unique label, all measured against the
    /// fixture (Mail 16.0, 30 mailboxes on one account):
    ///
    /// * It is what Mail itself accepts. `mailboxes.byName('Projects/Archive')`
    ///   resolves, and `byName('Archive')` resolves to the **top-level** one --
    ///   so a path is a handle, not just a name, and a bare name is a path with
    ///   one component. All 30 paths resolved, including the nested ones whose
    ///   leaf name does not (`byName('Sub')` for `Archive/Sub` is `exists()`
    ///   false) and including names carrying quotes, apostrophes, spaces,
    ///   ampersands, emoji and Hebrew.
    /// * It cannot be ambiguous. Mail treats `/` in a mailbox name as a
    ///   separator -- creating a mailbox named `a/b` produces a mailbox `b`
    ///   inside a mailbox `a` -- so no leaf name can contain one, and siblings
    ///   are unique.
    /// * It is cheap. The containers come back as bulk columns, one Apple Event
    ///   per level of nesting for the whole collection:
    ///   `mailboxes.container.name()`, then `.container.container.name()`, until
    ///   a level is entirely null. Bob's 30 mailboxes, 4 levels deep: 6 Apple
    ///   Events, ~100ms -- against ~520ms for the 30 `exists()` probes this
    ///   replaces.
    ///
    /// **A collection read twice is not the same collection.** Every collection
    /// Mail hands back is indexed by **position**, and JXA re-evaluates a
    /// specifier on every property access rather than snapshotting the object
    /// behind it. `boxes[i]` therefore means "whatever is at position i right
    /// now". The names and the container columns are separate Apple Events read
    /// in lockstep by index, exactly like the message scan's columns, so they
    /// get exactly the message scan's guard: the name column is read again at
    /// the end and has to come back identical, and every container column has
    /// to be the same length. The `exists()` probes that used to sit *between*
    /// the two reads -- ~386ms of the ~400ms window measured on Bob -- are gone
    /// from it entirely.
    ///
    /// The binding is `collection.byName(path)`, which re-resolves by identity
    /// and so answers for the same mailbox every time or raises. Two guards on
    /// it, neither costing more than one Apple Event:
    ///
    /// * A path that is not unique in the collection keeps the positional
    ///   specifier. Mail cannot produce one (siblings are unique) but a
    ///   collection with no containers at all can -- `mail.accounts` reaches
    ///   this helper too, and two accounts may share a name.
    /// * One probe per collection, on the deepest path, says whether this Mail
    ///   resolves paths at all; if it does not, the whole collection falls back
    ///   to positional specifiers, which is what it used before. Per-element
    ///   probes are what made the old window 400ms wide, and what the probe
    ///   guards against is a property of the collection rather than of one
    ///   mailbox.
    ///
    /// `boundByName` returns `null` when the collection would not hold still
    /// across three attempts. Callers turn that into an `unstable` report or a
    /// refusal; none of them guess.
    /// Not private: several generated scripts are only meaningful with these
    /// helpers in scope, so a test that runs one has to emit them too.
    static let boundByNameJXA = """
    \(scopeFoldJXA)
    var MB_MAX_DEPTH = 16;
    var MB_ATTEMPTS = 3;
    function mbSameNames(before, after) {
        if (before.length !== after.length) return false;
        for (var i = 0; i < before.length; i++) {
            if ((before[i] == null) !== (after[i] == null)) return false;
            if (before[i] != null && ('' + before[i]) !== ('' + after[i])) return false;
        }
        return true;
    }
    // The path of one already-resolved mailbox, asked of the mailbox itself.
    // Used where there is no collection to read a column from -- a message
    // saying which mailbox it is in. Costs one Apple Event per level plus one:
    // the container of a top-level mailbox answers `name()` with null rather
    // than raising, which is the stop condition.
    function mbPathOf(box) {
        var parts = [];
        var cur = box;
        for (var d = 0; d <= MB_MAX_DEPTH; d++) {
            var nm = null;
            try { nm = cur.name(); } catch (e) { return null; }
            if (nm == null) break;
            parts.unshift('' + nm);
            try { cur = cur.container; } catch (e) { break; }
            if (cur == null) break;
        }
        return parts.length === 0 ? null : parts.join('/');
    }
    // Where a message actually is, asked of the **message** rather than of the
    // collection it was reached through. `messages.byId(n)` resolves across
    // every account, so the specifier used to reach a message says nothing
    // about where it is: an id read out of Alice's INBOX still answers after it
    // has moved to Bob's. Anything that stamps a row with an account and a
    // mailbox has to read them back off the message before it can stand behind
    // that stamp.
    //
    // A local On My Mac mailbox raises on `.account`, which is how the two are
    // told apart -- the same rule `fmLocate` uses.
    function mbWhere(msg) {
        var box = null;
        try { box = msg.mailbox; } catch (e) { return null; }
        var path = mbPathOf(box);
        if (path === null) { try { path = '' + box.name(); } catch (e2) { return null; } }
        var acct = 'On My Mac';
        try { acct = '' + box.account.name(); } catch (e3) { acct = 'On My Mac'; }
        return {account: acct, mailbox: path};
    }
    // The account is compared case-insensitively, as `fmInScope` does, because
    // it travels through a caller's request and back. The mailbox path is
    // compared exactly: both sides come from Mail's own `name()`, and two
    // mailboxes in one account may differ only in case.
    function mbSamePlace(at, acctName, path) {
        return at !== null
            && scopeFold(at.account) === scopeFold(acctName)
            && ('' + at.mailbox) === ('' + path);
    }
    function boundByName(collection) {
        for (var attempt = 0; attempt < MB_ATTEMPTS; attempt++) {
            // --- the window. Bulk column fetches and nothing else: no probe,
            // no per-element access, nothing that can block.
            var names = collection.name();
            var levels = [];
            var up = collection;
            for (var d = 0; d < MB_MAX_DEPTH; d++) {
                var level = null;
                // A collection with no container chain (mail.accounts) raises
                // here, which is the same answer as "everything is top level".
                try { up = up.container; level = up.name(); } catch (e) { break; }
                if (level == null || level.length !== names.length) { levels = null; break; }
                levels.push(level);
                var deeper = false;
                for (var i = 0; i < level.length; i++) { if (level[i] != null) { deeper = true; break; } }
                if (!deeper) break;
            }
            var recheck = collection.name();
            // --- window closed. Everything below is arithmetic on what came
            // back, or one probe that cannot mispair anything.
            if (levels === null) continue;
            if (!mbSameNames(names, recheck)) continue;

            var out = [];
            for (var i = 0; i < names.length; i++) {
                var parts = ['' + names[i]];
                for (var d = 0; d < levels.length; d++) {
                    if (levels[d][i] == null) break;
                    parts.unshift('' + levels[d][i]);
                }
                out.push({element: null, name: '' + names[i], path: parts.join('/'), depth: parts.length - 1});
            }
            var once = Object.create(null);
            for (var i = 0; i < out.length; i++) once[out[i].path] = (once[out[i].path] || 0) + 1;

            var deepest = -1;
            for (var i = 0; i < out.length; i++) {
                if (once[out[i].path] !== 1) continue;
                if (deepest < 0 || out[i].depth > out[deepest].depth) deepest = i;
            }
            var pathsBind = false;
            if (deepest >= 0) {
                try { pathsBind = collection.byName(out[deepest].path).exists() === true; } catch (e) { pathsBind = false; }
            }
            var needElements = !pathsBind;
            for (var i = 0; i < out.length && !needElements; i++) {
                if (once[out[i].path] !== 1) needElements = true;
            }
            var elements = null;
            if (needElements) {
                // The fallback, and a second window of its own. Positional
                // specifiers are what this helper exists to avoid, so they are
                // fetched only when there is nothing better -- and then under
                // the same guard, because fetching them lazily further down
                // would reopen exactly the window this closes.
                elements = collection();
                if (elements.length !== names.length) continue;
                if (!mbSameNames(names, collection.name())) continue;
            }
            for (var i = 0; i < out.length; i++) {
                out[i].element = (pathsBind && once[out[i].path] === 1)
                    ? collection.byName(out[i].path)
                    : elements[i];
            }
            return out;
        }
        return null;
    }
    // What a caller does with a collection that would not hold still. Nothing
    // here guesses: a scan reports the mailboxes it could not read, and
    // anything that acts on one mailbox refuses outright.
    var MB_UNSTABLE = MB_UNSTABLE || [];
    function boundByNameOrReport(collection, label) {
        var bound = boundByName(collection);
        if (bound !== null) return bound;
        // Nothing in it can be bound, but the names are still readable, and
        // naming the mailboxes that could not be read is the difference
        // between a short answer and a short answer presented as a complete
        // one. The entries are carried through with no element so that the
        // caller's own filter applies to them: what comes back then names the
        // mailboxes in scope rather than every mailbox the account holds.
        var names = null;
        try { names = collection.name(); } catch (e) { names = null; }
        if (names === null || names.length === 0) { MB_UNSTABLE.push(label); return []; }
        var out = [];
        for (var i = 0; i < names.length; i++) {
            out.push({element: null, name: '' + names[i], path: '' + names[i], depth: 0});
        }
        return out;
    }
    function boundByNameOrThrow(collection, what) {
        var bound = boundByName(collection);
        if (bound !== null) return bound;
        throw new Error(what + ' kept changing while it was being read, so no mailbox could be identified; nothing was done. This is transient: try again in a moment.');
    }
    """

    private static func collectBoxesJXA(_ scope: BoxScope, varName: String) -> String {
        let pushAccountBoxes = """
                var acctName = accts[ai].name;
                var mboxes = boundByNameOrReport(accts[ai].element.mailboxes, acctName + ':<mailbox list>');
                for (var mj = 0; mj < mboxes.length; mj++) {
                    sink.push({mbox: mboxes[mj].element, acctName: acctName, name: mboxes[mj].name, path: mboxes[mj].path});
                }
        """
        let pushLocalBoxes = """
            var localBoxes = boundByNameOrReport(mail.mailboxes, 'On My Mac:<mailbox list>');
            for (var lj = 0; lj < localBoxes.length; lj++) {
                sink.push({mbox: localBoxes[lj].element, acctName: 'On My Mac', name: localBoxes[lj].name, path: localBoxes[lj].path});
            }
        """

        let body: String
        switch scope {
        case .account(let account):
            let escapedAccount = escapeJSString(account)
            body = """
            var accts = boundByNameOrThrow(mail.accounts, 'the account list');
            for (var ai = 0; ai < accts.length; ai++) {
                if (scopeFold(accts[ai].name) === scopeFold('\(escapedAccount)')) {
        \(pushAccountBoxes)
                    return sink;
                }
            }
            throw new Error('account not found: \(escapedAccount)');
        """
        case .local:
            body = """
        \(pushLocalBoxes)
            return sink;
        """
        case .everything:
            body = """
            var accts = boundByNameOrThrow(mail.accounts, 'the account list');
            for (var ai = 0; ai < accts.length; ai++) {
        \(pushAccountBoxes)
            }
        \(pushLocalBoxes)
            return sink;
        """
        }

        return """
        \(boundByNameJXA)
        var \(varName) = (function() {
            var sink = [];
        \(body)
        })();
        """
    }

    /// Convenience for the by-id helpers, where a nil account means "look
    /// everywhere" rather than "look at the local boxes".
    private static func collectBoxesJXA(account: String?, varName: String) -> String {
        guard let account else { return collectBoxesJXA(.everything, varName: varName) }
        return collectBoxesJXA(isLocalAccount(account) ? .local : .account(account), varName: varName)
    }

    /// Builds the JXA for one bulk mailbox scan, covering a single account
    /// (`account: nil` scans Mail's local On-My-Mac boxes).
    ///
    /// Every field is read with a bulk column fetch -- `mbox.messages.subject()`
    /// and friends -- which costs one Apple Event per column per mailbox no
    /// matter how many messages it holds: 14,000 subjects come back in about a
    /// second. Three things are deliberately absent, all measured against a
    /// 14,004-message mailbox:
    ///
    /// * Individual `messages[i].prop()` access. Resolving one element walks the
    ///   collection, so a single property read costs ~13ms on a small mailbox and
    ///   ~150ms on a large one, versus 0.07ms/message in bulk.
    /// * Specifier `slice()`. It looks like the bounded fetch you want, but it
    ///   resolves element by element -- 200 ids took 22s while all 14,004 took 1s.
    /// * `whose()`. Mail evaluates it with an internal linear scan, ~10x slower
    ///   than fetching the column and filtering here; and `whose({content: ...})`
    ///   decodes every message body, which times out on a few hundred messages.
    ///
    /// Filtering and per-mailbox trimming therefore happen in JS, on plain
    /// arrays that have already been fetched. The `slice` below is `Array.slice`
    /// on those results, not a specifier slice -- cheap, and not to be confused
    /// with the case above.
    /// The mailbox scan, minus the `var mail = Application('Mail');` line.
    ///
    /// Not private, and split from the handler, for the same reason the source
    /// and move scripts are: the logic worth testing is in the JavaScript, and
    /// a test has to be able to run it against a stub whose mailbox changes
    /// underneath it.
    static func scanScriptJXA(
        account: String?,
        mailbox: String,
        query: String?,
        searchRecipients: Bool,
        limit: Int,
        /// The allowed account names (`mail_accounts`), used to split
        /// `Account/Mailbox` entries in `scopeMailboxes` without misreading
        /// slashes inside mailbox paths such as `[Gmail]/All Mail`.
        scopeAccounts: [String]? = nil,
        /// The mailbox paths this call may read (ADR-011 `mail_mailboxes`), or
        /// `nil` when no scope is in play.
        ///
        /// **Injected rather than post-filtered.** Filtering the rows after
        /// the scan would still have read every mailbox the caller may not
        /// touch -- every subject, sender and date column of it -- and then
        /// thrown the bytes away, which is a confinement that confines only
        /// what comes back. The intersection is therefore done on the mailbox
        /// list, before a single message column is fetched, and it is done on
        /// the **path** (and account, for `Account/Mailbox` entries): a leaf
        /// name does not identify a mailbox, and an account can hold two called
        /// `Archive`.
        scopeMailboxes: [String]? = nil,
        /// Fetches the RFC Message-ID column too, and carries it on every row
        /// as `rfc_message_id`. `false` by default and for every existing
        /// caller: it is one more Apple Event per mailbox, and only
        /// `unreviewed_only` (`MailScanCache`) needs the identity a row can be
        /// recorded against.
        includeMessageID: Bool = false,
        /// Overridable only so a test can drive the exhausted-budget path, which
        /// is otherwise unreachable without a mailbox that changes for twenty
        /// seconds. A negative value expires it before the first row.
        reverifySeconds: TimeInterval = reverifyBudget
    ) -> String {
        // `nil` here means the local boxes, not "everywhere": the caller scans one
        // account per osascript and passes nil for the local pass. Naming them
        // explicitly reaches the same place.
        let collect = collectBoxesJXA(
            account.map { isLocalAccount($0) ? BoxScope.local : .account($0) } ?? .local,
            varName: "allBoxes"
        )

        // The scope, applied to the mailbox list itself, before the caller's
        // own `mailbox` argument is resolved against it. Doing it in this order
        // is what makes the two rules compose: within the scope, `Archive`
        // means the one mailbox the client may reach whose leaf name is
        // Archive, rather than a top-level `Archive` it may not.
        let scopeFilter = """
        \(scopeFoldJXA)
        \(scopeMailboxAllowsJXA)
        var SCOPE_MAILBOXES = \(scopeMailboxRulesJXA(scopeMailboxes, scopeAccounts: scopeAccounts));
        if (SCOPE_MAILBOXES !== null) {
            allBoxes = allBoxes.filter(function(b) {
                return scopeMailboxAllows(SCOPE_MAILBOXES, b.acctName, b.path);
            });
        }
        """

        let filter: String
        if mailbox.lowercased() == "all" {
            // Object.create(null) rather than {}: a mailbox named "constructor"
            // or "toString" would otherwise inherit a truthy Object.prototype
            // value and be silently dropped from the scan.
            filter = """
        var SKIP = Object.create(null);
        ['trash','junk','spam','junk email','deleted items','deleted messages','drafts','outbox']
            .forEach(function(n) { SKIP[n] = 1; });
        // Excluded by **identity**, not by leaf name. An account's own Trash is
        // the one at the root of it; a folder a user made called `Trash` three
        // levels down inside a project is ordinary mail, and matching the leaf
        // name dropped it from every scan. Measured on the fixture: 35 messages
        // reported against 38 on disk, `scan_complete: true`,
        // `skipped_mailboxes: []`.
        //
        // What is left out is now named. `all` means "everything except the
        // account's own Trash, Junk, Drafts and Outbox", and a caller who is
        // not told which mailboxes those were cannot tell a short count from a
        // complete one -- the same thing #57 fixed for mailboxes that could not
        // be read.
        var excluded = [];
        var entries = [];
        // Under a scope, `all` is exactly the scope and nothing is excluded.
        // ADR-011: a tool-level wildcard means "everything I am allowed to
        // see", and what this client is allowed to see is an enumeration an
        // operator typed. Subtracting Trash from it would overrule that
        // enumeration -- and a client whose profile names Trash was given it
        // on purpose, since there is no other way to express it.
        if (SCOPE_MAILBOXES !== null) {
            entries = allBoxes;
        } else {
        for (var f = 0; f < allBoxes.length; f++) {
            var box = allBoxes[f];
            if (box.path.indexOf('/') < 0 && SKIP[box.name.toLowerCase()]) {
                excluded.push(box.acctName + ':' + box.path);
            } else {
                entries.push(box);
            }
        }
        }
        """
        } else {
            let escaped = escapeJSString(mailbox)
            // A miss here is normal -- the caller scans each account separately
            // and only reports "no such mailbox" if every account came up empty.
            //
            // A path wins over a leaf name, and a bare name is a path with one
            // component, so `mailbox: "Archive"` is the mailbox at the root of
            // the account rather than whichever `Archive` Mail lists first --
            // the same rule `mailboxInAccountJXA` resolves a destination by, so
            // a name means the same mailbox to a read as it does to a move.
            // The leaf fallback is what lets `Sub` reach `Archive/Sub`; unlike
            // the move path it does not refuse when several mailboxes carry the
            // name, because rows come back labelled with their own paths and
            // reading two mailboxes is not a wrong answer, while filing into
            // one of two is.
            filter = """
        var excluded = [];
        var WANT = scopeFold('\(escaped)');
        var entries = allBoxes.filter(function(b) { return scopeFold(b.path) === WANT; });
        if (entries.length === 0) {
            entries = allBoxes.filter(function(b) { return scopeFold(b.name) === WANT; });
        }
        """
        }

        let queryLine = query.map { "var QUERY = '\(escapeJSString($0))'.toLowerCase();" } ?? "var QUERY = null;"
        let recipientFetch = !searchRecipients ? "" : """
                tos = mb.messages.toRecipients.address();
                ccs = mb.messages.ccRecipients.address();
                tns = mb.messages.toRecipients.name();
                cns = mb.messages.ccRecipients.name();
        """
        let recipientMatch = !searchRecipients ? "" : """
                        hay += ' ' + (tos[i] || []).join(' ') + ' ' + (ccs[i] || []).join(' ')
                             + ' ' + (tns[i] || []).join(' ') + ' ' + (cns[i] || []).join(' ');
        """
        let midFetch = !includeMessageID ? "" : "mid = mb.messages.messageId();"
        let midField = !includeMessageID ? "" : "rfc_message_id: mid ? bareId(mid[i]) : null,"
        let midReverifyRead = !includeMessageID ? "" : "rmid = m.messageId();"
        let midReverifyWrite = !includeMessageID ? "" : "row.rfc_message_id = rmid == null ? null : bareId(rmid);"

        return """
        \(queryLine)
        var LIMIT = \(max(limit, 1));
        \(collect)
        \(scopeFilter)
        \(filter)

        var rows = [], scanned = [], skipped = [], changed = [], total = 0, messagesScanned = 0;
        var reverified = 0, dropped = 0;
        // Gmail-style accounts file every message in both INBOX and "All Mail",
        // so ids are deduplicated across this account's mailboxes. Without it
        // `total` counts each message once per mailbox it appears in.
        var seen = Object.create(null);

        // Each column below is its own Apple Event, and they are read in
        // lockstep by index. A mailbox that changes between two of them pairs
        // one message's id with another message's subject -- and the id is the
        // handle mail_move, mail_mark_read and mail_get_email act on. So the id
        // column is read again at the end and has to come back the same.
        //
        // That re-read is a **trigger**, not a verdict. What it detects is that
        // the columns cannot be trusted *as a pairing*; it says nothing about
        // the ids, which arrived in one Apple Event and are therefore internally
        // consistent. Discarding the mailbox on detection threw away 11,807
        // readable rows on the fixture to avoid a mispairing that affects at
        // most the rows after the splice -- and reported `total_messages: 0`,
        // which is a claim that the mailbox is empty. What happens instead is
        // below in `reverify`.
        function unchanged(before, after) {
            if (before.length !== after.length) return false;
            for (var i = 0; i < before.length; i++) {
                if ('' + before[i] !== '' + after[i]) return false;
            }
            return true;
        }
        function sameLength(ids, columns) {
            for (var c = 0; c < columns.length; c++) {
                if (columns[c] !== null && columns[c].length !== ids.length) return false;
            }
            return true;
        }
        function scriptErrorText(err) {
            if (err == null) return 'it could not be read';
            var m = err.message == null ? ('' + err) : ('' + err.message);
            return m.length === 0 ? 'it could not be read' : m;
        }
        function bareId(v) { return v == null ? null : ('' + v).replace(/^</, '').replace(/>$/, ''); }

        // Re-reads the rows that are actually being returned, one message at a
        // time, and hands back the ones it can stand behind.
        //
        // `messages.byId(n)` re-resolves by identity, so the message that
        // answers is the message the row claims to be about, or nothing. Asking
        // *it* for its own subject, sender, date and read state settles the
        // pairing outright -- there is no second column to be out of step with.
        // Bounded by LIMIT, not by the size of the mailbox: ~11ms to bind plus
        // the properties, against a whole mailbox discarded.
        //
        // `byId` resolves across every account, so a message that has left this
        // mailbox since the id column was read still answers -- under a row
        // stamped with the mailbox it has left. Its place is therefore read back
        // off the message, and a row that no longer belongs where it says it
        // does is dropped rather than relabelled: relabelling would move it
        // outside the scope the caller asked for.
        //
        // The budget is wall clock rather than a row count because the cost is
        // per row and the number of changed mailboxes is not bounded by
        // anything. Past it, a changed mailbox goes back to being reported as
        // unread -- which is the old behaviour, kept for the pathological case
        // and only for it.
        var RV_DEADLINE = Date.now() + \(Int(reverifySeconds * 1000));
        // A row this mailbox cannot stand behind: the message is not here, or
        // not readable, or does not match after all. It stops being one of this
        // mailbox's matches -- the count it was added to comes back down, and
        // the claim it laid on the id is released, so a *different* mailbox
        // holding the same message can still return it. A message filed in two
        // mailboxes at once is the normal shape of a Gmail account, and a
        // mailbox that contributes nothing about one must not be what makes it
        // disappear.
        function letGo(claimed, row) {
            dropped++;
            total--;
            delete claimed[row.id];
        }
        function reverify(mb, list, acctName, path, claimed) {
            var out = [];
            for (var r = 0; r < list.length; r++) {
                if (Date.now() > RV_DEADLINE) return null;
                var row = list[r];
                var numeric = parseInt(row.id, 10);
                if (!isFinite(numeric)) { letGo(claimed, row); continue; }
                var m = mb.messages.byId(numeric);
                var here = false;
                try { here = m.exists() === true; } catch (e1) { here = false; }
                if (!here) { letGo(claimed, row); continue; }
                var subj, sndr, when, rdst, rmid;
                try {
                    subj = m.subject(); sndr = m.sender();
                    when = m.dateReceived(); rdst = m.readStatus();
                    \(midReverifyRead)
                } catch (e2) { letGo(claimed, row); continue; }
                if (!mbSamePlace(mbWhere(m), acctName, path)) { letGo(claimed, row); continue; }
                row.subject = subj == null ? '' : '' + subj;
                row.sender = sndr == null ? '' : '' + sndr;
                row.date_received = when ? '' + when : '';
                row.t = when ? when.getTime() : 0;
                row.read = rdst ? true : false;
                \(midReverifyWrite)
                // The query was applied to a column that has just been shown
                // not to line up, so it is applied again to the message's own
                // subject and sender. Recipients are not re-read: four more
                // Apple Events a row, for a haystack the caller opted into.
                if (QUERY !== null && !row.matchedOnRecipients) {
                    if ((row.subject + ' ' + row.sender).toLowerCase().indexOf(QUERY) === -1) { letGo(claimed, row); continue; }
                }
                reverified++;
                out.push(row);
            }
            out.sort(function(x, y) { return y.t - x.t; });
            return out;
        }

        for (var e = 0; e < entries.length; e++) {
            var label = entries[e].acctName + ':' + entries[e].path;
            // A mailbox whose collection would not hold still long enough to be
            // identified. It is reported here rather than where it was read, so
            // the caller is told about the mailboxes in scope and not about
            // every mailbox the account happens to hold.
            if (entries[e].mbox === null) {
                skipped.push(label + ': the mailbox list kept changing while it was being read, so this mailbox could not be identified (transient — try again in a moment)');
                continue;
            }
            try {
                var mb = entries[e].mbox;
                var su = null, se = null, dt = null, rd = null, mid = null;
                var tos = null, ccs = null, tns = null, cns = null;
                var ids = mb.messages.id();
                if (ids.length > 0) {
                    su = mb.messages.subject();
                    se = mb.messages.sender();
                    dt = mb.messages.dateReceived();
                    rd = mb.messages.readStatus();
        \(midFetch)
        \(recipientFetch)
                    var stable = sameLength(ids, [su, se, dt, rd, mid, tos, ccs, tns, cns])
                        && unchanged(ids, mb.messages.id());

                    // Counts, not pairings. `ids` arrived in a single Apple
                    // Event, so how many there are and which they are is not in
                    // doubt whatever happened afterwards.
                    messagesScanned += ids.length;
                    var local = [];
                    // Claimed by this mailbox, committed to `seen` only once
                    // this mailbox's rows are kept. A message can sit in two
                    // mailboxes at once (Gmail files one in INBOX and in All
                    // Mail), and `seen` is what stops it being returned twice
                    // -- but a mailbox that is then discarded has suppressed
                    // ids on behalf of an answer it did not contribute, so the
                    // message appears in no row and is counted in no total even
                    // though the other mailbox holding it was read cleanly.
                    var mine = Object.create(null);
                    for (var i = 0; i < ids.length; i++) {
                        var id = '' + ids[i];
                        if (seen[id] || mine[id]) continue;
                        mine[id] = true;
                        var onRecipients = false;
                        if (QUERY !== null) {
                            var meta = (su[i] == null ? '' : '' + su[i]) + ' ' + (se[i] == null ? '' : '' + se[i]);
                            var hay = meta;
        \(recipientMatch)
                            if (hay.toLowerCase().indexOf(QUERY) === -1) continue;
                            onRecipients = meta.toLowerCase().indexOf(QUERY) === -1;
                        }
                        local.push({
                            id: id,
                            account: entries[e].acctName,
                            mailbox: entries[e].path,
                            subject: su[i] == null ? '' : '' + su[i],
                            sender: se[i] == null ? '' : '' + se[i],
                            date_received: dt[i] ? '' + dt[i] : '',
                            read: rd[i] ? true : false,
                            \(midField)
                            t: dt[i] ? dt[i].getTime() : 0,
                            matchedOnRecipients: onRecipients
                        });
                    }
                    var counted = local.length;
                    total += counted;
                    local.sort(function(x, y) { return y.t - x.t; });
                    if (local.length > LIMIT) local = local.slice(0, LIMIT);
                    if (!stable) {
                        // What this mailbox's rows were counted on top of.
                        // `reverify` takes a row's count back off as it lets it
                        // go, so the rollback below cannot simply subtract
                        // `counted` -- part of it may already be gone.
                        var totalBefore = total - counted;
                        local = reverify(mb, local, entries[e].acctName, entries[e].path, mine);
                        if (local === null) {
                            // Out of budget. Nothing was verified, so nothing is
                            // returned from here and the mailbox is named as
                            // unread -- and a mailbox reported as unread must not
                            // be counted, so both counts are taken back out.
                            messagesScanned -= ids.length;
                            total = totalBefore;
                            skipped.push(label + ': it kept changing while it was being read and there was no time left to re-read its messages one by one (transient — try again in a moment)');
                            continue;
                        }
                        changed.push(label);
                    }
                    // Kept, so the claim stands.
                    for (var c in mine) seen[c] = true;
                    for (var q = 0; q < local.length; q++) {
                        delete local[q].matchedOnRecipients;
                        rows.push(local[q]);
                    }
                }
                scanned.push(label);
            } catch (err) {
                // Why, not just which. A mailbox that raised because it is gone
                // and one that raised because Mail was busy are the same word
                // otherwise, and only one of them is worth retrying.
                skipped.push(label + ': ' + scriptErrorText(err));
            }
        }
        for (var u = 0; u < MB_UNSTABLE.length; u++) {
            skipped.push(MB_UNSTABLE[u] + ': it kept changing while it was being read, so no mailbox in it could be identified (transient — try again in a moment)');
        }
        JSON.stringify({rows: rows, total: total, scanned: scanned, skipped: skipped, changed: changed, excluded: excluded, matched: entries.length, messages_scanned: messagesScanned, reverified: reverified, dropped: dropped});
        """
    }

    /// How long the per-row re-read of a changed mailbox may run, across every
    /// mailbox in one account's scan.
    ///
    /// The salvage costs a few Apple Events per row and is bounded by `limit`
    /// per mailbox, but the number of mailboxes that change under one scan is
    /// not bounded by anything -- a `mailbox: "all"` scan of a busy account
    /// could in principle need it for every one of them. Past this the scan
    /// reports the remaining changed mailboxes as unread rather than running on
    /// towards the 120s script timeout, which would cost the caller the whole
    /// account rather than one mailbox.
    private static let reverifyBudget: TimeInterval = 20

    /// Wall-clock allowance per message body. Mail needs ~1.2s to read and
    /// decode one off disk; the rest is headroom for slow disks and spawn cost.
    private static let bodyFetchBudget: TimeInterval = 3

    /// Hard ceiling on `body_scan_limit`, so the body pass cannot be talked into
    /// an arbitrarily long blocking run.
    private static let maxBodyScanLimit = 200

    /// Identifies one mailbox within one account.
    private struct MailboxKey: Hashable {
        let account: String
        let mailbox: String
    }

    /// Result of scanning every account, already merged and sorted newest-first.
    ///
    /// Not private: what it reports when a mailbox could not be read is a claim
    /// about the world, and the tests pin it directly rather than through a
    /// mailbox.
    struct ScanOutcome {
        var rows: [[String: Any]] = []
        var total = 0
        var messagesScanned = 0
        var scanned: [String] = []
        /// Mailboxes in scope that could not be read, each with the reason —
        /// the same shape `failed` carries for a whole account. "Could not be
        /// read" covers a mailbox that raised, one whose list would not hold
        /// still, and one that changed under the read with no budget left to
        /// re-read its rows; those are different conditions and only some are
        /// worth retrying, so the sentence travels with the name.
        var skipped: [String] = []
        /// Mailboxes that changed while their columns were being read.
        ///
        /// Not a failure: the rows returned from them were each re-read by id
        /// and are as sound as any other row — which is what `reverified` and
        /// `dropped` count. They are named because the mailbox moved under the
        /// scan, and for a *search* that means the count was taken from columns
        /// that have since been shown not to line up.
        var changed: [String] = []
        /// Rows re-read message by message after their mailbox changed, and the
        /// rows that were let go because the message that answered was no
        /// longer there, no longer in that mailbox, or no longer a match.
        var reverified = 0
        var dropped = 0
        /// Whether a query was applied, which is what decides whether the
        /// counts from a changed mailbox are exact or approximate.
        var filtered = false
        var failed: [String] = []
        /// Mailboxes `mailbox: "all"` deliberately left out: an account's own
        /// Trash, Junk, Drafts and Outbox.
        ///
        /// They are out of scope rather than unread, so they do not make
        /// `scan_complete` false -- a flag that is false for every `all` scan
        /// would say nothing, which is why the summary boolean on
        /// `mail_get_source` was removed. But leaving them unnamed is what let
        /// a nested `R4-PROBE-Deep/Trash` disappear from a scan that reported
        /// `scan_complete: true` and `skipped_mailboxes: []`, so they are
        /// named.
        var excluded: [String] = []
        var matchedMailbox = false

        /// Whether every mailbox in scope was actually read.
        ///
        /// `total_messages` and `total_matches` count what *was* read, so when
        /// this is false they are a floor rather than a total -- and a caller
        /// who does not know to look at `skipped_mailboxes` and
        /// `failed_accounts` reads a short count as a complete one. It is
        /// reported unconditionally, true or false: a flag that only appears
        /// when something is wrong is one a caller has to already suspect
        /// before it helps.
        ///
        /// A mailbox that *changed* under an unfiltered read is not in here. It
        /// was read, every row returned from it was then re-read by id, and the
        /// count is of ids that arrived in a single Apple Event -- so the answer
        /// is not short, and a flag saying it was would be false.
        ///
        /// Under a **query** it is, and that is the one thing the salvage cannot
        /// recover. The match decision is made against the subject and sender
        /// columns, which are exactly what has just been shown not to line up:
        /// a row that really matches can be filtered out under its neighbour's
        /// subject and never reach the re-read. Every row that does come back is
        /// verified, so nothing returned is wrong -- but the count is a floor,
        /// which is precisely what this flag means everywhere else.
        var scanComplete: Bool {
            skipped.isEmpty && failed.isEmpty && !(filtered && !changed.isEmpty)
        }

        /// What was not read, and what was read across a change, in words.
        ///
        /// Both belong in one place because both are answers to "how much of
        /// this can I lean on", and a caller reading a count needs them
        /// together.
        var coverageNote: String? {
            var parts: [String] = []
            if !skipped.isEmpty || !failed.isEmpty {
                var missed: [String] = []
                if !skipped.isEmpty { missed.append(skipped.joined(separator: "; ")) }
                if !failed.isEmpty { missed.append(failed.joined(separator: "; ")) }
                parts.append(
                    "Not every mailbox in scope was read, so the counts here are a floor rather than a total: "
                    + missed.joined(separator: "; ") + "."
                )
            }
            if !changed.isEmpty {
                let one = changed.count == 1
                var sentence = "\(changed.joined(separator: ", ")) changed while being read, so "
                    + "the columns a scan pairs by index could no longer be trusted to line up. "
                    + "Every row returned from \(one ? "it" : "them") was re-read message by message by its own id and "
                    + "carries that message's own subject, sender and date: \(reverified) re-read, "
                    + "\(dropped) let go because the message was no longer there, no longer in that mailbox, "
                    + "or no longer a match."
                sentence += filtered
                    ? " The match was decided against those columns, so a message that matches can have been passed over under its neighbour's subject: the count is a floor rather than a total, which is why scan_complete is false."
                    : " The counts above are of ids read in a single call and are unaffected."
                parts.append(sentence)
            }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }
    }

    /// Fetches the configured account names in one cheap call (~0.2s).
    /// `scopable` is passed straight through to the timeout message. Listing
    /// accounts has nothing to narrow when it is the whole request; when it is
    /// the first step of a scan, passing an `account` would skip it entirely.
    private static func accountNames(scopable: Bool, call: MailCall?) -> (names: [String], error: String?) {
        let script = """
        var mail = Application('Mail');
        var a = mail.accounts();
        var out = [];
        for (var i = 0; i < a.length; i++) out.push('' + a[i].name());
        JSON.stringify(out);
        """
        let (output, error) = runJXA(script, timeout: 30, scopable: scopable, call: call)
        if let error { return ([], error) }
        guard let data = output.data(using: .utf8),
              let names = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return ([], "could not parse account list from Mail")
        }
        return (names, nil)
    }

    /// Expands the `account` argument into scan targets. A named account scans
    /// only that account; omitting it scans every account plus the local
    /// On-My-Mac mailboxes -- or, when the call carries a resource scope,
    /// exactly the accounts that scope allows.
    ///
    /// **An omitted `account` resolves to the scope, not to everything.** That
    /// is ADR-011's reconciliation rule and it is the whole of finding 4: this
    /// function expanding an absent argument to `accountNames() + [nil]` is
    /// what made "read Bob's INBOX" mean "read both accounts and the local
    /// boxes". An explicit account the scope does not allow is refused rather
    /// than quietly narrowed, so an agent cannot build a false model of what
    /// it can reach and burn calls discovering the truth.
    ///
    /// `On My Mac` is nameable in `mail_accounts` and means the local pass,
    /// for the same reason it is nameable as an `account` argument (#54): the
    /// scan labels those rows with it, `mail_list_mailboxes` lists it, and
    /// relay cannot scope what the enumeration does not name. A scope that
    /// does not name it does not reach Mail's app-level mailboxes at all.
    ///
    /// A scoped call also spends no Apple Event here: the allowed list *is*
    /// the answer, so `mail.accounts()` is not read. An allowed name that no
    /// account carries is not silently dropped -- it becomes a target, and the
    /// scan reports it in `failed_accounts` the way any unreachable account is
    /// reported, which is the difference between a scope with a typo in it and
    /// a scope that quietly covers less than it says.
    ///
    /// Not private: mapping "On My Mac" onto the local pass is the whole of
    /// what makes those mailboxes scopable, and it is worth pinning without a
    /// mailbox.
    static func resolveTargets(account: String?, call: MailCall? = nil) -> (targets: [String?], failure: MCPCallResult?) {
        switch call?.scope.accountTargets(requested: account) ?? .unscoped {
        case .refuse(let message):
            return ([], scopeViolationResult(message))
        // Nothing account-shaped produces this today -- only `file_dirs`
        // carries a value macMCP can find unusable -- but it is a refusal
        // about the *scope* rather than about the caller, so it must never
        // wear the violation marker.
        case .misconfigured(let message):
            return ([], errorResult(message))
        case .use(let allowed):
            // `nil` is the local pass, so an allowed "On My Mac" is that pass.
            return (allowed.map { isLocalAccount($0) ? nil : $0 }, nil)
        case .unscoped:
            // `nil` is the local pass, so scoping to On My Mac is that pass alone.
            if let account { return ([isLocalAccount(account) ? nil : account], nil) }
            let (names, error) = accountNames(scopable: true, call: call)
            if let error { return ([], errorResult(error)) }
            return (names.map { Optional($0) } + [nil], nil)
        }
    }

    /// Runs one scan per account in its own osascript process, then merges.
    ///
    /// Per-account processes keep a wedged account from taking down the whole
    /// request: it lands in `failed` and the other accounts still return. Going
    /// finer than this (one process per mailbox) is counterproductive -- process
    /// startup is ~150ms, which across 90 mailboxes costs more than the scan.
    private static func scanAllAccounts(
        targets: [String?],
        mailbox: String,
        query: String?,
        searchRecipients: Bool,
        limit: Int,
        timeout: TimeInterval,
        call: MailCall,
        includeMessageID: Bool = false
    ) -> ScanOutcome {
        var outcome = ScanOutcome()
        outcome.filtered = query != nil
        // A `nil` target is Mail's local On-My-Mac mailboxes.
        for account in targets {
            let label = account ?? "On My Mac"
            // The budget belongs to the call, not to this account. Running out
            // is reported the way an account that timed out has always been
            // reported -- named in `failed`, which makes `scan_complete` false
            // and puts the reason in `note` -- rather than discarding the
            // accounts that were read.
            guard !call.isExhausted else {
                outcome.failed.append("\(label): \(call.skipReason(scopable: true))")
                continue
            }
            let script = """
            var mail = Application('Mail');
            \(scanScriptJXA(
                account: account,
                mailbox: mailbox,
                query: query,
                searchRecipients: searchRecipients,
                limit: limit,
                scopeAccounts: allowedList(call.scope.accountsAccess),
                scopeMailboxes: allowedList(call.scope.mailboxesAccess),
                includeMessageID: includeMessageID
            ))
            """
            let (output, error) = runJXA(script, timeout: timeout, scopable: true, call: call)
            if let error {
                outcome.failed.append("\(label): \(error)")
                continue
            }
            guard let data = output.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                outcome.failed.append("\(label): could not parse scan result")
                continue
            }
            outcome.rows.append(contentsOf: obj["rows"] as? [[String: Any]] ?? [])
            outcome.total += obj["total"] as? Int ?? 0
            outcome.messagesScanned += obj["messages_scanned"] as? Int ?? 0
            outcome.scanned.append(contentsOf: obj["scanned"] as? [String] ?? [])
            outcome.skipped.append(contentsOf: obj["skipped"] as? [String] ?? [])
            outcome.changed.append(contentsOf: obj["changed"] as? [String] ?? [])
            outcome.reverified += obj["reverified"] as? Int ?? 0
            outcome.dropped += obj["dropped"] as? Int ?? 0
            outcome.excluded.append(contentsOf: obj["excluded"] as? [String] ?? [])
            if (obj["matched"] as? Int ?? 0) > 0 { outcome.matchedMailbox = true }
        }
        sortNewestFirst(&outcome.rows)
        return outcome
    }

    /// Sorts rows newest-first. `Array.sort` is not stable, so id breaks ties:
    /// without it the mailbox a duplicated message is attributed to changes
    /// between otherwise identical calls.
    private static func sortNewestFirst(_ rows: inout [[String: Any]]) {
        rows.sort { a, b in
            let ta = a["t"] as? Double ?? 0
            let tb = b["t"] as? Double ?? 0
            if ta != tb { return ta > tb }
            return (a["id"] as? String ?? "") < (b["id"] as? String ?? "")
        }
    }

    /// Drops the internal sort key, removes ids seen in an earlier mailbox, and
    /// applies the caller's limit. Rows arrive newest-first, so the copy kept is
    /// the newest one.
    private static func presentRows(_ rows: [[String: Any]], limit: Int) -> [[String: Any]] {
        let cap = max(limit, 0)
        var seen = Set<String>()
        var out: [[String: Any]] = []
        out.reserveCapacity(min(rows.count, cap))
        for row in rows {
            if out.count >= cap { break }
            if let id = row["id"] as? String, !seen.insert(id).inserted { continue }
            var copy = row
            copy.removeValue(forKey: "t")
            out.append(copy)
        }
        return out
    }

    /// The two error paths every scan-backed handler shares. Returns nil when
    /// the scan produced something worth reporting.
    static func scanFailure(
        _ outcome: ScanOutcome,
        targets: [String?],
        mailbox: String,
        scope: MailScope = .none
    ) -> MCPCallResult? {
        if !targets.isEmpty && outcome.failed.count == targets.count {
            return errorResult("scan failed for every account — \(outcome.failed.joined(separator: "; "))")
        }
        // Anything below only fires when *no* mailbox was read at all: a scan
        // that read one mailbox of two is an answer, and `scan_complete` plus
        // `note` are what say it is short. `scanned` non-empty also implies the
        // requested mailbox matched somewhere, so the two conditions cannot
        // both be live.
        guard outcome.scanned.isEmpty else { return nil }

        let named = mailbox.lowercased() != "all"
        var unread: [String] = []
        if !outcome.skipped.isEmpty { unread.append(outcome.skipped.joined(separator: "; ")) }
        if !outcome.failed.isEmpty { unread.append(outcome.failed.joined(separator: "; ")) }

        // Nothing went wrong; the scope really was empty. A named mailbox that
        // matched nothing anywhere is the one definitive negative here, and it
        // is definitive precisely because every account was read.
        if unread.isEmpty {
            guard !outcome.matchedMailbox else { return nil }
            if named {
                return errorResult(
                    "no mailbox named \"\(mailbox)\" found — use mail_list_mailboxes to see available names, or pass mailbox \"all\""
                )
            }
            // A resource scope that matches no mailbox Mail holds is the same
            // shape of wrong answer, arriving by a different route: `all`
            // resolves to the scope, the scope names (say) `Inbox` where Mail
            // has `INBOX`, nothing intersects, and the caller is handed
            // `total_messages: 0` with `scan_complete: true` -- an affirmative
            // claim that the mailboxes it may read are empty. The accounts
            // *were* read, so this is not a coverage failure and not a
            // boundary being probed either: it is a scope that reaches
            // nothing, which is worth saying once rather than letting an
            // operator's typo read as an empty mailbox.
            if case .allowed(let allowed) = scope.mailboxesAccess {
                return errorResult(
                    "none of the mailboxes this client may reach (\(allowed.joined(separator: ", "))) "
                    + "exists in the account(s) that were read. Nothing was read, so a count of 0 here would be a "
                    + "claim that those mailboxes are empty rather than a report that none of them was found. "
                    + "Check the mailbox paths in the access profile against mail_list_mailboxes."
                )
            }
            return nil
        }

        // Part of the scope went unread, so "no mailbox named X" would be a
        // definitive negative built on an account nobody looked in -- and
        // reporting nothing as `total_messages: 0` beside `isError: false`
        // would be an affirmative claim that the scope is empty. Whatever the
        // mix, every reason is named: a scan where one account timed out and
        // one mailbox would not hold still used to mention only the second.
        let opening = (named && !outcome.matchedMailbox)
            ? "no mailbox named \"\(mailbox)\" was found in the part of the scope that could be read, and the rest of it could not be read"
            : "no mailbox in scope could be read"
        return errorResult(
            "\(opening) — \(unread.joined(separator: "; ")). "
            + "Nothing was read, so a count of 0 here would be a claim that there is nothing there rather than a report that nothing was looked at. "
            + "Most of these conditions are transient: try again in a moment, or narrow the scope."
        )
    }

    /// How many times a by-Message-ID lookup will re-read a mailbox that changed
    /// underneath it. The same allowance the scan takes, for the same reason: a
    /// mailbox changing under a read is a moment, not a state.
    private static let findAttempts = 3

    /// How many times a script that **changes** something may be re-run.
    ///
    /// Zero, and that is the whole point. `runJXAData` retries by running the
    /// *entire* script again, so a -1728 raised after `found.mailbox =
    /// destMbox` has already executed re-runs the move. Same-account that is
    /// merely wasteful; across accounts the move is a re-upload and the
    /// numeric id does not survive it, so the retry's `findMessageJXA` finds
    /// nothing and the caller is told "message not found with id: N" for a
    /// move that succeeded. `mail_send` and `mail_create_draft` have always
    /// passed 0 for the same reason; `mail_move` and `mail_mark_read` were
    /// left on the default.
    static let mutatingRetries = 0

    /// What a caller's `message_id` can be matched against.
    enum MessageHandle: Equatable {
        /// Mail's own numeric message id.
        case numeric(Int)
        /// An RFC 5322 Message-ID header value, angle brackets stripped.
        case rfc(String)
        /// Neither, so no message can carry it.
        case unmatchable
    }

    /// Classifies a `message_id` argument. Not private so the classification can
    /// be pinned without a mailbox.
    ///
    /// Angle brackets are optional -- `<x@y>` and `x@y` are the same handle. An
    /// identifier that is neither a plain integer nor something with an `@` in it
    /// is `unmatchable` rather than "search for it anyway": the old code compared
    /// such a string against the numeric id column, which could never match, so
    /// this is the same answer arrived at without the search. The integer has to
    /// round-trip, so `0123` stays unmatchable exactly as it was before rather
    /// than quietly becoming 123.
    static func messageHandle(_ raw: String) -> MessageHandle {
        var bare = raw
        if bare.hasPrefix("<") { bare.removeFirst() }
        if bare.hasSuffix(">") { bare.removeLast() }
        if let numeric = Int(bare), String(numeric) == bare { return .numeric(numeric) }
        if bare.contains("@") { return .rfc(bare) }
        return .unmatchable
    }

    /// JXA snippet that binds `found` to one message, plus `foundAccount` and
    /// `foundMailbox` saying where it is. `found` is null when nothing matched.
    ///
    /// **`found` is bound by identity, never by position** -- issue #50. This
    /// used to end with `found = subset[i].mbox.messages[k]`, an index into a
    /// bulk id column. JXA re-resolves a specifier on *every* property access
    /// rather than snapshotting the object, so that `found` meant "whatever is
    /// at position k right now" and each read off it could land on a different
    /// message than the last one did. Measured on the fixture at ~3,000 messages
    /// with continuous delivery, `mail_get_email` was wrong in 26 of 60 calls,
    /// and in 18 of those it returned the right id, the right subject and the
    /// right `rfc_message_id` beside **another message's body** -- a shape
    /// nothing in the response lets a caller detect. `mail_move` was worse
    /// still: it resolves the destination mailbox between reading the id and
    /// assigning `found.mailbox`, and reported no id at all.
    ///
    /// `messages.byId()` is the fix. It re-resolves on every access too, but by
    /// id, so it answers for the same message every time or raises. Two things
    /// about it, both measured against Mail 16:
    ///
    /// * Resolution is **global**, not scoped to the collection the specifier
    ///   hangs off: an id from Bob's INBOX resolves through Alice's, and the
    ///   message's own `mailbox` (and `mailbox.account`) says where it really
    ///   is. So a numeric lookup needs no mailbox enumeration at all -- it is
    ///   one Apple Event to resolve and two to locate, against one bulk id
    ///   column per mailbox before. On a 3,887-message mailbox that is ~11ms
    ///   against 54ms for the column it replaces.
    /// * A local On My Mac mailbox raises on `.account`, which is how the two
    ///   are told apart.
    ///
    /// An RFC Message-ID cannot be resolved that way -- Mail indexes messages by
    /// its own id -- so that path still reads a column to translate the header
    /// value into a numeric id, then binds by that id and **asks the bound
    /// message for its own Message-ID**. Whatever the two columns did between
    /// them, a shifted pairing cannot get past a message answering for itself.
    ///
    /// Matching an RFC Message-ID matters for drafts on IMAP accounts: saving a
    /// draft uploads it, the server hands back its own copy, and Mail's numeric
    /// id for the local one is dead within seconds -- while the Message-ID header
    /// survives the round trip.
    /// Not private: the binding this establishes is the whole of #50, and it
    /// can only be pinned by running the generated script against a mailbox that
    /// changes between two reads of the message it bound.
    static func findMessageJXA(
        account: String?,
        mailbox: String,
        messageId: String,
        /// The accounts and mailbox paths this call may reach (ADR-011), or
        /// `nil` for each that is not in play.
        ///
        /// **The check is necessarily post-hoc, and that is not a weakness.**
        /// `messages.byId` resolves globally -- an id from Bob's INBOX
        /// resolves through Alice's, through `mail.inbox`, and through a local
        /// On-My-Mac box -- so there is no collection to scope the *search* to.
        /// What settles it is `fmLocate`, which asks the bound message where
        /// it is, and that is a stronger answer than a scoped search would
        /// have been: it is read off the message rather than off whatever
        /// specifier reached it.
        ///
        /// Both halves are checked. Comparing the mailbox **name** alone is a
        /// bug that has already shipped here once -- every account has an
        /// `INBOX`, so a message that moved `Alice:INBOX` -> `Bob:INBOX` passed
        /// a name-only check and had its body returned under a row saying
        /// `"account": "Alice"`.
        scopeAccounts: [String]? = nil,
        scopeMailboxes: [String]? = nil
    ) -> String {
        let accountExpr = account.map { "'\(escapeJSString($0))'" } ?? "null"
        // Naming an account that does not exist is a different answer from not
        // finding the message in it. The numeric path no longer walks the
        // accounts to build a search scope, so it has to ask on its own account.
        let accountCheck = account.flatMap { account -> String? in
            // On My Mac is not in `mail.accounts()` -- it is the absence of one --
            // but it is a name every other mail tool accepts, so it is not a miss.
            if isLocalAccount(account) { return nil }
            return """
            (function() {
                var known = mail.accounts.name();
                for (var i = 0; i < known.length; i++) {
                    if (scopeFold(known[i]) === scopeFold(FM_ACCOUNT)) return;
                }
                throw new Error('account not found: \(escapeJSString(account))');
            })();
            """
        } ?? ""

        let preamble = """
    \(boundByNameJXA)
    \(scopeFoldJXA)
    var found = null; var foundAccount = null; var foundMailbox = null;
    var FM_ACCOUNT = \(accountExpr);
    function fmBare(v) { return v == null ? null : ('' + v).replace(/^</, '').replace(/>$/, ''); }
    // Where a message actually is, asked of the message rather than of the
    // collection it was reached through: `byId` resolves across every account,
    // so the specifier used to reach it says nothing about the answer.
    //
    // `mailbox` is the **path**, because the leaf name does not identify the
    // mailbox: an account holding `Projects/Archive` beside a top-level
    // `Archive` answered `"mailbox": "Archive"` for a message in either, and
    // that string is what `moved_from` reported and what a caller would pass
    // back as a scope. Walking the containers costs one Apple Event per level
    // plus one -- ~35ms for a top-level mailbox, ~80ms four deep.
    function fmLocate(msg) {
        var box = null;
        try { box = msg.mailbox; } catch (e) { return null; }
        var boxName = null;
        try { boxName = '' + box.name(); } catch (e) { return null; }
        // Whether the container walk succeeded travels with the answer.
        // Degrading to the leaf name and saying nothing was a hole: the leaf
        // name does not identify a mailbox -- an account holding
        // `Projects/Archive` beside a top-level `Archive` offers two of them
        // -- so a walk that lost a level to a rename or a delete handed
        // `fmScopeAllows` the string `Archive` for a message in
        // `Projects/Archive`, and a scope naming `Archive` admitted it. The
        // leaf is still what gets *reported* when there is no scope to check,
        // because a label is all it ever was there.
        var boxPath = mbPathOf(box);
        var pathKnown = boxPath !== null;
        if (!pathKnown) boxPath = boxName;
        // A local On My Mac mailbox has no account and raises here.
        var acctName = 'On My Mac';
        try { acctName = '' + box.account.name(); } catch (e) { acctName = 'On My Mac'; }
        return {account: acctName, mailbox: boxPath, leaf: boxName, pathKnown: pathKnown};
    }
    function fmInScope(at) {
        return FM_ACCOUNT === null
            || scopeFold(at.account) === scopeFold(FM_ACCOUNT);
    }
    // The relay-supplied resource scope, ANDed with the caller's own account
    // argument above rather than replacing it: they answer different
    // questions, and a caller narrowing further inside its own scope is
    // ordinary use.
    \(scopeMailboxAllowsJXA)
    var FM_SCOPE_ACCOUNTS = \(scopeArrayJXA(scopeAccounts));
    var FM_SCOPE_MAILBOXES = \(scopeMailboxRulesJXA(scopeMailboxes, scopeAccounts: scopeAccounts));
    // Set when a message was found and is not one this client may reach. It is
    // reported as a refusal rather than as "not found": a silent nothing lets
    // an agent build a false model of what it can reach, and the sentence
    // deliberately does not say where the message actually is.
    var FM_OUT_OF_SCOPE = false;
    // Set when the message was found but where it is could not be established
    // -- `mbPathOf` walks one container per level and an ancestor renamed or
    // deleted mid-walk loses it. That is a **transient failure to check**, not
    // a boundary being probed, so it is reported as an error the caller can
    // retry rather than as a violation: filling a security signal with races
    // is what ADR-011 decision 11 keeps a nonexistent mailbox out of it for.
    var FM_UNLOCATED = false;
    function fmAllowed(list, value) {
        if (list === null) return true;
        var v = scopeFold(value);
        for (var i = 0; i < list.length; i++) { if (list[i] === v) return true; }
        return false;
    }
    function fmScopeAllows(at) {
        if (!fmAllowed(FM_SCOPE_ACCOUNTS, at.account)) return false;
        if (FM_SCOPE_MAILBOXES === null) return true;
        // A scope is a list of **paths**, so a leaf name cannot be checked
        // against it. Refusing is the only honest answer: passing the leaf
        // through would let an out-of-scope `Projects/Archive` satisfy a scope
        // of `["Archive"]`, and silently allowing it is the one direction this
        // check must never fail in.
        if (!at.pathKnown) { FM_UNLOCATED = true; return false; }
        return scopeMailboxAllows(FM_SCOPE_MAILBOXES, at.account, at.mailbox);
    }
    function fmBind(msg, at) { found = msg; foundAccount = at.account; foundMailbox = at.mailbox; }
    \(accountCheck)
    """

        switch messageHandle(messageId) {
        case .unmatchable:
            // Nothing can carry this identifier, so `found` stays null and the
            // caller reports it not found -- the same answer the search used to
            // arrive at, without the Apple Events.
            return preamble

        case .numeric(let id):
            return """
    \(preamble)
    (function() {
        var byId = mail.inbox.messages.byId(\(id));
        var here = false;
        try { here = byId.exists(); } catch (e) { here = false; }
        if (!here) return;
        var at = fmLocate(byId);
        if (at === null || !fmInScope(at)) return;
        if (!fmScopeAllows(at)) { FM_OUT_OF_SCOPE = true; return; }
        fmBind(byId, at);
    })();
    """

        case .rfc(let rfcId):
            let escapedMailbox = escapeJSString(mailbox)
            let escapedRfc = escapeJSString(rfcId)
            return """
    \(collectBoxesJXA(account: account, varName: "fmBoxes"))
    \(preamble)
    // An RFC Message-ID cannot be resolved by id, so this path *does* read a
    // column out of every mailbox it searches -- which makes the scope a
    // question about where it may look, not only about what it may return.
    // Narrowed before the first column fetch for that reason.
    if (FM_SCOPE_ACCOUNTS !== null || FM_SCOPE_MAILBOXES !== null) {
        fmBoxes = fmBoxes.filter(function(b) {
            return fmAllowed(FM_SCOPE_ACCOUNTS, b.acctName) && scopeMailboxAllows(FM_SCOPE_MAILBOXES, b.acctName, b.path);
        });
    }
    (function() {
        var targetLC = scopeFold('\(escapedMailbox)');
        var TARGET = '\(escapedRfc)';
        function searchIn(subset) {
            for (var i = 0; i < subset.length; i++) {
                for (var attempt = 0; attempt < \(findAttempts); attempt++) {
                    var rfcs = null;
                    try { rfcs = subset[i].mbox.messages.messageId(); } catch (e) { break; }
                    var k = -1;
                    for (var r = 0; r < rfcs.length; r++) {
                        if (fmBare(rfcs[r]) === TARGET) { k = r; break; }
                    }
                    if (k < 0) break;
                    var ids = null;
                    try { ids = subset[i].mbox.messages.id(); } catch (e) { break; }
                    // Two Apple Events, so the mailbox can have changed between
                    // them. Nothing below trusts that it did not.
                    if (ids.length !== rfcs.length || ids[k] == null) continue;
                    var numeric = parseInt('' + ids[k], 10);
                    if (!isFinite(numeric)) continue;
                    var cand = mail.inbox.messages.byId(numeric);
                    var got = null;
                    try { got = cand.messageId(); } catch (e) { continue; }
                    // The message answering for itself. A pairing shifted by an
                    // arrival between the two columns fails here and is retried.
                    if (fmBare(got) !== TARGET) continue;
                    var at = fmLocate(cand);
                    if (at === null || !fmInScope(at)) continue;
                    if (!fmScopeAllows(at)) { FM_OUT_OF_SCOPE = true; return false; }
                    fmBind(cand, at);
                    return true;
                }
            }
            return false;
        }
        // The caller's `mailbox` is only a hint about where to look first, so
        // it matches either the identity (a path, and a bare name is a path
        // with one component) or the leaf name -- and a mailbox that could not
        // be identified at all is skipped rather than searched, since nothing
        // read out of it could be trusted.
        var named = []; var rest = [];
        for (var i = 0; i < fmBoxes.length; i++) {
            if (fmBoxes[i].mbox === null) continue;
            if (scopeFold(fmBoxes[i].path) === targetLC || scopeFold(fmBoxes[i].name) === targetLC) named.push(fmBoxes[i]); else rest.push(fmBoxes[i]);
        }
        if (!searchIn(named)) searchIn(rest);
    })();
    """
        }
    }

    /// The sentence for `found === null`, as a JavaScript expression.
    ///
    /// Two different answers wear the same shape, and telling them apart is
    /// the point. "Not found" is what a caller is owed when nothing carries
    /// the identifier; a message that exists and is outside this client's
    /// scope is a **refusal**, marked as such so relay can audit the probe,
    /// because a boundary that answers "not found" teaches an agent nothing
    /// and costs it calls discovering the truth. The sentence deliberately
    /// says only that the message is out of reach -- never which account or
    /// mailbox it is really in, which is the disclosure the scope exists to
    /// prevent.
    ///
    /// Not private: every caller of `findMessageJXA` reports this, and the two
    /// sentences are worth pinning without a mailbox.
    static func fmNotFoundJXA(messageId: String) -> String {
        let refusal = MailScopeRefusal.mark(
            "message \(messageId) is outside the accounts and mailboxes this client may reach"
        )
        // Three answers, and the third is neither of the other two. A message
        // whose mailbox could not be walked to the root was not shown to be
        // out of scope -- it was not checked at all -- so it is neither a
        // refusal to audit nor a miss, and saying either would be a claim
        // about a fact nobody established.
        let unlocated = "message \(messageId) was found, but the mailbox it is in could not be identified "
            + "-- a mailbox in the path above it was renamed or removed while it was being read -- so "
            + "whether this client may reach it could not be decided and nothing was done. This is "
            + "transient: try again in a moment."
        return "(FM_UNLOCATED ? '\(escapeJSString(unlocated))' : (FM_OUT_OF_SCOPE ? '\(escapeJSString(refusal))' : 'message not found with id: \(escapeJSString(messageId))'))"
    }

    /// JXA snippet resolving a mailbox *inside one account*, named by a
    /// JavaScript expression evaluated at run time.
    ///
    /// The run-time expression is the whole point. A destination mailbox has to
    /// be resolved relative to the account the message was actually found in,
    /// and that is only known once `findMessageJXA` has run — it comes back in
    /// `foundAccount`. Resolving by name across every account instead picks
    /// whichever account Mail happens to list first, which is how a message in
    /// Bob's INBOX ended up in *Alice's* Archive with the source copy gone:
    /// every account has an `Archive`, a `Sent`, a `Trash` and a `Drafts`, so
    /// the collision is the normal case rather than an unlucky one.
    ///
    /// **The same collision happens inside one account, and it used to be
    /// resolved by taking the first match.** Mail reports leaf names for a
    /// flattened tree, so an account holding `Projects/Archive` beside a
    /// top-level `Archive` offers two mailboxes called `Archive` — and Mail
    /// enumerates children before parents with the special mailboxes last, so
    /// "the first one" was systematically the nested one. Measured against the
    /// fixture: `mail_move` to `"Archive"` filed into `Projects/Archive`, and
    /// `mail_move` to `"Trash"` filed into `R4-PROBE-Deep/Trash` — a "delete
    /// this" that leaves the message undeleted in a user's project folder,
    /// reported as `{"mailbox": "Trash", "verified": true}`.
    ///
    /// Resolution is now in two steps, and neither of them guesses:
    ///
    /// 1. **An exact path wins.** A bare name is a path with one component, so
    ///    `Archive` names the mailbox at the root of the account and
    ///    `Projects/Archive` names the nested one. That is not a convention
    ///    invented here: it is how Mail's own `byName` reads the string, which
    ///    is why the resolved mailbox can then be *bound* by it. It also
    ///    answers the special-mailbox question without a special case — the
    ///    account's `Trash` wins over a user folder called `Trash` because it
    ///    is the one at the root, not because it is special.
    /// 2. **Otherwise the leaf name, and only when exactly one mailbox carries
    ///    it.** This is what lets `Sub` reach `Archive/Sub`, a mailbox no bare
    ///    name of Mail's own would resolve. When more than one carries it the
    ///    call is **refused and both paths are named**, in the same shape as
    ///    the refusal for a name no mailbox carries: filing into one of two
    ///    mailboxes is a coin toss whose result the caller cannot see, and the
    ///    caller can say which they meant with one more path component.
    ///
    /// Sets `<varName>` to the mailbox, `<varName>Account` to the account it
    /// came from and `<varName>Path` to the path that identifies it, so the
    /// caller can report where the message went and check it against what was
    /// asked for. Every list in an error message is a list of paths, because a
    /// list of leaf names is where this started: `Archive, ..., Archive`.
    ///
    /// The throw reaches the caller as prose because `runJXAData` unwraps
    /// osascript's wrapper (`scriptErrorMessage`); it used to arrive as
    /// `execution error: Error: Error: … (-2700)`.
    ///
    /// `scopeMailboxes` narrows what this resolves, at both steps, before an
    /// out-of-scope mailbox is considered at all -- which is the order the
    /// scan applies the same two rules in, and the two must agree or the same
    /// string means two mailboxes depending on which tool it was passed to.
    /// An exact out-of-scope path is resolved only as a **last** resort, so
    /// the caller gets the marked scope refusal `moveScriptJXA` raises before
    /// it mutates anything, rather than a "no such mailbox" that is both
    /// untrue and indistinguishable from a typo. What must not happen is the
    /// *listing* naming mailboxes this client may not reach -- that is the
    /// disclosure `mail_list_mailboxes` is scoped to prevent, and a wrong
    /// target_mailbox would have handed it over anyway.
    private static func mailboxInAccountJXA(
        mailbox: String,
        accountExpr: String,
        varName: String = "mbox",
        scopeAccounts: [String]? = nil,
        scopeMailboxes: [String]? = nil
    ) -> String {
        let escapedMailbox = escapeJSString(mailbox)
        return """
    \(boundByNameJXA)
    \(scopeFoldJXA)
    \(scopeMailboxAllowsJXA)
    var \(varName)Account = null;
    var \(varName)Path = null;
    var \(varName) = (function() {
        var wantName = scopeFold('\(escapedMailbox)');
        var wantAcct = \(accountExpr);
        var SCOPE_MAILBOXES = \(scopeMailboxRulesJXA(scopeMailboxes, scopeAccounts: scopeAccounts));
        function inScope(box, acctName) {
            return scopeMailboxAllows(SCOPE_MAILBOXES, acctName, box.path);
        }
        function reachable(boxes, acctName) { return boxes.filter(function(b) { return inScope(b, acctName); }); }
        // Name what the account does have, by path. The mailboxes are already
        // fetched by then, so it costs nothing, and "no mailbox named X" on its
        // own leaves a caller guessing at spelling, localisation and which
        // account owns the folder they meant.
        function pathList(boxes) {
            var names = [];
            for (var n = 0; n < boxes.length && n < 25; n++) names.push(boxes[n].path);
            if (boxes.length > names.length) names.push('...');
            return names.join(', ');
        }
        function pathsOf(boxes) {
            var names = [];
            for (var n = 0; n < boxes.length; n++) names.push('"' + boxes[n].path + '"');
            return names.join(' and ');
        }
        // **The scope is applied before the two resolution steps, not after
        // one of them.** The exact-path list used to be built from every
        // mailbox in the account while the leaf list was built from the
        // reachable ones, so an exact match anywhere beat a leaf match in
        // scope -- and the two ends of the same argument then disagreed:
        // the scan filters its mailboxes to the scope *first*, so under
        // `mail_mailboxes: ["Projects/Archive"]` a `mailbox: "Archive"` read
        // the nested one, while `mail_move target_mailbox: "Archive"` resolved
        // the top-level `Bob:Archive` and was refused naming a mailbox the
        // caller had never asked for, with the one it could reach unreachable
        // by that name. Within the scope, `Archive` means the one mailbox this
        // client may reach whose leaf name is Archive -- the same sentence the
        // scan's own comment makes -- so a name means the same mailbox to a
        // move as it does to a read.
        //
        // An exact path that exists but is out of scope is still resolved,
        // **last**, and only when nothing in scope carries the name. That is
        // what makes the refusal `moveScriptJXA` raises name the mailbox the
        // caller asked for rather than a "no such mailbox" that is both untrue
        // and indistinguishable from a typo.
        function pick(allBoxes, where, acctName) {
            var boxes = reachable(allBoxes, acctName);
            var exact = [], leaf = [], exactOutOfScope = [];
            for (var i = 0; i < allBoxes.length; i++) {
                if (allBoxes[i].element === null) continue;
                if (scopeFold(allBoxes[i].path) !== wantName) continue;
                if (inScope(allBoxes[i], acctName)) exact.push(allBoxes[i]); else exactOutOfScope.push(allBoxes[i]);
            }
            for (var j = 0; j < boxes.length; j++) {
                if (boxes[j].element === null) continue;
                if (scopeFold(boxes[j].path) !== wantName && scopeFold(boxes[j].name) === wantName) leaf.push(boxes[j]);
            }
            // Mail cannot produce two mailboxes at the same path -- siblings
            // are unique and `/` is its own separator -- so the ambiguity
            // branches are here because refusing costs nothing and resolving
            // one would be a guess.
            function ambiguousPath(hits) {
                throw new Error(where + ' has ' + hits.length + ' mailboxes at the path "\(escapedMailbox)"; it is ambiguous and nothing was done');
            }
            if (exact.length === 1) return exact[0];
            if (exact.length > 1) ambiguousPath(exact);
            if (leaf.length === 1) return leaf[0];
            if (leaf.length > 1) {
                throw new Error(where + ' has ' + leaf.length + ' mailboxes named "\(escapedMailbox)": ' + pathsOf(leaf)
                    + '. Name the one you mean by its full path -- nothing was done');
            }
            if (exactOutOfScope.length === 1) return exactOutOfScope[0];
            if (exactOutOfScope.length > 1) ambiguousPath(exactOutOfScope);
            throw new Error(where + ' has no mailbox named "\(escapedMailbox)"; it has: ' + pathList(boxes));
        }
        if (wantAcct !== null && scopeFold(wantAcct) !== 'on my mac') {
            var accts = boundByNameOrThrow(mail.accounts, 'the account list');
            for (var a = 0; a < accts.length; a++) {
                if (scopeFold(accts[a].name) === scopeFold(wantAcct)) {
                    var boxes = boundByNameOrThrow(accts[a].element.mailboxes, 'the mailbox list of account "' + accts[a].name + '"');
                    var hit = pick(boxes, 'account "' + accts[a].name + '"', accts[a].name);
                    \(varName)Account = accts[a].name;
                    \(varName)Path = hit.path;
                    return hit.element;
                }
            }
            throw new Error('account not found: ' + wantAcct);
        }
        var localBoxes = boundByNameOrThrow(mail.mailboxes, 'the mailbox list of On My Mac');
        var localHit = pick(localBoxes, 'On My Mac', 'On My Mac');
        \(varName)Account = 'On My Mac';
        \(varName)Path = localHit.path;
        return localHit.element;
    })();
    """
    }

    /// Returns JXA that resolves the sender address, plus the assignment that
    /// puts it on the message. `from` takes precedence over `account`.
    ///
    /// **Both forms are checked against the accounts Mail actually holds, and
    /// both refuse rather than fall back.** `from` used to be passed straight
    /// through to `msg.sender`, and Mail does not reject an address no account
    /// owns -- it quietly sends from the default account instead. A send with
    /// `from: "nosuch@relaytest.local"` therefore returned `{"status":
    /// "sent"}` and went out as `From: Alice Tester <alice@relaytest.local>`,
    /// Return-Path `alice@`, filed in Alice's Sent: a caller asking to send as
    /// one identity sent as another, with nothing in the response saying so
    /// and the message already gone. The `account` form has always thrown
    /// `account not found` for the same class of mistake; this is that
    /// refusal, for the other argument.
    ///
    /// The check runs **before** `mail.OutgoingMessage` is created, so a
    /// rejected sender leaves nothing behind at all -- no compose message, and
    /// therefore no draft for Mail to autosave.
    ///
    /// `emailAddresses()` is the right set to check against because it holds
    /// every address an account can send as, aliases included. A display name
    /// is allowed (`"A Tester" <alice@…>`): the address is what is matched,
    /// and the whole string is what is assigned, which is the form Mail wants.
    ///
    /// `senderAddr` is defined on every path, `null` when the caller named no
    /// sender, because `preSendGuardJXA` reads it back.
    ///
    /// Not private: whether an unowned sender is refused is a property of the
    /// generated script, and only running it can pin it.
    ///
    /// **`scopeAccounts` is a different question from ownership, and both are
    /// asked.** Mail owning an address says the message *can* go out as it;
    /// the scope says whether this client may be that identity. So an address
    /// Mail owns perfectly well is refused when its owning account is out of
    /// scope -- and the refusal is raised from inside the same walk, because
    /// which account owns an address is something only Mail can answer.
    ///
    /// **A call that names neither is the one that had to change most.** With
    /// no `from` and no `account`, Mail sends from its *default* account,
    /// which has nothing to do with what this client may reach: a Bob-scoped
    /// profile would have sent as Alice. Under a scope the sender is therefore
    /// resolved to the scope rather than left to Mail -- the single allowed
    /// account when there is one, a refusal naming them when there are
    /// several, since picking one would be macMCP choosing an identity on the
    /// caller's behalf, which is the substitution the paragraph above exists
    /// to rule out.
    static func senderJXA(
        from: String?,
        account: String?,
        scopeAccounts: [String]? = nil,
        scopeMailboxes: [String]? = nil,
        requiredMailbox: String? = nil
    ) -> (lines: String, prop: String) {
        let scopeSentinel = escapeJSString(MailScopeRefusal.sentinel)
        let mailboxGuardDecl: String
        if let requiredMailbox, scopeMailboxes != nil {
            let escapedReq = escapeJSString(requiredMailbox)
            mailboxGuardDecl = """
            \(scopeMailboxAllowsJXA)
            var SEND_SCOPE_MAILBOXES = \(scopeMailboxRulesJXA(scopeMailboxes, scopeAccounts: scopeAccounts));
            var SEND_REQUIRED_MAILBOX = '\(escapedReq)';
            function sendRequireMailbox(acctName, addr) {
                if (!scopeMailboxAllows(SEND_SCOPE_MAILBOXES, acctName, SEND_REQUIRED_MAILBOX)) {
                    throw new Error('\(scopeSentinel)a draft is saved in account "' + acctName
                        + '"\\'s "' + SEND_REQUIRED_MAILBOX
                        + '" mailbox, which is outside the mailboxes this client may reach; nothing was composed');
                }
                if (addr == null) return;
                var want = ('' + addr).trim().toLowerCase();
                var allAccts = mail.accounts();
                for (var k = 0; k < allAccts.length; k++) {
                    var nm = '' + allAccts[k].name();
                    if (scopeFold(nm) === scopeFold(acctName)) continue;
                    if (sendScopeAllows(nm) && scopeMailboxAllows(SEND_SCOPE_MAILBOXES, nm, SEND_REQUIRED_MAILBOX)) continue;
                    var others = null;
                    try { others = allAccts[k].emailAddresses(); } catch (e) { others = null; }
                    if (others === null) {
                        throw new Error('could not verify that address "' + want
                            + '" is not shared with another account outside the accounts or mailboxes allowed for "'
                            + SEND_REQUIRED_MAILBOX + '"; nothing was composed');
                    }
                    for (var j = 0; j < others.length; j++) {
                        if (('' + others[j]).trim().toLowerCase() === want) {
                            throw new Error('\(scopeSentinel)address "' + want
                                + '" is shared with another account outside the accounts or mailboxes allowed for "'
                                + SEND_REQUIRED_MAILBOX + '", so ownership is ambiguous; nothing was composed');
                        }
                    }
                }
            }
            """
        } else {
            mailboxGuardDecl = "function sendRequireMailbox() {}"
        }
        // Emitted by every branch below, so a scoped account walk reads the
        // same in all of them.
        let scopeDecl = """
        \(scopeFoldJXA)
        \(mailboxGuardDecl)
        var SEND_SCOPE_ACCOUNTS = \(scopeArrayJXA(scopeAccounts));
        function sendScopeAllows(name) {
            if (SEND_SCOPE_ACCOUNTS === null) return true;
            var n = scopeFold(name);
            for (var s = 0; s < SEND_SCOPE_ACCOUNTS.length; s++) { if (SEND_SCOPE_ACCOUNTS[s] === n) return true; }
            return false;
        }
        """
        if let from = from {
            let escapedFrom = escapeJSString(from)
            let wanted = escapeJSString(parseAddress(from).address.lowercased())
            let lines = """
            \(scopeDecl)
            var senderAddr = (function() {
                var want = '\(wanted)';
                var known = [];
                var outOfScope = false;
                var accts = mail.accounts();
                for (var i = 0; i < accts.length; i++) {
                    var addrs = [];
                    try { addrs = accts[i].emailAddresses(); } catch (e) { addrs = []; }
                    var mayUse = sendScopeAllows(accts[i].name());
                    for (var a = 0; a < addrs.length; a++) {
                        var one = ('' + addrs[a]).trim();
                        if (one.length === 0) continue;
                        // The addresses named in a refusal are the ones this
                        // client could actually have used; an account it may
                        // not send as is not a suggestion.
                        if (mayUse) known.push(one);
                        if (one.toLowerCase() !== want) continue;
                        if (mayUse) {
                            sendRequireMailbox('' + accts[i].name(), want);
                            return '\(escapedFrom)';
                        }
                        outOfScope = true;
                    }
                }
                if (outOfScope) {
                    throw new Error('\(scopeSentinel)the account that sends as "' + want + '" is outside the mail accounts this client may reach, so nothing was composed. It may send as: '
                        + (known.length ? known.join(', ') : '(no account it may reach has an address)'));
                }
                throw new Error('no account in Mail sends as "' + want + '", and Mail does not refuse an unknown sender -- it sends from the default account instead, so this would have gone out as someone else. Nothing was composed. Mail can send as: '
                    + (known.length ? known.join(', ') : '(no account has an address)'));
            })();
            """
            return (lines, "msg.sender = senderAddr;")
        }
        if let account = account {
            let escapedAccount = escapeJSString(account)
            let lines = """
            \(scopeDecl)
            var senderAddr = (function() {
                var accts = mail.accounts();
                for (var i = 0; i < accts.length; i++) {
                    if (scopeFold(accts[i].name()) === scopeFold('\(escapedAccount)')) {
                        if (!sendScopeAllows(accts[i].name())) {
                            throw new Error('\(scopeSentinel)account "\(escapedAccount)" is outside the mail accounts this client may reach, so nothing was composed');
                        }
                        var addrs = accts[i].emailAddresses();
                        if (addrs.length > 0) {
                            sendRequireMailbox('' + accts[i].name(), addrs[0]);
                            return addrs[0];
                        }
                        throw new Error('account has no email addresses: \(escapedAccount)');
                    }
                }
                throw new Error('account not found: \(escapedAccount)');
            })();
            """
            return (lines, "msg.sender = senderAddr;")
        }
        // No sender named. Unscoped, Mail uses its default account, which is
        // the right answer for a caller with one account -- `senderAddr` is
        // still declared so the guard has something to read, and the account
        // the message really went out from is reported back either way.
        //
        // Scoped, Mail's default is not an answer to anything the caller
        // asked, so the identity is resolved to the scope instead.
        if scopeAccounts == nil {
            guard requiredMailbox != nil, scopeMailboxes != nil else {
                return ("var senderAddr = null;", "")
            }
            let lines = """
            \(scopeDecl)
            var senderAddr = (function() {
                var accts = mail.accounts();
                var eligible = [];
                var allAllowed = accts.length > 0;
                for (var i = 0; i < accts.length; i++) {
                    if (scopeMailboxAllows(SEND_SCOPE_MAILBOXES, '' + accts[i].name(), SEND_REQUIRED_MAILBOX)) {
                        eligible.push(accts[i]);
                    } else {
                        allAllowed = false;
                    }
                }
                if (allAllowed) return null;
                if (eligible.length === 0) {
                    throw new Error('\(scopeSentinel)none of Mail\\'s accounts may write to "' + SEND_REQUIRED_MAILBOX + '" under this client\\'s mail_mailboxes scope, so nothing was composed');
                }
                if (eligible.length > 1) {
                    var names = [];
                    for (var n = 0; n < eligible.length; n++) names.push('' + eligible[n].name());
                    throw new Error('\(scopeSentinel)this client may write "' + SEND_REQUIRED_MAILBOX + '" in more than one account (' + names.join(', ')
                        + ') and named neither `from` nor `account`. Name one -- nothing was composed');
                }
                var addrs = eligible[0].emailAddresses();
                if (addrs.length > 0) {
                    sendRequireMailbox('' + eligible[0].name(), addrs[0]);
                    return addrs[0];
                }
                throw new Error('account has no email addresses: ' + eligible[0].name());
            })();
            """
            return (lines, "if (senderAddr !== null) msg.sender = senderAddr;")
        }
        let named = (scopeAccounts ?? []).map { "\"\($0)\"" }.joined(separator: ", ")
        let lines = """
        \(scopeDecl)
        var senderAddr = (function() {
            var allowed = [];
            var accts = mail.accounts();
            for (var i = 0; i < accts.length; i++) {
                if (sendScopeAllows(accts[i].name())) allowed.push(accts[i]);
            }
            if (allowed.length === 0) {
                throw new Error('\(scopeSentinel)Mail holds none of the accounts this client may send as (\(escapeJSString(named))), so nothing was composed');
            }
            if (allowed.length > 1) {
                var names = [];
                for (var n = 0; n < allowed.length; n++) names.push('' + allowed[n].name());
                throw new Error('\(scopeSentinel)this client may send as more than one account (' + names.join(', ')
                    + ') and named neither `from` nor `account`. Mail would have used its own default account, which need not be one of those. Name one -- nothing was composed');
            }
            var addrs = allowed[0].emailAddresses();
            if (addrs.length > 0) {
                sendRequireMailbox('' + allowed[0].name(), addrs[0]);
                return addrs[0];
            }
            throw new Error('account has no email addresses: ' + allowed[0].name());
        })();
        """
        return (lines, "msg.sender = senderAddr;")
    }

    // MARK: - Tool Handlers

    /// **An enumerator is scoped too** (ADR-011). Listing the machine's real
    /// account names to a confined client is a disclosure in itself, and it is
    /// also how that client learns what to try next -- so this reports the
    /// intersection of what Mail holds with what the client may reach, and
    /// nothing else.
    ///
    /// The intersection, rather than the scope's own list echoed back: an
    /// account named in a profile that Mail does not hold is not an account,
    /// and answering with it would send the caller looking for something that
    /// is not there.
    private static func listAccounts(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        let call = MailCall.forArguments(args, default: Budget.listAccounts, meta: ctx.meta)
        // It takes no `account` and no `mailbox`, so there is nothing to
        // reconcile -- but it is a `mail_*` tool and both operator fields
        // declare `applies_to: ["mail_*"]`, so the presence check governs it
        // exactly as it governs every other one. It used to consult
        // `mail_accounts` alone and never `mail_mailboxes`; relay's own
        // presence check covered the difference, which is the dependency
        // decision 4 exists to remove.
        if let refusal = scopeRefusal(for: ctx, call: call, accountKeys: [], mailboxKeys: []) { return refusal }
        // `scopable: false`: there is no account, no mailbox and no limit to
        // pass, so "narrow the scope" would be advice the caller cannot follow.
        // `timeout_seconds` is not scope -- it says how long to wait, not what
        // to wait for.
        let (names, error) = accountNames(scopable: false, call: call)
        if let error { return mailError(error) }
        guard let allowed = allowedList(call.scope.accountsAccess) else { return jsonResult(names) }
        return jsonResult(names.filter { MailScope.names($0, oneOf: allowed) })
    }

    /// Lists every mailbox a scan can reach, which now includes Mail's
    /// app-level ones (#54).
    ///
    /// It used to enumerate `mail.accounts()` and nothing else, while
    /// `mail.mailboxes()` on the same machine held `Recovered Messages (Alice)`,
    /// `SendLater`, `Outbox` and `Deleted Messages`. The scan covers those and
    /// labels their rows `On My Mac:<mailbox>`, so a caller could be handed a
    /// row from a mailbox the only enumeration tool said did not exist -- and
    /// could not ask for it by name, because nothing told them the name and no
    /// `account` value reached it.
    ///
    /// The entry is emitted whether or not there are any: "this account holds no
    /// mailboxes" is an answer, and omitting it puts a caller back to having to
    /// know the name before they can ask.
    ///
    /// **What it lists are paths.** Mail flattens the tree and reports leaf
    /// names, so this used to answer with `Archive, ..., Archive` and
    /// `Drafts, ..., Drafts` — two entries a caller cannot tell apart, for two
    /// different mailboxes — beside a `Sub` and an `L4` that no other tool
    /// would resolve, because a bare leaf name reaches a nested mailbox only
    /// when it is the only one of its kind. Every name here is now the string
    /// that identifies the mailbox and that every other mail tool accepts as
    /// `mailbox`, `source_mailbox` or `target_mailbox`.
    ///
    /// **One account that will not hold still costs that account and nothing
    /// else.** The listing used to throw out of the loop, so a single busy
    /// account returned `the mailbox list kept changing while it was being
    /// read` in place of every other account's mailboxes -- and this is the
    /// tool a caller consults to find out what to pass as `mailbox` anywhere
    /// else. Such an account is carried with an empty list and an `unread`
    /// sentence saying why, which is the shape the scan uses for
    /// `skipped_mailboxes`. Naming one account is different: there is nothing
    /// left to degrade to, so that path still refuses.
    private static func listMailboxes(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        let account = args?["account"]?.stringValue
        let call = MailCall.forArguments(args, default: Budget.listMailboxes, meta: ctx.meta)
        // **Both levels are filtered.** This is the discovery tool: every
        // `mailbox`, `source_mailbox` and `target_mailbox` a caller passes
        // anywhere else is a string they got from here, so an unfiltered
        // listing is both a disclosure of the machine's real folder names and
        // the map a confined client would use to plan around its confinement.
        if let refusal = scopeRefusal(for: ctx, call: call, mailboxKeys: []) { return refusal }
        // Naming an account is the only narrowing this tool offers, so once one
        // has been given there is nothing left to suggest.
        let (output, error) = runJXA(
            """
            var mail = Application('Mail');
            \(listMailboxesScriptJXA(
                account: account,
                scopeAccounts: allowedList(call.scope.accountsAccess),
                scopeMailboxes: allowedList(call.scope.mailboxesAccess)
            ))
            """,
            scopable: account == nil,
            call: call
        )
        if let error { return mailError(error) }
        return textResult(output)
    }

    /// The listing script, minus the `var mail = Application('Mail');` line.
    ///
    /// Not private: the degrade-per-account behaviour lives in the generated
    /// JavaScript, so a test has to run it against the stub.
    static func listMailboxesScriptJXA(
        account: String?,
        scopeAccounts: [String]? = nil,
        scopeMailboxes: [String]? = nil
    ) -> String {
        // One bulk build per collection rather than a `mailboxes[i].name()`
        // walk. The walk was one Apple Event per mailbox -- 436ms against 15ms
        // for Bob's 30 -- and it had no try/catch, so a mailbox vanishing
        // mid-walk cost the caller the whole listing including the accounts
        // already enumerated.
        let pathsOf = """
        \(scopeFoldJXA)
        \(scopeMailboxAllowsJXA)
        var SCOPE_ACCOUNTS = \(scopeArrayJXA(scopeAccounts));
        var SCOPE_MAILBOXES = \(scopeMailboxRulesJXA(scopeMailboxes, scopeAccounts: scopeAccounts));
        function scopeAllows(list, value) {
            if (list === null) return true;
            var v = scopeFold(value);
            for (var i = 0; i < list.length; i++) { if (list[i] === v) return true; }
            return false;
        }
        function pathsOf(collection, acctName) {
            var bound = boundByName(collection);
            if (bound === null) throw new Error('the mailbox list kept changing while it was being read; try again in a moment');
            var out = [];
            for (var i = 0; i < bound.length; i++) {
                if (!scopeMailboxAllows(SCOPE_MAILBOXES, acctName, bound[i].path)) continue;
                out.push(bound[i].path);
            }
            return out;
        }
        // One account that will not hold still costs that account's listing and
        // nothing else. Throwing out of the loop cost the caller every account
        // already enumerated -- the same all-or-nothing this file rejects
        // everywhere else (`boundByNameOrReport`, `skipped_mailboxes`) -- and
        // this is the discovery tool every other mail tool's `mailbox` argument
        // depends on, so it is the costliest place to keep it. What could not
        // be read is named as `unread` rather than shown as an empty account,
        // because "this account holds no mailboxes" is a different answer.
        function listingFor(collection, acctName) {
            try {
                return {mailboxes: pathsOf(collection, acctName)};
            } catch (err) {
                var m = err == null ? '' : ('' + (err.message == null ? err : err.message));
                return {mailboxes: [], unread: m.length === 0 ? 'it could not be read' : m};
            }
        }
        """
        let script: String
        if let account, isLocalAccount(account) {
            script = """
            \(boundByNameJXA)
            \(pathsOf)
            JSON.stringify(pathsOf(mail.mailboxes, '\(escapeJSString(localAccountName))'));
            """
        } else if let account {
            let escaped = escapeJSString(account)
            script = """
            \(boundByNameJXA)
            \(pathsOf)
            (function() {
                var accts = boundByNameOrThrow(mail.accounts, 'the account list');
                for (var i = 0; i < accts.length; i++) {
                    if (scopeFold(accts[i].name) === scopeFold('\(escaped)')) {
                        return JSON.stringify(pathsOf(accts[i].element.mailboxes, accts[i].name));
                    }
                }
                throw new Error('account not found: \(escaped)');
            })();
            """
        } else {
            script = """
            \(boundByNameJXA)
            \(pathsOf)
            var accts = boundByNameOrThrow(mail.accounts, 'the account list');
            var results = [];
            for (var i = 0; i < accts.length; i++) {
                if (!scopeAllows(SCOPE_ACCOUNTS, accts[i].name)) continue;
                var one = listingFor(accts[i].element.mailboxes, accts[i].name);
                results.push({account: accts[i].name, mailboxes: one.mailboxes, unread: one.unread});
            }
            // On My Mac is an account name every mail tool accepts, so it is
            // subject to the account scope like any other -- and, unlike the
            // rest, it is emitted even when it holds nothing, because "this
            // account holds no mailboxes" is an answer and omitting it puts a
            // caller back to having to know the name before they can ask.
            if (scopeAllows(SCOPE_ACCOUNTS, '\(escapeJSString(localAccountName))')) {
                var local = listingFor(mail.mailboxes, '\(escapeJSString(localAccountName))');
                results.push({account: '\(escapeJSString(localAccountName))', mailboxes: local.mailboxes, unread: local.unread});
            }
            JSON.stringify(results);
            """
        }
        return script
    }

    // MARK: - context/enumerate (ADR-011 decision 6)

    /// The account-name -> `context/enumerate` entry shape: `On My Mac`
    /// (CLAUDE.md: "an account name every mail tool accepts") appended when
    /// Mail's own list did not already carry it.
    ///
    /// Pure and therefore testable without a mailbox or even `osascript` --
    /// which matters here specifically, because "does `On My Mac` still need
    /// appending" is exactly the kind of thing a rename or a future Mail that
    /// starts listing it itself would break silently, with the effect showing
    /// up only as a picker entry that quietly duplicated or vanished.
    static func accountEnumerationEntries(fromNames names: [String]) -> [(value: String, label: String)] {
        var all = names
        if !all.contains(where: isLocalAccount) { all.append(localAccountName) }
        return all.map { (value: $0, label: $0) }
    }

    /// Every account Mail holds, plus `On My Mac`, unscoped -- this is the
    /// operator listing what exists on the host, not a client reading what it
    /// may reach.
    static func enumerateMailAccounts() -> ScopeEnumeration {
        let call = MailCall(budget: Budget.listAccounts)
        let (names, error) = accountNames(scopable: false, call: call)
        if let error { return ([], error) }
        return (accountEnumerationEntries(fromNames: names), nil)
    }

    /// Filters and labels the rows `listMailboxesScriptJXA`'s "everything"
    /// branch produces (`[{account, mailboxes: [path, ...]}]`) into
    /// `context/enumerate` entries, keeping only the accounts named in
    /// `accountFilter` (case-insensitively) when it is non-nil *and*
    /// non-empty -- an empty array means "every account" exactly as absent
    /// does, per the wire contract's "no values means all accounts", and the
    /// two must not be allowed to drift apart into "empty means nothing
    /// matches".
    ///
    /// Pure and therefore testable without a mailbox: the filter and the
    /// label format are the entirety of what this endpoint adds on top of
    /// the bytes `listMailboxesScriptJXA` already produces and already has
    /// its own hermetic tests for.
    static func mailboxEnumerationEntries(
        fromRows rows: [[String: Any]],
        accountFilter: [String]?
    ) -> [(value: String, label: String)] {
        let wanted: Set<String>? = (accountFilter?.isEmpty == false)
            ? Set(accountFilter!.map { $0.lowercased() })
            : nil
        var entries: [(value: String, label: String)] = []
        for row in rows {
            guard let account = row["account"] as? String else { continue }
            if let wanted, !wanted.contains(account.lowercased()) { continue }
            for path in row["mailboxes"] as? [String] ?? [] {
                entries.append((value: path, label: "\(path) (\(account))"))
            }
        }
        return entries
    }

    /// Every mailbox path in every account (`On My Mac` included), filtered
    /// to `accountFilter` when the operator has already chosen one or more
    /// accounts in the picker (`values.mail_accounts`, per `depends_on`).
    ///
    /// This runs the same "everything" branch of `listMailboxesScriptJXA`
    /// that an unscoped, account-less `mail_list_mailboxes` runs -- one
    /// Apple Event per account, cheap on any real machine -- and filters the
    /// rows in Swift (`mailboxEnumerationEntries`), rather than adding a
    /// second script path that accepts a list of accounts:
    /// `listMailboxesScriptJXA` only ever knew how to enumerate "one account"
    /// or "every account", and the picker's dependent field needs "these
    /// several", which is a filter over "every account" and not a new case
    /// in the generator.
    static func enumerateMailMailboxes(accountFilter: [String]?) -> ScopeEnumeration {
        let call = MailCall(budget: Budget.listMailboxes)
        let script = """
        var mail = Application('Mail');
        \(listMailboxesScriptJXA(account: nil))
        """
        let (output, error) = runJXA(script, scopable: false, call: call)
        if let error { return ([], error) }
        guard let data = output.data(using: .utf8),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return ([], "could not parse mailbox list from Mail")
        }
        return (mailboxEnumerationEntries(fromRows: rows, accountFilter: accountFilter), nil)
    }

    /// How much wider than `limit` an `unreviewed_only` scan asks the Mail
    /// side for, to leave room for rows the cache is about to filter back
    /// out. Mirrors the same widen-then-filter shape `mail_search`'s body
    /// sweep already uses for the same reason: a scan reads whole columns
    /// regardless of how many rows are kept, so widening costs no extra Apple
    /// Events, only more rows carried through the filter in Swift.
    private static func unreviewedScanWindow(_ limit: Int) -> Int {
        min(max(limit * 4, 100), 2000)
    }

    private static func getEmails(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        let limit = max(args?["limit"]?.intValue ?? 10, 0)
        let account = args?["account"]?.stringValue
        let unreviewedOnly = args?["unreviewed_only"]?.boolValue ?? false
        let call = MailCall.forArguments(args, default: Budget.getEmails, meta: ctx.meta)
        let mailbox = scopedMailboxArgument(args?["mailbox"]?.stringValue, default: "INBOX", call: call)
        if let refusal = scopeRefusal(for: ctx, call: call) { return refusal }

        let (targets, targetError) = resolveTargets(account: account, call: call)
        if let targetError { return targetError }

        let scanLimit = unreviewedOnly ? unreviewedScanWindow(limit) : limit
        let outcome = scanAllAccounts(
            targets: targets,
            mailbox: mailbox,
            query: nil,
            searchRecipients: false,
            limit: scanLimit,
            timeout: defaultTimeout,
            call: call,
            includeMessageID: unreviewedOnly
        )

        if let failure = scanFailure(outcome, targets: targets, mailbox: mailbox, scope: call.scope) { return failure }

        var rows = outcome.rows
        var shortfall = false
        if unreviewedOnly {
            let projectID = projectID(from: ctx.meta)
            // Rows without a message the cache can identify are kept rather
            // than dropped -- a message this cannot check the review state
            // of must not silently disappear from what the caller sees.
            var byAccount: [String: [String]] = [:]
            for row in rows {
                guard let acct = row["account"] as? String,
                      let rfcId = row["rfc_message_id"] as? String, !rfcId.isEmpty else { continue }
                byAccount[acct, default: []].append(rfcId)
            }
            var unreviewedIDs: Set<String> = []
            for (acct, ids) in byAccount {
                unreviewedIDs.formUnion(MailScanCache.unreviewed(projectID: projectID, account: acct, messageIDs: ids))
            }
            let before = rows.count
            rows = rows.filter { row in
                guard let rfcId = row["rfc_message_id"] as? String, !rfcId.isEmpty else { return true }
                return unreviewedIDs.contains(rfcId)
            }
            // A window that was itself capped by scope (scan_complete false,
            // or the window came back full) and still fell short of `limit`
            // once filtered may not have exhausted the mailbox -- there could
            // be more unreviewed rows past what this window read.
            shortfall = rows.count < limit && (before >= scanLimit || !outcome.scanComplete)
        }

        var payload: [String: Any] = [
            "messages": presentRows(rows, limit: limit),
            "total_messages": outcome.total,
            "truncated": outcome.total > limit,
            "messages_scanned": outcome.messagesScanned,
            "scanned_mailboxes": outcome.scanned,
            "skipped_mailboxes": outcome.skipped,
            "scan_complete": outcome.scanComplete
        ]
        if !outcome.failed.isEmpty { payload["failed_accounts"] = outcome.failed }
        if !outcome.excluded.isEmpty { payload["excluded_mailboxes"] = outcome.excluded }
        addChangedMailboxes(&payload, outcome)
        if let note = outcome.coverageNote { payload["note"] = note }
        if unreviewedOnly {
            payload["unreviewed_scan_window"] = scanLimit
            if shortfall {
                payload["unreviewed_shortfall"] = true
            }
        }
        return jsonResult(payload)
    }

    /// The one report a scan owes a caller when a mailbox moved under it.
    ///
    /// Shared by both scan-backed tools so the shape cannot drift between them,
    /// and only present when it happened -- a scan of a quiet mailbox is the
    /// normal case and says nothing.
    private static func addChangedMailboxes(_ payload: inout [String: Any], _ outcome: ScanOutcome) {
        guard !outcome.changed.isEmpty else { return }
        payload["changed_mailboxes"] = outcome.changed
        payload["rows_reverified"] = outcome.reverified
        payload["rows_dropped"] = outcome.dropped
    }

    /// The start of `mail_list_messages`' window: `since` (ISO 8601, read by
    /// `CalendarService.parseDate`) or `hours_ago` before `now`, never both.
    /// `nil` cutoff with a nil error means no window was asked for.
    static func windowCutoff(_ args: JSONObject?, now: Date = Date()) -> (cutoff: Date?, error: String?) {
        let since = args?["since"]?.stringValue
        var hours: Double?
        if let raw = args?["hours_ago"] {
            guard let value = raw.coercedStringValue.flatMap({ Double($0) }), value.isFinite, value > 0 else {
                return (nil, "hours_ago must be a positive number")
            }
            hours = min(value, 876_000)
        }
        if since != nil && hours != nil { return (nil, "pass either since or hours_ago, not both") }
        if let since {
            guard let date = CalendarService.parseDate(since) else {
                return (nil, "invalid since \"\(since)\": expected ISO 8601 such as 2026-06-12 or 2026-06-12T09:00:00-07:00")
            }
            return (date, nil)
        }
        return (hours.map { now.addingTimeInterval(-$0 * 3600) }, nil)
    }

    /// Keeps the rows received at or after `cutoff`. Scan rows carry their
    /// receive time as epoch milliseconds in `t`.
    static func rows(_ rows: [[String: Any]], since cutoff: Date?) -> [[String: Any]] {
        guard let cutoff else { return rows }
        return rows.filter { ($0["t"] as? Double ?? 0) >= cutoff.timeIntervalSince1970 * 1000 }
    }

    private static let listMessagesCap = 200

    private static func listMessages(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        let limit = min(Int(MessagesService.boundedLimit(args, key: "limit", default: 25)), listMessagesCap)
        let (cutoff, windowError) = windowCutoff(args)
        if let windowError { return errorResult(windowError) }
        let call = MailCall.forArguments(args, default: Budget.getEmails, meta: ctx.meta)
        let mailbox = scopedMailboxArgument(args?["mailbox"]?.stringValue, default: "INBOX", call: call)
        if let refusal = scopeRefusal(for: ctx, call: call) { return refusal }

        let (targets, targetError) = resolveTargets(account: args?["account"]?.stringValue, call: call)
        if let targetError { return targetError }

        let outcome = scanAllAccounts(
            targets: targets, mailbox: mailbox, query: nil, searchRecipients: false,
            limit: limit, timeout: defaultTimeout, call: call
        )
        if let failure = scanFailure(outcome, targets: targets, mailbox: mailbox, scope: call.scope) { return failure }

        let inWindow = rows(outcome.rows, since: cutoff)
        var payload: [String: Any] = [
            "messages": presentRows(inWindow, limit: limit),
            "total_messages": outcome.total,
            "truncated": cutoff == nil ? outcome.total > limit : inWindow.count >= limit,
            "messages_scanned": outcome.messagesScanned,
            "scanned_mailboxes": outcome.scanned,
            "skipped_mailboxes": outcome.skipped,
            "scan_complete": outcome.scanComplete
        ]
        if let cutoff { payload["window_start"] = ISO8601DateFormatter().string(from: cutoff) }
        if !outcome.failed.isEmpty { payload["failed_accounts"] = outcome.failed }
        if !outcome.excluded.isEmpty { payload["excluded_mailboxes"] = outcome.excluded }
        addChangedMailboxes(&payload, outcome)
        if let note = outcome.coverageNote { payload["note"] = note }
        return jsonResult(payload)
    }

    private static func getEmail(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        guard let messageId = args?["message_id"]?.coercedStringValue else {
            return errorResult("message_id is required")
        }
        let mailbox = args?["mailbox"]?.stringValue ?? "INBOX"
        let account = args?["account"]?.stringValue
        let call = MailCall.forArguments(args, default: Budget.getEmail, meta: ctx.meta)
        if let refusal = scopeRefusal(for: ctx, call: call) { return refusal }

        // **One script, one bind, one fetch.** This used to be two osascript
        // spawns with a `findMessageJXA` in each: the first for the properties,
        // the second for the source that the properties are then checked
        // against. The second one is not optional -- Mail's own answer for a
        // message it has not finished downloading is `body: ""` with
        // `has_attachments: false` and no complaint -- so the message was
        // downloaded on every call regardless, and the only thing the split
        // bought was a second process, a second bind, and two readings of
        // `messageSize` taken at two moments.
        let (source, _, meta, fidelity, fetchError) = fetchSource(
            account: account,
            mailbox: mailbox,
            messageId: messageId,
            call: call,
            meta: messagePropertiesJXA
        )
        if let fetchError {
            // A message this client may not reach has nothing to salvage
            // either, and salvaging is precisely the wrong instinct: the
            // second spawn would ask Mail to describe a message the first
            // spawn refused to describe.
            guard !MailScopeRefusal.split(fetchError).violation else { return mailError(fetchError) }
            // A message that is not there has nothing to salvage, and asking
            // Mail again would be a second spawn to be told the same thing.
            guard !fetchError.contains("message not found") else { return errorResult(fetchError) }
            // The bytes could not be read. Mail may still be able to answer for
            // the message, and its unverified answer with a warning attached is
            // worth more than nothing -- that is the `source_check` path, and
            // it is the only reason a second spawn is ever paid for here.
            return salvagedFromMail(
                messageId: messageId,
                account: account,
                mailbox: mailbox,
                call: call,
                reason: fetchError
            )
        }
        guard var payload = meta else {
            return errorResult("the message fetch returned its bytes without the properties that go with them, which is a bug in macMCP rather than something about the message; please report it")
        }
        if let error = payload["error"] as? String { return errorResult(error) }
        let listedByMail = payload["attachments"] as? [[String: Any]] ?? []
        payload.removeValue(forKey: "error")
        return jsonResult(messageChecked(
            payload,
            listedByMail: listedByMail,
            source: source,
            fidelity: fidelity
        ))
    }

    /// Everything about a message that only Mail can answer for, as a
    /// JavaScript expression evaluated against `found`.
    ///
    /// Every property is read behind `safe`: a message carrying attachments
    /// makes several of them raise "AppleEvent handler failed" (Mail's own
    /// bug), and one bad property must not cost the caller the whole message.
    /// `MIME type` on an attachment is not read at all -- it raises on every
    /// message that has one -- so the type comes from the message's own source.
    ///
    /// `body` is deliberately still Mail's `content()` rather than the source's
    /// `text/plain` part. They are not the same answer: Mail renders a
    /// plain-text body for an HTML-only message, and the source has none to
    /// give. What the source is authoritative for -- the attachment list, the
    /// declared types, whether the message is all here -- is taken from the
    /// source in `messageChecked`, and `body` is the one field Mail is the
    /// better witness for.
    private static let messagePropertiesJXA = """
    {
        id: '' + safe(function() { return found.id(); }, ''),
        account: foundAccount,
        mailbox: foundMailbox,
        subject: safe(function() { return found.subject(); }, ''),
        sender: safe(function() { return found.sender(); }, ''),
        rfc_message_id: '' + safe(function() { return found.messageId(); }, ''),
        date_received: '' + safe(function() { return found.dateReceived(); }, ''),
        date_sent: '' + safe(function() { return found.dateSent(); }, ''),
        message_size: safe(function() { return found.messageSize(); }, 0),
        read: safe(function() { return found.readStatus(); }, false),
        to: safe(function() { return found.toRecipients().map(function(r) { return r.address(); }); }, []),
        cc: safe(function() { return found.ccRecipients().map(function(r) { return r.address(); }); }, []),
        attachments: safe(function() {
            return found.mailAttachments().map(function(a) {
                return {
                    name: safe(function() { return '' + a.name(); }, ''),
                    size: safe(function() { return a.fileSize(); }, 0),
                    downloaded: safe(function() { return a.downloaded(); }, false),
                    id: safe(function() { return '' + a.id(); }, '')
                };
            });
        }, []),
        body: safe(function() { return found.content(); }, '')
    }
    """

    /// What `mail_get_email` can still say when the message's bytes could not
    /// be read at all.
    ///
    /// A source that will not fetch is not a reason to cost the caller a
    /// message Mail can describe. It is a reason to say that nothing confirmed
    /// the description, which is what `source_check` is. This is the only path
    /// on which the tool spawns twice, and it is reached only after a failure.
    private static func salvagedFromMail(
        messageId: String,
        account: String?,
        mailbox: String,
        call: MailCall,
        reason: String
    ) -> MCPCallResult {
        let script = """
        var mail = Application('Mail');
        \(findMessageJXA(
            account: account,
            mailbox: mailbox,
            messageId: messageId,
            scopeAccounts: allowedList(call.scope.accountsAccess),
            scopeMailboxes: allowedList(call.scope.mailboxesAccess)
        ))
        function safe(fn, dflt) { try { var v = fn(); return v == null ? dflt : v; } catch (e) { return dflt; } }
        if (!found) {
            JSON.stringify({error: \(fmNotFoundJXA(messageId: messageId))});
        } else {
            JSON.stringify(\(messagePropertiesJXA));
        }
        """
        let (output, error) = runJXA(script, retries: 0, call: call)
        if error != nil { return errorResult(reason) }
        var payload: [String: Any]
        switch scriptPayload(output) {
        case .failure: return errorResult(reason)
        case .text: return errorResult(reason)
        case .object(let object): payload = object
        }
        if let scriptError = payload["error"] as? String { return mailError(scriptError) }
        let listedByMail = payload["attachments"] as? [[String: Any]] ?? []
        payload["attachments"] = listedByMail.map(withFilenameGuess)
        payload["has_attachments"] = !listedByMail.isEmpty
        payload["source_check"] = "the message source could not be read (\(reason)), so the body and attachments here are Mail's own answer and nothing confirms the message had finished downloading"
        return jsonResult(payload)
    }

    /// Checks a message read out of Mail against the message itself, and reports
    /// what could not be checked instead of guessing.
    ///
    /// `content()` and `mailAttachments()` answer for what Mail has downloaded,
    /// and answer without complaint when that is nothing. With the server
    /// unreachable, a 400 KB message carrying one attachment came back as
    /// `body: ""`, `has_attachments: false`, `attachments: []` and no error --
    /// beside a `message_size` of 400595 in the same response. #31 put that
    /// check on `mail_get_source` and named this tool as a consumer of the same
    /// bytes; this is that check reaching it.
    ///
    /// Two rules, and the second is the one that matters:
    ///
    /// * **A negative from an incomplete fetch is not reported at all.** An
    ///   empty body and an empty attachment list are omitted rather than
    ///   returned, because "" and `false` are answers a caller acts on. What
    ///   Mail *does* have -- a partial body, an attachment it has already
    ///   listed -- is positive evidence and is kept, with `fidelity` saying the
    ///   message is not all here.
    /// * **The attachment list is reconciled with the message source**, which is
    ///   where `mail_save_attachment` reads it from. Mail's own list is not
    ///   authoritative even after the message arrives: a message first read
    ///   while it was still downloading kept `has_attachments: false`
    ///   permanently, while `mail_save_attachment` extracted its attachment
    ///   byte-exactly. Anything the source declares that Mail does not list is
    ///   added and flagged, so the two tools stop disagreeing about the same
    ///   message.
    ///
    /// A source fetch that fails leaves the message as Mail reported it, with
    /// `source_check` saying the check did not happen -- an unreadable source is
    /// not a reason to cost the caller a message that did read. See
    /// `salvagedFromMail`.
    ///
    /// Applies both rules to a message Mail reported and the source it was
    /// checked against. Split out from the fetch so the rules can be tested
    /// without a mailbox.
    static func messageChecked(
        _ message: [String: Any],
        listedByMail: [[String: Any]],
        source: Data,
        fidelity: SourceFidelity
    ) -> [String: Any] {
        var payload = message
        payload["fidelity"] = fidelity.dict

        // Parsed once and handed to both readers below. It used to be parsed
        // twice, which on a 70 MB source is not free, and the two could not have
        // disagreed about the message's structure without disagreeing silently.
        //
        // `structure` reports what the reader could and could not read, on the
        // same principle as `fidelity` beside it: a message whose parts nest
        // deeper than `MIME.maxDepth` yields a *shorter* attachment list, and a
        // short list is indistinguishable from a message with fewer
        // attachments. It appears only on the complete path because that is the
        // only path on which anything was parsed -- an incomplete fetch reports
        // Mail's own list, and `omitted` already covers it.
        var attachments: [[String: Any]]
        var notes: [String] = []
        if fidelity.complete {
            let parsed = MIME.parseReporting(source)
            payload["structure"] = parsed.report.dict
            let list = attachmentList(of: parsed.part)
            let reconciled = reconcileWithMail(list.attachments + list.inlineParts, listedByMail: listedByMail)
            let entries = reconciled.entries
            attachments = entries.filter { !$0.part.inline }.map(attachmentDict)
            let inlineParts = entries.filter { $0.part.inline }.map(attachmentDict)

            let notListed = entries.filter { !$0.part.inline && !$0.listedByMail }.count
            if notListed > 0 {
                notes.append("\(notListed) attachment(s) here are declared by the message but are not in Mail's own list for it, which Mail can leave empty for good once a message has been read while it was still downloading. They carry listed_by_mail: false.")
            }
            // Kept out of `attachments_note`, which is about the attachment
            // list: each of these describes the field beside it, and a note
            // filed under the wrong field is one a caller reads as being about
            // something else.
            if !inlineParts.isEmpty {
                payload["inline_parts"] = inlineParts
                payload["inline_parts_note"] = "\(inlineParts.count) part(s) the message displays inside its body — a logo, a pasted image — rather than offering as files. They are deliberately not attachments and do not count towards has_attachments; mail_save_attachment writes one only when asked for it by part_path."
            }
            if !reconciled.unlocated.isEmpty {
                payload["attachments_mail_lists_only"] = reconciled.unlocated
                payload["attachments_mail_lists_only_note"] = "\(reconciled.unlocated.count) entry(ies) Mail lists for this message could not be found in its source, so there are no bytes behind them here and mail_save_attachment cannot reach them. Check structure: a parse that stopped short is the usual reason."
            }
        } else {
            attachments = listedByMail.map(withFilenameGuess)
            if !attachments.isEmpty {
                notes.append("These are Mail's own entries for a message it has not finished downloading, not parts read out of the message, so the names are the ones Mail displays and mail_save_attachment cannot select on them — it refuses on an incomplete message anyway. Ask again once fidelity.complete is true.")
            }
        }
        if !notes.isEmpty { payload["attachments_note"] = notes.joined(separator: " ") }

        var omitted: [String] = []
        if attachments.isEmpty && !fidelity.complete {
            // "No attachments" measured against a message Mail does not have is
            // not a finding.
            payload.removeValue(forKey: "attachments")
            omitted += ["attachments", "has_attachments"]
        } else {
            payload["attachments"] = attachments
            payload["has_attachments"] = !attachments.isEmpty
        }

        if (payload["body"] as? String)?.isEmpty != false && !fidelity.complete {
            payload.removeValue(forKey: "body")
            omitted.append("body")
        }

        if !omitted.isEmpty {
            payload["omitted"] = omitted
            payload["omitted_reason"] = "Mail has not finished downloading this message (see fidelity), and these fields would have reported empty rather than measured. Ask again once fidelity.complete is true."
        }
        return payload
    }

    /// **The one attachment list.** Both `mail_get_email` and
    /// `mail_save_attachment` work from this and nothing else, which is the
    /// whole of the fix for #R2-2.
    ///
    /// They used to build their lists separately. `mail_get_email` reported
    /// Mail's `mailAttachments()` rows with source-declared extras appended;
    /// `mail_save_attachment` indexed `MIME.attachments(of:)` straight, in
    /// document order, *including* inline parts and with `attachment-<n>.<ext>`
    /// invented for the ones Mail had named something else. Different
    /// membership, different order, different names -- while the schema said
    /// `attachment_name` was "as reported by mail_get_email". Measured on a
    /// probe carrying an HTML body, a CID-only inline PNG and a `report.txt`:
    /// `mail_get_email` reported `[report.txt, Mail Attachment.png]`,
    /// `index: 0` wrote the **inline body image** and reported success, and
    /// `attachment_name: "Mail Attachment.png"` -- the name the caller had just
    /// been handed -- was rejected outright.
    ///
    /// The list is derived from the **message source**, never from Mail's rows.
    /// That is not a preference: Mail's list is provably non-authoritative --
    /// a message first read while it was still downloading kept
    /// `mailAttachments()` empty *permanently* against a source declaring one,
    /// which `mail_save_attachment` then extracted byte-exactly. So the source
    /// decides membership, order, names and types, and Mail's rows only annotate
    /// (`reconcileWithMail`).
    ///
    /// Inline parts are split off rather than dropped. Mail deliberately does
    /// not offer a body image as a file, and turning `has_attachments` true for
    /// every HTML message with a logo in it would be a new wrong answer in place
    /// of the old one -- but a caller who does want the logo has to be able to
    /// reach it, which is what `mail_save_attachment`'s `part_path` is for.
    /// Inline-ness is read off the message alone (an explicit
    /// `Content-Disposition: inline`, or a `Content-ID` with no disposition at
    /// all), never off whether Mail listed it: Mail listed the probe's CID-only
    /// PNG as "Mail Attachment.png", so letting Mail's list decide would put the
    /// body image straight back among the attachments.
    static func attachmentList(of parsed: MIME.Part)
        -> (attachments: [MIME.Attachment], inlineParts: [MIME.Attachment]) {
        let all = MIME.attachments(of: parsed)
        return (all.filter { !$0.inline }, all.filter(\.inline))
    }

    /// One part of the message, plus Mail's row for the same part when Mail
    /// listed it.
    struct AttachmentEntry {
        let part: MIME.Attachment
        /// Mail's `mailAttachments()` row for this part, or nil when Mail's list
        /// does not have it.
        let mailRow: [String: Any]?

        var listedByMail: Bool { mailRow != nil }
    }

    /// Matches Mail's own attachment rows onto the parts read out of the source.
    ///
    /// **Identity is the MIME part path, not the filename.** `mail attachment`
    /// carries an `id`, and that id is the part's position in the message --
    /// `2`, `3`, `1.2` -- the same numbering IMAP `BODYSTRUCTURE` uses.
    /// Measured on Mail 16 against fixture messages: three attachments of a flat
    /// `multipart/mixed` came back `2`, `3`, `4`, and an inline image inside a
    /// `multipart/related` that is part 1 of a `multipart/mixed` came back
    /// `1.2`, in a message four levels deep.
    ///
    /// Filename cannot be the identity, and #R4-4 found four independent proofs
    /// of it, each of which made one part come out as **two attachments** -- the
    /// Mail-derived one carrying a type guessed from an extension, so a part the
    /// message declares as `image/png` was reported as `text/csv`:
    ///
    /// * an escaped quote in a quoted-string filename (`da\"ta.csv` on the wire;
    ///   Mail says `da"ta.csv`, and so does macMCP now that `MIME.unquote`
    ///   exists, but this must not depend on that)
    /// * a raw non-ASCII filename -- Mail hands back its own Latin-1 mojibake,
    ///   `na\u{c3}\u{af}ve...`, verified through plain JXA, so macMCP is relaying
    ///   it faithfully and no amount of decoding on this side will make it equal
    ///   the source's `naïve—ünïcode.txt`
    /// * no `filename` parameter at all -- Mail invents "Mail Attachment",
    ///   the source has nothing to invent from
    /// * a "/" in the filename -- Mail sanitises it, the source keeps it
    ///
    /// The position survives all four because it is not a rendering of anything.
    ///
    /// Name and size are kept as later passes only for a Mail that does not
    /// report an id: the size pass takes a match only when exactly one unclaimed
    /// part has that size, because a wrong `listed_by_mail` is worse than an
    /// honest one. Every part is claimed at most once, so two parts sharing a
    /// name still get their own rows.
    ///
    /// A row that matches nothing comes back in `unlocated`. It is *not* turned
    /// into an attachment: there are no bytes behind it, so nothing could save
    /// it, and putting it in the list would break the one property this fix
    /// exists to establish -- that everything `mail_get_email` reports can be
    /// passed back to `mail_save_attachment`.
    static func reconcileWithMail(
        _ parts: [MIME.Attachment],
        listedByMail: [[String: Any]]
    ) -> (entries: [AttachmentEntry], unlocated: [[String: Any]]) {
        var claimedBy = [Int?](repeating: nil, count: parts.count)
        var rowUsed = [Bool](repeating: false, count: listedByMail.count)

        func claim(part: Int, row: Int) {
            claimedBy[part] = row
            rowUsed[row] = true
        }

        // Pass 1 -- the part path Mail reports as the attachment's id.
        for (r, row) in listedByMail.enumerated() {
            guard let id = (row["id"] as? String).map({ $0.trimmingCharacters(in: .whitespaces) }),
                  !id.isEmpty else { continue }
            if let p = parts.indices.first(where: { claimedBy[$0] == nil && parts[$0].path == id }) {
                claim(part: p, row: r)
            }
        }
        // Pass 2 -- exact name, for a Mail that reported no usable id.
        for (r, row) in listedByMail.enumerated() where !rowUsed[r] {
            let name = (row["name"] as? String ?? "").lowercased()
            guard !name.isEmpty else { continue }
            if let p = parts.indices.first(where: { claimedBy[$0] == nil && parts[$0].name.lowercased() == name }) {
                claim(part: p, row: r)
            }
        }
        // Pass 3 -- decoded size, and only when it picks out one part. Mail
        // quotes `fileSize` in decoded bytes (measured: 6 for a part whose
        // base64 body is 8 characters), which is what `data.count` is here.
        for (r, row) in listedByMail.enumerated() where !rowUsed[r] {
            guard let size = row["size"] as? Int else { continue }
            let candidates = parts.indices.filter { claimedBy[$0] == nil && parts[$0].data.count == size }
            if candidates.count == 1 { claim(part: candidates[0], row: r) }
        }

        let entries = parts.indices.map { i in
            AttachmentEntry(part: parts[i], mailRow: claimedBy[i].map { listedByMail[$0] })
        }
        let unlocated = listedByMail.indices.filter { !rowUsed[$0] }.map { listedByMail[$0] }
        return (entries, unlocated)
    }

    /// One attachment as a result object. The same builder for both tools, so
    /// the two cannot drift apart again.
    ///
    /// `name` and `mime_type` come from the **message**, which is what
    /// `mail_save_attachment` selects on and what `mime_type_source: "declared"`
    /// promises. `mail_name` carries what Mail.app displays for the same part
    /// when the two differ, so a caller reading a name off the Mail window can
    /// see which one is theirs -- it is a label, and the schema says the handle
    /// is `name` (or `part_path`, which is exact).
    static func attachmentDict(_ entry: AttachmentEntry) -> [String: Any] {
        let part = entry.part
        var out: [String: Any] = [
            "name": part.name,
            "part_path": part.path,
            // The decoded size of the part, which is also the unit Mail quotes
            // `fileSize` in.
            "size": part.data.count,
            "mime_type": part.mimeType,
            "mime_type_source": "declared",
            "listed_by_mail": entry.listedByMail,
            "downloaded": entry.mailRow?["downloaded"] as? Bool ?? true
        ]
        if part.inline { out["inline"] = true }
        if let cid = part.contentID, !cid.isEmpty { out["content_id"] = cid }
        if let row = entry.mailRow {
            if let id = row["id"] as? String, !id.isEmpty { out["id"] = id }
            if let mailName = row["name"] as? String, mailName != part.name {
                out["mail_name"] = mailName
            }
        }
        return out
    }

    // `attachmentTypeFetchTimeout` used to live here: 45s for the source fetch
    // `mail_get_email` checks itself against, on the reasoning that this is a
    // check on a read that already worked, so exceeding it costs the caller a
    // less precise answer rather than the message. The reasoning was sound and
    // the number was not. It is the **same fetch** `mail_get_source` gives 180s
    // to, running the same script -- which spends up to 10s in `delay()` and
    // does up to 21 `source()` reads waiting for a message to finish arriving,
    // ~33s on a 70 MB one. So the 45s expired exactly on the large or
    // still-arriving messages the check exists for, and the fallback is Mail's
    // unverified `body: ""` / `has_attachments: false` -- the confident wrong
    // answer #31 was filed about. Both call sites now take `sourceFetchTimeout`,
    // and what stops a wedged fetch from running away is the thing that should:
    // `mail_get_email`'s own call budget, which the fetch shares with everything
    // else the call does.
    //
    // What the fetch buys, beyond completeness: Mail's `MIME type` property on
    // `mail attachment` raises "AppleEvent handler failed" on every message
    // that has one, so the type used to be inferred from the filename -- a
    // guess presented as a fact, which disagreed with `mail_save_attachment`
    // for the same attachment (`text/csv` against `image/png` for a part
    // declared as `image/png; name="data.csv"`). `mime_type_source` says which
    // of the two a caller is looking at. It also used to happen only when Mail
    // had listed at least one attachment, which is exactly what a
    // half-downloaded message does not present; it happens on every read now.

    private static func withFilenameGuess(_ attachment: [String: Any]) -> [String: Any] {
        var out = attachment
        out["mime_type"] = MIME.mimeType(forFilename: attachment["name"] as? String ?? "")
        out["mime_type_source"] = "filename"
        return out
    }

    /// The JXA for one body-scan batch: the bodies of a known set of ids in one
    /// mailbox, minus the `var mail = Application('Mail');` line.
    ///
    /// Not private, and split from the caller, because the binding is the whole
    /// point and only running it against a mailbox that changes can prove it.
    ///
    /// Each body is fetched off a specifier bound by the id it is attributed to.
    /// This used to read the id column and then take `mb.messages[i].content()`
    /// at the matching index -- its own comment claimed to locate by id and did
    /// the opposite -- so a message arriving mid-call put one message's body
    /// under another message's id, and the row returned as a body-search hit was
    /// not the message whose body matched (#50). Nothing is read by index here,
    /// and the ids are already known, so no column is fetched at all.
    ///
    /// `byId` resolves across every mailbox **and every account**, so a message
    /// that has left this one since the metadata scan would still answer. Both
    /// halves of where it is are therefore read back off the message: the row
    /// carries an account and a mailbox, and both claims have to stay true.
    ///
    /// Checking the mailbox alone is not enough, and the gap is the ordinary
    /// case rather than an exotic one: every account has an `INBOX`, so a
    /// message that moved `Alice:INBOX` -> `Bob:INBOX` between the metadata scan
    /// and this pass passed a name-only check and had its body returned under a
    /// row saying `"account": "Alice"`.
    static func bodyFetchScriptJXA(account: String, mailbox: String, ids: [String]) -> String {
        let escapedAccount = escapeJSString(account)
        let escapedMailbox = escapeJSString(mailbox)
        let wantedLiteral = ids.map { "'\(escapeJSString($0))'" }.joined(separator: ",")
        return """
\(boundByNameJXA)
var WANT = [\(wantedLiteral)];
var mb = (function() {
    var boxes = [];
    var accts = boundByNameOrThrow(mail.accounts, 'the account list');
    for (var i = 0; i < accts.length; i++) {
        if (scopeFold(accts[i].name) === scopeFold('\(escapedAccount)')) { boxes = boundByNameOrReport(accts[i].element.mailboxes, accts[i].name); break; }
    }
    if (boxes.length === 0 && '\(escapedAccount)' === 'On My Mac') boxes = boundByNameOrReport(mail.mailboxes, 'On My Mac');
    // The mailbox comes from a row this pass is following up, and a row is
    // stamped with the mailbox's **path**. Matching the leaf name here would
    // reach whichever `Archive` came first, which is a different mailbox from
    // the one the row came out of.
    for (var j = 0; j < boxes.length; j++) {
        if (boxes[j].element !== null && boxes[j].path === '\(escapedMailbox)') return boxes[j].element;
    }
    return null;
})();
var out = [];
if (mb) {
    for (var i = 0; i < WANT.length; i++) {
        var numeric = parseInt(WANT[i], 10);
        if (!isFinite(numeric)) continue;
        try {
            var m = mb.messages.byId(numeric);
            // Account **and** mailbox, off the message. See the note above the
            // function: a name-only check cannot tell Alice's INBOX from Bob's.
            if (!mbSamePlace(mbWhere(m), '\(escapedAccount)', '\(escapedMailbox)')) continue;
            out.push({id: WANT[i], body: '' + m.content()});
        } catch (e) {}
    }
}
JSON.stringify(out);
"""
    }

    /// Fetches message bodies for a bounded candidate set and returns the ones
    /// matching `query`.
    ///
    /// Body text is the one thing Apple Events cannot serve at scale: a body
    /// costs ~1.2s whether fetched individually or as a bulk `content()` column,
    /// because Mail has to read and decode the message off disk each time. Both
    /// `whose({content: ...})` and a bulk `content()` fetch time out on a few
    /// hundred messages. So body matching is a deliberately capped second pass
    /// over the newest candidates, and the caller is told the coverage.
    private static func matchBodies(
        candidates: [[String: Any]],
        query: String,
        deadline: Date,
        call: MailCall
    ) -> (matches: [[String: Any]], scanned: Int, complete: Bool) {
        // Group by mailbox so each one costs a single bulk id fetch.
        //
        // **In the order the candidates arrived**, which is newest-first across
        // the whole scope. A `Dictionary` iterates in an order that depends on
        // its keys' hash seed, and the seed is per-process, so the groups used
        // to be visited in a different order on every call -- and this loop
        // stops when the deadline runs out. Two identical calls could therefore
        // read the bodies of two different sets of mailboxes and return
        // different matches, with nothing in either result to say so. Grouping
        // in arrival order also spends a short budget on the newest messages,
        // which is the order the caller asked for.
        var order: [MailboxKey] = []
        var byMailbox: [MailboxKey: [[String: Any]]] = [:]
        for row in candidates {
            let key = MailboxKey(
                account: row["account"] as? String ?? "",
                mailbox: row["mailbox"] as? String ?? ""
            )
            if byMailbox[key] == nil { order.append(key) }
            byMailbox[key, default: []].append(row)
        }

        let needle = query.lowercased()
        var matches: [[String: Any]] = []
        var scanned = 0
        var complete = true

        for key in order {
            let rows = byMailbox[key] ?? []
            let wanted = rows.compactMap { $0["id"] as? String }
            guard !wanted.isEmpty else { continue }

            // Budget per mailbox, not per request: the pass's own deadline
            // covers the whole of it, and a group of two must not be given all
            // of that. The call's budget bounds both -- a body pass that would
            // legitimately run for minutes is still not allowed to outlive the
            // call it belongs to.
            let remaining = min(deadline.timeIntervalSinceNow, call.remaining)
            guard remaining > 0, !call.isExhausted else { complete = false; break }
            let budget = min(remaining, Double(rows.count) * bodyFetchBudget + 30)

            let script = """
            var mail = Application('Mail');
            \(bodyFetchScriptJXA(account: key.account, mailbox: key.mailbox, ids: wanted))
            """

            let (output, error) = runJXA(script, retries: 0, timeout: budget, scopable: true, call: call)
            if error != nil { complete = false; continue }
            guard let data = output.data(using: .utf8),
                  let fetched = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                complete = false
                continue
            }

            // uniquingKeysWith, not uniqueKeysWithValues: a mailbox holding the
            // same id twice would trap the server on the latter.
            let bodies = Dictionary(
                fetched.compactMap { entry -> (String, String)? in
                    guard let id = entry["id"] as? String, let body = entry["body"] as? String else { return nil }
                    return (id, body)
                },
                uniquingKeysWith: { first, _ in first }
            )
            scanned += bodies.count
            if bodies.count < rows.count { complete = false }
            for row in rows {
                guard let id = row["id"] as? String, let body = bodies[id] else { continue }
                if body.lowercased().contains(needle) { matches.append(row) }
            }
        }
        return (matches, scanned, complete)
    }

    /// Whether the body pass covered everything it was asked to cover.
    ///
    /// Four things can make it short, and the last of them used to be missing.
    /// The sweep is a **second scan of the same scope**, run for the body pass
    /// alone, and it can fall short on its own: a mailbox it could not read
    /// contributes no candidates *and* nothing to `sweep.total`, so
    /// `rows.count >= total` was satisfied **by** the failure. A sweep that read
    /// nothing at all therefore reported `body_scan_complete: true` beside
    /// `bodies_read: 0` and `body_matches: 0` — a completeness claim resting on
    /// the completeness test never being reached. That is the shape #57 removed
    /// from the metadata scan, and it was never carried across to the sweep,
    /// whose `skipped`, `failed` and `changed` the caller only ever saw for the
    /// *other* scan.
    ///
    /// Not private: this is a claim about coverage, and it is worth pinning
    /// without a mailbox.
    static func bodyScanComplete(
        bodiesRead: Bool,
        candidates: Int,
        eligible: Int,
        sweep: ScanOutcome
    ) -> Bool {
        bodiesRead
            && candidates == eligible
            && sweep.rows.count >= sweep.total
            && sweep.scanComplete
    }

    /// How much of a message that matched on subject or sender the sweep is
    /// widened by, as a multiple of `body_scan_limit`, and the floor under that.
    ///
    /// The pad exists because the sweep's rows are eaten before any body is
    /// read: a message already being returned, or one that matched on its
    /// subject or sender, is not read again. Sweeping exactly
    /// `body_scan_limit` rows therefore left `body_scan_limit` minus the
    /// metadata hits to read, which for a query that matches a lot of subjects
    /// is nothing at all.
    ///
    /// The size of it is a cost decision, and the cost is not Apple Events: a
    /// scan reads whole columns whatever the limit is, and the limit only trims
    /// the rows each mailbox contributes. What it does cost is JSON out of the
    /// script, and the per-row re-read of a mailbox that changed under the scan
    /// -- which is bounded by the limit, at ~11ms a row against a 20s budget.
    /// A ceiling of `maxBodyScanLimit * (1 + factor)` = 1000 rows keeps the
    /// worst case of that inside its budget, and scaling with what the caller
    /// asked for keeps a `body_scan_limit: 5` request from paying for a
    /// thousand-row sweep. The floor is what makes a small limit usable at all:
    /// four times five is twenty, and twenty subject matches ahead of the first
    /// body-only one is an ordinary state of affairs.
    private static let bodyScanSweepPadFactor = 4
    private static let bodyScanSweepPadFloor = 100

    /// How many rows the body pass's own sweep asks for.
    ///
    /// **The sweep has to be wider than the number of bodies to be read, not
    /// the same size.** It used to run at `body_scan_limit` exactly, and the
    /// rows already being returned plus the rows that matched on subject or
    /// sender were then subtracted from that same set with no backfill.
    /// Measured on the fixture: `body_scan_limit: 5` with query `PROBE`
    /// returned `bodies_read: 0, body_matches: 0` -- indistinguishable, in the
    /// response, from five bodies read and none matching. Worse, a body-only
    /// hit at position six was unreachable at *every* limit, because raising
    /// the limit widened the sweep that ate it in exactly the same step.
    ///
    /// `metadataMatches` is the metadata scan's `total`, which is the most rows
    /// the sweep can lose to matches; capped, because a query matching
    /// thousands of subjects would otherwise ask for thousands of rows to find
    /// bodies for messages that have already matched.
    static func bodyScanSweepLimit(bodyScanLimit: Int, metadataMatches: Int) -> Int {
        guard bodyScanLimit > 0 else { return 0 }
        let ceiling = max(bodyScanLimit * bodyScanSweepPadFactor, bodyScanSweepPadFloor)
        return bodyScanLimit + min(max(metadataMatches, 0), ceiling)
    }

    /// Picks the messages whose bodies are worth reading out of the sweep, and
    /// says how far short of the caller's budget it came.
    ///
    /// Eligible means: not a row already being returned (its body would be read
    /// to decide something already decided), and not a row that matched on its
    /// own subject or sender (counting it again would inflate
    /// `total_matches`). What is left is read newest-first up to
    /// `bodyScanLimit`.
    ///
    /// `shortfall` is how many of the bodies the caller made room for could not
    /// be found to read. It is reported rather than absorbed: reading three
    /// bodies when twenty-five were asked for and saying nothing is the shape
    /// this whole seam exists to remove.
    static func bodyScanCandidates(
        sweepRows: [[String: Any]],
        metadataRows: [[String: Any]],
        query: String,
        bodyScanLimit: Int
    ) -> (candidates: [[String: Any]], eligible: Int, shortfall: Int) {
        let cap = max(bodyScanLimit, 0)
        let needle = query.lowercased()
        let returned = Set(metadataRows.compactMap { $0["id"] as? String })
        let eligible = sweepRows.filter { row in
            guard let id = row["id"] as? String, !returned.contains(id) else { return false }
            let meta = "\(row["subject"] as? String ?? "") \(row["sender"] as? String ?? "")"
            return !meta.lowercased().contains(needle)
        }
        let candidates = Array(eligible.prefix(cap))
        return (candidates, eligible.count, cap - candidates.count)
    }

    private static func searchEmails(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        guard let query = args?["query"]?.stringValue else {
            return errorResult("query is required")
        }
        let limit = max(args?["limit"]?.intValue ?? 10, 0)
        let account = args?["account"]?.stringValue
        let searchRecipients = args?["search_recipients"]?.boolValue ?? false
        let searchBody = args?["search_body"]?.boolValue ?? false
        // Each body costs ~1.2s, so this stays small by default and is clamped at
        // both ends -- a negative value would trap in `prefix` below.
        let bodyScanLimit = min(max(args?["body_scan_limit"]?.intValue ?? 25, 0), maxBodyScanLimit)
        let call = MailCall.forArguments(args, default: Budget.search, meta: ctx.meta)
        let mailbox = scopedMailboxArgument(args?["mailbox"]?.stringValue, default: "all", call: call)
        if let refusal = scopeRefusal(for: ctx, call: call) { return refusal }

        let (targets, targetError) = resolveTargets(account: account, call: call)
        if let targetError { return targetError }

        let outcome = scanAllAccounts(
            targets: targets,
            mailbox: mailbox,
            query: query,
            searchRecipients: searchRecipients,
            limit: limit,
            timeout: defaultTimeout,
            call: call
        )

        if let failure = scanFailure(outcome, targets: targets, mailbox: mailbox, scope: call.scope) { return failure }

        var rows = outcome.rows
        var total = outcome.total
        var bodyInfo: [String: Any]? = nil

        if searchBody {
            // Second pass: the newest messages in scope, regardless of whether
            // their metadata matched, so body-only hits can still surface.
            //
            // **Wider than the number of bodies to be read**, because the rows
            // already being returned and the rows that matched on subject or
            // sender come out of it before a single body is fetched. Sweeping
            // exactly `body_scan_limit` and then subtracting from that same set
            // is what made a body-only hit at position `body_scan_limit + 1`
            // unreachable at every limit. See `bodyScanSweepLimit`.
            let sweepLimit = bodyScanSweepLimit(
                bodyScanLimit: bodyScanLimit,
                metadataMatches: outcome.total
            )
            let sweep = scanAllAccounts(
                targets: targets,
                mailbox: mailbox,
                query: nil,
                searchRecipients: false,
                limit: sweepLimit,
                timeout: defaultTimeout,
                call: call
            )
            // The sweep re-reads the same messages the metadata pass did, so it
            // adds nothing to `messages_scanned` -- that field is documented as
            // scan coverage, not as work performed.

            // Skip anything the metadata pass already counted. Testing the row's
            // own subject/sender catches matches that `outcome.total` counted but
            // that the per-mailbox limit trimmed out of `rows` -- counting those
            // again here would inflate total_matches.
            let selection = bodyScanCandidates(
                sweepRows: sweep.rows,
                metadataRows: rows,
                query: query,
                bodyScanLimit: bodyScanLimit
            )
            let candidates = selection.candidates

            let (bodyMatches, bodiesRead, bodiesComplete) = matchBodies(
                candidates: candidates,
                query: query,
                // One deadline for the whole pass, sized to the candidates we
                // actually have rather than to the cap the caller asked for.
                deadline: Date().addingTimeInterval(Double(candidates.count) * bodyFetchBudget + 30),
                call: call
            )
            rows.append(contentsOf: bodyMatches)
            sortNewestFirst(&rows)
            total += bodyMatches.count
            bodyInfo = [
                "bodies_read": bodiesRead,
                "body_matches": bodyMatches.count,
                "body_scan_limit": bodyScanLimit,
                // Complete only if every body was read AND nothing was dropped
                // on the way there: not by the candidate cap, not by the
                // per-mailbox trim inside the sweep itself, and -- the part
                // that was missing -- not by a mailbox the sweep could not read.
                //
                // The sweep is its own scan of the same scope and can fail on
                // its own: a mailbox that raised there, or an account that
                // timed out there, contributes no candidates AND nothing to
                // `sweep.total`, so `rows.count >= total` was satisfied *by*
                // the failure and a sweep that read nothing at all reported
                // `body_scan_complete: true` beside `bodies_read: 0`. That is
                // the shape #57 removed from the metadata scan; the sweep never
                // got it.
                "body_scan_complete": bodyScanComplete(
                    bodiesRead: bodiesComplete,
                    candidates: candidates.count,
                    eligible: selection.eligible,
                    sweep: sweep
                )
            ]
            // How many of the bodies the caller made room for could not be
            // found to read. Reported rather than absorbed: reading three when
            // twenty-five were asked for, and saying nothing, is the shape this
            // whole pass was rebuilt to remove.
            if selection.shortfall > 0 {
                bodyInfo?["body_scan_shortfall"] = selection.shortfall
                let capped = sweep.rows.count < sweep.total
                bodyInfo?["body_scan_shortfall_note"] =
                    "There was room to read \(bodyScanLimit) message body(ies) and only \(candidates.count) message(s) to read them from. "
                    + "The second pass over the newest messages in scope returned \(sweep.rows.count) row(s); a message already among the results, or one that matched on its subject or sender, is not read again. "
                    + (capped
                        ? "That pass is capped at \(sweepLimit) of the \(sweep.total) messages in scope, so raising body_scan_limit widens it."
                        : "That is every message in scope, so no larger body_scan_limit would read more.")
            }
            // The sweep's own coverage, kept separate from the metadata scan's
            // rather than merged into it: they are two reads of the same scope
            // at two moments, and one can succeed where the other failed.
            if !sweep.skipped.isEmpty { bodyInfo?["body_scan_skipped_mailboxes"] = sweep.skipped }
            if !sweep.failed.isEmpty { bodyInfo?["body_scan_failed_accounts"] = sweep.failed }
            if !sweep.changed.isEmpty {
                bodyInfo?["body_scan_changed_mailboxes"] = sweep.changed
                bodyInfo?["body_scan_rows_reverified"] = sweep.reverified
                bodyInfo?["body_scan_rows_dropped"] = sweep.dropped
            }
            if let sweepNote = sweep.coverageNote {
                bodyInfo?["body_scan_note"] =
                    "This describes the second pass, over the newest messages in scope, that the bodies were read from. " + sweepNote
            }
        }

        var payload: [String: Any] = [
            "messages": presentRows(rows, limit: limit),
            "total_matches": total,
            "truncated": total > limit,
            "messages_scanned": outcome.messagesScanned,
            "scanned_mailboxes": outcome.scanned,
            "skipped_mailboxes": outcome.skipped,
            "scan_complete": outcome.scanComplete
        ]
        if let bodyInfo { payload["body_search"] = bodyInfo }
        if !outcome.failed.isEmpty { payload["failed_accounts"] = outcome.failed }
        if !outcome.excluded.isEmpty { payload["excluded_mailboxes"] = outcome.excluded }
        addChangedMailboxes(&payload, outcome)
        if let note = outcome.coverageNote { payload["note"] = note }
        return jsonResult(payload)
    }

    // MARK: - Composition

    /// Splits a recipient field into individual addresses.
    ///
    /// Accepts an array or a single string. A string is split on commas that
    /// sit outside quotes and angle brackets, so a display name like
    /// `"Cross, Susan" <s@example.org>` survives intact — the comma-joined form
    /// was already the only way to reach more than one recipient, so it keeps
    /// working, it just is no longer undefined behaviour.
    private static func recipientList(_ value: JSONValue?) -> [String] {
        guard let strings = value?.stringsValue else { return [] }
        return strings.flatMap(splitAddresses)
    }

    private static func splitAddresses(_ s: String) -> [String] {
        var out: [String] = []
        var current = ""
        var inQuotes = false
        var angleDepth = 0
        for ch in s {
            switch ch {
            case "\"":
                inQuotes.toggle()
                current.append(ch)
            case "<" where !inQuotes:
                angleDepth += 1
                current.append(ch)
            case ">" where !inQuotes:
                angleDepth = max(0, angleDepth - 1)
                current.append(ch)
            case "," where !inQuotes && angleDepth == 0:
                out.append(current)
                current = ""
            default:
                current.append(ch)
            }
        }
        out.append(current)
        return out.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Splits `Display Name <addr@host>` apart. Mail keeps name and address in
    /// separate properties; handed the combined form it files the whole string
    /// as the address.
    private static func parseAddress(_ s: String) -> (name: String?, address: String) {
        guard let open = s.lastIndex(of: "<"),
              let close = s.lastIndex(of: ">"),
              open < close else {
            return (nil, s)
        }
        let address = String(s[s.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
        var name = String(s[s.startIndex..<open]).trimmingCharacters(in: .whitespaces)
        if name.count >= 2 && name.hasPrefix("\"") && name.hasSuffix("\"") {
            name = String(name.dropFirst().dropLast())
        }
        return (name.isEmpty ? nil : name, address.isEmpty ? s : address)
    }

    private static func recipientLinesJXA(_ addresses: [String], className: String, collection: String) -> String {
        addresses.map { entry in
            let parsed = parseAddress(entry)
            let nameProp = parsed.name.map { ", name: '\(escapeJSString($0))'" } ?? ""
            return "msg.\(collection).push(mail.\(className)({address: '\(escapeJSString(parsed.address))'\(nameProp)}));"
        }.joined(separator: "\n")
    }

    /// Rough count of the visible characters in an HTML fragment, used only to
    /// decide whether an empty rendered body means Mail rejected the HTML.
    private static func visibleTextLength(inHTML html: String) -> Int {
        var count = 0
        var inTag = false
        for ch in html {
            if ch == "<" { inTag = true; continue }
            if ch == ">" { inTag = false; continue }
            if !inTag && !ch.isWhitespace { count += 1 }
        }
        return count
    }

    /// Turns the `attachments` argument into verified absolute paths, confined
    /// to `file_dirs`.
    ///
    /// **This is the read half of ADR-011 finding 1 and it was open.** An
    /// attachment path is an absolute POSIX path that macMCP opens on the host
    /// and puts, byte for byte, into a message that then leaves the machine.
    /// Nothing scoped it: `file_dirs` (then `write_dirs`) governed
    /// `destination` and `save_to` and no code path anywhere compared an
    /// attachment path against anything. Reproduced through the live
    /// `hermes-alice` write profile -- `mail_send {"attachments":
    /// ["/tmp/zsec-secret.txt"]}` -- with the file's content arriving base64'd
    /// in Alice's `.Sent` Maildir and decoding back to the secret. A write mail
    /// profile could mail out any file Mail could read.
    ///
    /// The confinement is the same one the write side uses, in the same
    /// direction of failure: a mediated call whose profile carries no
    /// `file_dirs` may attach nothing at all (an access profile has no project
    /// directory, relay derives nothing, so every use of the field refuses --
    /// ADR-011's own logic for finding 1, run the other way), and a call that
    /// has one is confined to it by `realPath`'s component-by-component
    /// resolution, so a symlink inside an allowed directory cannot walk out of
    /// it. An unmediated call -- macmcp on a bare stdio pipe, same-user local
    /// access -- attaches whatever it always could.
    ///
    /// The order is deliberate: the scope is checked **before** the file is
    /// stat'ed, so a refusal cannot be turned into an existence oracle for
    /// paths outside the scope.
    ///
    /// The path handed to Mail is the tilde-expanded one rather than the
    /// symlink-resolved one, matching `destination` and `save_to`: what is
    /// resolved is what gets *checked*, and resolving what gets *used* would
    /// silently rename an attachment reached through a symlink. ADR-011
    /// decision 10 names the residual check-then-use race and why it is
    /// accepted -- planting a symlink inside an allowed directory takes the
    /// same-user access that already runs this process.
    private static func attachmentPaths(_ value: JSONValue?, call: MailCall) -> (paths: [String], failure: MCPCallResult?) {
        guard let raw = value?.stringsValue, !raw.isEmpty else { return ([], nil) }
        var paths: [String] = []
        var missing: [String] = []
        for entry in raw {
            switch call.scope.readableAttachment(entry) {
            case .unscoped, .use: break
            case .refuse(let message): return ([], scopeViolationResult(message))
            case .misconfigured(let message): return ([], errorResult(message))
            }
            let expanded = (entry as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory), !isDirectory.boolValue {
                paths.append(expanded)
            } else {
                missing.append(entry)
            }
        }
        if !missing.isEmpty {
            return ([], errorResult("attachment not found: \(missing.joined(separator: ", "))"))
        }
        return (paths, nil)
    }

    /// JXA that attaches each file after the body.
    ///
    /// `attachments.push` puts the file at the *start* of the message — the
    /// paperclip lands above the text — so the attachment is made at a position
    /// after the last paragraph instead, which is the AppleScript idiom. The
    /// paragraph count is re-read each time because attaching changes it, and
    /// an empty body has no paragraph to insert after, so that case falls back
    /// to push. The settle delay before saving or sending is Mail's long-
    /// standing quirk: a large attachment is still being copied in when the
    /// save command arrives, and the draft is written without it.
    private static func attachmentsJXA(_ paths: [String]) -> String {
        guard !paths.isEmpty else { return "" }
        let literals = paths.map { "'\(escapeJSString($0))'" }.joined(separator: ", ")
        var totalBytes = 0
        for path in paths {
            totalBytes += (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int)
                .flatMap { $0 } ?? 0
        }
        let settle = min(0.5 + Double(totalBytes) / 5_000_000, 8.0)
        return """
        var ATTACHMENTS = [\(literals)];
        for (var ai = 0; ai < ATTACHMENTS.length; ai++) {
            var paras = msg.content.paragraphs;
            var pcount = paras.length;
            if (pcount > 0) {
                mail.make({new: 'attachment', at: paras.at(pcount - 1).after, withProperties: {fileName: Path(ATTACHMENTS[ai])}});
            } else {
                msg.content.attachments.push(mail.Attachment({fileName: Path(ATTACHMENTS[ai])}));
            }
        }
        $.NSThread.sleepForTimeInterval(\(String(format: "%.2f", settle)));
        """
    }

    /// JXA that refuses to hand the message on unless Mail holds exactly the
    /// message the caller asked for: the same recipients, the same subject and
    /// the same sender.
    ///
    /// This is the last line of defence against mail leaving the machine as
    /// something other than what was requested, and both halves of that have
    /// happened. With several compose windows open, the reference returned by
    /// `OutgoingMessage()` bound to a pre-existing window instead of the new
    /// message and `send()` delivered that window's recipient;
    /// `resolveOutgoingJXA` should make that impossible, but the cost of being
    /// wrong is a message that cannot be recalled. And a `from` naming an
    /// address no account owns used to be accepted in silence, Mail
    /// substituting its default account -- so the sender is read back here
    /// too, not only validated up front. What Mail holds is the evidence;
    /// what was asked for is only the request.
    ///
    /// **The abort names the field that differed.** It used to render the two
    /// recipient lists whatever the mismatch was, so a subject carrying a CR
    /// (Mail normalises it to a space, correctly tripping the guard) aborted
    /// with two *identical* recipient lists printed side by side -- reading
    /// like a recipient-tampering alarm, which is the scariest false positive
    /// this guard can raise.
    ///
    /// **And it does not claim more than it knows.** The tail sentence comes
    /// from `composeLeftBehind` when compose defines it, because Mail
    /// autosaves the message being composed and `close({saving: 'no'})` does
    /// not remove a copy already written: "Nothing was sent or saved" was
    /// false every time this fired. Standing alone -- which is how the tests
    /// run it -- it says only that nothing was sent, which is always true at
    /// this point.
    ///
    /// Not private: this is the guard, and a guard that has never been run
    /// against a message it should refuse is not known to work.
    static func preSendGuardJXA(
        to: [String],
        cc: [String],
        bcc: [String],
        subject: String,
        from: String?,
        account: String?,
        /// Whether `senderJXA` resolved `senderAddr` even though the caller
        /// named neither `from` nor `account` -- which it does under a
        /// resource scope, where Mail's default account is not an answer to
        /// anything the caller asked. When it did, there is something to check
        /// the message's own sender against, and it is checked.
        senderResolved: Bool = false
    ) -> String {
        let expected = (to + cc + bcc)
            .map { parseAddress($0).address.lowercased() }
            .map { "'\(escapeJSString($0))'" }
            .joined(separator: ", ")
        // What the sender is expected to be. A `from` is known here in full. An
        // `account` resolves to an address only at run time, in `senderAddr`,
        // which `senderJXA` has already defined by the time this runs. Naming
        // neither leaves nothing to check: Mail's default account is a correct
        // answer to a request that expressed no preference, and the address it
        // chose is reported in the result instead.
        let expectedSender: String
        if let from {
            expectedSender = "'\(escapeJSString(parseAddress(from).address.lowercased()))'"
        } else if account != nil || senderResolved {
            expectedSender = "(typeof senderAddr === 'undefined' || senderAddr === null) ? null : mailAddressOf(senderAddr)"
        } else {
            expectedSender = "null"
        }
        return """
        (function() {
            // Mail hands back a sender as `Display Name <addr>` or as a bare
            // address depending on how the account is configured, so the
            // address is what is compared.
            function mailAddressOf(v) {
                var s = ('' + (v == null ? '' : v)).trim();
                var lt = s.lastIndexOf('<'), gt = s.lastIndexOf('>');
                if (lt >= 0 && gt > lt) s = s.slice(lt + 1, gt).trim();
                return s.toLowerCase();
            }
            function addressesOf(list) {
                var out = [];
                for (var i = 0; i < list.length; i++) {
                    var a = null;
                    try { a = list[i].address(); } catch (e) {}
                    if (a) out.push(('' + a).toLowerCase());
                }
                return out;
            }
            var actual = addressesOf(msg.toRecipients())
                .concat(addressesOf(msg.ccRecipients()))
                .concat(addressesOf(msg.bccRecipients()));
            var expected = [\(expected)];
            var missing = expected.filter(function(a) { return actual.indexOf(a) === -1; });
            var extra = actual.filter(function(a) { return expected.indexOf(a) === -1; });
            var wantSubject = '\(escapeJSString(subject))';
            var gotSubject = '' + msg.subject();
            var wantSender = \(expectedSender);
            var gotSender = null;
            try { gotSender = mailAddressOf(msg.sender()); } catch (e) { gotSender = null; }

            var problems = [];
            if (missing.length || extra.length) {
                problems.push('Mail has it addressed to [' + actual.join(', ')
                    + '] rather than [' + expected.join(', ') + ']');
            }
            if (gotSubject !== wantSubject) {
                problems.push('Mail has the subject as "' + gotSubject + '" rather than "' + wantSubject + '"');
            }
            if (wantSender !== null && gotSender !== wantSender) {
                problems.push('Mail would send it from ' + (gotSender ? gotSender : '(no sender)')
                    + ' rather than ' + wantSender);
            }
            if (problems.length) {
                // Close first, then say what is there: closing stops Mail
                // writing any further copy, so what Drafts holds afterwards is
                // final rather than a value that can still change.
                try { msg.close({saving: 'no'}); } catch (e) {}
                var tail = (typeof composeLeftBehind === 'function')
                    ? composeLeftBehind()
                    : 'Nothing was sent.';
                throw new Error('aborted before sending: ' + problems.join('; ') + '. ' + tail);
            }
        })();
        """
    }

    /// JXA that owns the draft Mail writes behind a compose message's back.
    ///
    /// Mail autosaves whatever it is composing. A message typed by hand has
    /// that copy removed when its window closes; `visible: false` plus a
    /// scripted `send()` means the close never happens, so **every** send left
    /// a permanent full copy -- body, recipients, subject, and an
    /// `X-Apple-Auto-Saved: 1` header -- in the sending account's Drafts.
    /// Three copies on disk per send instead of two, Alice's Drafts going
    /// 13 -> 14 -> 15 across two sends, in a folder `mailbox: "all"` excludes,
    /// so no tool here would have shown a caller it happened. The abort path
    /// was worse: it already called `close({saving: 'no'})` and told the
    /// caller "Nothing was sent or saved" while the draft -- carrying the very
    /// recipient the guard had just refused -- sat on the server.
    ///
    /// Three measurements against Mail 16.0 on the fixture shape this, and the
    /// design follows from them rather than from guessing:
    ///
    /// * `send()` and `save()` each clear the autosaved copy that exists at
    ///   that moment, and Mail writes a **new** one for the message that is
    ///   still open a few seconds later (the leaked draft's own `Date` header
    ///   was 7s *after* the sent copy's). Closing the message stops that: a
    ///   send followed immediately by `close({saving: 'no'})` left Drafts
    ///   unchanged at 20 while delivering the message and filing it in Sent.
    /// * `close({saving: 'no'})` prevents any further autosave but does
    ///   **not** delete one already written. A compose message left open for
    ///   14s autosaved at ~0.3s, and closing it afterwards left the draft
    ///   exactly where it was. That is why the abort path leaked despite
    ///   already closing, and it is why closing alone is not the whole fix.
    /// * A draft saved on purpose carries no `X-Apple-Auto-Saved` header and
    ///   an autosaved one always does, so the two can be told apart. Verified
    ///   across 22 drafts on the fixture: every deliberate `mail.save` draft
    ///   lacked it, every leaked one had it.
    ///
    /// So compose closes the message it opened, and then **checks**. The check
    /// is not decoration: it is what turns "closing prevents the leak" from
    /// something believed into something established on each call, and it is
    /// the only thing that can clean up the abort path, where the copy already
    /// exists by the time anything goes wrong.
    ///
    /// A draft is removed only when all three of these hold, because the
    /// alternative to being sure is deleting a draft the user wrote:
    ///
    /// 1. its id was **not** in that account's Drafts before the compose
    ///    message was created (the snapshot below, taken first for that
    ///    reason),
    /// 2. its subject is this message's subject, and
    /// 3. it carries `X-Apple-Auto-Saved`.
    ///
    /// `mail.delete` moves the draft to Trash rather than erasing it, and the
    /// result says so -- reporting a removal as more final than it is would be
    /// the same kind of claim this exists to stop making.
    ///
    /// Not private: what the sweep will and will not delete is the whole of
    /// its correctness, and it is generated JavaScript, so it is pinned by
    /// running it.
    static func composeDraftHygieneJXA(subject: String) -> String {
        """
        var COMPOSE_SUBJECT = '\(escapeJSString(subject))';
        function mailAddressOf(v) {
            var s = ('' + (v == null ? '' : v)).trim();
            var lt = s.lastIndexOf('<'), gt = s.lastIndexOf('>');
            if (lt >= 0 && gt > lt) s = s.slice(lt + 1, gt).trim();
            return s.toLowerCase();
        }
        function composeAccounts() {
            var out = [];
            try {
                var accts = mail.accounts();
                for (var i = 0; i < accts.length; i++) out.push(accts[i]);
            } catch (e) {}
            return out;
        }
        // The account's own Drafts. A bare name is a path with one component,
        // so `byName('Drafts')` reaches the mailbox at the root rather than a
        // project folder that happens to be called Drafts -- one Apple Event,
        // and Mail's own reading of the string. The full path build is the
        // fallback for an account that does not answer to it, and costs
        // nothing until then.
        function composeDraftsBox(acct) {
            try {
                var direct = acct.mailboxes.byName('Drafts');
                if (direct.exists() === true) return direct;
            } catch (e) {}
            var bound = null;
            try { bound = boundByName(acct.mailboxes); } catch (e) { bound = null; }
            if (bound === null) return null;
            for (var i = 0; i < bound.length; i++) {
                if (bound[i].element !== null && ('' + bound[i].path).toLowerCase() === 'drafts') return bound[i].element;
            }
            return null;
        }
        // Taken before the compose message exists, which is the only moment at
        // which "this draft is not ours" can be established. One bulk id
        // column per account.
        var COMPOSE_DRAFTS_BEFORE = (function() {
            var snap = [];
            var accts = composeAccounts();
            for (var i = 0; i < accts.length; i++) {
                var name = null;
                try { name = '' + accts[i].name(); } catch (e) { continue; }
                var box = composeDraftsBox(accts[i]);
                if (box === null) { snap.push({account: name, box: null, ids: null}); continue; }
                var ids = null;
                try { ids = box.messages.id(); } catch (e) { ids = null; }
                var seen = null;
                if (ids !== null) {
                    seen = Object.create(null);
                    for (var k = 0; k < ids.length; k++) seen['' + ids[k]] = true;
                }
                snap.push({account: name, box: box, ids: seen});
            }
            return snap;
        })();
        // Which account Mail is actually sending from, read off the message
        // rather than off the request. With no `from` and no `account` this is
        // the only way to know, and it is what tells the sweep and the saved
        // draft lookup where to look.
        function composeResolveSenderAccount() {
            var addr = null;
            try { addr = mailAddressOf(msg.sender()); } catch (e) { addr = null; }
            if (addr === null || addr.length === 0) return {address: null, account: null};
            var accts = composeAccounts();
            for (var i = 0; i < accts.length; i++) {
                var addrs = [];
                try { addrs = accts[i].emailAddresses(); } catch (e) { continue; }
                for (var a = 0; a < addrs.length; a++) {
                    if (('' + addrs[a]).trim().toLowerCase() === addr) {
                        try { return {address: addr, account: '' + accts[i].name()}; } catch (e) { return {address: addr, account: null}; }
                    }
                }
            }
            return {address: addr, account: null};
        }
        // Everything the cleanup needs off the live message, taken while it is
        // still open. Two reasons it cannot be left until afterwards. The
        // abort path closes the message before it reports, and a closed
        // message answers nothing. And the subject an autosaved copy carries
        // is the one **Mail** holds, not the one that was asked for: a subject
        // with a CR in it reaches Drafts with a space, so matching on the
        // request alone found no copy and reported a leak as a clean abort --
        // measured, 19 -> 20 drafts under "Nothing was sent or saved".
        var COMPOSE_SENDER = {address: null, account: null};
        var COMPOSE_SUBJECT_SEEN = null;
        function composeObserve() {
            COMPOSE_SENDER = composeResolveSenderAccount();
            try { COMPOSE_SUBJECT_SEEN = '' + msg.subject(); } catch (e) { COMPOSE_SUBJECT_SEEN = null; }
            return COMPOSE_SENDER;
        }
        function composeSubjectMatches(v) {
            var got = '' + v;
            return got === COMPOSE_SUBJECT
                || (COMPOSE_SUBJECT_SEEN !== null && got === COMPOSE_SUBJECT_SEEN);
        }
        // The snapshot entry for one account, or null with `out.detail` saying
        // why there is none.
        function composeDraftEntry(acctName, out) {
            if (acctName === null) {
                out.detail = 'the account Mail composed from could not be identified, so its Drafts was not checked';
                return null;
            }
            for (var i = 0; i < COMPOSE_DRAFTS_BEFORE.length; i++) {
                if (('' + COMPOSE_DRAFTS_BEFORE[i].account).toLowerCase() === ('' + acctName).toLowerCase()) {
                    var entry = COMPOSE_DRAFTS_BEFORE[i];
                    out.account = entry.account;
                    if (entry.box === null || entry.ids === null) {
                        out.detail = 'the Drafts mailbox of account "' + entry.account + '" could not be read';
                        return null;
                    }
                    return entry;
                }
            }
            out.detail = 'account "' + acctName + '" was not in the account list when the message was created';
            return null;
        }
        // The drafts in `entry` that were not there before this message was
        // composed and that carry its subject. Returns null, with
        // `out.detail`, if the mailbox would not hold still.
        //
        // Two columns, two Apple Events, walked by index -- so they are paired
        // only if they came back the same length, the same rule the scan lives
        // by. A mismatch would pair one message's id with another's subject,
        // and this one deletes. It is not hypothetical: this runs moments
        // after `send()`, which is itself removing the autosaved copy, and the
        // first send measured against the fixture caught Drafts mid-change. So
        // it is retried rather than abandoned -- the churn is Mail finishing
        // what the send started, and it settles.
        function composeNewMatchingDrafts(entry, out) {
            var ids = null, subs = null;
            for (var attempt = 0; attempt < \(findAttempts); attempt++) {
                ids = null; subs = null;
                try {
                    ids = entry.box.messages.id();
                    subs = entry.box.messages.subject();
                } catch (e) {
                    out.detail = 'the Drafts mailbox of account "' + entry.account + '" could not be read back: ' + e;
                    return null;
                }
                if (ids.length === subs.length) break;
                ids = null;
                delay(0.4);
            }
            if (ids === null) {
                out.detail = 'the Drafts mailbox of account "' + entry.account + '" kept changing while it was being read';
                return null;
            }
            var hits = [];
            for (var k = 0; k < ids.length; k++) {
                if (entry.ids['' + ids[k]]) continue;
                if (!composeSubjectMatches(subs[k])) continue;
                var numeric = parseInt('' + ids[k], 10);
                if (!isFinite(numeric)) continue;
                hits.push({id: '' + ids[k], numeric: numeric});
            }
            return hits;
        }
        // Finds the copy Mail autosaved, and removes it **only when Mail has
        // let go of the message it was composing**.
        //
        // `mayRemove` is that condition, and it is narrow on purpose. Measured
        // against Mail 16.0: delete the autosaved draft of a compose message
        // Mail still holds and Mail writes it straight back -- 3s later in one
        // run, 12s in another, 15s in a third -- so the delete does not remove
        // a copy, it adds one in Trash beside the copy that returns. That was
        // watched happen end to end: an abort that deleted what it found
        // reported "that copy has been moved to Trash" and Drafts went from 21
        // to 22, one in Trash and a fresh one in Drafts, where doing nothing
        // would have left exactly one.
        //
        // Closing first does not help -- closing stops Mail *updating* the
        // draft, not re-creating one that has gone -- and neither does
        // `mail.delete` on the outgoing message, nor setting it visible and
        // closing it. Every sequence tried ends with one copy in Drafts.
        // `send()` is the one thing that ends Mail's interest in the message,
        // which is why a send followed immediately by a close leaves Drafts
        // untouched, and why removing a leftover is sound only after one.
        //
        // So an abort deletes nothing, and there is a second reason not to:
        // this guard fires when what Mail is holding is not what was asked
        // for, which is the worst possible moment to start deleting things on
        // the strength of having identified them. What it does instead is say
        // what is there, which is all "Nothing was sent or saved" was ever
        // standing in for.
        // Of those, the ones Mail wrote by itself. Without the header a draft
        // is one something else saved on purpose -- including the one
        // `mail_create_draft` just asked for, which is new since the snapshot
        // and carries the same subject -- and it is none of this code's
        // business. Verified across the fixture's 22 drafts: every deliberate
        // save lacks the header, every autosave has it.
        // The RFC Message-ID a draft carries, bare. Read off the bound message,
        // one Apple Event per hit -- and there are normally none or one. It is
        // what tells `mail_create_draft`'s own draft from a copy Mail wrote
        // behind its back when the two share the autosave header; see
        // composeDisownSavedDraft.
        function composeRfcOf(el) {
            var v = null;
            try { v = el.messageId(); } catch (e) { return null; }
            return v == null ? null : ('' + v).replace(/^</, '').replace(/>$/, '');
        }
        function composeAutosavedOnly(entry, hits) {
            var out = [];
            for (var k = 0; k < hits.length; k++) {
                var bound = entry.box.messages.byId(hits[k].numeric);
                var headers = null;
                try { headers = '' + bound.allHeaders(); } catch (e) { headers = null; }
                if (headers === null || !/^X-Apple-Auto-Saved:/im.test(headers)) continue;
                out.push({id: hits[k].id, rfc: composeRfcOf(bound), element: bound});
            }
            return out;
        }
        // The summary, built from the entries still held against this message.
        // Separate from the sweep because it is built twice: once when the
        // sweep runs, and again if the draft this call deliberately saved
        // turns out to be one of them (composeDisownSavedDraft).
        function composeSummariseSweep(out, left, mayRemove) {
            out.found = out.removed + left.length;
            if (left.length) {
                out.left_in_drafts = left.map(function(e) { return e.id; });
            } else {
                delete out.left_in_drafts;
            }
            if (out.found > 0) {
                if (out.removed === out.found) {
                    out.note = 'Mail autosaved a copy of this message while composing it; that copy has been moved to Trash';
                } else if (!mayRemove) {
                    out.note = 'Mail autosaved a copy of this message and it is still in Drafts. It is left alone deliberately: Mail re-creates the autosaved copy of a message it is still holding, so deleting it leaves two copies rather than none';
                } else {
                    out.note = 'Mail autosaved a copy of this message while composing it and it could not be removed; it is still in Drafts';
                }
            } else {
                // Finding nothing is a reading taken at a moment, and the
                // moment is immediately after Mail was told to stop. That is
                // what makes it usually final -- five sends and a 114-second
                // watch on a saved draft produced no copy -- but it is not
                // final under load: six sends run while Mail was being driven
                // hard each left an autosaved copy whose own Date header was
                // 7s after the sent copy's, appearing after this check had
                // already looked and found nothing. So it says what it saw
                // rather than what will be true.
                out.note = 'None was in Drafts when this was checked, immediately after Mail was told to close the message. Mail writes its autosaved copy on its own schedule and has been measured writing one several seconds later when it is busy, so a copy of this message can still appear there.';
            }
            return out;
        }
        function composeSweepDrafts(acctName, mayRemove) {
            var out = {checked: false, removed: 0};
            var entry = composeDraftEntry(acctName, out);
            if (entry === null) return out;
            var hits = composeNewMatchingDrafts(entry, out);
            if (hits === null) return out;
            var autosaved = composeAutosavedOnly(entry, hits);
            out.checked = true;
            out.mayRemove = mayRemove ? true : false;
            var leftAlone = [];
            var failures = [];
            for (var k = 0; k < autosaved.length; k++) {
                if (!mayRemove) { leftAlone.push({id: autosaved[k].id, rfc: autosaved[k].rfc}); continue; }
                try { mail.delete(autosaved[k].element); out.removed++; }
                catch (e) { failures.push('' + autosaved[k].id + ': ' + e); }
            }
            if (failures.length) out.not_removed = failures;
            // Kept so the summary can be rebuilt once the deliberate draft is
            // known. Removed from the result before it is returned -- see
            // composeCloseSweep.
            out.held = leftAlone;
            return composeSummariseSweep(out, leftAlone, mayRemove);
        }
        // **The draft `mail_create_draft` asked for is not a leak, whatever
        // header it carries.**
        //
        // The rule this replaces -- a deliberate draft has no
        // X-Apple-Auto-Saved, an autosave always has one -- held for all 22
        // fixture drafts and for every compose that finishes quickly, and it
        // does not hold for a slow one. Reproduced on Mail 16.0 against the
        // fixture with a 300,000-character body and 40 attachments (~30s of
        // compose): Mail's autosave timer fired while the message was still
        // being built, `mail.save()` then saved **over that same copy**, and
        // the one message in Drafts came out carrying `X-Apple-Auto-Saved: 1`
        // *and* the Message-Id this call reports as the draft. It appeared in
        // `draft` and in `autosaved_draft.left_in_drafts` at once: one copy on
        // disk, nothing deleted, and a report saying a copy had leaked.
        //
        // The discriminator is the draft's own identity, which the saved-draft
        // lookup has already read back off the message. Both handles are
        // checked -- the numeric id, and the RFC Message-ID for the case where
        // the account has re-uploaded the draft and the numeric id has moved
        // on -- because either one matching is proof enough that this is the
        // message that was asked for.
        //
        // Nothing is un-deleted here: this only ever runs on the
        // `mail_create_draft` path, where `mayRemove` is false and the entries
        // are the ones that were left alone.
        function composeDisownSavedDraft(sweep, saved) {
            if (sweep === null || sweep === undefined || !sweep.checked) return sweep;
            var held = sweep.held || [];
            if (saved === null || saved === undefined || held.length === 0) return sweep;
            var wantId = saved.message_id == null ? null : '' + saved.message_id;
            var wantRfc = (saved.rfc_message_id == null || saved.rfc_message_id === '')
                ? null : ('' + saved.rfc_message_id).replace(/^</, '').replace(/>$/, '');
            var kept = [], mine = 0;
            for (var i = 0; i < held.length; i++) {
                var e = held[i];
                var isOwn = (wantId !== null && e.id === wantId)
                    || (wantRfc !== null && e.rfc !== null && e.rfc === wantRfc);
                if (isOwn) { mine++; continue; }
                kept.push(e);
            }
            if (mine === 0) return sweep;
            sweep.held = kept;
            composeSummariseSweep(sweep, kept, sweep.mayRemove);
            sweep.saved_over_autosave = true;
            sweep.note = 'Mail autosaved a copy of this message while it was still being composed and the save then landed on that same copy, so the draft reported above carries Mail\\'s X-Apple-Auto-Saved header. That is the draft that was asked for, not an extra copy of it'
                + (sweep.found > 0 ? '; the count here excludes it.' : ', and nothing else was in Drafts when this was checked.');
            return sweep;
        }
        // Takes the bookkeeping back out of the reported object. `held` exists
        // so the summary can be rebuilt; it is not an answer to anything.
        function composeCloseSweep(sweep) {
            if (sweep !== null && sweep !== undefined) { delete sweep.held; delete sweep.mayRemove; }
            return sweep;
        }
        // The sentence the pre-send guard puts after what went wrong. It says
        // what was left behind rather than asserting that nothing was.
        var COMPOSE_SWEEP = null;
        function composeLeftBehind() {
            // Nothing is deleted here -- see composeSweepDrafts.
            COMPOSE_SWEEP = composeSweepDrafts(COMPOSE_SENDER.account, false);
            if (!COMPOSE_SWEEP.checked) {
                return 'Nothing was sent. Mail autosaves the message it is composing, and whether it left a copy in Drafts could not be checked: '
                    + COMPOSE_SWEEP.detail + '.';
            }
            // Never "nothing was saved". An abort is the one path that hands
            // the message to Mail neither by sending it nor by saving it, so
            // Mail keeps the compose message -- `close` does not remove it
            // from `outgoingMessages` -- and autosaves it whenever its timer
            // next comes round. That was measured at under a second on a Mail
            // that had been running a while and at **30 seconds** on one just
            // relaunched, which is long enough for this check to look, find
            // nothing, and say so truthfully about a copy that then appears.
            // What it can say is what it saw.
            if (COMPOSE_SWEEP.found === 0) {
                return 'Nothing was sent, and no draft was saved for it. Mail keeps a compose message it has been told to close, though, and autosaves it into Drafts on its own schedule -- within a second on a busy Mail, 30s on one just relaunched -- so a copy of this message may still appear in the Drafts of account "'
                    + COMPOSE_SWEEP.account + '". None was there when this was checked.';
            }
            return 'Nothing was sent, but Mail had already autosaved a copy of this message in the Drafts of account "'
                + COMPOSE_SWEEP.account + '" and it is still there (message id '
                + (COMPOSE_SWEEP.left_in_drafts || []).join(', ')
                + '). It is not deleted, because Mail re-creates the autosaved copy of a message it is still holding: deleting it would leave two copies rather than none.';
        }
        """
    }

    /// JXA that pins `msg` to the outgoing message just created.
    ///
    /// The reference `OutgoingMessage()` hands back is not reliably the message
    /// that `push` added — with other compose windows open it can resolve to
    /// one of those instead, which is how a test send once went to a stranger's
    /// address that appeared nowhere in the request. `id` is assigned on
    /// creation and read-only, so re-finding the message by id in the live
    /// collection gives an unambiguous reference to mutate and send.
    private static let resolveOutgoingJXA = """
    var newMessageId = draft.id();
    var msg = (function() {
        // `byId`, not a walk ending in `open[i]`. A positional specifier
        // re-resolves by position on every access, and this reference is held
        // across setting the recipients, the body and the attachments, then the
        // send -- so another compose message appearing in the collection
        // meanwhile would move it onto a different message (#50).
        var byId = mail.outgoingMessages.byId(newMessageId);
        var here = false;
        try { here = byId.exists(); } catch (e) { here = false; }
        return here ? byId : null;
    })();
    if (!msg) { throw new Error('could not identify the newly created message in Mail; nothing was sent or saved'); }
    """

    /// Shared email composition: validates params, builds JXA, runs it.
    ///
    /// `visible` controls whether a compose window opens. `finalAction` is the
    /// JXA run once the message is fully built, and must leave a `result`
    /// object in scope for the caller to return. `afterClose` runs after the
    /// compose message has been closed, for work that needs the *saved*
    /// message rather than the one being composed.
    /// `postProcess` gets the decoded result payload before it is returned, so
    /// a caller can add to it something only a read-back can establish.
    ///
    /// **Compose owns the compose message from creation to close.** It is
    /// created, used, closed, and then the account's Drafts is checked for the
    /// copy Mail autosaves behind its back -- see `composeDraftHygieneJXA` for
    /// why each of those steps is there and what was measured to put it there.
    /// The order is deliberate at both ends: the sender is validated and the
    /// Drafts snapshot taken **before** `mail.OutgoingMessage` exists, so a
    /// request that is going to be refused creates nothing at all; and the
    /// close comes immediately after the send or save, before anything slow,
    /// because everything between them is time in which Mail can autosave.
    private static func composeEmail(
        _ args: JSONObject?,
        visible: Bool,
        finalAction: String,
        disposesMessage: Bool,
        call: MailCall,
        requiredMailbox: String? = nil,
        afterClose: String = "",
        postProcess: (([String: Any]) -> [String: Any])? = nil
    ) -> MCPCallResult {
        let to = recipientList(args?["to"])
        guard !to.isEmpty else {
            return errorResult("to is required")
        }
        guard let subject = args?["subject"]?.stringValue else {
            return errorResult("subject is required")
        }
        let body = args?["body"]?.stringValue
        let htmlBody = args?["html_body"]?.stringValue
        guard body != nil || htmlBody != nil else {
            return errorResult("body or html_body is required")
        }

        // Before `mail.OutgoingMessage` exists, for the same reason the sender
        // is validated before it: a request that is going to be refused must
        // compose nothing at all, or Mail is left holding a message it will
        // autosave into Drafts behind the caller's back.
        let (attachments, attachmentFailure) = attachmentPaths(args?["attachments"], call: call)
        if let attachmentFailure { return attachmentFailure }

        // `html content` and `content` are the same underlying body, and the
        // HTML wins when both are set, so only one is sent. Mail generates the
        // plain-text alternative part itself.
        let contentProp: String
        if let htmlBody {
            contentProp = "htmlContent: '\(escapeJSString(htmlBody))'"
        } else {
            contentProp = "content: '\(escapeJSString(body ?? ""))'"
        }

        var recipientLines = recipientLinesJXA(to, className: "Recipient", collection: "toRecipients")
        let cc = recipientList(args?["cc"])
        if !cc.isEmpty {
            recipientLines += "\n" + recipientLinesJXA(cc, className: "CcRecipient", collection: "ccRecipients")
        }
        let bcc = recipientList(args?["bcc"])
        if !bcc.isEmpty {
            recipientLines += "\n" + recipientLinesJXA(bcc, className: "BccRecipient", collection: "bccRecipients")
        }

        // ADR-011: `mail_accounts` scopes the identity a message is sent *as*.
        // It says nothing about who it is sent *to* -- a `write` mail profile
        // is an exfiltration channel and this does not close it, which is why
        // `read` is the default mode and why the tool allowlist matters.
        let scopeAccounts = allowedList(call.scope.accountsAccess)
        let draftScopeMailboxes = requiredMailbox == nil ? nil : allowedList(call.scope.mailboxesAccess)
        let senderSnippet = senderJXA(
            from: args?["from"]?.stringValue,
            account: args?["account"]?.stringValue,
            scopeAccounts: scopeAccounts,
            scopeMailboxes: draftScopeMailboxes,
            requiredMailbox: requiredMailbox
        )
        let visibleProp = visible ? "" : ",\n    visible: false"

        // `html content` is marked deprecated in Mail's dictionary ("does
        // nothing at all") but in fact still renders when set at creation. If a
        // future Mail makes good on the deprecation the body would silently
        // come out empty, so it is checked rather than assumed.
        let htmlGuard = htmlBody.map { html in
            visibleTextLength(inHTML: html) == 0 ? "" : """
            if (renderedChars === 0) {
                try { msg.close({saving: 'no'}); } catch (e) {}
                throw new Error('Mail produced an empty body from html_body — this build of Mail no longer accepts HTML. Resend using body instead. ' + composeLeftBehind());
            }
            """
        } ?? ""

        let script = """
        ObjC.import('Foundation');
        var mail = Application('Mail');
        \(boundByNameJXA)
        \(senderSnippet.lines)
        \(composeDraftHygieneJXA(subject: subject))
        var draft = mail.OutgoingMessage({
            subject: '\(escapeJSString(subject))',
            \(contentProp)\(visibleProp)
        });
        mail.outgoingMessages.push(draft);
        \(resolveOutgoingJXA)
        \(recipientLines)
        \(senderSnippet.prop)
        \(attachmentsJXA(attachments))
        // Read off the live message, before anything can close it: which
        // identity Mail is really sending as, and the subject Mail really
        // holds. Both are what the cleanup and the result are then built from.
        composeObserve();
        // Whitespace is stripped before counting, so this is not the body's
        // length -- 'just one line here' reports 15, not 18. It is deliberate:
        // the question it answers is "did Mail render anything visible", and
        // that is better served by ignoring whitespace than by counting it. Both
        // compose schemas say so, because a caller comparing this against
        // body.count otherwise sees a mismatch on every message with a space in
        // it and has nothing to explain it.
        var renderedChars = 0;
        try { renderedChars = ('' + msg.content()).replace(/\\s+/g, '').length; } catch (e) {}
        \(htmlGuard)
        \(preSendGuardJXA(
            to: to,
            cc: cc,
            bcc: bcc,
            subject: subject,
            from: args?["from"]?.stringValue,
            account: args?["account"]?.stringValue,
            senderResolved: scopeAccounts != nil || draftScopeMailboxes != nil
        ))
        // With neither `from` nor `account` given this is the only thing that
        // says which identity the message went out as, and it is what points
        // the Drafts sweep and the saved-draft lookup at the right account.
        var composeSenderAccount = COMPOSE_SENDER.account;
        var result = {
            recipients: {to: \(to.count), cc: \(cc.count), bcc: \(bcc.count)},
            attachments: \(attachments.count),
            content_type: '\(htmlBody != nil ? "html" : "text")',
            rendered_chars: renderedChars,
            from: COMPOSE_SENDER.address,
            account: composeSenderAccount
        };
        \(finalAction)
        // Close the moment the send or save is done, with **nothing** in
        // between. Mail writes an autosaved copy of the message it is still
        // holding a few seconds after a send -- the leaked draft's own Date
        // header was 7s after the sent copy's -- and closing is what stops it.
        // The width of this gap is the whole of the fix: a send followed
        // immediately by this close left Drafts unchanged across two sends on
        // the fixture, and putting the Drafts check in the gap instead (a
        // second or so of Apple Events) was enough to let the copy through
        // again, once for Alice and once for Bob.
        try { msg.close({saving: 'no'}); } catch (e) {}
        // Then account for it, which is now a reading taken after Mail has
        // been told to stop. Reported unconditionally, found or not: a leaked
        // draft is invisible to every other tool here -- `mailbox: "all"`
        // excludes Drafts -- so "there was none" and "nobody looked" have to
        // be told apart in the result rather than inferred from a missing
        // field.
        result.autosaved_draft = COMPOSE_SWEEP === null
            ? composeSweepDrafts(composeSenderAccount, \(disposesMessage))
            : COMPOSE_SWEEP;
        \(afterClose)
        // `afterClose` is where the deliberate draft becomes identifiable, so
        // the sweep's bookkeeping is only finished here.
        composeCloseSweep(result.autosaved_draft);
        JSON.stringify(result);
        """
        // `scopable: false` is about the *timeout* message -- composing has
        // nothing to narrow, so "narrow the scope" would be advice the caller
        // cannot follow. It is a different word from the resource scope above.
        let (output, error) = runJXA(script, retries: 0, scopable: false, call: call)
        if let error { return mailError(error) }
        guard let data = output.data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return textResult(output)
        }
        return jsonResult(postProcess?(payload) ?? payload)
    }

    /// What Mail actually composed, compared with what the caller asked for.
    struct BodyCheck {
        /// True when the message's `text/plain` alternative is the body that was
        /// asked for.
        let matches: Bool
        /// Present when it is not, saying how it differs.
        let detail: String?

        var dict: [String: Any] {
            var out: [String: Any] = ["plain_text_matches_body": matches]
            if let detail { out["detail"] = detail }
            return out
        }
    }

    /// Compares the `text/plain` alternative of a composed message against the
    /// body that was requested.
    ///
    /// This exists because Mail rewrites the body of anything composed through
    /// its scripting interface, and the compose script cannot see it happen:
    /// `msg.content()` reads back exactly what was set, and the alternatives are
    /// generated later. So `rendered_chars` reports a plausible number for a
    /// message whose plain-text part is quoted, or empty.
    ///
    /// Reading the saved message is the only way to know, which is why this
    /// takes raw source rather than anything Mail said.
    static func checkComposedBody(source: Data, requestedBody: String) -> BodyCheck {
        func normalise(_ s: String) -> String {
            s.replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        guard let plainPart = firstPlainTextPart(of: MIME.parse(source)) else {
            return BodyCheck(
                matches: false,
                detail: "the message has no text/plain part — the body exists only as HTML, which a plain-text-preferring client will show as blank"
            )
        }
        let plain = normalise(
            String(data: plainPart, encoding: .utf8)
                ?? String(data: plainPart, encoding: .isoLatin1)
                ?? ""
        )
        let wanted = normalise(requestedBody)
        if plain == wanted { return BodyCheck(matches: true, detail: nil) }

        if plain.isEmpty && !wanted.isEmpty {
            return BodyCheck(
                matches: false,
                detail: "Mail wrote an empty text/plain part; the body survives only in the text/html alternative, so any client that prefers plain text shows this message as blank"
            )
        }
        // Mail derives the plain-text alternative from HTML, and it wraps a
        // scripted body in <blockquote type="cite">, which comes out as "> " on
        // every line.
        let unquoted = normalise(
            plain.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.hasPrefix("> ") ? String($0.dropFirst(2)) : ($0 == ">" ? "" : String($0)) }
                .joined(separator: "\n")
        )
        if unquoted == wanted {
            return BodyCheck(
                matches: false,
                detail: "Mail quoted the body: every line of the text/plain part is prefixed with \"> \", so the recipient reads it as quoted or forwarded text rather than as the sender's own words"
            )
        }
        return BodyCheck(
            matches: false,
            detail: "the text/plain part is not the body that was supplied"
        )
    }

    /// The first `text/plain` part that is a body rather than an attachment.
    ///
    /// Iterative, like `MIME.attachments(of:)` and for the same reason: a walk
    /// that recurses over a tree whose depth the sender chose is a way to
    /// exhaust the stack, and this one is reached from a compose path that can
    /// be handed back a message someone else wrote.
    private static func firstPlainTextPart(of root: MIME.Part) -> Data? {
        var stack: [MIME.Part] = [root]
        while let part = stack.popLast() {
            if part.isMultipart {
                stack.append(contentsOf: part.parts.reversed())
                continue
            }
            guard part.contentType == "text/plain",
                  part.filename == nil,
                  part.disposition != "attachment" else { continue }
            return part.decodedBody
        }
        return nil
    }

    /// Composed invisibly on purpose. Composing with `visible: true` puts a real
    /// window on screen, and a frontmost compose window is something Mail can
    /// act on in place of the message the script is holding — which is how a
    /// send once went out to the recipient of an unrelated window the user had
    /// open, rather than the address that was passed in. Nothing is gained by
    /// the window: `send` needs no UI.
    ///
    /// The close that `composeEmail` runs straight after this is what stops
    /// the send leaving a full copy of the message in Drafts. `visible: false`
    /// is what made it necessary -- there is no window whose closing would
    /// have done it -- so the two go together, and neither can be dropped in
    /// favour of the other.
    private static func sendEmail(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        let call = MailCall.forArguments(args, default: Budget.send, meta: ctx.meta)
        // Compose takes no mailbox. The account it may send *as* is the whole
        // of what `mail_accounts` governs here, and a `from` whose owning
        // account is out of scope is refused inside `senderJXA`, where which
        // account owns an address is answerable.
        //
        // **And `mail_send`, unlike `mail_create_draft`, does not check a
        // destination mailbox against `mail_mailboxes`.** The two compose the
        // identical message and they are deliberately answered differently.
        // What this tool produces is a message on the wire; the copy Mail
        // files in the sending account's Sent afterwards is bookkeeping about
        // a message the call has already delivered -- the same category
        // ADR-011 decision 11 exempts the autosave sweep under, and not a
        // destination the caller chose, named, or gets a handle to. Requiring
        // `Sent` in `mail_mailboxes` would take sending away from every write
        // profile in order to bound a copy that changes nothing about who
        // received the mail. `mail_create_draft` is the opposite case in every
        // one of those respects; see `draftDestinationRefusal`.
        if let refusal = scopeRefusal(for: ctx, call: call, mailboxKeys: []) { return refusal }
        invalidateSourceCache()
        // `disposesMessage: true`: after `send()` Mail has let go of the
        // compose message, which is the one state in which removing a leftover
        // autosaved copy sticks rather than provoking another.
        return composeEmail(args, visible: false, finalAction: """
        msg.send();
        result.status = 'sent';
        """, disposesMessage: true, call: call)
    }

    /// After saving, the draft is looked up and its identifiers returned.
    ///
    /// This is what makes a draft verifiable. Mail's numeric id for a freshly
    /// saved IMAP draft is short-lived — the server takes the upload and hands
    /// back its own copy, and the local one is gone — so the RFC Message-ID
    /// goes back too, and `mail_get_email` accepts either.
    /// JXA that finds the draft just saved and names it, defining `savedDraft`.
    ///
    /// Nothing in the compose script can hand the saved message back: `save`
    /// returns nothing, and the outgoing message it was composed from is not the
    /// draft the account filed. So the draft is found by subject in the
    /// account's Drafts mailbox, newest id first.
    ///
    /// The id and subject columns are separate Apple Events, so the newest id
    /// carrying that subject is a **guess** until the message confirms it.
    /// Binding by that id and reading the subject back off the bound message is
    /// what turns it into an answer -- and it is the handle `body_check` then
    /// fetches a source for, so naming the wrong message here would check the
    /// wrong draft's body (#50). The Message-ID is read off the same bound
    /// message rather than out of a third column, which is one Apple Event
    /// fewer and one fewer thing to zip by index.
    ///
    /// **A caller who named neither `account` nor `from` gets an answer too.**
    /// The walk used to admit an account only when its name matched `account`
    /// or one of its addresses matched `from`; with both null nothing could
    /// ever match, so `savedDraft` came back null and `mail_create_draft`
    /// answered `{"status": "draft created", "draft": null}` with no
    /// `body_check` at all -- on the **default** path, which is what a caller
    /// with one account uses. The draft was written; its `text/plain` part was
    /// empty, which is exactly the failure `body_check` exists to report.
    ///
    /// Two things scope it instead. `composeSenderAccount`, when compose has
    /// defined it, is the account Mail said it was sending from, read off the
    /// message -- an answer rather than a guess. Failing that the search is
    /// unscoped, which is right for the request that named no scope: the draft
    /// is looked for wherever it is, and the subject plus the read-back off
    /// the bound message is still what decides.
    ///
    /// `includeHelpers` is false where the caller has already emitted
    /// `boundByNameJXA` -- compose has, since its Drafts snapshot needs it.
    ///
    /// Not private: this is the fourth place the same positional binding was
    /// found, and it can only be pinned by running it against a mailbox that
    /// changes between two column fetches.
    static func savedDraftLookupJXA(
        account: String?,
        from: String?,
        subject: String,
        includeHelpers: Bool = true
    ) -> String {
        let acctExpr = account.map { "'\(escapeJSString($0))'.toLowerCase()" } ?? "null"
        let fromExpr = from.map { "'\(escapeJSString($0))'.toLowerCase()" } ?? "null"
        return """
\(includeHelpers ? boundByNameJXA : "")
var savedDraft = (function() {
    var wantAcct = \(acctExpr);
    var wantFrom = \(fromExpr);
    var SUBJECT = '\(escapeJSString(subject))';
    // Nothing was named, so ask the message. `composeSenderAccount` is the
    // account Mail reported as the sender of the message that was just saved;
    // outside compose there is no such variable and the search stays unscoped.
    if (wantAcct === null && wantFrom === null
            && typeof composeSenderAccount !== 'undefined' && composeSenderAccount) {
        wantAcct = ('' + composeSenderAccount).toLowerCase();
    }
    // With no scope of any kind, every account is a candidate. Returning null
    // instead is what cost the default path its draft id and its body_check.
    var unscoped = wantAcct === null && wantFrom === null;
    try {
        var accts = boundByNameOrThrow(mail.accounts, 'the account list');
        for (var i = 0; i < accts.length; i++) {
            var name = accts[i].name;
            var match = unscoped || (wantAcct !== null && name.toLowerCase() === wantAcct);
            if (!match && wantFrom !== null) {
                var addrs = accts[i].element.emailAddresses();
                for (var a = 0; a < addrs.length; a++) {
                    if (('' + addrs[a]).toLowerCase() === wantFrom) { match = true; break; }
                }
            }
            if (!match) continue;
            var mbs = boundByNameOrThrow(accts[i].element.mailboxes, 'the mailbox list of account "' + name + '"');
            // The account's own Drafts is the one at the root of it, so it is
            // tried first: a user folder called `Drafts` nested inside a
            // project is enumerated under the same leaf name and Mail lists
            // children before parents. The loop still falls through to any
            // other mailbox of that name rather than giving up, which is what
            // it did before and is why a nested Drafts never shadowed the real
            // one -- this only stops it costing a wasted pass.
            var order = [];
            for (var j = 0; j < mbs.length; j++) {
                if (mbs[j].element !== null && mbs[j].path.toLowerCase() === 'drafts') order.push(mbs[j]);
            }
            for (var j = 0; j < mbs.length; j++) {
                if (mbs[j].element !== null && mbs[j].path.toLowerCase() !== 'drafts'
                    && mbs[j].name.toLowerCase() === 'drafts') order.push(mbs[j]);
            }
            for (var j = 0; j < order.length; j++) {
                var box = order[j];
                var drafts = box.element;
                // The id and subject columns are separate Apple Events,
                // so the newest id carrying this subject is a guess
                // until the message itself confirms it. Binding by that
                // id and reading the subject back off the bound message
                // is what turns it into an answer -- and it is the
                // handle `body_check` then fetches a source for, so
                // naming the wrong message here would check the wrong
                // draft's body (#50). The third column this used to
                // fetch is gone: the Message-ID is read off the message.
                for (var attempt = 0; attempt < \(findAttempts); attempt++) {
                    var ids = drafts.messages.id();
                    var subs = drafts.messages.subject();
                    if (ids.length !== subs.length) continue;
                    var best = -1;
                    for (var k = 0; k < ids.length; k++) {
                        if (('' + subs[k]) !== SUBJECT) continue;
                        if (best < 0 || ids[k] > ids[best]) best = k;
                    }
                    if (best < 0) break;
                    var numeric = parseInt('' + ids[best], 10);
                    if (!isFinite(numeric)) break;
                    var saved = drafts.messages.byId(numeric);
                    var gotSubject = null;
                    try { gotSubject = '' + saved.subject(); } catch (e) { continue; }
                    if (gotSubject !== SUBJECT) continue;
                    var rfc = '';
                    try { var r = saved.messageId(); rfc = r == null ? '' : '' + r; } catch (e) {}
                    return {
                        account: name,
                        mailbox: box.path,
                        message_id: '' + ids[best],
                        rfc_message_id: rfc
                    };
                }
            }
        }
    } catch (e) { return {lookup_error: '' + e}; }
    return null;
})();
"""
    }

    /// The mailbox `mail.save()` files a draft into: the sending account's
    /// own `Drafts`, at the root of it.
    ///
    /// A bare name is a path with one component, so this is the path the
    /// compose script already binds (`acct.mailboxes.byName('Drafts')`) and
    /// the path `savedDraftLookupJXA` reports back as the draft's `mailbox`.
    static let draftDestination = "Drafts"

    /// ADR-011's reconciliation rule applied to the one mailbox
    /// `mail_create_draft` writes into.
    ///
    /// **Three tools used to give three answers about one mailbox.** With
    /// `mail_mailboxes: ["Archive", "INBOX"]`: `mail_move` to `Drafts` was
    /// refused as "outside the mailboxes this client may reach";
    /// `mail_create_draft` wrote a complete message -- recipients, subject,
    /// body, attachments -- into that same `Drafts`; and `mail_get_email` on
    /// the id it handed back refused it as out of scope. So a profile could
    /// put a message somewhere it could not move one and could not read one,
    /// and the tool that did it returned the handle that every other tool then
    /// declined to honour.
    ///
    /// `mail_mailboxes` is described to the operator as "mailbox paths within
    /// those accounts this client may reach", and writing a message into a
    /// mailbox is reaching it -- more so than reading, not less. Decision 11's
    /// exemption does not stretch to cover this: it excuses *bookkeeping about
    /// the message a tool just wrote* (the Drafts sweep for the copy Mail
    /// autosaves behind the caller's back, which can surface nothing but the
    /// client's own message), and the creation itself is the write, not
    /// bookkeeping about it. The alternative reading -- `mail_mailboxes`
    /// governs reads only -- would have to be written into the field's
    /// description and would leave `mail_move`, which is also a write,
    /// enforcing something the field no longer claimed.
    ///
    /// So a profile whose `mail_mailboxes` does not name `Drafts` cannot
    /// draft. That is a real cost and it is the intended one: it is exactly
    /// the cost of not being able to `mail_move` into `Drafts`, which that
    /// profile already pays.
    ///
    /// **Matched as a path, with no leaf-name fallback.** `mailboxTargets`
    /// accepts a leaf name for an argument the caller *wrote*, because a bare
    /// name a human typed is worth resolving; nobody wrote this one. A grant
    /// of `Projects/Drafts` is a grant of a project folder that happens to be
    /// called Drafts, and it is not a grant of the account's Drafts -- which
    /// is the same conclusion `mail_move` reaches, one step later, when
    /// `fmAllowed` checks the *resolved* destination path rather than the
    /// string the caller passed.
    static func draftDestinationRefusal(call: MailCall, account: String? = nil) -> MCPCallResult? {
        // `.refuse` is `presenceRefusal`'s to answer and it has already run;
        // `.unscoped` is macmcp on a bare stdio pipe and must be untouched.
        // Written as an exhaustive switch rather than `guard case .allowed
        // ... else { return nil }`: that shape's `else` used to catch only
        // those two already-handled states, and silently caught
        // `.confirmedEmpty` too the moment it was added -- a profile with
        // zero mailboxes in scope could draft into Drafts anyway, which is
        // exactly the hole this function exists to close.
        switch call.scope.mailboxesAccess {
        case .unscoped, .refuse:
            return nil
        // Every mailbox reachable, Drafts included -- nothing to check.
        case .unrestricted:
            return nil
        // Zero mailboxes in scope, Drafts among the rest of them.
        case .confirmedEmpty:
            return scopeViolationResult(
                "a draft is saved in the sending account's \"\(draftDestination)\" mailbox, which "
                + "is outside the mailboxes this client may reach. This client's mail_mailboxes is "
                + "confirmed empty — it may reach no mailbox at all. Nothing was composed and "
                + "nothing was written. `mail_create_draft` takes no mailbox argument -- the "
                + "destination is always the account's own \(draftDestination) -- so this profile "
                + "cannot create drafts at all until \(draftDestination) is one of the mailboxes it "
                + "may reach."
            )
        case .allowed(let allowed):
            let applicable = call.scope.allowedMailboxes(forAccount: account) ?? []
            guard MailScope.names(draftDestination, oneOf: applicable) else {
                return scopeViolationResult(
                    "a draft is saved in the sending account's \"\(draftDestination)\" mailbox, which "
                    + "is outside the mailboxes this client may reach. It may reach: "
                    + allowed.joined(separator: ", ") + ". Nothing was composed and nothing was "
                    + "written. `mail_create_draft` takes no mailbox argument -- the destination is "
                    + "always the account's own \(draftDestination) -- so this profile cannot create "
                    + "drafts at all until \(draftDestination) is one of the mailboxes it may reach. "
                    + "It is the same refusal mail_move gives for a move into \(draftDestination)."
                )
            }
            return nil
        }
    }

    private static func createDraft(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        let call = MailCall.forArguments(args, default: Budget.createDraft, meta: ctx.meta)
        if let refusal = scopeRefusal(for: ctx, call: call, mailboxKeys: []) { return refusal }
        let account = args?["account"]?.stringValue
        let from = args?["from"]?.stringValue
        // The mailbox this call writes into. It is not an argument, which is
        // why it went unchecked; it is still a mailbox this client is reaching.
        // `from` takes precedence over `account` in `senderJXA`, so only narrow
        // the Swift pre-check by `account` when `from` is absent; `senderJXA`
        // enforces the actual resolved sender account before creating the message.
        if let refusal = draftDestinationRefusal(call: call, account: from == nil ? account : nil) { return refusal }
        invalidateSourceCache()
        let subject = args?["subject"]?.stringValue ?? ""

        let finalAction = """
        mail.save(msg);
        result.status = 'draft created';
        """
        // Everything below runs after the compose message has been closed.
        // The 1.5s wait for the account to file the draft used to sit between
        // the save and the close, which is a second and a half of Mail being
        // free to autosave a second copy of the same message.
        let afterClose = """
        // Let the account file the saved draft before looking for it.
        $.NSThread.sleepForTimeInterval(1.5);
        \(savedDraftLookupJXA(account: account, from: from, subject: subject, includeHelpers: false))
        result.draft = savedDraft;
        // The draft that was just saved is not one of Mail's leaked copies,
        // even when it carries Mail's autosave header -- which it does when
        // the autosave timer fired mid-compose and the save landed on that
        // copy. See composeDisownSavedDraft.
        composeDisownSavedDraft(result.autosaved_draft, savedDraft);
        """
        // **`body_check` is a measurement, and it is no longer taken unasked.**
        //
        // Mail rewrites the body of anything composed through its scripting
        // interface -- a plain body comes back quoted, and a saved draft's
        // `text/plain` part comes back empty -- and nothing in the compose
        // script can see it happen, because `content()` reads back exactly what
        // was set and the alternatives are generated afterwards. Reporting
        // `rendered_chars` and calling it a success is how that went unnoticed,
        // and reading the saved draft back is the only way to know.
        //
        // But it is the *same answer every time*: CLAUDE.md and this tool's own
        // description both state that the plain part comes back empty for every
        // scripted draft, ruled out against eight alternatives on Mail 16. A
        // guard documented to fire on 100% of calls is a diagnostic, and paying
        // a full source download on every draft to be told a constant is not
        // what a caller asked for -- on a 70 MB draft it is 70 MB.
        //
        // So it is behind `verify_body`, and what is reported by default is
        // `null` rather than `false`. Null is the difference between "not
        // measured" and "measured and wrong", and it is the shape `fidelity`
        // already uses for a `message_size` Mail would not give: a hardcoded
        // `false` would become a confidently wrong answer the day a Mail
        // release stops rewriting the body, which is precisely the failure this
        // whole check exists to catch.
        //
        // Only ever for a plain `body`: the plain-text part of an html_body
        // message is Mail's own rendering, and there is nothing to compare it
        // against.
        //
        // `disposesMessage: false`: `save` does not end Mail's interest in the
        // compose message, so an autosaved copy is reported rather than
        // deleted -- deleting one Mail is still holding brings it back.
        let verifyBody = args?["verify_body"]?.boolValue ?? false
        return composeEmail(args, visible: false, finalAction: finalAction, disposesMessage: false, call: call, requiredMailbox: draftDestination, afterClose: afterClose) { payload in
            guard let body = args?["body"]?.stringValue,
                  args?["html_body"]?.stringValue == nil,
                  let draft = payload["draft"] as? [String: Any] else { return payload }
            var enriched = payload
            guard verifyBody else {
                enriched["body_check"] = [
                    "plain_text_matches_body": NSNull(),
                    "measured": false,
                    "detail": "Not measured. Mail rewrites the body of anything composed through its scripting interface, and every scripted draft measured on Mail 16 came back with an empty text/plain part, the body surviving only as HTML — so a plain-text-preferring client shows this draft as blank. That is Mail's behaviour rather than a reading of this draft, which is why this says null and not false. Pass verify_body: true to have the saved draft fetched back from the server and its text/plain part compared with the body that was asked for; it costs a full download of the draft."
                ]
                return enriched
            }
            let identifier = (draft["rfc_message_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (draft["message_id"] as? String)
            guard let identifier else { return payload }

            let (source, _, _, _, fetchError) = fetchSource(
                account: draft["account"] as? String,
                mailbox: draft["mailbox"] as? String ?? "Drafts",
                messageId: identifier,
                call: call
            )
            guard fetchError == nil else {
                enriched["body_check"] = [
                    "plain_text_matches_body": NSNull(),
                    "measured": false,
                    "detail": "could not read the saved draft back: \(fetchError!)"
                ]
                return enriched
            }
            var check = checkComposedBody(source: source, requestedBody: body).dict
            check["measured"] = true
            enriched["body_check"] = check
            return enriched
        }
    }

    // MARK: - Attachments and raw source

    /// Wall-clock allowance for a `source` fetch. A 5.9 MB message takes a few
    /// seconds; the ceiling is generous because the alternative to waiting is
    /// having no way to reach the attachment at all.
    private static let sourceFetchTimeout: TimeInterval = 180

    /// Fetches one message's raw RFC 822 source.
    ///
    /// The source goes to stdout, which `runJXAData` has already pointed at a
    /// file, so multi-megabyte messages are fine. A miss throws inside the
    /// script rather than printing a marker, because any marker printed on
    /// stdout could also be a legitimate first line of a message.
    /// Recovers a message's real bytes from what osascript wrote to stdout.
    ///
    /// `found.source()` is a JavaScript string, and Mail builds it by decoding
    /// the message's raw bytes as ISO-8859-1. osascript then writes that string
    /// out as UTF-8. The bytes that arrive are therefore one encoding layer
    /// removed from the message: every byte above 0x7F comes through UTF-8
    /// double-encoded, so `Content-Transfer-Encoding: 8bit` mail arrives as
    /// mojibake and a non-base64 attachment is written to disk as something
    /// that is not the attachment. (Base64 is pure ASCII, which is why the
    /// corruption goes unnoticed in ordinary use.)
    ///
    /// The transform is exactly invertible, so undoing it is one step: decode
    /// the stdout bytes as UTF-8, then re-encode as ISO-8859-1. Both halves are
    /// guarded. If stdout is not valid UTF-8, or if the string holds a scalar
    /// above U+00FF -- which is what a future Mail that decoded the source
    /// correctly would produce -- the bytes are handed back untouched rather
    /// than mangled a second time.
    ///
    /// osascript also appends a newline after the script's result, and that
    /// newline is not part of the message. It is dropped: exactly one is added,
    /// unconditionally, whether or not the value already ended in one.
    ///
    /// Known limits, neither of them recoverable here, both measured against
    /// the testMail fixture's Maildir and reported by `sourceFidelity`:
    ///
    /// * A NUL in the message comes back as `0x80`.
    /// * Every CRLF comes back as LF.
    ///
    /// Both happen **inside Mail**, before macMCP is involved. The text channel
    /// is not at fault, though this comment used to say it was: plain JXA emits
    /// both fine (`'a' + String.fromCharCode(0)` reaches stdout as `61 00`, and
    /// `'a\r\nb'` as `61 0d 0a 62`), Swift's UTF-8/Latin-1 round trip preserves
    /// `0d 0a`, and Mail's own `.emlx` copy of a message written to disk with 21
    /// CRLFs and one NUL holds 0 CRs and 0 NULs. Nothing downstream can undo
    /// that, so it is reported rather than papered over.
    static func decodeSourceBytes(_ raw: Data) -> Data {
        var data = raw
        if data.last == 0x0A { data = data.dropLast() }
        guard let text = String(data: data, encoding: .utf8),
              let recovered = text.data(using: .isoLatin1) else {
            return data
        }
        return recovered
    }

    /// How faithfully a fetched source matches the message the server holds.
    ///
    /// #5 was closed on the claim that a fetched source is byte-identical to the
    /// message. Measured against the fixture's Maildir it is not, in two ways,
    /// and both are Mail's doing rather than anything macMCP can undo:
    ///
    /// * **A NUL arrives as `0x80`.** 253 of the 254 byte values a probe message
    ///   carried round-tripped exactly; `0x00` did not. Worse than losing it, it
    ///   is now *ambiguous*: a `0x80` in a returned source is either a real
    ///   `0x80` in the message or a NUL that did not survive, and after the fact
    ///   nothing can tell the two apart. So the count is reported, not a claim.
    /// * **Every CRLF arrives as LF.** A message stored with 21 CRLFs came back
    ///   with 21 LFs and no CR at all, which means a byte comparison against the
    ///   message's wire form differs on every line break.
    ///
    /// A code comment is not an interface, which is the whole point of this
    /// function: a caller checksumming a saved message, or writing an 8bit
    /// attachment to disk, has to be able to see this in the response.
    ///
    /// `source_encoding` is not the place for it. That field says how the inline
    /// `source` string was encoded for return; it exists only on the inline path,
    /// and a source can be perfectly valid `utf-8` and still be missing a NUL.
    ///
    /// There is deliberately **no summary boolean** here. There used to be:
    /// `exact`, true when the source was complete, free of `0x80`, and had CRLF
    /// line endings. Mail strips every CR, so the third condition never held on
    /// the live pipeline and `exact` was false for every real message --
    /// including one whose fetched bytes were byte-identical to the copy on
    /// disk. A field that cannot be true tells a caller nothing, and three tests
    /// asserted it on a branch only synthetic data could reach. What is left is
    /// three facts, each of which can go either way, and a note that says what
    /// they mean.
    struct SourceFidelity {
        /// "crlf", "lf", "mixed", or "none" for a source with no line breaks.
        let lineEndings: String
        /// How many bytes are `0x80` where a NUL could have been lost.
        ///
        /// Not every `0x80`. A `0x80` sitting in a well-formed multi-byte UTF-8
        /// sequence is a continuation byte and cannot be Mail's replacement for
        /// a NUL, which always lands standalone -- counting those reported
        /// `ambiguous_nul_bytes: 3` for a body whose only sin was three em
        /// dashes (`E2 80 94`), on a message containing no NUL and no real
        /// `0x80` at all.
        let ambiguousNulBytes: Int
        /// The wire size Mail reports for the message, when it could be read.
        let expectedSize: Int?
        /// How many bytes were measured -- the whole source Mail handed over,
        /// which is not necessarily the number of bytes a result returns.
        let byteCount: Int
        /// What the returned bytes would measure on the wire: one CR back for
        /// every LF, since that is the transform they came through.
        let wireSize: Int
        /// Whether a `multipart/*` message ends with the delimiter that closes
        /// it, or nil when the message is not multipart or declares no usable
        /// boundary.
        ///
        /// This is the one piece of evidence about completeness that does not
        /// come from a byte count, and it costs nothing: the bytes are already
        /// here. It matters because the `"wire"` reading of `messageSize` has
        /// slack in it that scales with the message -- measured at 919,823
        /// bytes on a 70.8 MB probe, so a fragment nearly a megabyte short
        /// passed as complete and `mail_save_attachment` would have cut a file
        /// out of it. A truncated multipart has no close-delimiter whatever its
        /// byte count says.
        let multipartTerminated: Bool?
        /// Whether bytes that fall short of `expectedSize` are nevertheless a
        /// closed multipart with content in every part. Always false when the
        /// bytes reach the size, because then nothing asks.
        let wholeByStructure: Bool

        /// False when Mail was still downloading and handed over a fragment --
        /// 838 bytes of a 300 KB message in one measurement, with nothing in the
        /// old response to distinguish that from a 838-byte message.
        ///
        /// Two things it is worth being precise about:
        ///
        /// * **Zero bytes is never complete**, whatever Mail says the size is.
        ///   Every RFC 822 message has a header block, so an empty source is
        ///   the absence of a message rather than an empty one, and it is the
        ///   one case that needs no size to judge.
        /// * **A message whose size Mail would not report is not accused.** An
        ///   unreadable `messageSize` is not evidence that the download is
        ///   unfinished, and refusing every such message would cost reads that
        ///   work. `complete` is then "nothing contradicts it" rather than a
        ///   verified match -- `sizeKnown` says which of the two a caller has,
        ///   and the note says so in words.
        var complete: Bool {
            completeBasis != "short" && completeBasis != "none" && completeBasis != "unterminated"
        }

        /// What `complete` rests on, because it is not always the same thing
        /// and the weaker case has slack in it (#53).
        ///
        /// `messageSize` is quoted in one of two units and Mail does not say
        /// which. A message the server holds is quoted in **wire** units, CRLFs
        /// counted: a 489-byte message measured 375+19 here and 394 there. A
        /// **local draft** is quoted in the units Mail stores it in, LF endings
        /// and all -- measured at `bytes_measured: 1362` against
        /// `message_size: 1362`, matching the Maildir's `S=1362` rather than its
        /// `W=1395`.
        ///
        /// Counting every LF as a CRLF, which is what makes the server case come
        /// out right, therefore hands the local case one byte of slack per line
        /// break: a 1362-byte draft passes at `1362 + 33 >= 1362`, and so would a
        /// fragment of it 33 bytes short. Hence:
        ///
        /// * `"bytes"` -- the bytes reach the size **on their own**, so it holds
        ///   whichever unit Mail quoted. Nothing is assumed.
        /// * `"wire+terminated"` -- they reach it once each LF is counted as a
        ///   CRLF, **and** the message is a multipart that ends with the
        ///   delimiter closing it. The slack in the wire reading is then
        ///   irrelevant: a fragment cut anywhere before the last part does not
        ///   carry the close-delimiter, whatever its bytes add up to.
        /// * `"wire"` -- they reach it only once each LF is counted as a CRLF,
        ///   and there is no structural marker to check that against (a
        ///   single-part message, or a multipart declaring no boundary). True
        ///   for the ordinary single-part server-side message, and the note
        ///   says how many bytes would be missing if Mail had meant the other
        ///   unit.
        /// * `"unterminated"` -- they reach it only on the wire reading and the
        ///   message is a multipart that does **not** end where it says it
        ///   ends. Not complete.
        /// * `"terminated"` -- they do not reach it either way, but the message
        ///   is a multipart that ends with its close-delimiter, was read to the
        ///   bottom, and has content in every part. Some servers report a size
        ///   far above the message they deliver (measured: 112,083 for a whole
        ///   message of 52,377 bytes), so there the structure decides.
        /// * `"short"` -- they do not reach it either way and the structure does
        ///   not vouch for them. A fragment.
        /// * `"unchecked"` -- Mail would not report a size.
        /// * `"none"` -- no bytes at all, which is never a message.
        ///
        /// The obvious tightening -- requiring one of the two readings to match
        /// *exactly*, which both measurements above do -- is deliberately not
        /// taken. It would close the slack, and it would turn any imprecision in
        /// `messageSize` into a permanent false `incomplete`, which costs a
        /// caller `mail_save_attachment` entirely. Reporting the basis costs
        /// them nothing.
        ///
        /// The close-delimiter check is what that tightening was wanted for and
        /// does not have its failure mode. It is applied **only** on the wire
        /// reading, which is the only one with slack in it: on `"bytes"` the
        /// count stands on its own and nothing is added to it. A sender that
        /// omits the close-delimiter from a complete multipart -- malformed,
        /// and RFC 2046 requires it -- is the one message this can be wrong
        /// about, and the note says so in words so a refusal can be understood.
        var completeBasis: String {
            if byteCount == 0 { return "none" }
            guard let expectedSize else { return "unchecked" }
            if byteCount >= expectedSize { return "bytes" }
            guard wireSize >= expectedSize else { return wholeByStructure ? "terminated" : "short" }
            switch multipartTerminated {
            case true: return "wire+terminated"
            case false: return "unterminated"
            case nil: return "wire"
            }
        }

        /// Whether `complete` was checked against a size Mail supplied.
        var sizeKnown: Bool { expectedSize != nil }

        /// How many bytes would be missing if `messageSize` were quoted in the
        /// units Mail stores the message in rather than in wire units. Zero
        /// unless `completeBasis` is `"wire"`.
        var slackBytes: Int {
            guard completeBasis == "wire" || completeBasis == "wire+terminated",
                  let expectedSize else { return 0 }
            return max(expectedSize - byteCount, 0)
        }

        var note: String? {
            var sentences: [String] = []
            if byteCount == 0 {
                sentences.append("Mail returned no bytes at all for this message — not even its headers had arrived. An RFC 822 message always has a header block, so this is the absence of a message rather than an empty one. Try again in a moment.")
            } else if completeBasis == "unterminated", let expectedSize {
                sentences.append("These \(byteCount) bytes reach the \(expectedSize) Mail reports only once each LF is counted as the CRLF it stood for on the wire, which leaves \(expectedSize - byteCount) byte(s) of slack — and the message is a multipart that does not end with the \"--boundary--\" line that closes it, so it stops short of where it says it ends. That is a fragment, and an attachment cut out of one is silently truncated on disk. Try again in a moment. The one other thing this can be is a sender that left the closing line out of a message that is all here; mail_get_source will still return what there is.")
            } else if !complete, let expectedSize {
                sentences.append("Mail had only \(wireSize) of this message's \(expectedSize) bytes when the source was read and did not finish downloading the rest within the wait, so what is here is a fragment rather than the message. Try again in a moment.")
            } else if completeBasis == "terminated", let expectedSize {
                sentences.append("These \(byteCount) bytes do not reach the \(expectedSize) Mail reports, but the message is a multipart that ends with the \"--boundary--\" line closing it and every part in it has content, so it is read as whole and the reported size as too large. Some mail servers overstate it.")
            } else if completeBasis == "wire+terminated", let expectedSize {
                sentences.append("These \(byteCount) bytes reach the \(expectedSize) Mail reports once each LF is counted as the CRLF it stood for on the wire, which on its own leaves \(slackBytes) byte(s) of slack — but the message is a multipart and ends with the \"--boundary--\" line that closes it, so it is all here whichever unit Mail meant.")
            } else if !sizeKnown {
                sentences.append("Mail would not report this message's size, so whether it had finished downloading could not be checked: complete is \"nothing contradicts it\" here rather than a verified match.")
            } else if completeBasis == "wire" {
                sentences.append("These \(byteCount) bytes reach the \(expectedSize ?? 0) Mail reports only once each LF is counted as the CRLF it stood for on the wire, which is how a server-side message is sized. Mail sizes a local draft in the units it stores it in instead, and read that way \(slackBytes) byte(s) of this message would still be missing — so complete rests on which unit Mail meant here, and complete_basis says so.")
            }
            if lineEndings == "lf" || lineEndings == "mixed" {
                sentences.append("Mail hands a source back with LF line endings where the message's wire form has CRLF, so a byte comparison against the wire form differs on every line break; a copy stored with LF endings, as a Maildir server holds it, can still match exactly.")
            }
            if ambiguousNulBytes > 0 {
                sentences.append("\(ambiguousNulBytes) byte(s) of this source are 0x80 in a position where a NUL could have been lost — counted across all \(byteCount) bytes Mail returned, not only across any slice this result carries. Mail turns a NUL into 0x80 before macMCP sees it, so each one is either a real 0x80 in the message or a NUL that did not survive — the two are indistinguishable. A 0x80 that is part of a valid UTF-8 character is not counted, and parts carried as base64 or quoted-printable are unaffected, their encoded form being pure ASCII.")
            }
            return sentences.isEmpty ? nil : sentences.joined(separator: " ")
        }

        var dict: [String: Any] {
            var out: [String: Any] = [
                "complete": complete,
                // What `complete` rests on: "bytes" when the bytes reach the
                // size on their own, "wire" when they reach it only once each
                // LF is counted as a CRLF, "terminated" when they do not reach
                // it but the structure is whole, "short", "unchecked", or "none".
                "complete_basis": completeBasis,
                "line_endings": lineEndings,
                "ambiguous_nul_bytes": ambiguousNulBytes,
                // Which bytes the two counts above were measured over, since a
                // result may return fewer than these.
                "bytes_measured": byteCount,
                // null rather than absent: "Mail would not say" is a different
                // answer from "nobody asked", and it is what makes `complete`
                // above unverified.
                "message_size": expectedSize as Any? ?? NSNull()
            ]
            if let note { out["note"] = note }
            return out
        }
    }

    static func sourceFidelity(_ data: Data, expectedSize: Int? = nil) -> SourceFidelity {
        var crlf = 0, bareLF = 0, bareCR = 0
        var previous: UInt8 = 0
        for byte in data {
            switch byte {
            case 0x0A: if previous == 0x0D { crlf += 1 } else { bareLF += 1 }
            default: break
            }
            if previous == 0x0D && byte != 0x0A { bareCR += 1 }
            previous = byte
        }
        if previous == 0x0D { bareCR += 1 }

        let endings: String
        switch (crlf, bareLF + bareCR) {
        case (0, 0): endings = "none"
        case (_, 0): endings = "crlf"
        case (0, _): endings = bareLF > 0 && bareCR == 0 ? "lf" : "mixed"
        default: endings = "mixed"
        }
        let terminated = MIME.multipartIsTerminated(data)
        let isShort = expectedSize.map { data.count + bareLF < $0 } ?? false
        return SourceFidelity(
            lineEndings: endings,
            ambiguousNulBytes: standaloneHighBytes(data),
            expectedSize: expectedSize,
            byteCount: data.count,
            // A *bare* LF here stood for a CRLF on the wire, so this is what
            // these bytes weigh in the units `messageSize` is quoted in. A CRLF
            // that survived is already two bytes of `data.count` and gets
            // nothing added: counting it again inflated the wire size by one
            // byte per line, which is the wrong direction for a guard whose job
            // is to refuse a fragment — enough slack promotes `short` to
            // `wire`, and `mail_save_attachment` cuts a file out of a
            // half-downloaded message on the strength of it. Mail strips every
            // CR today, so `crlf` is 0 in practice; `line_endings` models
            // `crlf` and `mixed` as reachable, and this must be right when they
            // are.
            wireSize: data.count + bareLF,
            // Free: the bytes are already here, and it is the only evidence of
            // completeness that is not a byte count. See `completeBasis`.
            multipartTerminated: terminated,
            // A full parse, so only for the bytes whose verdict depends on it.
            wholeByStructure: isShort && terminated == true && MIME.everyPartHasContent(data)
        )
    }

    /// Counts `0x80` bytes that are not continuation bytes of a well-formed
    /// UTF-8 sequence.
    ///
    /// Mail's replacement for a NUL is a lone `0x80`. `E2 80 94` — an em dash —
    /// also contains one, and so does a large share of ordinary mail: a body
    /// reading `em dash — here — and Hebrew שלום — end` has no NUL and no real
    /// `0x80` in it, and was reported as carrying three lost NULs. A `0x80` that
    /// completes a valid multi-byte character cannot be one, so the sequence is
    /// stepped over whole.
    ///
    /// A source is not required to be UTF-8 — it is raw RFC 822 bytes, and a
    /// binary part can hold anything. Byte values that happen to spell a valid
    /// sequence are therefore skipped there too, which under-counts rather than
    /// over-counts. That is the right way round: the count exists to make a real
    /// loss visible, and a warning that fires on em dashes is one callers learn
    /// to ignore.
    static func standaloneHighBytes(_ data: Data) -> Int {
        let bytes = [UInt8](data)
        var count = 0
        var i = 0
        while i < bytes.count {
            let byte = bytes[i]
            if byte < 0x80 { i += 1; continue }
            if let length = utf8SequenceLength(bytes, at: i) { i += length; continue }
            if byte == 0x80 { count += 1 }
            i += 1
        }
        return count
    }

    /// The length of the well-formed UTF-8 sequence starting at `index`, or nil
    /// if there is not one. Rejects overlong forms, surrogates and anything
    /// above U+10FFFF, so their continuation bytes are not skipped over.
    private static func utf8SequenceLength(_ bytes: [UInt8], at index: Int) -> Int? {
        func continuation(_ offset: Int, _ range: ClosedRange<UInt8>) -> Bool {
            index + offset < bytes.count && range.contains(bytes[index + offset])
        }
        let lead = bytes[index]
        switch lead {
        case 0xC2...0xDF:
            return continuation(1, 0x80...0xBF) ? 2 : nil
        case 0xE0:
            return continuation(1, 0xA0...0xBF) && continuation(2, 0x80...0xBF) ? 3 : nil
        case 0xE1...0xEC, 0xEE...0xEF:
            return continuation(1, 0x80...0xBF) && continuation(2, 0x80...0xBF) ? 3 : nil
        case 0xED:
            return continuation(1, 0x80...0x9F) && continuation(2, 0x80...0xBF) ? 3 : nil
        case 0xF0:
            return continuation(1, 0x90...0xBF) && continuation(2, 0x80...0xBF) && continuation(3, 0x80...0xBF) ? 4 : nil
        case 0xF1...0xF3:
            return continuation(1, 0x80...0xBF) && continuation(2, 0x80...0xBF) && continuation(3, 0x80...0xBF) ? 4 : nil
        case 0xF4:
            return continuation(1, 0x80...0x8F) && continuation(2, 0x80...0xBF) && continuation(3, 0x80...0xBF) ? 4 : nil
        default:
            return nil
        }
    }

    /// How long the source fetch waits for Mail to finish downloading a message
    /// it has only part of, and how often it looks.
    static let sourceCompletionAttempts = 20
    static let sourceCompletionInterval = 0.5

    /// Marks the size line the source script prints ahead of the message.
    ///
    /// The source itself is raw bytes on stdout, so there is nowhere else to put
    /// the size without either corrupting it or paying for a second osascript
    /// spawn. One ASCII line, stripped only when it is exactly this shape.
    private static let sourceSizeMarker = "MACMCP-SIZE:"

    /// Marks the line carrying everything a caller wanted to know about the
    /// message *besides* its bytes: subject, sender, recipients, read state,
    /// Mail's own attachment rows, the body Mail renders.
    ///
    /// It exists so `mail_get_email` is one osascript spawn rather than two.
    /// It used to run its own script for the properties and then a second one,
    /// with a second `findMessageJXA` in it, for the source -- one whole
    /// process and one whole message bind to fetch bytes it already had a
    /// reason to fetch. Both scripts also answered from their own moment, so a
    /// message still arriving could report one `message_size` in the properties
    /// and be measured against another in `fidelity`.
    ///
    /// **The line is ASCII and holds no newline**, which is what lets it sit in
    /// front of raw message bytes. `JSON.stringify` never emits a literal
    /// control character, and the script escapes every scalar above U+007F as
    /// `\\uXXXX` before writing it -- so the line survives `decodeSourceBytes`'
    /// UTF-8-to-Latin-1 round trip byte for byte, the same reason CLAUDE.md
    /// gives for Mail escaping non-ASCII in generated JXA.
    private static let sourceMetaMarker = "MACMCP-META:"

    /// The source fetch, minus the `var mail = Application('Mail');` line.
    ///
    /// Not private, and split from the handler, for the same reason the move
    /// script is: the logic worth testing is in the JavaScript. `attempts` and
    /// `interval` are parameters so a test can run the wait without spending ten
    /// seconds on it.
    ///
    /// `source()` returns what Mail has downloaded so far, which for a message
    /// still arriving is the headers and a fragment -- 838 bytes of a 300 KB
    /// message in one measurement, reported as the whole thing (#31). So the
    /// script asks Mail how big the message is and waits, bounded, for the bytes
    /// to add up. `messageSize` is the wire size, and every LF in a returned
    /// source stands for one CRLF on the wire, which makes the check exact
    /// rather than a heuristic.
    ///
    /// An **empty** source is waited for whatever the size says, including when
    /// `messageSize` could not be read at all. That is the one judgement a size
    /// is not needed for: no RFC 822 message has an empty source, so zero bytes
    /// is always Mail not having started rather than a message to report.
    static func sourceScriptJXA(
        account: String?,
        mailbox: String,
        messageId: String,
        attempts: Int = sourceCompletionAttempts,
        interval: Double = sourceCompletionInterval,
        meta: String? = nil,
        scopeAccounts: [String]? = nil,
        scopeMailboxes: [String]? = nil
    ) -> String {
        // Read after the wait, not before: a body or an attachment list taken
        // off a message Mail is still downloading is exactly the empty answer
        // #31 exists to stop reporting, and waiting costs nothing extra here
        // because the source loop has already waited.
        let metaBlock = meta.map { expression in
            """
            function safe(fn, dflt) { try { var v = fn(); return v == null ? dflt : v; } catch (e) { return dflt; } }
            // Every scalar above U+007F as \\uXXXX, so this line is pure ASCII
            // and survives the UTF-8/Latin-1 round trip the message bytes
            // behind it are decoded through.
            function macmcpAscii(s) {
                return s.replace(/[\\u0080-\\uffff]/g, function(c) {
                    return '\\\\u' + ('0000' + c.charCodeAt(0).toString(16)).slice(-4);
                });
            }
            var metaLine = '\(sourceMetaMarker)' + macmcpAscii(JSON.stringify(\(expression))) + '\\n';
            """
        } ?? "var metaLine = '';"
        return """
        \(findMessageJXA(
            account: account,
            mailbox: mailbox,
            messageId: messageId,
            scopeAccounts: scopeAccounts,
            scopeMailboxes: scopeMailboxes
        ))
        if (!found) { throw new Error(\(fmNotFoundJXA(messageId: messageId))); }
        var expected = -1;
        try { expected = found.messageSize(); } catch (e) {}
        function wireLength(s) { return s.length + (s.split('\\n').length - 1); }
        var src = '' + found.source();
        function short(s) { return s.length === 0 || (expected > 0 && wireLength(s) < expected); }
        for (var attempt = 0; attempt < \(attempts) && short(src); attempt++) {
            delay(\(interval));
            src = '' + found.source();
        }
        \(metaBlock)
        var sourceResult = metaLine + '\(sourceSizeMarker)' + expected + '\\n' + src;
        sourceResult;
        """
    }

    /// One message's source, held so the call after this one does not fetch it
    /// again.
    ///
    /// **The natural sequence downloads the message twice.** `mail_get_email`
    /// has to read the source to check the message against it and to build the
    /// attachment list; `mail_save_attachment` then reads exactly the same
    /// bytes to cut a file out of them. Measured on a 70.8 MB message, that is
    /// 141 MB moved through Apple Events to save one attachment.
    ///
    /// What makes it safe to keep is narrow, and each part of it is enforced
    /// below:
    ///
    /// * **Only a complete source is kept.** A fragment is exactly what a
    ///   caller retries for, and serving the same fragment back would turn a
    ///   transient into a permanent one.
    /// * **One entry**, replaced by the next fetch. The bound on memory is one
    ///   message, and it is why there is no size limit -- capping it would
    ///   exclude precisely the messages this exists for.
    /// * **60 seconds.** Long enough for a `mail_get_email` followed by a
    ///   `mail_save_attachment`, short enough that a numeric id Mail has since
    ///   reissued cannot be answered for.
    /// * **Any mutation clears it.** `mail_move`, `mail_mark_read`,
    ///   `mail_send` and `mail_create_draft` all call
    ///   `invalidateSourceCache()` before they run.
    /// * **It is never read for a fetch that also wants Mail's own properties**
    ///   (`meta`), since those are not in it and are not cacheable -- read
    ///   state and mailbox both change under the message.
    ///
    /// `main.swift` serves one request at a time on one thread, which is what
    /// makes a bare static safe here.
    private struct CachedSource {
        let key: String
        let data: Data
        let expectedSize: Int?
        let fidelity: SourceFidelity
        let at: Date
    }
    private static var cachedSource: CachedSource?
    private static let sourceCacheTTL: TimeInterval = 60

    /// Drops the held source. Called by every tool that changes something in
    /// Mail, because after one the id it was keyed on may name another message.
    static func invalidateSourceCache() { cachedSource = nil }

    /// What identifies the bytes, which is not the same as what identifies the
    /// request.
    ///
    /// A numeric id resolves globally -- `findMessageJXA` ignores `mailbox`
    /// entirely for one -- so the mailbox is not part of it, and
    /// `mail_get_email` (which knows where the message is) and
    /// `mail_save_attachment` (which defaults to `INBOX`) reach the same entry.
    /// An RFC Message-ID *is* searched mailbox-first and a duplicate can exist
    /// in two mailboxes, so for one the mailbox stays in the key.
    /// The **resource scope is part of the key**, and has to be. A cache hit
    /// returns bytes without running a script, and the script is where the
    /// scope check lives (`fmScopeAllows` reads the message's real account and
    /// mailbox off the message). Two callers with different scopes reaching
    /// one macmcp process would otherwise let the second be served a message
    /// the first was entitled to and it is not -- a confinement bypassed by a
    /// cache, which is the quietest kind there is. Unscoped is its own bucket
    /// for the same reason.
    static func sourceCacheKey(
        account: String?,
        mailbox: String,
        messageId: String,
        scope: MailScope = .none
    ) -> String? {
        let acct = (account ?? "").lowercased()
        let confinement = scope.cacheFingerprint
        switch messageHandle(messageId) {
        case .numeric(let id): return "n\u{0}\(confinement)\u{0}\(acct)\u{0}\(id)"
        case .rfc(let rfc): return "r\u{0}\(confinement)\u{0}\(acct)\u{0}\(mailbox.lowercased())\u{0}\(rfc)"
        case .unmatchable: return nil
        }
    }

    /// Fetches a message's raw source, and -- when `meta` is given -- everything
    /// Mail alone can say about the same message, in the same script.
    ///
    /// `meta` is a JavaScript expression evaluating to an object; it is
    /// evaluated after the wait for the download to finish, so what it reports
    /// describes the message the bytes describe.
    private static func fetchSource(
        account: String?,
        mailbox: String,
        messageId: String,
        call: MailCall,
        timeout: TimeInterval = sourceFetchTimeout,
        meta: String? = nil
    ) -> (data: Data, expectedSize: Int?, meta: [String: Any]?, fidelity: SourceFidelity, error: String?) {
        // Measured once and handed back, not measured once here to decide
        // whether to cache and again in every caller. Each measurement is two
        // full walks of the bytes plus `MIME.multipartIsTerminated`, which
        // starts by copying the whole buffer -- on a 70 MB message that is a
        // second 70 MB copy and two more passes, paid on every call, for an
        // answer already in hand.
        let empty = sourceFidelity(Data())
        let key = sourceCacheKey(account: account, mailbox: mailbox, messageId: messageId, scope: call.scope)
        if meta == nil, let key, let held = cachedSource,
           held.key == key, Date().timeIntervalSince(held.at) < sourceCacheTTL {
            return (held.data, held.expectedSize, nil, held.fidelity, nil)
        }
        let script = """
        var mail = Application('Mail');
        \(sourceScriptJXA(
            account: account,
            mailbox: mailbox,
            messageId: messageId,
            meta: meta,
            scopeAccounts: allowedList(call.scope.accountsAccess),
            scopeMailboxes: allowedList(call.scope.mailboxesAccess)
        ))
        """
        let (data, error) = runJXAData(script, retries: 0, timeout: timeout, scopable: true, call: call)
        if let error {
            if error.contains("message not found") {
                return (Data(), nil, nil, empty, "message not found with id: \(messageId)")
            }
            return (Data(), nil, nil, empty, error)
        }
        let head = splitMetaMarker(data)
        if let error = head.error { return (Data(), nil, nil, empty, error) }
        let marker = splitSourceSizeMarker(head.rest)
        if let error = marker.error { return (Data(), nil, head.meta, empty, error) }
        let source = decodeSourceBytes(marker.body)
        let fidelity = sourceFidelity(source, expectedSize: marker.size)
        if let key, fidelity.complete {
            cachedSource = CachedSource(
                key: key,
                data: source,
                expectedSize: marker.size,
                fidelity: fidelity,
                at: Date()
            )
        }
        return (source, marker.size, head.meta, fidelity, nil)
    }

    /// Splits the properties line off the front of the script's output, when
    /// one was asked for.
    ///
    /// Like `splitSourceSizeMarker` this fails closed, and for the same reason:
    /// anything left on the front of the bytes reaches `save_to` files, byte
    /// counts and `MIME.parse` as a bogus header. A caller that did not ask for
    /// a meta line gets the bytes back untouched -- the marker cannot be at
    /// offset 0 then, because `MACMCP-SIZE:` is.
    static func splitMetaMarker(_ raw: Data) -> (meta: [String: Any]?, rest: Data, error: String?) {
        let marker = Data(sourceMetaMarker.utf8)
        guard raw.starts(with: marker) else { return (nil, raw, nil) }
        guard let newline = raw.firstIndex(of: 0x0A) else {
            return (nil, Data(), "the source fetch wrote a \(sourceMetaMarker) line with no end to it, so nothing here can tell macMCP's own bytes from the message's and none are returned. This is a bug in macMCP rather than something about the message; please report it.")
        }
        let json = Data(raw[(raw.startIndex + marker.count)..<newline])
        let rest = Data(raw[(newline + 1)...])
        guard let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            return (nil, Data(), "the source fetch wrote a \(sourceMetaMarker) line that is not the JSON object macMCP writes there, so what follows it cannot be trusted to be the message and is not returned. This is a bug in macMCP rather than something about the message; please report it.")
        }
        return (object, rest, nil)
    }

    /// Splits the size line off the front of the script's output.
    ///
    /// Not private, and separate from the fetch, because this is where a
    /// sideband line of macMCP's own can end up inside a caller's message.
    ///
    /// **The line is macMCP's, always, and is always at offset 0.**
    /// `sourceScriptJXA` builds its result as `'MACMCP-SIZE:' + expected + '\n'`
    /// before a single byte of the message, unconditionally and on every path
    /// including the one where `messageSize()` threw. So this used to fail
    /// *open* -- returning the raw bytes untouched when the value on the line
    /// did not parse, on the reasoning that a message beginning with something
    /// that merely looks like the marker must not lose its first line. That
    /// reasoning is void: the caller's first line is never at offset 0, because
    /// the marker is. What failing open actually did was leave
    /// `MACMCP-SIZE:null` in the bytes, where it reaches `save_to` files,
    /// `bytes_total`, `sourceFidelity`'s counts, and `MIME.parse` as a bogus
    /// `macmcp-size:` header on the message.
    ///
    /// So it fails closed, in the two ways it can:
    ///
    /// * **The line is stripped whatever is on it.** Losing the size costs a
    ///   caller `complete_basis: "unchecked"`, which is an answer the result
    ///   already knows how to give. Keeping the line costs them their message.
    /// * **A value macMCP did not write is an error**, named as one. `-1` is
    ///   accepted because the script writes it itself -- it is the initialiser
    ///   of `expected`, and the documented way to say `messageSize()` raised.
    ///   Anything else (`null`, `NaN`, a float) means the script's own contract
    ///   did not hold, and the wait loop that decides whether the source is
    ///   complete ran on that same value. Nothing here can say what was
    ///   fetched, so it does not.
    static func splitSourceSizeMarker(_ raw: Data) -> (size: Int?, body: Data, error: String?) {
        let marker = Data(sourceSizeMarker.utf8)
        guard raw.starts(with: marker), let newline = raw.firstIndex(of: 0x0A) else {
            return (nil, Data(), "the source fetch returned output that does not begin with its own \(sourceSizeMarker) line, which the script writes before every message on every path — so nothing here can tell macMCP's own bytes from the message's, and none are returned. This is a bug in macMCP rather than something about the message; please report it.")
        }
        let body = Data(raw[(newline + 1)...])
        let digits = raw[(raw.startIndex + marker.count)..<newline]
        guard !digits.isEmpty,
              digits.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 || $0 == 0x2D }),
              let size = Int(String(decoding: digits, as: UTF8.self)) else {
            let text = String(decoding: digits, as: UTF8.self)
            return (nil, body, "the source fetch reported this message's size as \"\(text)\", which is not a number macMCP wrote — the script writes a count, or -1 when Mail would not give one. The wait that decides whether the whole message had arrived ran against that same value, so whether these bytes are the message or a fragment of it is unknown and they are not returned. Try again in a moment.")
        }
        return (size > 0 ? size : nil, body, nil)
    }

    /// Strips anything that could steer a filename out of the destination
    /// directory. Mail filenames come from the sender and are not trustworthy.
    private static func safeFilename(_ name: String) -> String {
        var cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\u{0}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        return cleaned.isEmpty ? "attachment" : cleaned
    }

    /// Returns a path that does not already exist, by suffixing " (2)", " (3)"…
    private static func uniquePath(_ url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        let dir = url.deletingLastPathComponent()
        var n = 2
        while n < 1000 {
            let candidate = dir.appendingPathComponent(
                ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            )
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
        return url
    }

    private static func saveAttachment(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        guard let messageId = args?["message_id"]?.coercedStringValue else {
            return errorResult("message_id is required")
        }
        guard let destinationArg = args?["destination"]?.stringValue else {
            return errorResult("destination is required")
        }
        let mailbox = args?["mailbox"]?.stringValue ?? "INBOX"
        let overwrite = args?["overwrite"]?.boolValue ?? false
        let call = MailCall.forArguments(args, default: Budget.saveAttachment, meta: ctx.meta)
        if let refusal = scopeRefusal(for: ctx, call: call) { return refusal }

        // **ADR-011 finding 1, and the one place in macMCP where the threat is
        // escalation rather than exfiltration.** `destination` is an arbitrary
        // absolute path, so a mail-only remote client held a filesystem write
        // on the host -- `~/.zshrc`, `~/Library/LaunchAgents/*.plist` -- from
        // inside a grant whose whole premise was that it never touches the
        // host filesystem. `file_dirs` is `source: "project_path"`, so an
        // access profile (which has no path) gets no value for it and this
        // tool is unusable to one **by construction**: it requires
        // `destination`, and there is nowhere it may write.
        //
        // Checked before the fetch, because a refusal that first downloads a
        // 70 MB message has spent the caller's budget to say no.
        switch call.scope.writeDestination(destinationArg) {
        case .unscoped, .use: break
        case .refuse(let message): return scopeViolationResult(message)
        case .misconfigured(let message): return errorResult(message)
        }

        let (data, expectedSize, _, fidelity, fetchError) = fetchSource(
            account: args?["account"]?.stringValue,
            mailbox: mailbox,
            messageId: messageId,
            call: call
        )
        if let fetchError { return mailError(fetchError) }

        // Refuse rather than write a file cut out of a fragment. An attachment
        // saved from a half-downloaded message is silently wrong on disk, which
        // is worse than a failure the caller can retry.
        if !fidelity.complete {
            guard let expectedSize else {
                return errorResult("Mail returned none of this message's bytes — not even its headers — so there is nothing to cut an attachment out of. Try again in a moment.")
            }
            // Named separately because it is a different finding. A byte count
            // short of the size says how much is missing; a multipart with no
            // closing delimiter says the message stops before its own end,
            // which the count could not have shown -- the wire reading of
            // messageSize has slack in it worth 919,823 bytes on a 70.8 MB
            // message.
            if fidelity.completeBasis == "unterminated" {
                return errorResult("Message \(messageId) is a multipart that does not end with the \"--boundary--\" line closing it, and its \(fidelity.byteCount) bytes reach the \(expectedSize) Mail reports only once every LF is counted as a CRLF — so it stops short of where it says it ends and anything cut out of it would be truncated. Try again in a moment. If it keeps happening, the message itself may be missing that closing line; mail_get_source will still hand back what there is.")
            }
            return errorResult("Mail has only \(fidelity.wireSize) of this message's \(expectedSize) bytes and did not finish downloading it — attachments cut from that would be truncated. Try again in a moment.")
        }

        let parsed = MIME.parseReporting(data)
        // The same list `mail_get_email` reports, built by the same helper, in
        // the same order and under the same names -- which is the point of
        // `attachmentList` existing. `index` is an index into `mail_get_email`'s
        // `attachments`, and `attachment_name` is one of its `name`s, because
        // this *is* that list.
        let (all, inlineParts) = attachmentList(of: parsed.part)
        let wantedPath = args?["part_path"]?.stringValue

        func describe(_ parts: [MIME.Attachment]) -> String {
            parts.map { "\($0.path) \"\($0.name)\"" }.joined(separator: ", ")
        }

        if all.isEmpty && wantedPath == nil {
            // "No attachments" measured against a message the reader could not
            // read in full is the same class of confident wrong answer as one
            // measured against a message Mail had not finished downloading, and
            // is refused for the same reason.
            guard parsed.report.complete else {
                return errorResult("no attachment could be read out of message \(messageId), which is not the same as the message having none: \(parsed.report.note ?? "the message could not be read in full")")
            }
            guard inlineParts.isEmpty else {
                return errorResult("message \(messageId) has no attachments. Its \(inlineParts.count) non-body part(s) are inline — the message displays them in its body rather than offering them as files, and mail_get_email lists them under inline_parts rather than attachments. Pass part_path to save one anyway: \(describe(inlineParts))")
            }
            return errorResult("message \(messageId) has no attachments")
        }

        var selected = all
        if let path = wantedPath {
            // The exact handle, and the only way to reach an inline part. It is
            // the part's position in the message, so it cannot be ambiguous and
            // cannot be rendered two ways.
            guard let hit = (all + inlineParts).first(where: { $0.path == path }) else {
                return errorResult("message \(messageId) has no part at path \"\(path)\" — it has: \(describe(all + inlineParts))")
            }
            selected = [hit]
        } else if let index = args?["index"]?.intValue {
            guard index >= 0 && index < all.count else {
                return errorResult("index \(index) out of range — message has \(all.count) attachment(s)")
            }
            selected = [all[index]]
        } else if let wanted = args?["attachment_name"]?.stringValue {
            let needle = wanted.lowercased()
            selected = all.filter { $0.name.lowercased() == needle }
            if selected.isEmpty { selected = all.filter { $0.name.lowercased().contains(needle) } }
            guard !selected.isEmpty else {
                // An inline part matching the name is worth saying so about:
                // the caller asked for something real, it is simply not one of
                // the message's attachments, and there is an exact way to get it.
                if let inline = inlineParts.first(where: { $0.name.lowercased() == needle })
                    ?? inlineParts.first(where: { $0.name.lowercased().contains(needle) }) {
                    return errorResult("\"\(wanted)\" is an inline part of message \(messageId) (part \(inline.path)), which the message displays in its body rather than offering as a file, so it is not one of the attachments mail_get_email lists. Pass part_path: \"\(inline.path)\" to save it anyway.")
                }
                let alsoInline = inlineParts.isEmpty ? "" : " It also has \(inlineParts.count) inline part(s), which are not attachments and are reachable only by part_path: \(describe(inlineParts))."
                return errorResult("no attachment matching \"\(wanted)\" — message \(messageId) has: \(describe(all)).\(alsoInline) These are the names the message itself declares, which is what mail_get_email reports as `name`; Mail.app may display a different one for the same part, and mail_get_email reports that as `mail_name` rather than as a handle.")
            }
        }

        // A destination that exists as a directory, or that carries no file
        // extension, is a folder to drop files into. Anything else is a full
        // path, which only makes sense for a single attachment.
        let destination = URL(fileURLWithPath: (destinationArg as NSString).expandingTildeInPath)
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory)
        let treatAsDirectory = (exists && isDirectory.boolValue)
            || (!exists && destination.pathExtension.isEmpty)
        if !treatAsDirectory && selected.count > 1 {
            return errorResult("destination \"\(destinationArg)\" is a file path but \(selected.count) attachments were selected — pass a directory, or narrow with attachment_name or index")
        }

        let directory = treatAsDirectory ? destination : destination.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return errorResult("could not create \(directory.path): \(error.localizedDescription)")
        }

        var saved: [[String: Any]] = []
        for attachment in selected {
            var target = treatAsDirectory
                ? directory.appendingPathComponent(safeFilename(attachment.name))
                : destination
            if !overwrite { target = uniquePath(target) }
            do {
                try attachment.data.write(to: target)
            } catch {
                // The files written before this one are on disk and stay there.
                // Returning a bare sentence discarded `saved`, so a caller was
                // told the call failed with no way to learn what it had already
                // created -- and then either left them or deleted the wrong
                // thing (#R2-5). The failure is still a failure; it just names
                // what exists.
                var result = jsonResult([
                    "error": "could not write \(target.path): \(error.localizedDescription)",
                    "saved": saved,
                    "saved_before_the_failure": saved.count,
                    "note": saved.isEmpty
                        ? "Nothing was written."
                        : "\(saved.count) file(s) had already been written when this failed and are still on disk; they are listed under saved.",
                    "message_id": messageId
                ])
                result.isError = true
                return result
            }
            saved.append([
                "name": attachment.name,
                "part_path": attachment.path,
                "path": target.path,
                "bytes": attachment.data.count,
                "mime_type": attachment.mimeType,
                "inline": attachment.inline
            ])
        }

        return jsonResult([
            "saved": saved,
            "attachments_in_message": all.count,
            // Not attachments, and not counted as any -- reported so a caller
            // can see there is something else in the message and how to ask
            // for it.
            "inline_parts_in_message": inlineParts.count,
            // Of the source the attachments were cut out of. What is written to
            // disk is only as faithful as what Mail handed over, and a caller
            // saving an 8bit part has no other way to learn that.
            "fidelity": fidelity.dict,
            // Of the parse the attachments were cut out of, on the same footing
            // as `fidelity` above: an attachment nested below `MIME.maxDepth`
            // is simply absent from `saved`, and `parsed_complete` is the only
            // thing that separates that from a message that did not have one.
            "structure": parsed.report.dict,
            "message_id": messageId
        ])
    }

    private static func getSource(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        guard let messageId = args?["message_id"]?.coercedStringValue else {
            return errorResult("message_id is required")
        }
        let mailbox = args?["mailbox"]?.stringValue ?? "INBOX"
        let call = MailCall.forArguments(args, default: Budget.getSource, meta: ctx.meta)
        if let refusal = scopeRefusal(for: ctx, call: call) { return refusal }
        // `file_dirs` governs the *parameter*, not the tool. Unlike
        // `mail_save_attachment`, whose `destination` is required, this one
        // works perfectly well inline -- so a client with no write scope loses
        // `save_to` and keeps the tool. Checked before the fetch so a refusal
        // does not first download the message.
        if let saveTo = args?["save_to"]?.stringValue {
            switch call.scope.writeDestination(saveTo) {
            case .unscoped, .use: break
            case .refuse(let message): return scopeViolationResult(message)
            case .misconfigured(let message): return errorResult(message)
            }
        }
        let (data, expectedSize, _, fidelity, fetchError) = fetchSource(
            account: args?["account"]?.stringValue,
            mailbox: mailbox,
            messageId: messageId,
            call: call
        )
        if let fetchError { return mailError(fetchError) }

        // A fragment is returned, with `fidelity` saying how much of the message
        // it is: headers alone are worth having, and reporting them honestly is
        // what this seam is for. Zero bytes is different. There is nothing to
        // report on, no RFC 822 message has an empty source, and returning
        // `"source": ""` with `truncated: false` reads as "this message is
        // empty" to anyone who does not also read `fidelity` — the same
        // confident wrong answer `mail_save_attachment` already refuses to give.
        if data.isEmpty {
            var message = "Mail returned no bytes at all for this message — not even its headers had arrived, so there is no source to return. Try again in a moment."
            if let expectedSize { message += " Mail reports the message as \(expectedSize) bytes." }
            return errorResult(message)
        }

        if let saveTo = args?["save_to"]?.stringValue {
            let url = URL(fileURLWithPath: (saveTo as NSString).expandingTildeInPath)
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: url)
            } catch {
                return errorResult("could not write \(url.path): \(error.localizedDescription)")
            }
            return jsonResult([
                "path": url.path,
                "bytes": data.count,
                "message_id": messageId,
                "fidelity": fidelity.dict
            ])
        }

        // Sources run to megabytes, so an unbounded return would bury the
        // caller. The cap is on bytes taken from the front, which is where the
        // headers and the structure are.
        let slice = sourceSlice(data, maxBytes: clampMaxBytes(args?["max_bytes"]?.intValue))
        return jsonResult([
            "source": slice.text,
            "bytes_total": data.count,
            "bytes_returned": slice.bytesReturned,
            "source_encoding": slice.encoding,
            "truncated": data.count > slice.bytesReturned,
            // Measured over the whole source, not the returned slice: the
            // caveats are properties of how Mail handed the message over, and a
            // caller asking for the first kilobyte still needs to know that the
            // rest of it is subject to them.
            "fidelity": fidelity.dict,
            "message_id": messageId
        ])
    }

    /// Clamps `max_bytes` to the range the schema advertises.
    ///
    /// The old lower bound was 1000, so `max_bytes: 10` silently returned a
    /// kilobyte. Nothing documented a floor, and a caller asking for ten bytes
    /// has a reason. Only the ceiling and "at least one byte" are enforced.
    static func clampMaxBytes(_ requested: Int?) -> Int {
        min(max(requested ?? 100_000, 1), 2_000_000)
    }

    /// What `mail_get_source` hands back inline, and an honest description of it.
    struct SourceSlice {
        let text: String
        /// How many bytes of the message `text` represents, in the encoding
        /// named below. Derived from what is returned, never from what was asked
        /// for.
        let bytesReturned: Int
        let encoding: String
    }

    /// Drops a partial UTF-8 sequence from the end of a truncated slice.
    ///
    /// At most three bytes come off: enough to complete the longest sequence,
    /// and bounded so that data which is not UTF-8 at all is left alone rather
    /// than eaten a byte at a time.
    static func trimPartialUTF8(_ data: Data) -> Data {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty else { return data }
        var lead = bytes.count - 1
        var continuations = 0
        while lead >= 0 && bytes[lead] & 0xC0 == 0x80 && continuations < 3 {
            lead -= 1
            continuations += 1
        }
        guard lead >= 0 else { return data }

        let expected: Int
        switch bytes[lead] {
        case 0x00...0x7F: expected = 1
        case 0xC0...0xDF: expected = 2
        case 0xE0...0xEF: expected = 3
        case 0xF0...0xF7: expected = 4
        // Not a lead byte: this is not UTF-8, so there is no boundary to find.
        default: return data
        }
        return bytes.count - lead < expected ? Data(bytes[0..<lead]) : data
    }

    /// Takes the first `maxBytes` of a source and decodes them for return.
    ///
    /// A cut landing inside a multi-byte sequence used to make the `.utf8`
    /// initialiser fail for the *whole* slice, and the `.isoLatin1` fallback
    /// then reinterpreted every non-ASCII byte in it -- so one split character
    /// corrupted the entire response, and `bytes_returned` (which described the
    /// slice, not the string) stopped matching what was actually returned.
    ///
    /// The slice is trimmed back to a character boundary first, so the fallback
    /// now fires only for a source that genuinely is not UTF-8 -- and when it
    /// does, the caller is told, because `bytes_returned` can only be read
    /// correctly alongside the encoding it was measured in.
    static func sourceSlice(_ data: Data, maxBytes: Int) -> SourceSlice {
        var slice = Data(data.prefix(maxBytes))
        if slice.count < data.count { slice = trimPartialUTF8(slice) }
        if let text = String(data: slice, encoding: .utf8) {
            return SourceSlice(text: text, bytesReturned: slice.count, encoding: "utf-8")
        }
        return SourceSlice(
            text: String(data: slice, encoding: .isoLatin1) ?? "",
            bytesReturned: slice.count,
            encoding: "iso-8859-1"
        )
    }

    /// How long the post-move read-back is allowed to wait for the message to
    /// appear in its destination, and how often it looks.
    private static let moveVerifyAttempts = 12
    private static let moveVerifyInterval = 0.25

    /// Which of `moveVerifyAttempts` fetch the destination's whole
    /// `messageId()` column, as a JavaScript array literal.
    ///
    /// The column is the only thing that can identify a moved message when its
    /// numeric id did not survive (see `moveScriptJXA`), and it costs 555ms on
    /// an 11,808-message mailbox. Fetching it on every attempt made the worst
    /// case ~9.4s of Apple Events; fetching it five times, front-loaded, makes
    /// it ~2.8s while leaving the same three seconds of wall clock for a slow
    /// move to become visible. A move that is going to be visible is visible on
    /// the first one, which is what the fixture measures at 0.55s.
    private static let moveVerifyColumnAttempts = "[0, 1, 3, 7, 11]"

    /// The move script, minus the `var mail = Application('Mail');` line.
    ///
    /// Not private, and split from the handler, so the tests can run it with
    /// `mail` bound to a stub: the thing worth testing here is which mailbox
    /// object the generated JavaScript picks, and that is not visible from
    /// Swift.
    static func moveScriptJXA(
        messageId: String,
        sourceMailbox: String,
        targetMailbox: String,
        account: String?,
        targetAccount: String?,
        /// Both ends of the move are checked against this: the mailbox the
        /// message was found in (through `findMessageJXA`, post-hoc off the
        /// message) and the destination the request resolved to, account and
        /// full path, **before** anything is assigned.
        scopeAccounts: [String]? = nil,
        scopeMailboxes: [String]? = nil
    ) -> String {
        let escapedId = escapeJSString(messageId)
        let targetAccountExpr = targetAccount.map { "'\(escapeJSString($0))'" } ?? "null"
        // Default the destination account to the one the message was found in.
        // An explicit `target_account` is the only way to move across an account
        // boundary, so doing it is a decision the caller made rather than an
        // artefact of which account Mail lists first.
        let destination = mailboxInAccountJXA(
            mailbox: targetMailbox,
            accountExpr: "(TARGET_ACCOUNT !== null ? TARGET_ACCOUNT : foundAccount)",
            varName: "destMbox",
            scopeAccounts: scopeAccounts,
            scopeMailboxes: scopeMailboxes
        )
        return """
    var TARGET_ACCOUNT = \(targetAccountExpr);
    \(findMessageJXA(
        account: account,
        mailbox: sourceMailbox,
        messageId: messageId,
        scopeAccounts: scopeAccounts,
        scopeMailboxes: scopeMailboxes
    ))
    var moveResult;
    if (!found) {
        moveResult = {error: \(fmNotFoundJXA(messageId: messageId))};
    } else {
        // Read the identifiers before the move: assigning `mailbox` invalidates
        // the reference, and every property read on it afterwards raises
        // "Invalid index". The RFC Message-ID is what the read-back matches on,
        // because an IMAP move re-files the message server-side and Mail's
        // numeric id for it does not survive.
        var rfcId = null;
        try { rfcId = found.messageId(); } catch (e) {}
        rfcId = (rfcId == null) ? null : ('' + rfcId).replace(/^</, '').replace(/>$/, '');
        var numericId = null;
        try { numericId = '' + found.id(); } catch (e) {}
    \(destination)
        // The destination the caller asked for, checked against the mailbox
        // that is about to be written to -- asked of that mailbox rather than
        // of the list it came out of. `destMboxPath` is what the request
        // resolved to; `mbPathOf` walks the bound mailbox's own containers. If
        // the two disagree the binding found something other than what was
        // asked for, and the right answer is to move nothing.
        //
        // This is the half of the old verification that was missing. The
        // read-back below looks for the message in `destMbox`, which confirms
        // *where it was put* and can never contradict the pick; a move to
        // "Trash" that filed into `R4-PROBE-Deep/Trash` came back
        // `verified: true`. Both halves are needed: this one says the mailbox
        // is the one that was asked for, that one says the message reached it.
        var destName = mbPathOf(destMbox);
        if (destName === null || destName.toLowerCase() !== ('' + destMboxPath).toLowerCase()) {
            moveResult = {error: 'the destination resolved to "' + destMboxPath + '" but reads back as "'
                + destName + '"; nothing was moved'};
        // The resource scope, checked here because here is the last moment at
        // which what the destination *is* -- account and full path -- is known
        // and nothing has been assigned yet. It is checked against the
        // resolved mailbox rather than against `target_mailbox`, because a
        // leaf name, a defaulted `target_account` and Mail's own path
        // resolution all sit between the string the caller wrote and the
        // mailbox that would be written to. `found` was already checked at the
        // other end, off the message, by `fmScopeAllows`.
        } else if (!fmAllowed(FM_SCOPE_ACCOUNTS, destMboxAccount) || !scopeMailboxAllows(FM_SCOPE_MAILBOXES, destMboxAccount, destName)) {
            moveResult = {error: '\(escapeJSString(MailScopeRefusal.sentinel))'
                + 'the destination resolved to "' + destMboxAccount + ':' + destName
                + '", which is outside the accounts and mailboxes this client may reach; nothing was moved'};
        } else {
        // Where the message is *now*. Resolving the destination is dozens of
        // Apple Events, and `moved_from` claims to describe the move that is
        // about to happen rather than the state the search left behind. `found`
        // is bound by id, so this either answers for the same message or says
        // it has gone -- which is the one case where refusing beats moving.
        var origin = fmLocate(found);
        if (origin === null) {
            moveResult = {error: 'message \(escapedId) is no longer in Mail; nothing was moved'};
        } else {
        var sourceAccount = origin.account;
        var sourceMailboxName = origin.mailbox;
        var sameAccount = ('' + destMboxAccount).toLowerCase() === ('' + sourceAccount).toLowerCase();
        found.mailbox = destMbox;
        // Read back where the message actually landed. `moved` on its own said
        // nothing about the destination, which is exactly why a cross-account
        // move went unnoticed.
        //
        // **Two ways to ask, and the cheap one is tried first.**
        //
        // The expensive one fetches the destination's whole `messageId()`
        // column and scans it for the RFC Message-ID -- 555ms on Alice's
        // 11,808-message INBOX, and it was being paid on **every one of up to
        // twelve attempts**, ~9.4s of Apple Events inside a 120s script.
        //
        // The cheap one asks the message: `destMbox.messages.byId(n)` plus
        // `fmLocate`, ~15-35ms and independent of how big the destination is.
        // It works only while Mail's numeric id for the message survives the
        // move, and **it does not survive one here**: measured against the
        // fixture, moving message 133106 from Alice's INBOX to Alice's Archive
        // produced 133107 in the destination. An IMAP re-file is a new UID even
        // inside one account, which is what R5-F11 assumed away -- making the
        // by-id path the *only* verification turned a 0.55s move into 3.69s,
        // twelve failed probes and their delays before the column scan that was
        // always going to be the answer. So it is a fast path, not a
        // replacement: it costs one cheap probe when it fails and saves the
        // whole column when it works (a local On-My-Mac move, or a Mail that
        // keeps the id).
        //
        // What bounds the worst case instead is the number of full column
        // scans, which is now a constant rather than the attempt count. The
        // scans are front-loaded, because a move that is going to be visible is
        // visible almost at once, and the later attempts exist for one that is
        // slow -- for which sleeping is the useful part, not re-reading.
        //
        // `byId` resolves across every account, so `exists()` says the message
        // is somewhere, not that it is here. Where it is comes off the message
        // (`fmLocate`), which is the same rule the scan and `findMessageJXA`
        // live by.
        function moveVerifyById() {
            var again = destMbox.messages.byId(parseInt(numericId, 10));
            var here = false;
            try { here = again.exists() === true; } catch (e) { return false; }
            if (!here) return false;
            var at = fmLocate(again);
            return at !== null
                && ('' + at.mailbox).toLowerCase() === ('' + destMboxPath).toLowerCase()
                && ('' + at.account).toLowerCase() === ('' + destMboxAccount).toLowerCase();
        }
        function moveVerifyByColumn() {
            if (rfcId !== null) {
                var rids = destMbox.messages.messageId();
                for (var i = 0; i < rids.length; i++) {
                    if (rids[i] == null) continue;
                    if (('' + rids[i]).replace(/^</, '').replace(/>$/, '') === rfcId) return true;
                }
                return false;
            }
            if (numericId !== null) {
                var nids = destMbox.messages.id();
                for (var j = 0; j < nids.length; j++) {
                    if (('' + nids[j]) === numericId) return true;
                }
            }
            return false;
        }
        var byId = sameAccount && numericId !== null;
        var COLUMN_AT = \(moveVerifyColumnAttempts);
        var verified = false;
        for (var attempt = 0; attempt < \(moveVerifyAttempts) && !verified; attempt++) {
            try {
                if (byId && moveVerifyById()) { verified = true; break; }
                if (COLUMN_AT.indexOf(attempt) >= 0 && moveVerifyByColumn()) { verified = true; break; }
            } catch (e) {}
            delay(\(moveVerifyInterval));
        }
        moveResult = {
            status: 'moved',
            account: destMboxAccount,
            mailbox: destName,
            // Which message this happened to. The result used to name only the
            // destination, so a message filed under the wrong id was invisible
            // in it (#50). The numeric id does not survive an IMAP re-file, so
            // it identifies what was acted on rather than what to ask for next;
            // the RFC Message-ID does survive, and is the handle to use.
            message_id: numericId,
            rfc_message_id: rfcId,
            moved_from: {account: sourceAccount, mailbox: sourceMailboxName},
            cross_account: !sameAccount,
            verified: verified
        };
        }
        }
    }
    JSON.stringify(moveResult);
    """
    }

    /// The `mail_move_to_junk` script, minus the `var mail = Application('Mail');`
    /// line.
    ///
    /// Deliberately narrower than `moveScriptJXA`: the destination is never a
    /// caller-supplied string, it is the found account's own root-level `Junk`
    /// mailbox (`mailboxInAccountJXA` with no `scopeMailboxes`, so it resolves
    /// regardless of `mail_mailboxes`). That is intentional, not an
    /// oversight -- see the tool's registration comment for why requiring
    /// Junk in `mail_mailboxes` would hand a read-only triage profile write
    /// access it never asked for. There is no `target_account`: a junk move
    /// never crosses an account boundary, so the destination account is
    /// always `foundAccount` and the numeric-id fast path is always the one
    /// to try.
    static func moveToJunkScriptJXA(
        messageId: String,
        sourceMailbox: String,
        account: String?,
        scopeAccounts: [String]? = nil,
        scopeMailboxes: [String]? = nil
    ) -> String {
        let escapedId = escapeJSString(messageId)
        let destination = mailboxInAccountJXA(mailbox: "Junk", accountExpr: "foundAccount", varName: "destMbox")
        return """
    \(findMessageJXA(
        account: account,
        mailbox: sourceMailbox,
        messageId: messageId,
        scopeAccounts: scopeAccounts,
        scopeMailboxes: scopeMailboxes
    ))
    var moveResult;
    if (!found) {
        moveResult = {error: \(fmNotFoundJXA(messageId: messageId))};
    } else {
        var rfcId = null;
        try { rfcId = found.messageId(); } catch (e) {}
        rfcId = (rfcId == null) ? null : ('' + rfcId).replace(/^</, '').replace(/>$/, '');
        var numericId = null;
        try { numericId = '' + found.id(); } catch (e) {}
    \(destination)
        // Same identity guard `moveScriptJXA` applies: the pick is checked
        // against what the bound mailbox itself reports before anything is
        // assigned, closing the window in which the Junk mailbox could be
        // renamed or removed mid-resolution.
        var destName = mbPathOf(destMbox);
        if (destName === null || destName.toLowerCase() !== ('' + destMboxPath).toLowerCase()) {
            moveResult = {error: 'the Junk mailbox resolved to "' + destMboxPath + '" but reads back as "'
                + destName + '"; nothing was moved'};
        } else {
        var origin = fmLocate(found);
        if (origin === null) {
            moveResult = {error: 'message \(escapedId) is no longer in Mail; nothing was moved'};
        } else {
        var sourceAccount = origin.account;
        var sourceMailboxName = origin.mailbox;
        found.mailbox = destMbox;
        function moveVerifyById() {
            var again = destMbox.messages.byId(parseInt(numericId, 10));
            var here = false;
            try { here = again.exists() === true; } catch (e) { return false; }
            if (!here) return false;
            var at = fmLocate(again);
            return at !== null
                && ('' + at.mailbox).toLowerCase() === ('' + destName).toLowerCase()
                && ('' + at.account).toLowerCase() === ('' + destMboxAccount).toLowerCase();
        }
        function moveVerifyByColumn() {
            if (rfcId !== null) {
                var rids = destMbox.messages.messageId();
                for (var i = 0; i < rids.length; i++) {
                    if (rids[i] == null) continue;
                    if (('' + rids[i]).replace(/^</, '').replace(/>$/, '') === rfcId) return true;
                }
                return false;
            }
            if (numericId !== null) {
                var nids = destMbox.messages.id();
                for (var j = 0; j < nids.length; j++) {
                    if (('' + nids[j]) === numericId) return true;
                }
            }
            return false;
        }
        var COLUMN_AT = \(moveVerifyColumnAttempts);
        var verified = false;
        for (var attempt = 0; attempt < \(moveVerifyAttempts) && !verified; attempt++) {
            try {
                if (numericId !== null && moveVerifyById()) { verified = true; break; }
                if (COLUMN_AT.indexOf(attempt) >= 0 && moveVerifyByColumn()) { verified = true; break; }
            } catch (e) {}
            delay(\(moveVerifyInterval));
        }
        moveResult = {
            status: 'moved',
            account: destMboxAccount,
            mailbox: destName,
            message_id: numericId,
            rfc_message_id: rfcId,
            moved_from: {account: sourceAccount, mailbox: sourceMailboxName},
            cross_account: false,
            verified: verified
        };
        }
        }
    }
    JSON.stringify(moveResult);
    """
    }

    /// `_meta.project_id`, or `""` for an unmediated call. Used only to key
    /// `MailScanCache` -- nothing security-relevant reads this, unlike
    /// `MailScope`, so an absent or malformed value degrades to "one shared
    /// bucket" rather than a refusal.
    static func projectID(from meta: JSONObject?) -> String {
        meta?["project_id"]?.stringValue ?? ""
    }

    private static func moveToJunk(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        guard let messageId = args?["message_id"]?.coercedStringValue else {
            return errorResult("message_id is required")
        }
        let sourceMailbox = args?["mailbox"]?.stringValue ?? "INBOX"
        let call = MailCall.forArguments(args, default: Budget.moveToJunk, meta: ctx.meta)
        // Only the source end is checked against `mail_mailboxes` -- the
        // destination is always the account's own Junk, which this tool
        // deliberately does not gate on that field (see moveToJunkScriptJXA).
        if let refusal = scopeRefusal(for: ctx, call: call, mailboxKeys: ["mailbox"]) { return refusal }
        invalidateSourceCache()

        let script = """
        var mail = Application('Mail');
        \(moveToJunkScriptJXA(
            messageId: messageId,
            sourceMailbox: sourceMailbox,
            account: args?["account"]?.stringValue,
            scopeAccounts: allowedList(call.scope.accountsAccess),
            scopeMailboxes: allowedList(call.scope.mailboxesAccess)
        ))
        """
        let (output, error) = runJXA(script, retries: mutatingRetries, call: call)
        if let error { return mailError(error) }
        var payload: [String: Any]
        switch scriptPayload(output) {
        case .failure(let message): return mailError(message)
        case .text(let text): return textResult(text.isEmpty ? "moved to junk" : text)
        case .object(let object): payload = object
        }
        if let scriptError = payload["error"] as? String { return mailError(scriptError) }
        // Record the verdict for the batch-triage pattern (mail_get_emails'
        // unreviewed_only) regardless of whether the caller ever calls
        // mail_mark_reviewed for the messages it judged clean -- a message
        // moved to Junk has definitely been looked at.
        if let account = payload["account"] as? String, let rfcId = payload["rfc_message_id"] as? String {
            MailScanCache.record(
                projectID: projectID(from: ctx.meta),
                account: account,
                messageID: rfcId,
                verdict: "junk",
                note: nil
            )
        }
        return jsonResult(payload)
    }

    /// `mail_mark_reviewed`'s Mail-side half: find the message and read back
    /// exactly the identifiers `MailScanCache` keys on. No property on the
    /// message is written -- the verdict is recorded in macMCP's own cache
    /// only, which is what lets this be `readOnlyHint: true`.
    private static func markReviewed(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        guard let messageId = args?["message_id"]?.coercedStringValue else {
            return errorResult("message_id is required")
        }
        guard let verdict = args?["verdict"]?.stringValue, !verdict.isEmpty else {
            return errorResult("verdict is required")
        }
        let note = args?["note"]?.stringValue
        let mailbox = args?["mailbox"]?.stringValue ?? "INBOX"
        let call = MailCall.forArguments(args, default: Budget.markRead, meta: ctx.meta)
        if let refusal = scopeRefusal(for: ctx, call: call, mailboxKeys: ["mailbox"]) { return refusal }

        let script = """
        var mail = Application('Mail');
        \(findMessageJXA(
            account: args?["account"]?.stringValue,
            mailbox: mailbox,
            messageId: messageId,
            scopeAccounts: allowedList(call.scope.accountsAccess),
            scopeMailboxes: allowedList(call.scope.mailboxesAccess)
        ))
        if (!found) {
            JSON.stringify({error: \(fmNotFoundJXA(messageId: messageId))});
        } else {
            var rfcId = null;
            try { rfcId = found.messageId(); } catch (e) {}
            rfcId = (rfcId == null) ? null : ('' + rfcId).replace(/^</, '').replace(/>$/, '');
            var numericId = null;
            try { numericId = '' + found.id(); } catch (e) {}
            JSON.stringify({
                message_id: numericId,
                rfc_message_id: rfcId,
                account: foundAccount,
                mailbox: foundMailbox
            });
        }
        """
        let (output, error) = runJXA(script, call: call)
        if let error { return mailError(error) }
        var payload: [String: Any]
        switch scriptPayload(output) {
        case .failure(let message): return mailError(message)
        case .text: return errorResult("message \(messageId) was not found")
        case .object(let object): payload = object
        }
        if let scriptError = payload["error"] as? String { return mailError(scriptError) }
        guard let account = payload["account"] as? String, let rfcId = payload["rfc_message_id"] as? String else {
            return errorResult("message \(messageId) has no RFC Message-ID, so no verdict can be recorded against it")
        }
        MailScanCache.record(
            projectID: projectID(from: ctx.meta),
            account: account,
            messageID: rfcId,
            verdict: verdict,
            note: note
        )
        payload["status"] = "recorded"
        payload["verdict"] = verdict
        return jsonResult(payload)
    }

    /// Touches only macMCP's own cache file, never Mail -- so this needs no
    /// `MailCall`/`runJXA` at all. Still runs `presenceRefusal` under a
    /// mediated call: a profile with no mail scope at all was never granted
    /// any mail_* tool, and one that has a mail scope pays nothing extra to
    /// also cover this one.
    private static func clearScanCache(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        let call = MailCall.forArguments(args, default: Budget.markRead, meta: ctx.meta)
        if let refusal = presenceRefusal(tool: ctx.toolName, call: call) { return refusal }

        let account = args?["account"]?.stringValue
        let messageId = args?["message_id"]?.coercedStringValue
        let olderThanDays = args?["older_than_days"]?.intValue
        let all = args?["all"]?.boolValue ?? false
        guard account != nil || messageId != nil || olderThanDays != nil || all else {
            return errorResult(
                "at least one of message_id, account or older_than_days is required, "
                    + "or pass all: true to clear every entry this client has recorded"
            )
        }
        let removed = MailScanCache.clear(
            projectID: projectID(from: ctx.meta),
            account: account,
            messageID: messageId,
            olderThanDays: olderThanDays
        )
        return jsonResult(["removed": removed])
    }

    private static func moveEmail(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        guard let messageId = args?["message_id"]?.coercedStringValue else {
            return errorResult("message_id is required")
        }
        guard let targetMailbox = args?["target_mailbox"]?.stringValue else {
            return errorResult("target_mailbox is required")
        }
        let sourceMailbox = args?["source_mailbox"]?.stringValue ?? "INBOX"
        let call = MailCall.forArguments(args, default: Budget.move, meta: ctx.meta)
        // Both ends, and both accounts. `target_account` is checked here as an
        // explicit argument; the resolved destination is checked again inside
        // the script, against the mailbox that would actually be written to,
        // because a leaf name and a defaulted `target_account` both sit
        // between the string the caller wrote and the mailbox it names.
        if let refusal = scopeRefusal(
            for: ctx,
            call: call,
            accountKeys: ["account", "target_account"],
            mailboxKeys: ["source_mailbox", "target_mailbox"]
        ) { return refusal }
        // A move re-files the message, and across accounts it is re-uploaded
        // under a new numeric id -- so any source held under the old one may
        // now name something else. See `CachedSource`.
        invalidateSourceCache()

        let script = """
        var mail = Application('Mail');
        \(moveScriptJXA(
            messageId: messageId,
            sourceMailbox: sourceMailbox,
            targetMailbox: targetMailbox,
            account: args?["account"]?.stringValue,
            targetAccount: args?["target_account"]?.stringValue,
            scopeAccounts: allowedList(call.scope.accountsAccess),
            scopeMailboxes: allowedList(call.scope.mailboxesAccess)
        ))
        """
        // See `mutatingRetries`: this script moves a message, and a retry
        // re-runs the move.
        let (output, error) = runJXA(script, retries: mutatingRetries, call: call)
        if let error { return mailError(error) }
        switch scriptPayload(output) {
        case .failure(let message): return mailError(message)
        case .object(let payload):
            // A refusal the script wrote as `{error: ...}` -- the destination
            // being out of scope, or the message being somewhere this client
            // may not reach -- is an error, and `mail_move` used to hand the
            // whole payload back as a success with an `error` key in it.
            if let scriptError = payload["error"] as? String { return mailError(scriptError) }
            return jsonResult(payload)
        case .text(let text): return textResult(text.isEmpty ? "email moved" : text)
        }
    }

    /// The mark-read script, minus the `var mail = Application('Mail');` line.
    ///
    /// **The answer is read back off the message, not restated from the
    /// request.** This used to set `readStatus` and return the sentence
    /// "marked read": a claim about Mail assembled entirely out of what the
    /// caller had asked for, with nothing read back, and naming neither the
    /// message it had happened to nor the mailbox it had been found in. For a
    /// call whose `message_id` may be an RFC Message-ID resolved across every
    /// account, those are exactly what the caller does not already know.
    ///
    /// `found` is already bound by id, so asking it for its own read state
    /// costs one Apple Event -- the difference between reporting a request and
    /// reporting a fact.
    ///
    /// Not private, and split from the handler, for the same reason the move
    /// script is: the behaviour worth pinning lives in the JavaScript.
    static func markReadScriptJXA(
        account: String?,
        mailbox: String,
        messageId: String,
        read: Bool,
        scopeAccounts: [String]? = nil,
        scopeMailboxes: [String]? = nil
    ) -> String {
        """
        \(findMessageJXA(
            account: account,
            mailbox: mailbox,
            messageId: messageId,
            scopeAccounts: scopeAccounts,
            scopeMailboxes: scopeMailboxes
        ))
        if (!found) {
            JSON.stringify({error: \(fmNotFoundJXA(messageId: messageId))});
        } else {
            found.readStatus = \(read);
            var nowRead = null;
            try { nowRead = found.readStatus() ? true : false; } catch (e) { nowRead = null; }
            var rfcId = null;
            try { rfcId = found.messageId(); } catch (e) {}
            var numericId = null;
            try { numericId = '' + found.id(); } catch (e) {}
            JSON.stringify({
                requested: \(read),
                read: nowRead,
                message_id: numericId,
                rfc_message_id: rfcId == null ? null : ('' + rfcId).replace(/^</, '').replace(/>$/, ''),
                account: foundAccount,
                mailbox: foundMailbox
            });
        }
        """
    }

    private static func markRead(_ ctx: MCPCallContext) -> MCPCallResult {
        let args = ctx.arguments
        guard let messageId = args?["message_id"]?.coercedStringValue else {
            return errorResult("message_id is required")
        }
        guard let read = args?["read"]?.boolValue else {
            return errorResult("read is required")
        }

        let mailbox = args?["mailbox"]?.stringValue ?? "INBOX"
        let call = MailCall.forArguments(args, default: Budget.markRead, meta: ctx.meta)
        if let refusal = scopeRefusal(for: ctx, call: call) { return refusal }
        invalidateSourceCache()
        let script = """
        var mail = Application('Mail');
        \(markReadScriptJXA(
            account: args?["account"]?.stringValue,
            mailbox: mailbox,
            messageId: messageId,
            read: read,
            scopeAccounts: allowedList(call.scope.accountsAccess),
            scopeMailboxes: allowedList(call.scope.mailboxesAccess)
        ))
        """
        // See `mutatingRetries`. Setting the flag twice is harmless in
        // itself, but a retried mutation is a habit rather than a judgement,
        // and the id this one binds by is no more guaranteed to still resolve
        // on the second run than the moved message's was.
        let (output, error) = runJXA(script, retries: mutatingRetries, call: call)
        if let error { return mailError(error) }
        var payload: [String: Any]
        switch scriptPayload(output) {
        case .failure(let message): return mailError(message)
        case .text(let text): return textResult(text.isEmpty ? "marked \(read ? "read" : "unread")" : text)
        case .object(let object): payload = object
        }
        if let scriptError = payload["error"] as? String { return mailError(scriptError) }
        let now = payload["read"] as? Bool
        let where_ = "\(payload["account"] as? String ?? "?"):\(payload["mailbox"] as? String ?? "?")"
        guard now == read else {
            // The flag was set and Mail does not agree that it is set. Saying
            // "marked read" here is the wrong answer whichever way it went.
            let seen = now.map { $0 ? "read" : "unread" } ?? "nothing at all"
            return errorResult("message \(payload["message_id"] as? String ?? messageId) in \(where_) was set to \(read ? "read" : "unread") and Mail reports it as \(seen). Nothing here can say which is true of the server's copy; read it back with mail_get_email before relying on either.")
        }
        payload["status"] = "marked \(read ? "read" : "unread")"
        payload["verified"] = true
        return jsonResult(payload)
    }

    // MARK: - Registration

    /// `mail_send` and `mail_create_draft` take the same message, so they take
    /// the same schema.
    private static func composeSchema(
        action: String,
        budget: TimeInterval,
        extra: [String: JSONValue] = [:]
    ) -> JSONValue {
        schema(
            properties: extra.merging([
                "to": stringOrStringArrayProp("Recipient address(es). One string, an array of strings, or a comma-separated list. Display names are allowed: \"Susan Cross\" <s@example.org>"),
                "subject": stringProp("Email subject"),
                "body": stringProp("Plain-text email body. Required unless html_body is given"),
                "html_body": stringProp("HTML email body. Sent as a real text/html message, so tables, headings and links render. Takes precedence over body when both are given (Mail generates its own plain-text alternative)"),
                "cc": stringOrStringArrayProp("CC recipient address(es), same forms as `to`"),
                "bcc": stringOrStringArrayProp("BCC recipient address(es), same forms as `to`"),
                "attachments": stringArrayProp("Absolute POSIX paths of files to attach, e.g. [\"/Users/me/Budget.pdf\"]. Attached after the body so they appear at the end of the message. Each path is read off this host and its bytes leave the machine in the message, so it is confined to the file_dirs of the calling client's resource scope; a client whose scope carries no file_dirs may compose and send but may not attach a file from this host, and an out-of-scope path is refused with nothing composed"),
                "from": stringProp("Sender email address (overrides account lookup). Must be an address one of Mail's accounts sends as; an address no account owns is refused rather than substituted, because Mail's own behaviour is to send from the default account instead. The address the message actually went out as is reported back as `from`"),
                "account": stringProp("Account name to \(action) (uses default account if omitted)"),
                "timeout_seconds": timeoutProp(budget, mutating: true)
            ], uniquingKeysWith: { extra, _ in extra }),
            required: ["to", "subject"]
        )
    }

    /// **Exactly one mail tool is open world, and it is `mail_send`.**
    ///
    /// Every other tool here addresses messages and mailboxes that already
    /// exist in Mail.app's local store, or puts one there. Mail replicates
    /// that store to the accounts the user configured -- an IMAP fetch to
    /// finish downloading a message a read asked for, an upload of a draft or
    /// a re-file after `mail_move` -- and none of that is counted as this
    /// server reaching out, for a reason worth stating rather than assuming:
    /// the counterparty is an account this Mac is already logged into and
    /// syncs with whether or not any tool is called, nothing the caller
    /// composed is delivered to anyone new, and every one of those effects is
    /// reversible from the same account. Counting it would make
    /// `mail_get_emails` and `mail_send` the same claim, and the whole use
    /// this annotation was added for -- an agent that may read and draft, but
    /// not send -- would become inexpressible.
    ///
    /// `mail_send` is the other side of exactly that line: it hands a message
    /// the caller wrote to a recipient the caller named, at a destination that
    /// was never configured on this Mac, and there is no unsending it. Its
    /// `attachments` parameter makes it the concrete exfiltration channel
    /// ADR-011's consequences name -- anything this process can read can be
    /// mailed anywhere -- which is precisely the reach `allow_external` exists
    /// to withhold.
    static func register(_ registry: ToolRegistry) {
        let cat = "Mail"

        registry.register(
            MCPTool(
                name: "mail_list_accounts",
                description: "List the mail accounts configured in Mail.app. Returns a JSON array of account names, each usable as the account argument of every other mail tool. Mail's local mailboxes are not an account and are not listed here; they are addressed as \"On My Mac\" (see mail_list_mailboxes). Under a resource scope that names mail accounts, only those accounts are returned",
                inputSchema: schema(properties: ["timeout_seconds": timeoutProp(Budget.listAccounts)]),
                annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
            ),
            category: cat,
            handler: listAccounts
        )

        registry.register(
            MCPTool(
                name: "mail_list_mailboxes",
                description: "List mailboxes. Groups by account when no account specified. Includes Mail's app-level mailboxes under the account name \"On My Mac\" — those belong to no account, and every mail tool accepts that name wherever an account is taken, so they can be scoped like any other. Nested folders are listed by their full path with / separators (Projects/Archive), because Mail reports leaf names for a flattened tree and one account can hold two mailboxes called Archive. Each string here is what identifies that mailbox and is accepted as mailbox, source_mailbox or target_mailbox by every other mail tool",
                inputSchema: schema(
                    properties: [
                        "account": stringProp("Account name, or \"On My Mac\" for Mail's local mailboxes (lists every account if omitted)"),
                        "timeout_seconds": timeoutProp(Budget.listMailboxes)
                    ]
                ),
                annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
            ),
            category: cat,
            handler: listMailboxes
        )

        registry.register(
            MCPTool(
                name: "mail_get_emails",
                description: "Get the most recent emails (newest first) from matching mailboxes across accounts. Returns messages plus scan-coverage metadata (total_messages, truncated, messages_scanned, scanned/skipped mailboxes). Mailbox names in the result are paths (Projects/Archive), which is what identifies a mailbox and what you can pass straight back as mailbox/target_mailbox. excluded_mailboxes names what a mailbox 'all' scan deliberately left out — the accounts' own Trash, Junk, Drafts and Outbox — which are out of scope rather than unread, so they do not make scan_complete false. scan_complete says whether every mailbox in scope was actually read; when it is false the counts are a floor rather than a total and note says what was missed. The columns a scan reads arrive in separate Apple Events, so a mailbox that changes between them would pair one message's id with another message's subject. When that is detected, every row being returned from that mailbox is re-read message by message by its own id and carries that message's own subject, sender and date; the mailbox is named in changed_mailboxes with rows_reverified and rows_dropped, and note says what that means for the count. skipped_mailboxes names mailboxes that could not be read at all, each with the reason. If nothing in scope could be read the call is an error rather than an empty result, because total_messages 0 would be a claim that the mailbox is empty. unreviewed_only drives a batch-triage pattern: pass it to walk a large mailbox in pages of `limit` without re-fetching messages mail_move_to_junk or mail_mark_reviewed already recorded a verdict for (macMCP's own local cache, scoped to this client — see those tools). Each returned row then also carries rfc_message_id, the handle both of those take. Internally this scans a wider window than `limit` to leave room for ones already reviewed, so it costs more Apple Events than a plain call; unreviewed_scan_window reports how wide, and unreviewed_shortfall (present only when it fires) says the window came back short of `limit` unreviewed rows and does not by itself mean the mailbox is exhausted — call again once the returned rows have been triaged and progress will keep being made until it does",
                inputSchema: schema(
                    properties: [
                        "account": stringProp("Account name, or \"On My Mac\" for Mail's local mailboxes (scans every account and the local boxes if omitted)"),
                        "mailbox": stringProp("Mailbox to read, matched case-insensitively in every account and local On-My-Mac boxes (default: INBOX). A mailbox is named by its path: Mail reports leaf names for a flattened tree, so one account can hold two mailboxes called Archive and two called Trash. A bare name means the mailbox at the root of the account (Archive is the account's own Archive, never Projects/Archive); a nested one is named by its full path with / separators (Projects/Archive). A leaf name that only one mailbox in the account carries also works. mail_list_mailboxes lists these paths, and every mailbox reported back to you is one. Pass 'all' to scan every mailbox except the account's own junk/trash/drafts/outbox — those are named in excluded_mailboxes, and a nested folder that happens to be called Trash is ordinary mail and is scanned"),
                        "limit": intProp("Maximum number of emails to return (default: 10)"),
                        "unreviewed_only": boolProp("Skip messages already recorded in the local scan cache by mail_move_to_junk or mail_mark_reviewed for this client (default: false). Use to batch through a large mailbox a fixed number at a time without re-reading what was already triaged"),
                        "timeout_seconds": timeoutProp(Budget.getEmails)
                    ]
                ),
                annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
            ),
            category: cat,
            handler: getEmails
        )

        registry.register(
            MCPTool(
                name: "mail_list_messages",
                description: "List recent emails newest first without a search query, optionally limited to a time window (hours_ago, or since). Same rows and scan-coverage fields as mail_get_emails (id, subject, sender, date_received, read, mailbox, account; scan_complete, skipped_mailboxes, note), plus window_start when a window is set. total_messages is the mailbox total, not the number inside the window; truncated says whether more in-window messages than limit were read. limit defaults to 25 and is capped at 200",
                inputSchema: schema(
                    properties: [
                        "account": stringProp("Account name, or \"On My Mac\" for Mail's local mailboxes (every account and the local boxes if omitted)"),
                        "mailbox": stringProp("Mailbox path to read (default: INBOX); 'all' scans every mailbox except the account's own junk/trash/drafts/outbox. See mail_get_emails and mail_list_mailboxes"),
                        "hours_ago": numberProp("Only messages received in the last this many hours (a positive number, fractions allowed). Not combinable with since"),
                        "since": stringProp("Only messages received at or after this ISO 8601 date or datetime (2026-06-12 or 2026-06-12T09:00:00-07:00). Not combinable with hours_ago"),
                        "limit": intProp("Maximum number of emails to return (default: 25, max: 200)"),
                        "timeout_seconds": timeoutProp(Budget.getEmails)
                    ]
                ),
                annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
            ),
            category: cat,
            handler: listMessages
        )

        registry.register(
            MCPTool(
                name: "mail_get_email",
                description: "Get full email by message ID, including the list of attachments (name, part_path, size, mime_type, mime_type_source, listed_by_mail). The attachments list is read out of the message's own source and is the SAME list mail_save_attachment selects from, in the same order: index N there is entry N here, and every name here works as attachment_name. name is the filename the message declares; when Mail.app displays a different one for the same part — it mangles a non-ASCII filename, strips a \"/\", and invents \"Mail Attachment\" for a part that has none — that appears beside it as mail_name, which is a label rather than a handle. part_path is the part's position in the message (\"2\", \"1.2\") and is the exact handle mail_save_attachment takes. mime_type is the Content-Type the message itself declares, so it agrees with mail_save_attachment; mime_type_source is \"declared\" for that, or \"filename\" when the source could not be read and the type had to be guessed from the extension. inline_parts lists parts the message displays inside its body (a logo, a pasted image) — they are deliberately not attachments and do not count towards has_attachments, and mail_save_attachment writes one only when asked for it by part_path. attachments_mail_lists_only holds anything Mail claims for the message that is not in its source, which has no bytes behind it and cannot be saved. The message is checked against its own source, and the result reports fidelity (as mail_get_source does): when Mail has NOT finished downloading it, body, attachments and has_attachments are OMITTED rather than reported empty — an empty body and an empty attachment list from a half-downloaded message are answers a caller acts on — and the omitted field lists what was left out. listed_by_mail says whether Mail's own attachment list has the part, matched to it by MIME part path rather than by filename; false is common and not a fault, because Mail's list can stay empty for good for a message first read while it was still arriving. source_check appears instead of fidelity when the source could not be read at all, in which case the body and attachments are Mail's unverified answer. structure reports what the MIME reader made of the source: parsed_complete is false when the message nests multipart parts deeper than macMCP descends (max_depth) or declares more parts than it reads (max_parts), and the attachment list is then short by whatever those parts contain rather than complete — a short list and a message with fewer attachments look identical without it. Searches all accounts when account omitted. Use mail_save_attachment to retrieve attachment contents",
                inputSchema: schema(
                    properties: [
                        "message_id": stringOrIntProp("Numeric message ID from mail_get_emails or mail_search, or an RFC Message-ID such as <abc@example.org> (use the RFC form for drafts, whose numeric id goes stale once the server syncs them)"),
                        "account": stringProp("Account name from results (optional, speeds up lookup)"),
                        "mailbox": stringProp("Mailbox to check first (default: INBOX); automatically falls back to searching all mailboxes. Matches a full path (Projects/Archive) or a leaf name"),
                        "timeout_seconds": timeoutProp(Budget.getEmail)
                    ],
                    required: ["message_id"]
                ),
                annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
            ),
            category: cat,
            handler: getEmail
        )

        registry.register(
            MCPTool(
                name: "mail_search",
                description: "Search emails by subject and sender, optionally recipients and body (case-insensitive). Scans every mailbox in every account by default, newest first. Returns matches plus scan-coverage metadata (total_matches, truncated, messages_scanned, scanned/skipped mailboxes). Mailbox names in the result are paths (Projects/Archive), which is what identifies a mailbox and what you can pass straight back as mailbox/target_mailbox. excluded_mailboxes names what a mailbox 'all' scan deliberately left out — the accounts' own Trash, Junk, Drafts and Outbox — which are out of scope rather than unread, so they do not make scan_complete false. scan_complete says whether every mailbox in scope was actually read; when it is false the counts are a floor rather than a total and note says what was missed. The columns a scan reads arrive in separate Apple Events, so a mailbox that changes between them would pair one message's id with another message's subject. When that is detected, every row being returned from that mailbox is re-read message by message by its own id and carries that message's own subject, sender and date; the mailbox is named in changed_mailboxes with rows_reverified and rows_dropped, and note says what that means for the count, which was taken from the columns. skipped_mailboxes names mailboxes that could not be read at all, each with the reason. If nothing in scope could be read the call is an error rather than an empty result, because total_matches 0 would be a claim that nothing matched. With search_body, body_search reports the second pass's own coverage separately (body_scan_complete, and body_scan_skipped_mailboxes / body_scan_failed_accounts / body_scan_changed_mailboxes / body_scan_note when they apply), because it is a second read of the same scope and can fall short where the first did not. That second pass is deliberately WIDER than body_scan_limit, because a message already among the results and a message that matched on its own subject or sender are not read again; when there were still fewer bodies to read than there was room for, body_scan_shortfall says how many and body_scan_shortfall_note says why",
                inputSchema: schema(
                    properties: [
                        "query": stringProp("Literal text matched case-insensitively as a substring of the subject or the sender (and of recipients or body when those options are on). No operators, wildcards, field prefixes or date filters: the whole string is one substring"),
                        "account": stringProp("Account name, or \"On My Mac\" for Mail's local mailboxes (searches every account and the local boxes if omitted)"),
                        "mailbox": stringProp("Mailbox to search (default: 'all' — every mailbox except the account's own junk/trash/drafts/outbox, which are named in excluded_mailboxes; a nested folder called Trash is ordinary mail and is searched). A mailbox is named by its path: Mail reports leaf names for a flattened tree, so one account can hold two mailboxes called Archive and two called Trash. A bare name means the mailbox at the root of the account (Archive is the account's own Archive, never Projects/Archive); a nested one is named by its full path with / separators (Projects/Archive). A leaf name that only one mailbox in the account carries also works. mail_list_mailboxes lists these paths, and every mailbox reported back to you is one"),
                        "limit": intProp("Maximum number of results, newest first (default: 10)"),
                        "search_recipients": boolProp("Also match To/CC recipient names and addresses (adds roughly 1s per 1000 messages scanned)"),
                        "search_body": boolProp("Also match body text. Mail can only supply bodies one at a time (~1.2s each), so this is a capped second pass over the newest messages in scope — it does NOT search every body. Coverage is reported in the body_search field of the result"),
                        "body_scan_limit": intProp("How many bodies the search_body pass may read (default: 25, max: 200). Expect ~1.2s per body"),
                        "timeout_seconds": timeoutProp(Budget.search)
                    ],
                    required: ["query"]
                ),
                annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
            ),
            category: cat,
            handler: searchEmails
        )

        // **The send/draft split is the feature, so it is stated at both
        // ends.** `mail_send` delivers to an arbitrary recipient: open world.
        // `mail_create_draft` below composes the identical message, with the
        // identical attachments, and leaves it in the sending account's own
        // Drafts for a human to read and send -- it is not open world, and the
        // two tools differing on this one hint is what lets an operator grant
        // "may draft, may not send" without maintaining a tool-name denylist.
        registry.register(
            MCPTool(
                name: "mail_send",
                description: "Send an email via Mail.app, optionally as HTML and with file attachments. The result reports rendered_chars: the length of the body Mail composed with all whitespace removed, so an 18-character body of \"just one line here\" reports 15. It exists to catch a body Mail rendered as empty, not to match the length of what was sent. Note: Mail rewrites the body of anything composed through its scripting interface — the delivered message carries the text inside <blockquote type=\"cite\">, so its text/plain alternative arrives with \"> \" on every line. This is Mail's own behaviour (a message typed by hand in Mail is unaffected, and plain AppleScript produces the same result), not something this tool can turn off. Use mail_create_draft, whose result reports body_check from the saved message, if you need to see what Mail actually produced. The result also reports from and account (the identity Mail actually sent as, read off the message) and autosaved_draft: Mail autosaves whatever it is composing, and this says whether that copy was found in Drafts and removed",
                inputSchema: composeSchema(action: "send from", budget: Budget.send),
                annotations: MCPAnnotations(readOnlyHint: false, openWorldHint: true)
            ),
            category: cat,
            handler: sendEmail
        )

        // Not open world, and deliberately so: a draft is written into the
        // Drafts mailbox of an account this Mac already holds, it is delivered
        // to nobody, and deleting it undoes the call entirely. What syncs it
        // upward is Mail doing what it does with that mailbox anyway. See the
        // note on `register` for why account replication is not counted here.
        registry.register(
            MCPTool(
                name: "mail_create_draft",
                description: "Create an email draft in Mail.app's Drafts folder, optionally as HTML and with file attachments. Does NOT send the email. Returns the saved draft's numeric and RFC message IDs so it can be read back with mail_get_email. rendered_chars is the length of the body Mail composed with all whitespace removed (an 18-character body of \"just one line here\" reports 15), and exists to catch a body Mail rendered as empty rather than to match the length of what was asked for. Mail rewrites the body of anything composed through its scripting interface: every scripted draft measured on Mail 16 came back with an EMPTY text/plain part, the body surviving only as HTML, so a plain-text-preferring client shows the draft as blank. That is reported as body_check, whose plain_text_matches_body is null and measured false unless you pass verify_body — the default does not re-download the draft to be told a constant, and says null rather than false because a hardcoded claim would go wrong the day Mail stops rewriting. verify_body: true fetches the saved draft back and compares its text/plain part with the body that was asked for. The result also reports from and account (the identity Mail composed as, read off the message) and autosaved_draft: Mail autosaves whatever it is composing, and this says whether that extra copy was found in Drafts. The draft you asked for is never counted as one of those, even when a compose slow enough for Mail's autosave timer to fire means the save landed on Mail's own copy and the draft carries its X-Apple-Auto-Saved header — that case is reported as saved_over_autosave. The draft is written into the sending account's own Drafts mailbox and takes no mailbox argument, so a client whose resource scope carries mail_mailboxes must have Drafts among them; without it the call is refused with nothing composed, the same refusal mail_move gives for a move into Drafts",
                inputSchema: composeSchema(
                    action: "save the draft in",
                    budget: Budget.createDraft,
                    extra: ["verify_body": boolProp("Fetch the saved draft back from the server and compare its text/plain part with the body that was asked for, reported as body_check (default: false). Mail rewrites a scripted body and the answer has been the same on every draft measured, so this is off by default: it costs a full download of the draft to confirm something already known. Turn it on to confirm it for this draft, or to find out that a Mail release has changed")]
                ),
                annotations: MCPAnnotations(readOnlyHint: false, openWorldHint: false)
            ),
            category: cat,
            handler: createDraft
        )

        registry.register(
            MCPTool(
                name: "mail_save_attachment",
                description: "Save attachments from a received message to disk. Writes the files directly (Mail's own save is blocked by its sandbox). Selects out of exactly the list mail_get_email reports in attachments — same membership, same order, same names — so index is an index into that list and attachment_name is one of its name values. Saves every attachment in it when none of part_path, attachment_name or index is given. Inline parts (a logo, a pasted image the message displays in its body) are never in that list and are never saved by default; mail_get_email reports them separately under inline_parts, and part_path — the part's position in the message, e.g. \"2\" or \"1.2\" — is the exact handle that reaches one, or any other single part. Each saved entry reports part_path too. The result reports fidelity for the message source the attachments were cut out of: Mail normalises CRLF to LF and turns any NUL into 0x80 before macMCP sees the bytes, so a part carried as 8bit or binary can reach disk altered in those two ways. A part carried as base64 or quoted-printable is unaffected. Refuses rather than writing a truncated file when Mail has not finished downloading the message, including when a multipart message stops before the \"--boundary--\" line that closes it (fidelity.complete_basis \"unterminated\"), which catches a fragment that the byte count alone cannot — Mail's size is quoted in units it does not name, and the slack in reading it as wire bytes is worth ~1.3% of a large message. A message under the size Mail reports is still saved from when it is a multipart that ends with that line and has content in every part (complete_basis \"terminated\"), because some servers overstate the size. Note that fidelity.message_size is null when Mail would not report the size, and completeness could then not be checked. The result also reports structure: parsed_complete is false when the message nests multipart parts deeper than macMCP descends (max_depth) or declares more parts than it reads (max_parts), in which case an attachment inside those parts is not in saved and not counted in attachments_in_message",
                inputSchema: schema(
                    properties: [
                        "message_id": stringOrIntProp("Numeric message ID from mail_get_emails or mail_search, or an RFC Message-ID"),
                        "destination": stringProp("Absolute POSIX path: a directory to save into (created if missing), or a full file path when saving a single attachment"),
                        "attachment_name": stringProp("Name of the attachment to save, as reported by mail_get_email in attachments[].name — the name the message itself declares (exact match preferred, substring accepted). Not mail_name, which is what Mail.app displays for the same part and can differ from what the message says"),
                        "index": intProp("Zero-based index into mail_get_email's attachments list, as an alternative to attachment_name. Never selects an inline part"),
                        "part_path": stringProp("Exact position of one part in the message (\"2\", \"1.2\"), as reported by mail_get_email in attachments[].part_path and inline_parts[].part_path. The one selector that reaches an inline part, and unambiguous where a name is not"),
                        "account": stringProp("Account name (optional, speeds up lookup)"),
                        "mailbox": stringProp("Mailbox to check first (default: INBOX); automatically falls back to searching all mailboxes. Matches a full path (Projects/Archive) or a leaf name"),
                        "overwrite": boolProp("Overwrite an existing file instead of saving alongside it as \"name (2).ext\" (default: false)"),
                        "timeout_seconds": timeoutProp(Budget.saveAttachment)
                    ],
                    required: ["message_id", "destination"]
                ),
                annotations: MCPAnnotations(readOnlyHint: false, openWorldHint: false)
            ),
            category: cat,
            handler: saveAttachment
        )

        registry.register(
            MCPTool(
                name: "mail_get_source",
                description: "Get a message's raw RFC 822 source. Returns the first max_bytes by default, or writes the whole thing to save_to. An inline result reports source_encoding (utf-8, or iso-8859-1 for a source that is not valid UTF-8) and bytes_returned, which counts the bytes actually returned in that encoding — a truncation is moved back to a character boundary rather than cutting one in half. NOT byte-identical to the message on the server, so every result reports fidelity, measured over the WHOLE source (bytes_measured) rather than over the slice returned: line_endings is lf for every real message because Mail hands a source over with LF where the wire form has CRLF; ambiguous_nul_bytes counts bytes that are 0x80 where a NUL could have been lost, since Mail turns a NUL into 0x80 before macMCP sees it (a 0x80 inside a valid UTF-8 character is not counted, and base64 or quoted-printable parts are unaffected); complete says whether Mail had finished downloading the message — the fetch waits for it and reports a fragment as one rather than passing it off as the message — and complete_basis says what that rests on: \"bytes\" when the bytes reach message_size on their own, \"wire\" when they only reach it once each LF is counted as the CRLF it stood for (right for a server-side message, but a local draft is sized in LF units, so the note then says how many bytes would still be missing under that reading), \"wire+terminated\" when that reading is confirmed by the message being a multipart that ends with the \"--boundary--\" line closing it — which no fragment carries, whatever its bytes add up to — \"unterminated\" for a multipart on the wire reading that does NOT end where it says it ends, which is NOT complete, \"terminated\" when the bytes do not reach message_size but the message is a multipart that ends with its closing line and has content in every part, so the size is taken to be overstated, \"short\" for a fragment, \"unchecked\" when Mail would not report a size, \"none\" for no bytes at all. message_size is Mail's own size, or null when Mail would not report it, in which case complete means \"nothing contradicts it\" rather than a verified match. Errors rather than returning an empty string when Mail has none of the message yet. Use mail_save_attachment instead when the goal is just to extract attachments",
                inputSchema: schema(
                    properties: [
                        "message_id": stringOrIntProp("Numeric message ID from mail_get_emails or mail_search, or an RFC Message-ID"),
                        "account": stringProp("Account name (optional, speeds up lookup)"),
                        "mailbox": stringProp("Mailbox to check first (default: INBOX); automatically falls back to searching all mailboxes. Matches a full path (Projects/Archive) or a leaf name"),
                        "save_to": stringProp("Absolute POSIX path to write the full source to. Prefer this for large messages. Confined to the file_dirs of the calling client's resource scope; a client whose scope carries no file_dirs may still read a message's source inline, but an out-of-scope save_to (including no file_dirs at all) is refused before anything is fetched -- omit save_to to read inline instead"),
                        "max_bytes": intProp("How much source to return inline when save_to is omitted (default: 100000, max: 2000000). The cut is moved back to the nearest character boundary, so bytes_returned can be up to 3 less than this"),
                        "timeout_seconds": timeoutProp(Budget.getSource)
                    ],
                    required: ["message_id"]
                ),
                // false, not true: save_to writes a file, and readOnlyHint is a
                // mode gate ("did this call mutate anything"), which is a
                // different axis from context-scope's write_dirs ("mutate
                // WHERE"). A write_dirs restriction (once enforced) bounds the
                // destination directory; it says nothing about whether the
                // operation itself counts as a write for a client that holds
                // only `read` access. Leaving this `true` would let a
                // read-only access profile call save_to before write_dirs
                // enforcement exists to refuse it -- ADR-011 finding 9 names
                // this `true` as wrong for exactly that reason.
                annotations: MCPAnnotations(readOnlyHint: false, openWorldHint: false)
            ),
            category: cat,
            handler: getSource
        )

        registry.register(
            MCPTool(
                name: "mail_move",
                description: "Move an email to a different mailbox of the same account. Searches all accounts when account omitted, and the destination is resolved inside whichever account the message was found in — pass target_account to move it to a different account instead. Returns where the message landed and whether that was confirmed by reading it back",
                inputSchema: schema(
                    properties: [
                        "message_id": stringOrIntProp("Message ID from mail_get_emails or mail_search results"),
                        "source_mailbox": stringProp("Source mailbox to check first (default: INBOX); automatically falls back to searching all mailboxes. Matches a full path (Projects/Archive) or a leaf name"),
                        "target_mailbox": stringProp("Destination mailbox, resolved within the message's own account. A mailbox is named by its path: Mail reports leaf names for a flattened tree, so one account can hold two mailboxes called Archive and two called Trash. A bare name means the mailbox at the root of the account (Archive is the account's own Archive, never Projects/Archive); a nested one is named by its full path with / separators (Projects/Archive). A leaf name that only one mailbox in the account carries also works. mail_list_mailboxes lists these paths, and every mailbox reported back to you is one. If two mailboxes in the account carry the name and neither is at the root, the move is refused and both paths are named rather than one being guessed at"),
                        "account": stringProp("Account name to search for the message (optional, speeds up lookup)"),
                        "timeout_seconds": timeoutProp(Budget.move, mutating: true),
                        "target_account": stringProp("Account to move the message INTO. Omit to keep it in its own account — which is almost always what you want, since every account has an Archive, Sent, Trash and Drafts. Setting this to another account uploads the message to that account and removes it from this one. That upload is a re-send of Mail's own copy, not a server-side move, so the bytes change: headers, content and RFC Message-Id survive, but the numeric message_id does not, line endings arrive as LF, and any NUL byte is lost — the same caveats mail_get_source reports as fidelity. Mail does fetch a message it holds only partially before uploading it, so nothing is truncated")
                    ],
                    required: ["message_id", "target_mailbox"]
                ),
                annotations: MCPAnnotations(readOnlyHint: false, openWorldHint: false)
            ),
            category: cat,
            handler: moveEmail
        )

        registry.register(
            MCPTool(
                name: "mail_move_to_junk",
                description: "Move an email to its own account's Junk mailbox. This is a narrower capability than mail_move on purpose: it takes no target_mailbox and cannot move a message anywhere else, cannot cross an account boundary, and does NOT require Junk to be in a client's mail_mailboxes scope (that field is read+write, and requiring the destination in it would hand a read-only triage profile write access to every other mailbox the field also names). A profile can therefore be granted \"may read INBOX, may triage-move suspicious mail to Junk\" without ever being able to move mail anywhere else, draft, or send -- the intended shape for an agent evaluating untrusted mail, where the mail body itself may contain injected instructions. Refuses, naming the account, if it has no mailbox named Junk at all -- it never falls back to Trash, since recoverability from Junk is the reason this tool exists rather than mail_move. On success this is recorded in the local scan cache (verdict: junk) so a later mail_get_emails call with unreviewed_only can skip it; see mail_mark_reviewed for recording the other verdict",
                inputSchema: schema(
                    properties: [
                        "message_id": stringOrIntProp("Message ID from mail_get_emails or mail_search results"),
                        "mailbox": stringProp("Mailbox to check first (default: INBOX); automatically falls back to searching all mailboxes. Matches a full path (Projects/Archive) or a leaf name"),
                        "account": stringProp("Account name to search for the message (optional, speeds up lookup)"),
                        "timeout_seconds": timeoutProp(Budget.moveToJunk, mutating: true)
                    ],
                    required: ["message_id"]
                ),
                annotations: MCPAnnotations(readOnlyHint: false, openWorldHint: false)
            ),
            category: cat,
            handler: moveToJunk
        )

        registry.register(
            MCPTool(
                name: "mail_mark_reviewed",
                description: "Record a triage verdict for a message in macMCP's own local scan cache, without touching Mail.app at all -- no flag, colour or property on the message changes. This is the read-only half of the batch-triage pattern: mail_move_to_junk already records \"junk\" for a message it moves, so call this for the messages you looked at and decided were NOT junk, so a later mail_get_emails with unreviewed_only does not hand them back to you again. The cache is keyed on the account and the message's RFC Message-ID (never the numeric id, which does not survive a move) and is scoped to the calling client -- a different client's triage progress is never visible here and this call never affects what mail_move_to_junk or any other tool does. See mail_clear_scan_cache to remove entries",
                inputSchema: schema(
                    properties: [
                        "message_id": stringOrIntProp("Message ID from mail_get_emails or mail_search results"),
                        "verdict": stringProp("Free-form label for what was decided, e.g. \"not_junk\". Stored and returned verbatim; mail_get_emails' unreviewed_only only cares whether a verdict was recorded at all, not which one"),
                        "note": stringProp("Optional free-form note, e.g. why -- stored alongside the verdict"),
                        "mailbox": stringProp("Mailbox to check first (default: INBOX); automatically falls back to searching all mailboxes. Matches a full path (Projects/Archive) or a leaf name"),
                        "account": stringProp("Account name to search for the message (optional, speeds up lookup)"),
                        "timeout_seconds": timeoutProp(Budget.markRead)
                    ],
                    required: ["message_id", "verdict"]
                ),
                // true: nothing in Mail.app changes, only macMCP's own local
                // cache file. A profile confined to read access can call this
                // freely -- it is bookkeeping about calls that profile already
                // made, not a new capability over Mail.
                annotations: MCPAnnotations(readOnlyHint: true, openWorldHint: false)
            ),
            category: cat,
            handler: markReviewed
        )

        registry.register(
            MCPTool(
                name: "mail_clear_scan_cache",
                description: "Delete entries from macMCP's local scan cache (see mail_mark_reviewed and mail_move_to_junk). Only ever affects the calling client's own cache entries. At least one of message_id, account or older_than_days is required, or pass all: true to clear every entry this client has recorded -- an empty call with none of these is refused rather than silently clearing everything. Returns the number of entries removed",
                inputSchema: schema(
                    properties: [
                        "message_id": stringOrIntProp("Clear the cache entry for one message's RFC Message-ID (as returned by mail_move_to_junk, mail_mark_reviewed, mail_get_emails or mail_search)"),
                        "account": stringProp("Clear every entry for this account"),
                        "older_than_days": intProp("Clear every entry recorded more than this many days ago"),
                        "all": boolProp("Clear every entry this client has recorded. Required to be explicitly true when no other filter is given"),
                        "timeout_seconds": timeoutProp(Budget.scanCache)
                    ]
                ),
                annotations: MCPAnnotations(readOnlyHint: false, openWorldHint: false)
            ),
            category: cat,
            handler: clearScanCache
        )

        registry.register(
            MCPTool(
                name: "mail_mark_read",
                description: "Mark an email as read or unread. Searches all accounts when account omitted. The result is read back off the message rather than restated from the request: it names the message (numeric and RFC ids), the account and mailbox it was found in, and the read state Mail reports afterwards. If Mail does not agree the flag was set, that is an error rather than a success sentence",
                inputSchema: schema(
                    properties: [
                        "message_id": stringOrIntProp("Message ID from mail_get_emails or mail_search results"),
                        "read": boolProp("true to mark as read, false to mark as unread"),
                        "account": stringProp("Account name"),
                        "mailbox": stringProp("Mailbox to check first (default: INBOX); automatically falls back to searching all mailboxes. Matches a full path (Projects/Archive) or a leaf name"),
                        "timeout_seconds": timeoutProp(Budget.markRead, mutating: true)
                    ],
                    required: ["message_id", "read"]
                ),
                annotations: MCPAnnotations(readOnlyHint: false, openWorldHint: false)
            ),
            category: cat,
            handler: markRead
        )
    }
}
