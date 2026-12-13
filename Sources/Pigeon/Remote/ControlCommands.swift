import Foundation

/// The `pigeon` CLI's commands (see RemoteControl). Output is plain text
/// written for whoever runs the CLI — often an LLM agent — so every
/// response says what happened and what to run next; `--json` gives the
/// same data structured.
@MainActor
enum ControlCommands {
    struct Response {
        var status: Int
        var body: String

        static func ok(_ body: String) -> Response { Response(status: 200, body: body) }
        static func fail(_ status: Int, _ message: String) -> Response {
            Response(status: status, body: "pigeon: " + message + "\n")
        }
    }

    /// Parsed command line: positional words plus --flags.
    struct Invocation {
        var words: [String] = []
        var flags: [String: String] = [:]
        var json: Bool { flags["json"] != nil }

        func int(_ name: String, default value: Int, range: ClosedRange<Int>) -> Int? {
            guard let raw = flags[name] else { return value }
            guard let number = Int(raw) else { return nil }
            return min(max(number, range.lowerBound), range.upperBound)
        }
    }

    /// Flags that take a value, and switches. Anything else starting with
    /// -- is an error, not silently ignored.
    private static let valueFlags: Set<String> = ["since", "wait", "last", "lines"]
    private static let switchFlags: Set<String> = ["json", "all", "help"]

    /// Commands that end in free text, and the word (counting the command
    /// as word 0) where it starts: `send <session> <message…>`, `deny <id>
    /// [reason…]`, `answer <id> <answer…>`. From there on every argument
    /// is text, taken as given — a message mentioning `--force` must reach
    /// the agent unchanged.
    private static let freeTextStart: [String: Int] = ["send": 2, "deny": 2, "answer": 2]

    struct ParseError: Error {
        var message: String
    }

    /// "--" ends flag parsing anywhere (so a session id or message may
    /// start with "--").
    static func parse(_ argv: [String]) throws(ParseError) -> Invocation {
        var invocation = Invocation()
        var index = 0
        var flagsDone = false
        while index < argv.count {
            let arg = argv[index]
            index += 1
            if let command = invocation.words.first?.lowercased(),
               let start = freeTextStart[command], invocation.words.count >= start {
                var text = argv[(index - 1)...]
                if !flagsDone, text.first == "--" { text = text.dropFirst() }
                invocation.words.append(contentsOf: text)
                break
            }
            if !flagsDone, arg == "--" {
                flagsDone = true
                continue
            }
            guard !flagsDone, arg.hasPrefix("--"), arg.count > 2 else {
                invocation.words.append(arg)
                continue
            }
            let body = String(arg.dropFirst(2))
            let name: String
            let value: String?
            if let eq = body.firstIndex(of: "=") {
                name = String(body[..<eq])
                value = String(body[body.index(after: eq)...])
            } else {
                name = body
                value = nil
            }
            if valueFlags.contains(name) {
                if let value {
                    invocation.flags[name] = value
                } else if index < argv.count {
                    invocation.flags[name] = argv[index]
                    index += 1
                } else {
                    throw ParseError(message: "--\(name) needs a value")
                }
            } else if switchFlags.contains(name), value == nil {
                invocation.flags[name] = ""
            } else {
                throw ParseError(message: "unknown option '\(arg)'. Run `pigeon help`; "
                    + "put `--` before text that starts with --.")
            }
        }
        return invocation
    }

    static func run(argv: [String], cwd: String?, caller: ProcessAncestry.Origin) async -> Response {
        var invocation: Invocation
        do {
            invocation = try parse(argv)
        } catch {
            return .fail(400, error.message)
        }
        guard !invocation.words.isEmpty else { return .ok(ControlText.help) }
        let command = invocation.words.removeFirst().lowercased()
        let context = ControlContext(
            invocation: invocation, cwd: cwd, caller: caller)

        switch command {
        case "help", "-h", "--help":
            return .ok(ControlText.help)
        case "sessions", "ls", "list", "status":
            return await context.sessions()
        case "show":
            return context.show()
        case "screen":
            return context.screen()
        case "send":
            return await context.send()
        case "interrupt", "stop":
            return context.interrupt()
        case "key":
            return context.key()
        case "approvals":
            return context.approvals()
        case "approve":
            return context.decide(allow: true)
        case "deny":
            return context.decide(allow: false)
        case "answer":
            return context.answer()
        case "events":
            return await context.events()
        case "new":
            return context.newSession()
        default:
            return .fail(400, "unknown command '\(command)'. Run `pigeon help`.")
        }
    }
}

