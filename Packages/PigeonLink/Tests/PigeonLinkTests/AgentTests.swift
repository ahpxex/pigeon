import Foundation
@testable import PigeonLink
import XCTest

final class AgentTests: XCTestCase {
    private func roundTrip(_ control: Link.Control) throws -> Link.Control {
        var decoder = LinkCodec.Decoder()
        var result: Link.Message?
        for record in try LinkCodec.encode(.control(control)) {
            result = try decoder.feed(record)
        }
        guard case .control(let decoded)? = result else {
            XCTFail("no control came back")
            return control
        }
        return decoded
    }

    func testAgentControlsRoundTrip() throws {
        let request = Link.Agent.Request(
            id: "p1a2b3", tool: "AskUserQuestion", kind: .questions, description: nil,
            input: "1. Which?", allowIgnored: false,
            questions: [
                Link.Agent.Question(text: "Which?", header: "Pick", notes: [], input: .choice(options: [
                    Link.Agent.Option(label: "A", description: "first", preview: "a()", notes: []),
                    Link.Agent.Option(label: "B", description: nil, preview: nil, notes: ["extra"]),
                ], multiSelect: true)),
                Link.Agent.Question(text: "How many?", header: nil, notes: [],
                                    input: .number(min: 1, max: 9, step: nil, initial: 3, unit: "x")),
                Link.Agent.Question(text: "Why?", header: nil, notes: [], input: .text(placeholder: nil)),
            ])
        let plan = Link.Agent.Request(
            id: "p00001", tool: "ExitPlanMode", kind: .plan, description: nil, input: "# Plan",
            allowIgnored: false, plan: Link.Agent.Plan(markdown: "# Plan", filePath: "/tmp/p.md", allowedPrompts: nil))
        let update = Link.Agent.Update(
            tab: "T", reset: true,
            status: Link.Agent.Status(source: "claude-code", state: .awaitingApproval, attention: nil,
                                      workingFor: 12.5, requests: [request, plan]),
            exchanges: [Link.Agent.Exchange(id: 4, prompt: "hi", reply: nil, duration: nil, finished: false)],
            firstID: 4)
        let controls: [Link.Control] = [
            .watch(tab: "T"),
            .unwatch(tab: "T"),
            .act(id: 7, action: .send(tab: "T", text: "do it --force")),
            .act(id: 8, action: .interrupt(tab: "T")),
            .act(id: 9, action: .decide(request: "p1a2b3", decision: .answer([
                Link.Agent.Pick(options: [0, 1]), Link.Agent.Pick(custom: "4"),
                Link.Agent.Pick(custom: "because", useCustom: true),
            ]))),
            .act(id: 10, action: .decide(request: "p00001", decision: .deny(reason: nil))),
            .act(id: 11, action: .decide(request: "p00001", decision: .allow)),
            .agent(update),
            .acted(id: 7, error: nil),
            .acted(id: 8, error: "No coding agent is running in this tab."),
        ]
        for control in controls {
            XCTAssertEqual(try roundTrip(control), control)
        }
    }

    /// A large update (long replies) crosses many records and comes back
    /// whole: controls aren't compressed, so this is the size that goes.
    func testLargeUpdate() throws {
        let reply = String(repeating: "长回复 ", count: 30_000)
        let update = Link.Agent.Update(
            tab: "T", reset: true, status: Link.Agent.Status(),
            exchanges: (0..<5).map { Link.Agent.Exchange(id: $0, prompt: "p", reply: reply, duration: 1, finished: true) },
            firstID: 0)
        XCTAssertGreaterThan(try LinkCodec.encode(.control(.agent(update))).count, 10)
        XCTAssertEqual(try roundTrip(.agent(update)), .agent(update))
    }

    func testViewAppliesUpdates() {
        var view = Link.Agent.View()
        let start = Date(timeIntervalSince1970: 1_000)
        let exchange = { (id: Int, reply: String?) in
            Link.Agent.Exchange(id: id, prompt: "p\(id)", reply: reply, duration: nil, finished: reply != nil)
        }
        view.apply(Link.Agent.Update(
            tab: "T", reset: true, status: Link.Agent.Status(source: "pi", state: .working, workingFor: 5),
            exchanges: [exchange(1, "r1"), exchange(2, nil)], firstID: 1), at: start)
        XCTAssertEqual(view.exchanges.map(\.id), [1, 2])
        XCTAssertEqual(view.workingFor(at: start.addingTimeInterval(3)), 8)

        // A change: exchange 2 finished, 3 started, 1 dropped on the Mac.
        view.apply(Link.Agent.Update(
            tab: "T", reset: false, status: Link.Agent.Status(source: "pi", state: .idle),
            exchanges: [exchange(2, "r2"), exchange(3, nil)], firstID: 2), at: start)
        XCTAssertEqual(view.exchanges.map(\.id), [2, 3])
        XCTAssertEqual(view.exchanges.first?.reply, "r2")
        XCTAssertNil(view.workingFor(at: start))

        // A reset replaces everything.
        view.apply(Link.Agent.Update(
            tab: "T", reset: true, status: Link.Agent.Status(), exchanges: [exchange(9, nil)], firstID: 9))
        XCTAssertEqual(view.exchanges.map(\.id), [9])
    }

