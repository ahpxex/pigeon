import Foundation

/// Claude Code's AskUserQuestion / ExitPlanMode as Pigeon shows and
/// answers them, and the plan's Markdown structure.
func interactiveRequestsTests(_ t: Harness) {
    func json(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    // As captured from Claude Code 2.1.346's PermissionRequest hook.
    let captured = json("""
        {"questions": [
          {"question": "Which color do you prefer?", "header": "Color", "multiSelect": false,
           "options": [{"label": "Red", "description": "Red"}, {"label": "Blue", "description": "Blue"}]},
          {"question": "Which fruits should I list?", "header": "Fruit", "multiSelect": true,
           "options": [{"label": "Apple", "description": "Apple"}, {"label": "Banana", "description": "Banana"},
                       {"label": "Cherry", "description": "Cherry"}]}
        ]}
        """)

    t.test("questions: the captured input parses") {
        guard let form = QuestionForm.parse(captured) else { return t.check(false, "did not parse") }
        t.equal(form.questions.count, 2)
        t.equal(form.questions[0].header, "Color")
        guard case .choice(let options, let multi) = form.questions[1].input else {
            return t.check(false, "not a choice")
        }
        t.equal(options.map(\.label), ["Apple", "Banana", "Cherry"])
        t.equal(multi, true)
        t.equal(form.headline, "Which color do you prefer? (+1 more question)")
    }

    t.test("questions: picks become answers keyed by question text") {
        let form = QuestionForm.parse(captured)!
        var picks = form.questions.indices.map(form.initialPick)
        t.check(form.answers(picks) == nil, "unanswered form has answers")
        picks[0].options = [1]
        t.check(form.answers(picks) == nil, "half-answered form has answers")
        picks[1].options = [2, 0]
        t.equal(form.answers(picks), [
            "Which color do you prefer?": "Blue",
            "Which fruits should I list?": "Apple, Cherry",
        ])
        // Own words: replaces the pick for single-select, adds for multi.
        picks[0].useCustom = true
        picks[0].custom = "  Green  "
        picks[1].useCustom = true
        picks[1].custom = "Kiwi"
        t.equal(form.answers(picks), [
            "Which color do you prefer?": "Green",
            "Which fruits should I list?": "Apple, Cherry, Kiwi",
        ])
        picks[0].custom = "   "
        t.check(form.answers(picks) == nil, "an empty Other answers nothing")
    }

    t.test("questions: updatedInput echoes the input and adds answers") {
        let form = QuestionForm.parse(captured)!
        let answers = ["Which color do you prefer?": "Red", "Which fruits should I list?": "Apple"]
        let updated = form.updatedInput(answers: answers)
        t.equal(updated["answers"] as? [String: String], answers)
        let echoed = try JSONSerialization.data(
            withJSONObject: updated["questions"]!, options: [.sortedKeys])
        let original = try JSONSerialization.data(
            withJSONObject: captured["questions"]!, options: [.sortedKeys])
        t.equal(echoed, original, "questions echoed unchanged")
    }

    t.test("questions: answer keys are the raw text, display is made visible") {
        let input = json(#"{"questions": [{"question": "Pick \u001b[31mone‮", "options": [{"label": "A\nB"}, {"label": "C"}]}]}"#)
        let form = QuestionForm.parse(input)!
        var pick = QuestionForm.Pick()
        pick.options = [0]
        t.equal(form.answers([pick]), ["Pick \u{1B}[31mone\u{202E}": "A\nB"])
        t.check(!form.text.contains("\u{1B}") && form.text.contains("\\u{001B}[31m"), form.text)
        t.check(form.text.contains("\\u{202E}"), "bidi override not visible")
        t.check(form.text.contains("A ⏎ B"), "label not kept on one line: \(form.text)")
    }

    t.test("questions: CLI answers by number, label, list, or own words") {
        let form = QuestionForm.parse(captured)!
        t.equal(try form.answers(fromArguments: ["2", "1,3"]), [
            "Which color do you prefer?": "Blue", "Which fruits should I list?": "Apple, Cherry",
        ])
        t.equal(try form.answers(fromArguments: ["Red", " 3 , 1, 3 "]), [
            "Which color do you prefer?": "Red", "Which fruits should I list?": "Cherry, Apple",
        ])
        t.equal(try form.answers(fromArguments: ["something green", "Apple and kiwi"]), [
            "Which color do you prefer?": "something green", "Which fruits should I list?": "Apple and kiwi",
        ])
        let few = t.throwsError("one answer for two questions") { _ = try form.answers(fromArguments: ["1"]) }
        t.check("\(few!)".contains("2 answers"), "\(few!)")
        _ = t.throwsError("option out of range") { _ = try form.answers(fromArguments: ["3", "1"]) }
        _ = t.throwsError("several for single-select") { _ = try form.answers(fromArguments: ["1,2", "1"]) }
        _ = t.throwsError("empty answer") { _ = try form.answers(fromArguments: [" ", "1"]) }
    }

    t.test("questions: text and number kinds") {
        let input = json("""
            {"title": "Before I build your deck", "questions": [
              {"question": "Deck title?", "kind": "text", "placeholder": "Q3 review"},
              {"question": "How many slides?", "kind": "number", "min": 3, "max": 20, "defaultValue": 8, "unit": "slides"}
            ]}
            """)
        guard let form = QuestionForm.parse(input) else { return t.check(false, "did not parse") }
        t.equal(form.notes, ["Before I build your deck"])
        var picks = form.questions.indices.map(form.initialPick)
        t.equal(picks[1].custom, "8", "number starts at its default")
        t.check(form.answers(picks) == nil, "text unanswered")
        picks[0].custom = "Roadmap"
        t.equal(form.answers(picks), ["Deck title?": "Roadmap", "How many slides?": "8"])
        picks[1].custom = "25"
        t.check(form.answers(picks) == nil, "number out of range accepted")
        t.equal(try form.answers(fromArguments: ["Roadmap", "12.0"]),
                ["Deck title?": "Roadmap", "How many slides?": "12"])
        _ = t.throwsError("number out of range") { _ = try form.answers(fromArguments: ["x", "2"]) }
        t.check(form.problem(with: ["Deck title?": "x", "How many slides?": "30"]) != nil, "30 accepted")
        t.check(form.problem(with: ["Deck title?": "x"]) != nil, "missing answer accepted")
        t.check(form.problem(with: ["Deck title?": "x", "How many slides?": "4", "Other?": "y"]) != nil,
                "unknown question accepted")
        t.equal(form.problem(with: ["Deck title?": "x", "How many slides?": "4"]), nil)
    }

    t.test("questions: anything not understood falls back to the generic view") {
        let unknownKind = json(#"{"questions": [{"question": "Q?", "kind": "slider"}]}"#)
        t.check(QuestionForm.parse(unknownKind) == nil, "unknown kind parsed")
        let objectField = json(#"{"questions": [{"question": "Q?", "options": [{"label": "A"}], "extra": {"x": 1}}]}"#)
        t.check(QuestionForm.parse(objectField) == nil, "non-string field parsed (would be hidden)")
        let prefilled = json(#"{"questions": [{"question": "Q?", "options": [{"label": "A"}]}], "answers": {"Q?": "A"}}"#)
        t.check(QuestionForm.parse(prefilled) == nil, "pre-filled answers parsed")
        let duplicate = json(#"{"questions": [{"question": "Q?", "options": [{"label": "A"}, {"label": "A"}]}]}"#)
        t.check(QuestionForm.parse(duplicate) == nil, "duplicate labels parsed")
        let boolNumber = json(#"{"questions": [{"question": "N?", "kind": "number", "min": true, "max": 3}]}"#)
        t.check(QuestionForm.parse(boolNumber) == nil, "boolean min parsed")
        t.check(QuestionForm.parse(json(#"{"questions": []}"#)) == nil, "no questions parsed")
        // Unknown string fields are shown, not dropped.
        let helper = json(#"{"questions": [{"question": "Q?", "helper": "Pick wisely", "options": [{"label": "A", "hint": "fast"}]}]}"#)
        let form = QuestionForm.parse(helper)
        t.equal(form?.questions[0].notes, ["Pick wisely"])
        t.check(form?.text.contains("fast") == true, "option note not shown")
    }

    t.test("plan: parse, echo, and fallbacks") {
        let input = json(##"{"plan": "# Plan: create hello.txt\n\n1. Do it", "planFilePath": "/Users/x/.claude/plans/p.md"}"##)
        guard let plan = PlanReview.parse(input) else { return t.check(false, "did not parse") }
        t.equal(plan.headline, "plan: Plan: create hello.txt")
        t.equal(plan.inputObject["planFilePath"] as? String, "/Users/x/.claude/plans/p.md")
        t.check(plan.text.contains("1. Do it") && plan.text.contains("plan file:"), plan.text)
        // What Claude Code sends when the model wrote no plan file.
        let empty = PlanReview.parse([:])
        t.check(empty != nil && empty?.markdown == nil, "empty input")
        t.check(PlanReview.parse(json(#"{"plan": 3}"#)) == nil, "non-string plan parsed")
        t.check(PlanReview.parse(json(#"{"plan": "x", "mode": "acceptEdits"}"#)) == nil, "unknown field parsed")
        // Echoed back on approval, so shown — not skipped as "ignored".
        let prompts = PlanReview.parse(json(#"{"plan": "x", "allowedPrompts": [{"tool": "Bash", "prompt": "run tests"}]}"#))
        t.check(prompts?.allowedPrompts?.contains("run tests") == true, "allowedPrompts not kept")
        t.check(prompts?.text.contains("run tests") == true, "allowedPrompts not shown: \(prompts?.text ?? "nil")")
        t.equal(PlanReview.parse(json(#"{"plan": "x", "allowedPrompts": []}"#))?.allowedPrompts, nil)
    }

    t.test("markdown blocks") {
        let blocks = MarkdownBlock.parse("""
            # Plan: hello
            Intro line one
            continues here.

            ## Steps
            1. Create `hello.txt`
               with **Green**
            2) Print it
              - nested
            * bullet

            ```sh
            cat hello.txt
            # not a heading
            ```
            > quoted
            > more
            | a | b |
            |---|---|
            ---
            #hashtag stays text
            """)
        t.equal(blocks, [
            .heading(level: 1, text: "Plan: hello"),
            .paragraph("Intro line one continues here."),
            .heading(level: 2, text: "Steps"),
            .listItem(depth: 0, marker: "1.", text: "Create `hello.txt` with **Green**"),
            .listItem(depth: 0, marker: "2.", text: "Print it"),
            .listItem(depth: 1, marker: "•", text: "nested"),
            .listItem(depth: 0, marker: "•", text: "bullet"),
            .code("cat hello.txt\n# not a heading"),
            .quote("quoted more"),
            .table("| a | b |\n|---|---|"),
            .rule,
            .paragraph("#hashtag stays text"),
        ])
        t.equal(MarkdownBlock.parse("```\nunclosed\nfence"), [.code("unclosed\nfence")])
    }
}