/// One command invocation's view of the app.
@MainActor
struct ControlContext {
    typealias Response = ControlCommands.Response

    let invocation: ControlCommands.Invocation
    let cwd: String?
    let caller: ProcessAncestry.Origin

    private var store: AgentSessions { .shared }
    private var broker: PermissionBroker { .shared }

    // MARK: Read-only

    func sessions() async -> Response {
        let tabs = TabManager.all.flatMap(\.tabs)
        let agentTabs = tabs.filter { isAgentSession($0) }
        let otherTabs = tabs.filter { !isAgentSession($0) }
        if invocation.json {
            var object: [String: Any] = [
                "sessions": agentTabs.map { ControlText.sessionJSON($0) },
                "cursor": store.lastSeq,
            ]
            if invocation.flags["all"] != nil {
                object["other_tabs"] = otherTabs.map { ControlText.tabJSON($0) }
            }
            return .ok(ControlText.json(object))
        }
        var out = ""
        if agentTabs.isEmpty {
            out += "No coding-agent sessions are running in Pigeon.\n"
            out += "Start one with `pigeon new <directory> claude|codex|pi`.\n"
        } else {
            out += agentTabs.count == 1
                ? "1 agent session:\n" : "\(agentTabs.count) agent sessions:\n"
            for tab in agentTabs { out += "\n" + ControlText.sessionSummary(tab) }
        }
        if invocation.flags["all"] != nil {
            if !otherTabs.isEmpty {
                out += "\nOther tabs (no agent session):\n"
                for tab in otherTabs { out += ControlText.tabLine(tab) + "\n" }
            }
        } else if !otherTabs.isEmpty {
            out += "\n\(otherTabs.count) other tab(s) without an agent (`pigeon sessions --all`).\n"
        }
        // Reads the agents' config files: off the main thread, which runs
        // the terminals.
        let missingHooks = await Task.detached {
            ActivityHooks.Source.allCases.filter { !ActivityHooks.isInstalled($0) }
        }.value
        if !missingHooks.isEmpty {
            out += "\nNot tracked (Pigeon hooks not installed): "
                + missingHooks.map(\.displayName).joined(separator: ", ")
                + ". Install in Pigeon → Settings → Agent → Coding Agents.\n"
        }
        out += "\nEvent cursor: \(store.lastSeq)  (`pigeon events --since \(store.lastSeq) --wait 60`)\n"
        return .ok(out)
    }

    func show() -> Response {
        guard let tab = resolveTab() else { return tabError() }
        guard let last = invocation.int("last", default: 3, range: 1...AgentSessions.maxExchanges)
        else { return .fail(400, "--last needs a number") }
        let surfaceID = tab.surfaceView.agentSurfaceID
        let record = store.sessions[surfaceID]
        let exchanges = Array((record?.exchanges ?? []).suffix(last))
        if invocation.json {
            var object = ControlText.sessionJSON(tab)
            object["exchanges"] = exchanges.map(ControlText.exchangeJSON)
            return .ok(ControlText.json(object))
        }
        var out = ControlText.header(tab) + "\n"
        if let attention = record?.attention {
            out += "Waiting for the user: \(attention)\n"
            out += "(see `pigeon screen \(ControlText.shortID(tab))`, answer with `pigeon key`)\n"
        }
        for request in broker.requests(for: surfaceID) {
            out += ControlText.approvalBlock(request)
        }
        if record == nil {
            out += "\nNo coding agent has reported from this tab. `pigeon screen \(ControlText.shortID(tab))` shows the terminal.\n"
        } else if exchanges.isEmpty {
            out += "\nNo messages recorded yet (Pigeon records messages sent since it started).\n"
        } else {
            for exchange in exchanges {
                out += ControlText.exchangeText(exchange, agent: ControlText.agentName(record?.source))
            }
        }
        return .ok(out)
    }

