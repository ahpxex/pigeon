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
}