    private func tool(_ status: Link.Agent.Tool.Status, output: String? = nil) -> Link.Agent.Item {
        Link.Agent.Item(id: "u3", content: .tool(Link.Agent.Tool(
            name: "Bash", summary: "ls -la", purpose: "List files", status: status,
            output: output.map { Link.Agent.Clipped(head: $0) })))
    }

    func testTimelineRoundTrips() throws {
        let items: [Link.Agent.Item] = [
            .init(id: "u1", content: .prompt("整理一下")),
            .init(id: "u2", content: .thinking),
            tool(.done, output: "a\nb"),
            .init(id: "u4", content: .tool(Link.Agent.Tool(
                name: "Edit", summary: "Sources/a.swift", detail: Link.Agent.Clipped(head: "x", tail: "y", omitted: 40),
                status: .failed, diff: [Link.Agent.Hunk(oldStart: 3, newStart: 3, lines: [" a", "-b", "+c"], omitted: 2)]))),
            .init(id: "u5", content: .text("**done**")),
            .init(id: "u6", content: .notice("Conversation compacted")),
        ]
        let update = Link.Agent.Update(
            tab: "T", reset: true, status: Link.Agent.Status(), exchanges: [], firstID: nil,
            timeline: Link.Agent.Timeline(order: items.map(\.id), items: items, hasOlder: true))
        XCTAssertEqual(try roundTrip(.agent(update)), .agent(update))
    }

    /// A newer Mac's item kinds reach an older phone as `.unknown` rather
    /// than failing the whole update; an older Mac's updates (no timeline)
    /// still decode.
    func testUnknownItemKindsAndMissingTimelineDecode() throws {
        let item = try JSONDecoder().decode(Link.Agent.Item.self,
                                            from: Data(#"{"id":"x","content":{"t":"image","url":"…"}}"#.utf8))
        XCTAssertEqual(item, Link.Agent.Item(id: "x", content: .unknown))
        let update = try JSONDecoder().decode(Link.Agent.Update.self, from: Data(
            #"{"tab":"T","reset":true,"status":{"requests":[]},"exchanges":[]}"#.utf8))
        XCTAssertNil(update.timeline)
    }

    func testViewAppliesTimeline() {
        var view = Link.Agent.View()
        let prompt = Link.Agent.Item(id: "u1", content: .prompt("hi"))
        let text = Link.Agent.Item(id: "u2", content: .text("hello"))
        let update = { (reset: Bool, timeline: Link.Agent.Timeline?) in
            Link.Agent.Update(tab: "T", reset: reset, status: Link.Agent.Status(), exchanges: [], firstID: nil,
                              timeline: timeline)
        }
        view.apply(update(true, Link.Agent.Timeline(order: ["u1", "u2", "u3"], items: [prompt, text, tool(.running)],
                                                     hasOlder: false)))
        XCTAssertEqual(view.timeline.map(\.id), ["u1", "u2", "u3"])

        // The tool's result came in: only it is sent; the rest is kept.
        view.apply(update(false, Link.Agent.Timeline(order: ["u1", "u2", "u3"], items: [tool(.done, output: "ok")],
                                                      hasOlder: false)))
        XCTAssertEqual(view.timeline.last, tool(.done, output: "ok"))
        XCTAssertEqual(view.timeline.count, 3)

        // No timeline in an update: unchanged.
        view.apply(update(false, nil))
        XCTAssertEqual(view.timeline.count, 3)

        // The window moved on (u1 out, older items exist), and the user
        // rewound past u3: both just leave the order. Unknown and repeated
        // ids are left out.
        let next = Link.Agent.Item(id: "u9", content: .prompt("again"))
        view.apply(update(false, Link.Agent.Timeline(order: ["u2", "u9", "u9", "nope"], items: [next], hasOlder: true)))
        XCTAssertEqual(view.timeline.map(\.id), ["u2", "u9"])
        XCTAssertTrue(view.timelineHasOlder)

        // Items that left the order are forgotten, not resurrected.
        view.apply(update(false, Link.Agent.Timeline(order: ["u2", "u9", "u3"], items: [], hasOlder: true)))
        XCTAssertEqual(view.timeline.map(\.id), ["u2", "u9"])

        // An empty order clears it; a reset without a timeline clears too.
        view.apply(update(false, Link.Agent.Timeline(order: [], items: [], hasOlder: false)))
        XCTAssertTrue(view.timeline.isEmpty)
        view.apply(update(true, Link.Agent.Timeline(order: ["u1"], items: [prompt], hasOlder: false)))
        view.apply(update(true, nil))
        XCTAssertTrue(view.timeline.isEmpty)
    }
}