    func screen() -> Response {
        guard let tab = resolveTab() else { return tabError() }
        guard let count = invocation.int("lines", default: 60, range: 1...500)
        else { return .fail(400, "--lines needs a number") }
        let text = tab.surfaceView.screenTail(lines: count)
        if invocation.json {
            return .ok(ControlText.json(["id": ControlText.shortID(tab), "text": text]))
        }
        return .ok(ControlText.header(tab) + "\n--- last \(count) lines ---\n" + text + "\n")
    }

    func approvals() -> Response {
        let pending = broker.pending
        if invocation.json {
            return .ok(ControlText.json(["approvals": pending.map(ControlText.approvalJSON)]))
        }
        guard !pending.isEmpty else { return .ok("No pending approvals.\n") }
        var out = ""
        for request in pending { out += ControlText.approvalBlock(request) }
        return .ok(out)
    }

    func events() async -> Response {
        let since: Int
        let status: AgentSessions.CursorStatus
        if let raw = invocation.flags["since"] {
            guard let value = Int(raw) else { return .fail(400, "--since needs a number") }
            since = value
            status = store.cursorStatus(value)
        } else {
            // No cursor yet: the recent backlog.
            since = max(store.runStart, store.lastSeq - 20)
            status = .current
        }
        // Waiting is the default with a cursor; without one, only when
        // asked (`events --wait 30`): the backlog comes back at once if
        // there is any, otherwise it waits like a cursor would.
        let defaultWait = invocation.flags["since"] == nil ? 0 : 30
        guard let wait = invocation.int("wait", default: defaultWait, range: 0...600)
        else { return .fail(400, "--wait needs a number of seconds") }

        // A stale cursor is answered right away: the note matters more
        // than waiting for something new.
        let events = await store.waitForEvents(
            after: since, timeout: status == .current ? TimeInterval(wait) : 0)
        let cursor = events.last?.seq ?? (status == .current ? since : store.lastSeq)
        let note = Self.cursorNote(status)
        if invocation.json {
            var object: [String: Any] = [
                "events": events.map(ControlText.eventJSON),
                "cursor": cursor,
            ]
            if let note { object["note"] = note }
            if case .dropped(let count) = status { object["dropped"] = count }
            return .ok(ControlText.json(object))
        }
        var out = note.map { "Note: \($0)\n" } ?? ""
        out += events.isEmpty
            ? "No new events\(wait > 0 && status == .current ? " in \(wait)s" : "").\n"
            : events.map(ControlText.eventLine).joined(separator: "\n") + "\n"
        out += "cursor: \(cursor)  (next: `pigeon events --since \(cursor) --wait 60`)\n"
        return .ok(out)
    }

    private static func cursorNote(_ status: AgentSessions.CursorStatus) -> String? {
        switch status {
        case .current:
            return nil
        case .restarted:
            return "Pigeon restarted after this cursor was issued; events from before "
                + "the restart are gone. Showing everything since. "
                + "Run `pigeon sessions` for the current state."
        case .unknown:
            return "This cursor wasn't issued by the running Pigeon; showing everything "
                + "it has. Run `pigeon sessions` for the current state."
        case .dropped(let count):
            return "\(count) event\(count == 1 ? "" : "s") after this cursor were dropped "
                + "(Pigeon keeps the last \(AgentSessions.maxEvents)). "
                + "Run `pigeon sessions` for the current state."
        }
    }

    // MARK: Actions

