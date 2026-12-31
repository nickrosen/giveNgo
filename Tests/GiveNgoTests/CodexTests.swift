import XCTest
@testable import GiveNgo

private func body(of request: URLRequest) -> Data {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(contentsOf: buffer.prefix(count))
    }
    return data
}

/// Serves canned responses; records every request.
private final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var captured = request
        captured.httpBody = body(of: request)
        Self.requests.append(captured)
        let (status, data) = Self.handler!(captured)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static func session(_ handler: @escaping (URLRequest) -> (Int, Data)) -> URLSession {
        self.handler = handler
        requests = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }
}

private func sse(_ events: [[String: Any]]) -> Data {
    Data(events.map { "event: \($0["type"]!)\ndata: " + String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n\n" }.joined().utf8)
}

@MainActor
final class CodexClientTests: XCTestCase {
    func testStreamedFunctionCallAndRequestShape() async throws {
        let call: [String: Any] = ["type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "step",
                                   "arguments": #"{"instruction":"Type in the search field","text":"adele"}"#]
        let reasoning: [String: Any] = ["type": "reasoning", "id": "rs_1", "encrypted_content": "opaque", "summary": []]
        let session = StubProtocol.session { _ in (200, sse([
            ["type": "response.created", "response": ["id": "resp_1"]],
            ["type": "response.output_item.done", "item": reasoning],
            ["type": "response.output_item.done", "item": call],
            ["type": "response.completed", "response": ["id": "resp_1", "output": [reasoning, call]]]
        ])) }
        let client = CodexClient(apiKey: "sk-test", session: session)
        let response = try await client.respond(model: "gpt-test", instructions: "Be helpful", input: [CodexAgent.userMessage("hi")], tools: CodexAgent.tools)
        XCTAssertEqual(response.functionCalls, [CodexFunctionCall(callID: "call_1", name: "step", arguments: call["arguments"] as! String)])
        XCTAssertEqual(response.output.count, 2, "Reasoning items are kept for the next turn")

        let request = StubProtocol.requests[0]
        XCTAssertEqual(request.url, CodexClient.endpoint)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/responses")
        XCTAssertFalse((request.value(forHTTPHeaderField: "User-Agent") ?? "").contains("opencode"))
        let json = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        XCTAssertEqual(json["model"] as? String, "gpt-test")
        XCTAssertEqual(json["instructions"] as? String, "Be helpful")
        XCTAssertEqual(json["store"] as? Bool, false)
        XCTAssertEqual(json["stream"] as? Bool, true)
        XCTAssertEqual(json["parallel_tool_calls"] as? Bool, false)
        XCTAssertEqual(json["include"] as? [String], ["reasoning.encrypted_content"])
    }

    func testFailedStreamAndHTTPErrorsSendNoAction() async throws {
        let failing = StubProtocol.session { _ in (200, sse([["type": "response.failed", "response": ["error": ["message": "boom"]]]])) }
        do {
            _ = try await CodexClient(apiKey: "sk-test", session: failing)
                .respond(model: "gpt-test", instructions: "x", input: [], tools: [])
            XCTFail("A failed stream must not produce calls")
        } catch let error as CodexServiceError { XCTAssertEqual(error.status, 502) }

        let expired = StubProtocol.session { _ in (401, Data(#"{"detail":"Unauthorized"}"#.utf8)) }
        do {
            _ = try await CodexClient(apiKey: "sk-test", session: expired)
                .respond(model: "gpt-test", instructions: "x", input: [], tools: [])
            XCTFail("Expected an auth error")
        } catch let error as CodexServiceError {
            XCTAssertEqual(error.status, 401)
            XCTAssertTrue(error.message.contains("API key"))
        }
    }

    func testAPIErrorsExplainWhatToDo() async throws {
        let broke = StubProtocol.session { _ in (429, Data(#"{"error":{"code":"insufficient_quota","message":"quota"}}"#.utf8)) }
        do {
            _ = try await CodexClient(apiKey: "sk-test", session: broke)
                .respond(model: "gpt-test", instructions: "x", input: [], tools: [])
            XCTFail("Expected a quota error")
        } catch let error as CodexServiceError { XCTAssertTrue(error.message.contains("billing")) }
        let failed = sse([["type": "response.failed", "response": ["error": ["code": "model_not_found"]]]])
        XCTAssertThrowsError(try CodexClient.collect(failed.split(separator: UInt8(ascii: "\n")).compactMap {
            CodexClient.event(fromLine: String(decoding: $0, as: UTF8.self)) })) {
            XCTAssertTrue(($0 as? CodexServiceError)?.message.contains("model access") == true)
        }
    }

    func testModelListKeepsListedSlugs() async throws {
        let session = StubProtocol.session { _ in (200, Data(#"{"models":[{"slug":"gpt-6.1-sol","visibility":"list"},{"slug":"hidden","visibility":"hide"}]}"#.utf8)) }
        let models = try await CodexClient(apiKey: "sk-test", session: session).availableModels()
        XCTAssertEqual(models, ["gpt-6.1-sol"])
        XCTAssertEqual(StubProtocol.requests[0].url?.absoluteString, "https://api.openai.com/v1/models")
        XCTAssertEqual(StubProtocol.requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
    }

    func testSSELineParsingIgnoresNonDataLines() {
        XCTAssertNil(CodexClient.event(fromLine: "event: response.completed"))
        XCTAssertNil(CodexClient.event(fromLine: "data: [DONE]"))
        XCTAssertEqual(CodexClient.event(fromLine: #"data: {"type":"x"}"#)?["type"] as? String, "x")
    }
}

@MainActor
private final class ScriptedPlanner: Planner {
    var turns: [[[String: Any]]]
    var inputs: [[[String: Any]]] = []
    var models: [String] = []
    init(_ turns: [[[String: Any]]]) { self.turns = turns }
    func respond(model: String, instructions: String, input: [[String: Any]], tools: [[String: Any]], effort: String) async throws -> CodexResponse {
        inputs.append(input)
        models.append(model + "/" + effort)
        return CodexResponse(output: turns.isEmpty ? [] : turns.removeFirst())
    }
}

@MainActor
private final class RecordingLayer: ActionLayer {
    var steps: [(String, String?)] = []
    /// Status per performed step; defaults to verified.
    var statuses: [String] = []
    func currentElements() async throws -> [AccessibilityElement] {
        [AccessibilityElement(id: 1, role: "AXTextField", label: "Search", value: nil, enabled: true, actions: [], axElement: nil)]
    }
    func perform(step: PlanStep) async throws -> StepOutcome {
        steps.append((step.target ?? step.key ?? step.action, step.text))
        let status = statuses.isEmpty ? "verified" : statuses.removeFirst()
        return StepOutcome(status: status, detail: "ok", elements: [
            AccessibilityElement(id: 1, role: "AXTextField", label: "Search", value: "screen \(steps.count)", enabled: true, actions: [], axElement: nil)
        ])
    }
}

private func call(_ id: String, _ name: String, _ args: [String: Any?]) -> [String: Any] {
    let arguments = String(decoding: try! JSONSerialization.data(withJSONObject: args.mapValues { $0 ?? NSNull() }), as: UTF8.self)
    return ["type": "function_call", "call_id": id, "name": name, "arguments": arguments]
}

private func act(_ id: String, _ steps: [(String, String?)], summary: String?) -> [String: Any] {
    // ("Press Return", nil) is a press step, (label, text) a type step, and (label, nil) a click step.
    func step(_ label: String, _ text: String?) -> [String: Any] {
        var step: [String: Any] = ["action": "click", "target": label, "role": NSNull(), "near": NSNull(), "text": NSNull(), "key": NSNull(), "direction": NSNull()]
        if label.hasPrefix("Press ") {
            step["action"] = "press"; step["target"] = NSNull(); step["key"] = String(label.dropFirst(6)).lowercased()
        } else if let text {
            step["action"] = "type"; step["text"] = text
        }
        return step
    }
    return call(id, "act", ["steps": steps.map { step($0.0, $0.1) },
                     "finishes_task": summary != nil, "summary": summary ?? "Check the results."])
}

private let fast = PlannerTier(model: "gpt-6-sol", effort: "none")

@MainActor
final class CodexAgentTests: XCTestCase {
    func testFailedPlanEscalatesEffortAndKeepsSameModelReasoning() async throws {
        let reasoning: [String: Any] = ["type": "reasoning", "id": "rs_1", "encrypted_content": "sol"]
        let planner = ScriptedPlanner([
            [reasoning, act("c1", [("Click Search", nil)], summary: "Searched.")],
            [call("c2", "done", ["summary": "ok"])]
        ])
        let layer = RecordingLayer()
        layer.statuses = ["blocked"]
        let outcome = try await CodexAgent(planner: planner, tier: fast, escalation: .strong).run(goal: "g", appName: "App", layer: layer)
        XCTAssertEqual(outcome, .done("ok"))
        XCTAssertEqual(planner.models, ["gpt-6-sol/none", "gpt-6-sol/low"])
        XCTAssertTrue(planner.inputs[1].contains { $0["type"] as? String == "reasoning" }, "Same-model reasoning is kept")
        XCTAssertEqual(planner.inputs[1].filter { $0["type"] as? String == "function_call_output" }.count, 1)
    }

    func testSwitchingModelsDropsForeignReasoning() async throws {
        let reasoning: [String: Any] = ["type": "reasoning", "id": "rs_1", "encrypted_content": "other-model"]
        let planner = ScriptedPlanner([
            [reasoning, act("c1", [("Click Search", nil)], summary: "Searched.")],
            [call("c2", "done", ["summary": "ok"])]
        ])
        let layer = RecordingLayer()
        layer.statuses = ["blocked"]
        _ = try await CodexAgent(planner: planner, tier: PlannerTier(model: "gpt-other", effort: "none"), escalation: .strong)
            .run(goal: "g", appName: "App", layer: layer)
        XCTAssertEqual(planner.models, ["gpt-other/none", "gpt-6-sol/low"])
        XCTAssertFalse(planner.inputs[1].contains { $0["type"] as? String == "reasoning" })
    }

    func testSuccessfulPlanNeverEscalates() async throws {
        let planner = ScriptedPlanner([[act("c1", [("Click Search", nil)], summary: "Done.")], [call("c2", "done", ["summary": "Done."])]])
        _ = try await CodexAgent(planner: planner, tier: fast, escalation: .strong).run(goal: "g", appName: "App", layer: RecordingLayer())
        XCTAssertEqual(planner.models, ["gpt-6-sol/none", "gpt-6-sol/none"])
    }

    func testWholeTaskRunsFromOnePlanThenItsResultIsChecked() async throws {
        let planner = ScriptedPlanner([[act("c1", [("Click the Search field", nil),
                                                   ("Type into the search field", "Adele — Skyfall (2012)"),
                                                   ("Press Return", nil)], summary: "Searched for Skyfall.")],
                                       [call("c2", "done", ["summary": "Results for Skyfall are showing."])]])
        let layer = RecordingLayer()
        let outcome = try await CodexAgent(planner: planner, tier: fast).run(goal: "search skyfall", appName: "Spotify", layer: layer)
        XCTAssertEqual(outcome, .done("Results for Skyfall are showing."), "The answer comes from the screen, not from the plan")
        XCTAssertEqual(planner.inputs.count, 2)
        let check = try XCTUnwrap(planner.inputs[1].last?["output"] as? String)
        XCTAssertTrue(check.contains("screen 3"), "The check sees the screen after the last step")
        XCTAssertTrue(check.contains("Every step ran"))
        XCTAssertEqual(layer.steps.map(\.0), ["Click the Search field", "Type into the search field", "return"])
        XCTAssertEqual(layer.steps[1].1, "Adele — Skyfall (2012)", "Planner text is typed verbatim")
        XCTAssertNil(layer.steps[2].1)
    }

    func testFailedStepStopsPlanAndReturnsScreenToPlanner() async throws {
        let planner = ScriptedPlanner([
            [act("c1", [("Click Search", nil), ("Type query", "adele"), ("Press Return", nil)], summary: "Searched.")],
            [call("c2", "fail", ["reason": "No search field."])]
        ])
        let layer = RecordingLayer()
        layer.statuses = ["verified", "blocked"]
        let outcome = try await CodexAgent(planner: planner, tier: fast).run(goal: "g", appName: "App", layer: layer)
        XCTAssertEqual(outcome, .failed("No search field."))
        XCTAssertEqual(layer.steps.count, 2, "Steps after a failure are not run")
        let output = try XCTUnwrap(planner.inputs[1].last?["output"] as? String)
        let result = try JSONSerialization.jsonObject(with: Data(output.utf8)) as! [String: Any]
        XCTAssertEqual(result["completed_all_steps"] as? Bool, false)
        XCTAssertTrue((result["screen"] as? String)?.contains("screen 2") == true)
        XCTAssertTrue(output.contains("not_run"))
    }

    func testTerminalInputSentCountsAsProgress() async throws {
        let planner = ScriptedPlanner([[act("c1", [("Type the command", "ls -la"), ("Press Return", nil)], summary: "Listed files.")],
                                       [call("c2", "done", ["summary": "Listed files."])]])
        let layer = RecordingLayer()
        layer.statuses = ["sent", "verified"]
        let outcome = try await CodexAgent(planner: planner, tier: fast).run(goal: "list files", appName: "Terminal", layer: layer)
        XCTAssertEqual(outcome, .done("Listed files."))
    }

    func testNullSummaryReturnsScreenAndOnlyNewestScreenIsFull() async throws {
        let planner = ScriptedPlanner([
            [act("c1", [("Click Search", nil)], summary: nil)],
            [act("c2", [("Click Search again", nil)], summary: nil)],
            [call("c3", "done", ["summary": "ok"])]
        ])
        _ = try await CodexAgent(planner: planner, tier: fast).run(goal: "g", appName: "App", layer: RecordingLayer())
        let last = planner.inputs[2]
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: last), as: UTF8.self)
        XCTAssertFalse(serialized.contains("Current screen"), "The opening screen is compacted after a step")
        XCTAssertFalse(serialized.contains("screen 1"), "Older step screens are compacted")
        XCTAssertTrue(serialized.contains("screen 2"))
        let outputs = last.filter { $0["type"] as? String == "function_call_output" }.map { $0["call_id"] as? String }
        XCTAssertEqual(outputs, ["c1", "c2"])
    }

    func testEveryExtraCallGetsAnOutputAndIsNotExecuted() async throws {
        let planner = ScriptedPlanner([
            [act("c1", [("Click A", nil)], summary: nil), act("c2", [("Click B", nil)], summary: nil)],
            [call("c3", "fail", ["reason": "Needs sign-in."])]
        ])
        let layer = RecordingLayer()
        let outcome = try await CodexAgent(planner: planner, tier: fast).run(goal: "g", appName: "App", layer: layer)
        XCTAssertEqual(outcome, .failed("Needs sign-in."))
        XCTAssertEqual(layer.steps.map(\.0), ["Click A"])
        let outputs = planner.inputs[1].filter { $0["type"] as? String == "function_call_output" }.map { $0["call_id"] as? String }
        XCTAssertEqual(outputs, ["c1", "c2"])
    }

    func testPlannerThatNeverCallsAToolStopsAfterOneNudge() async throws {
        let message: [String: Any] = ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": "I can't do that."]]]
        let planner = ScriptedPlanner([[message], [message]])
        let layer = RecordingLayer()
        let outcome = try await CodexAgent(planner: planner, tier: fast).run(goal: "g", appName: "App", layer: layer)
        XCTAssertEqual(outcome, .failed("I can't do that."))
        XCTAssertEqual(planner.inputs.count, 2)
        XCTAssertTrue(layer.steps.isEmpty)
    }

    func testInvalidPlanIsRejectedBeforeAnyInput() async throws {
        let planner = ScriptedPlanner([
            [act("c1", [("Click A", nil), ("  ", nil)], summary: "x")],
            [call("c2", "done", ["summary": "ok"])]
        ])
        let layer = RecordingLayer()
        _ = try await CodexAgent(planner: planner, tier: fast).run(goal: "g", appName: "App", layer: layer)
        XCTAssertTrue(layer.steps.isEmpty, "A plan with any invalid step sends no input")
        let output = planner.inputs[1].last?["output"] as? String
        XCTAssertTrue(output?.contains("rejected") == true)
    }

    func testActToolRequiresExplicitFinishDecision() throws {
        let act = CodexAgent.tools.first { $0["name"] as? String == "act" }!
        let parameters = act["parameters"] as! [String: Any]
        XCTAssertEqual(parameters["required"] as? [String], ["notes", "finishes_task", "summary", "steps"])
        XCTAssertEqual(act["strict"] as? Bool, true)
    }
}

@MainActor
final class PlannerEffortTests: XCTestCase {
    func testRejectedEffortRetriesWithLow() async throws {
        let done = sse([["type": "response.completed", "response": ["output": [
            ["type": "function_call", "call_id": "c", "name": "done", "arguments": #"{"summary":"ok"}"#]]]]])
        let session = StubProtocol.session { request in
            let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let effort = (body["reasoning"] as! [String: Any])["effort"] as! String
            return effort == "minimal" ? (400, Data(#"{"error":{"message":"Unsupported value: minimal"}}"#.utf8)) : (200, done)
        }
        let client = CodexClient(apiKey: "sk-test", session: session)
        let response = try await client.respond(model: "gpt-6-sol", instructions: "x", input: [], tools: [], effort: "minimal")
        XCTAssertEqual(response.functionCalls.first?.name, "done")
        XCTAssertEqual(StubProtocol.requests.count, 2)
    }
}

@MainActor
final class PlanValidationTests: XCTestCase {
    func testPlanNamesTheFailingStep() {
        let args: [String: Any] = ["steps": [["action": "click", "target": "Play"], ["action": "type", "target": "Search"]]]
        guard case .failure(let error) = CodexAgent.plan(from: args) else { return XCTFail("Missing text must reject the plan") }
        XCTAssertTrue(error.localizedDescription.hasPrefix("Step 2:"))
    }

    func testScreenKeepsControlsAndEvidenceButBoundsOtherText() {
        func el(_ id: Int, _ role: String, _ label: String?, focused: Bool = false) -> AccessibilityElement {
            AccessibilityElement(id: id, role: role, label: label, value: nil, enabled: true, actions: [], axElement: nil, focused: focused)
        }
        var elements = [el(1, "AXButton", "Play"), el(2, "AXButton", nil), el(3, "AXTextField", "Search", focused: true),
                        el(4, "AXGroup", "Now playing: Skyfall"), el(5, "AXButton", "Play")]
        elements += (100..<200).map { el($0, "AXStaticText", "Caption \($0)") }
        elements.append(el(900, "AXRow", "Nights · Song"))
        let screen = CodexAgent.describe(elements)
        XCTAssertEqual(screen.components(separatedBy: "button \"Play\"").count - 1, 1, "Exact duplicates collapse")
        XCTAssertFalse(screen.contains("(unlabeled)"))
        XCTAssertTrue(screen.contains("textField \"Search\" [focused]"))
        XCTAssertTrue(screen.contains("Now playing: Skyfall"))
        XCTAssertTrue(screen.contains("row \"Nights · Song\""), "Controls after the text budget are still listed")
        XCTAssertEqual(screen.components(separatedBy: "staticText").count - 1, CodexAgent.maxContextLines)
        XCTAssertTrue(screen.contains("60 more non-interactive elements omitted"))
    }

    func testStepSchemaFixesTheActionSet() throws {
        let act = CodexAgent.tools.first { $0["name"] as? String == "act" }!
        let steps = (act["parameters"] as! [String: Any])["properties"] as! [String: Any]
        let item = (steps["steps"] as! [String: Any])["items"] as! [String: Any]
        XCTAssertEqual(item["required"] as? [String], ["action", "target", "role", "near", "text", "key", "direction", "effect"])
        let action = (item["properties"] as! [String: Any])["action"] as! [String: Any]
        XCTAssertEqual(action["enum"] as? [String], ["click", "type", "press", "scroll", "wait"])
    }
}

@MainActor
final class RequestCostTests: XCTestCase {
    private func usage(_ input: Int, cached: Int = 0, write: Int = 0, output: Int, tier: String = "default") -> [String: Any] {
        ["service_tier": tier, "output": [], "usage": ["input_tokens": input, "output_tokens": output,
            "input_tokens_details": ["cached_tokens": cached, "cache_write_tokens": write]]]
    }

    func testPricesEachKindOfToken() {
        // 1,000 plain at $2, 2,000 cached at $0.20, 1,000 written at $2.50, 100 out at $10, per million.
        let mixed = TokenUsage(input: 4_000, cached: 2_000, cacheWrite: 1_000, output: 100)
        XCTAssertEqual(APIPrice.cost(of: mixed, model: "gpt-6-sol"), 2_000_000 + 400_000 + 2_500_000 + 1_000_000)
        XCTAssertEqual(APIPrice.cost(of: mixed, model: "gpt-6-sol-2026-09-01"), 5_900_000, "Dated versions cost the same")
        XCTAssertEqual(APIPrice.cost(of: TokenUsage(input: 1_000, output: 100), model: "gpt-6-luna", billsOutput: false), 100_000)
        var other = TokenUsage(input: 1_000, tier: "priority")
        XCTAssertEqual(APIPrice.cost(of: other, model: "gpt-6-sol"), 4_000_000)
        other.tier = "flex"
        XCTAssertEqual(APIPrice.cost(of: other, model: "gpt-6-sol"), 1_000_000)
        other.tier = "something new"
        XCTAssertNil(APIPrice.cost(of: other, model: "gpt-6-sol"))
        XCTAssertNil(APIPrice.cost(of: mixed, model: "gpt-9"))
    }

    func testLongRequestsCostMoreThroughout() {
        XCTAssertEqual(APIPrice.cost(of: TokenUsage(input: 272_000, output: 100), model: "gpt-6-sol"), 545_000_000)
        XCTAssertEqual(APIPrice.cost(of: TokenUsage(input: 272_001, output: 100), model: "gpt-6-sol"), 272_001 * 4_000 + 1_500_000)
    }

    func testPlannerAndDecisionsAreCountedSeparatelyAndSummed() async throws {
        RunMetrics.current = RunMetrics()
        let session = StubProtocol.session { [self] request in
            if request.url?.path == "/v1/decisions" {
                var body = usage(500, output: 40)
                body["answers"] = [["type": "choice", "name": "target", "choice": "1"]]
                return (200, try! JSONSerialization.data(withJSONObject: body))
            }
            return (200, sse([["type": "response.completed", "response": usage(1_000, output: 100)]]))
        }
        _ = try await CodexClient(apiKey: "k", session: session).respond(model: "gpt-6-sol", instructions: "", input: [], tools: [])
        let save = AccessibilityElement(id: 1, role: "AXButton", label: "Save", value: nil, enabled: true, actions: [], axElement: nil)
        _ = try await DecisionsClient(apiKey: "k", session: session).ground(action: "click", target: "Save", role: nil, candidates: [save], appName: "Notes")
        let cost = try XCTUnwrap(RequestCost(metrics: RunMetrics.current.summary))
        XCTAssertEqual(cost.llm, 3_000_000)
        XCTAssertEqual(cost.decisions, 50_000, "Decisions output isn't billed")
        XCTAssertEqual(cost.line(finished: true), "$0.00305 total · $0.00300 LLM · $0.00005 Decisions API")
    }

    func testRefusedCallsAreFreeAndUnreportedOnesAreFlagged() async throws {
        RunMetrics.current = RunMetrics()
        let refused = StubProtocol.session { _ in (429, Data()) }
        _ = try? await CodexClient(apiKey: "k", session: refused).respond(model: "gpt-6-sol", instructions: "", input: [], tools: [])
        XCTAssertEqual(RunMetrics.current.unknownCostCalls, 0)
        // The stream ends without usage, as when a call is stopped partway.
        let cut = StubProtocol.session { _ in (200, sse([["type": "response.created", "response": [:]]])) }
        _ = try? await CodexClient(apiKey: "k", session: cut).respond(model: "gpt-6-sol", instructions: "", input: [], tools: [])
        let cost = try XCTUnwrap(RequestCost(metrics: RunMetrics.current.summary))
        XCTAssertEqual(cost.line(finished: false), "$0 total · $0 LLM · $0 Decisions API")
        XCTAssertTrue(cost.line(finished: true).hasSuffix("plus 1 call of unknown cost"))
        XCTAssertNil(RequestCost(metrics: ["codex_calls": 2]), "Requests from before costs were recorded show none")
    }

    func testACutShortResponseIsStillCounted() async {
        RunMetrics.current = RunMetrics()
        let session = StubProtocol.session { [self] _ in (200, sse([["type": "response.incomplete", "response": usage(1_000, output: 0)]])) }
        _ = try? await CodexClient(apiKey: "k", session: session).respond(model: "gpt-6-sol", instructions: "", input: [], tools: [])
        XCTAssertEqual(RunMetrics.current.llmCost, 2_000_000)
        XCTAssertEqual(RunMetrics.current.unknownCostCalls, 0)
    }
}