    /// C0 (except newline and tab), DEL and C1 controls.
    private static func isDisallowedControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0A, 0x09: return false
        case 0x00..<0x20, 0x7F...0x9F: return true
        default: return false
        }
    }

    func send() async -> Response {
        if let refusal = refuseInsidePigeon() { return refusal }
        guard invocation.words.count >= 2 else {
            return .fail(400, "usage: pigeon send <session> <message>")
        }
        let message = invocation.words.dropFirst().joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return .fail(400, "the message is empty") }
        // The text goes in as a bracketed paste: a control character
        // has no business in a message, and ESC could end the paste early
        // and turn the rest into keystrokes.
        if let control = message.unicodeScalars.first(where: Self.isDisallowedControl) {
            return .fail(400, "the message contains a control character "
                + "(U+\(String(format: "%04X", control.value))); send plain text")
        }
        guard message.count <= 20_000 else { return .fail(400, "the message is too long (20000 characters max)") }
        guard let tab = resolveTab() else { return tabError() }
        if let problem = typingProblem(tab) { return problem }

        let surfaceID = tab.surfaceView.agentSurfaceID
        if let request = broker.requests(for: surfaceID).first {
            return .fail(409, "\(ControlText.shortID(tab)) is waiting for \(ControlText.waitingFor(request)) — "
                + "answer it first (\(ControlText.actionHint(request))).")
        }
        if let attention = store.sessions[surfaceID]?.attention {
            return .fail(409, "\(ControlText.shortID(tab)) is waiting on a prompt (\(attention)); typed text "
                + "would go into it. Look with `pigeon screen \(ControlText.shortID(tab))` and answer with `pigeon key`.")
        }
        let wasBusy = tab.isBusy
        tab.surfaceView.sendText(message)
        // Let the TUI finish handling the paste before Enter arrives.
        try? await Task.sleep(nanoseconds: 150_000_000)
        guard typingProblem(tab) == nil else {
            return .fail(409, "the agent left the foreground while sending; Enter was not pressed")
        }
        ControlKeys.press("enter", on: tab.surfaceView)

        let id = ControlText.shortID(tab)
        let cursor = store.lastSeq
        if invocation.json {
            return .ok(ControlText.json(["ok": true, "id": id, "was_busy": wasBusy, "cursor": cursor]))
        }
        let state = wasBusy
            ? "It was busy, so the agent queues the message until its current turn ends."
            : "It is working on it now."
        return .ok("Sent to \(id). \(state)\n"
            + "Wait for the reply: `pigeon events --since \(cursor) --wait 60`, then `pigeon show \(id)`.\n")
    }

    func interrupt() -> Response {
        if let refusal = refuseInsidePigeon() { return refusal }
        guard let tab = resolveTab() else { return tabError() }
        if let problem = typingProblem(tab) { return problem }
        ControlKeys.press("escape", on: tab.surfaceView)
        var out = "Pressed Esc in \(ControlText.shortID(tab)) (interrupts the current turn).\n"
        if store.sessions[tab.surfaceView.agentSurfaceID]?.source
            == ActivityHooks.Source.claudeCode.rawValue {
            // Claude Code fires no hook for a user interrupt.
            out += "Claude Code doesn't report interrupts, so it may keep showing as working "
                + "until its next message; check with `pigeon screen \(ControlText.shortID(tab))`.\n"
        }
        return .ok(out)
    }

    func key() -> Response {
        if let refusal = refuseInsidePigeon() { return refusal }
        guard invocation.words.count == 2 else {
            return .fail(400, "usage: pigeon key <session> <\(ControlKeys.names)>")
        }
        guard let tab = resolveTab() else { return tabError() }
        if let problem = typingProblem(tab), !launchedAgentInFront(tab) { return problem }
        let name = invocation.words[1].lowercased()
        guard ControlKeys.press(name, on: tab.surfaceView) else {
            return .fail(400, "unknown key '\(name)'; use one of: \(ControlKeys.names)")
        }
        return .ok("Pressed \(name) in \(ControlText.shortID(tab)).\n")
    }

    func decide(allow: Bool) -> Response {
        if let refusal = refuseInsidePigeon() { return refusal }
        guard let id = invocation.words.first?.lowercased() else {
            return .fail(400, "usage: pigeon \(allow ? "approve <id>" : "deny <id> [reason]")")
        }
        guard let request = broker.request(id: id) else {
            return .fail(404, "no pending approval '\(id)' (already answered or withdrawn). See `pigeon approvals`.")
        }
        let reason = invocation.words.dropFirst().joined(separator: " ")
        let decision: PermissionBroker.Decision = allow
            ? .allow : .deny(reason: reason.isEmpty ? nil : reason)
        if let problem = request.problem(with: decision) { return .fail(400, problem) }
        guard broker.resolve(id: id, decision: decision, by: .remote) else {
            return .fail(404, "approval '\(id)' was answered meanwhile")
        }
        let verb: String
        switch (allow, request.kind) {
        case (true, .plan): verb = "Approved the plan"
        case (true, _): verb = "Allowed"
        case (false, .plan): verb = "Sent back the plan"
        case (false, .questions): verb = "Declined to answer"
        case (false, .tool): verb = "Denied"
        }
        return .ok("\(verb) \(id) (\(request.summaryLine)).\n")
    }

    /// `pigeon answer <id> <answer>…`: one argument per question, in order.
    func answer() -> Response {
        if let refusal = refuseInsidePigeon() { return refusal }
        guard let id = invocation.words.first?.lowercased() else {
            return .fail(400, "usage: pigeon answer <id> <answer> [<answer> …] (one per question)")
        }
        guard let request = broker.request(id: id) else {
            return .fail(404, "no pending question '\(id)' (already answered or withdrawn). See `pigeon approvals`.")
        }
        guard case .questions(let form) = request.kind else {
            return .fail(400, "\(id) isn't a question; use `pigeon approve` or `pigeon deny`")
        }
        let answers: [String: String]
        do {
            answers = try form.answers(fromArguments: Array(invocation.words.dropFirst()))
        } catch {
            return .fail(400, "\(error.message). The questions:\n" + form.text)
        }
        guard broker.resolve(id: id, decision: .answer(answers), by: .remote) else {
            return .fail(404, "question '\(id)' was answered meanwhile")
        }
        var out = "Answered \(id):\n"
        for question in form.questions {
            out += "  \(VisibleText.oneLine(question.text)) → \(VisibleText.oneLine(answers[question.text] ?? ""))\n"
        }
        return .ok(out)
    }

    func newSession() -> Response {
        if let refusal = refuseInsidePigeon() { return refusal }
        guard invocation.words.count == 2 else {
            return .fail(400, "usage: pigeon new <directory> <claude|codex|pi>")
        }
        let agent = invocation.words[1].lowercased()
        let commands = ["claude": ActivityHooks.Source.claudeCode,
                        "codex": .codex, "pi": .pi]
        guard let source = commands[agent] else {
            return .fail(400, "agent must be one of: claude, codex, pi")
        }
        let directory = resolvePath(invocation.words[0])
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return .fail(404, "no such directory: \(directory)") }
        guard let manager = TabManager.forKeyWindow else {
            return .fail(409, "no Pigeon window is open")
        }
        // Only the fixed agent name is typed; any first message goes
        // through `send` once the session reports in.
        guard let tab = manager.newTab(workingDirectory: directory, initialInput: agent + "\n")
        else { return .fail(500, "could not open a tab") }
        AgentSessions.shared.markLaunched(surfaceID: tab.surfaceView.agentSurfaceID)
        let id = ControlText.shortID(tab)
        var out = "Opened \(id) in \(ControlText.displayPath(directory)) and started `\(agent)`.\n"
        if ActivityHooks.isInstalled(source) {
            out += "It appears in `pigeon sessions` once \(source.displayName) is up; "
                + "then `pigeon send \(id) <message>`. If it doesn't, it may be asking "
                + "something first (e.g. whether to trust the folder): check "
                + "`pigeon screen \(id)` and answer with `pigeon key \(id) <key>`.\n"
        } else {
            out += "Note: Pigeon's \(source.displayName) hooks are not installed, so this session "
                + "can't be tracked or messaged (Pigeon → Settings → Agent → Coding Agents).\n"
        }
        if invocation.json {
            return .ok(ControlText.json(["ok": true, "id": id, "cursor": store.lastSeq]))
        }
        return .ok(out)
    }

    // MARK: Guards

    /// Mutations are refused from inside this Pigeon's own terminals, so
    /// an agent can't approve its own tool requests (or drive its
    /// siblings) through the CLI. A process running as the user can
    /// always get around local checks — this keeps the ordinary path
    /// honest, it is not a sandbox.
    private func refuseInsidePigeon() -> Response? {
        switch caller {
        case .outside:
            return nil
        case .insidePigeon:
            return .fail(403, "refused: this command was run from inside a Pigeon terminal. "
                + "Approving or driving agents is only allowed from outside Pigeon.")
        case .unknown:
            // Fail closed: a caller that exits right after connecting
            // would otherwise break the chain and pass as "outside".
            return .fail(403, "refused: could not verify that this command came from outside Pigeon "
                + "(a process in the calling chain had already exited). Run it again from a live shell.")
        }
    }

    /// Typing is only safe while the agent that reported in is the pty's
    /// foreground process group: after a crash or kill (no final hook)
    /// the shell is back in front and text would run as commands; with
    /// the agent in the background, text would go to whatever job is in
    /// front.
    private func typingProblem(_ tab: TerminalTab) -> Response? {
        let id = ControlText.shortID(tab)
        guard let record = store.sessions[tab.surfaceView.agentSurfaceID], record.active else {
            return .fail(409, "\(id) has no running coding agent; refusing to type into a shell.")
        }
        guard let agentGroup = record.agentProcessGroup,
              tab.surfaceView.foregroundProcessGroup == agentGroup
        else {
            return .fail(409, "the agent in \(id) isn't the program in the terminal's foreground "
                + "(it may have exited, or it runs in the background); "
                + "refusing to type into whatever is in front.")
        }
        return nil
    }

    /// A tab opened by `pigeon new` whose launched agent is up but hasn't
    /// reported in yet — typically it is asking whether to trust the
    /// folder, before any hook runs. Single key presses are allowed then
    /// (for AgentSessions.launchKeyWindow after the launch), as long as a
    /// program started from the shell (not the shell itself) is in the
    /// foreground.
    private func launchedAgentInFront(_ tab: TerminalTab) -> Bool {
        let surface = tab.surfaceView
        guard store.isAwaitingLaunchedAgent(surfaceID: surface.agentSurfaceID),
              store.sessions[surface.agentSurfaceID] == nil,
              let group = surface.foregroundProcessGroup
        else { return false }
        return ProcessAncestry.isShellJob(foregroundGroup: group, app: getpid())
    }

    private func isAgentSession(_ tab: TerminalTab) -> Bool {
        store.sessions[tab.surfaceView.agentSurfaceID]?.active == true
    }

    // MARK: Resolution

    /// The tab named by the first word: a prefix (4+ characters) of its id.
    private func resolveTab() -> TerminalTab? {
        guard case .found(let tab) = lookup() else { return nil }
        return tab
    }

    private enum Lookup {
        case found(TerminalTab)
        case missing
        case none(String)
        case ambiguous(String)
    }

    private func lookup() -> Lookup {
        guard let reference = invocation.words.first?.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]#"))
        else { return .missing }
        guard reference.count >= 4 else { return .none(reference) }
        let matches = TabManager.all.flatMap(\.tabs).filter {
            $0.id.uuidString.lowercased().hasPrefix(reference)
        }
        switch matches.count {
        case 1: return .found(matches[0])
        case 0: return .none(reference)
        default: return .ambiguous(reference)
        }
    }

    private func tabError() -> Response {
        switch lookup() {
        case .missing:
            return .fail(400, "name a session (an id from `pigeon sessions`)")
        case .none(let reference):
            return .fail(404, "no session '\(reference)'. See `pigeon sessions`.")
        case .ambiguous(let reference):
            return .fail(400, "'\(reference)' matches several sessions; use more characters")
        case .found:
            return .fail(500, "internal error")
        }
    }

    private func resolvePath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return (expanded as NSString).standardizingPath }
        let base = cwd ?? FileManager.default.homeDirectoryForCurrentUser.path
        return ((base as NSString).appendingPathComponent(expanded) as NSString).standardizingPath
    }
}
