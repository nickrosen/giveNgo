import XCTest
import ApplicationServices
@testable import GiveNgo

private func control(_ id: Int, _ role: String, _ label: String = "Control", value: String? = nil,
                     enabled: Bool = true, focused: Bool = false, source: String = "accessibility") -> AccessibilityElement {
    AccessibilityElement(id: id, role: role, label: label, value: value, enabled: enabled, actions: [], axElement: nil,
                         frame: source == "ocr" ? CGRect(x: 0, y: 0, width: 40, height: 20) : nil, focused: focused, source: source)
}

private func requestBody(_ request: URLRequest) -> [String: Any] {
    var data = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
    return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
}

/// A Decisions request's questions, by name.
func decisionQuestions(_ body: [String: Any]) -> [String: [String: Any]] {
    let list = body["questions"] as! [[String: Any]]
    return Dictionary(uniqueKeysWithValues: list.map { ($0["name"] as! String, $0) })
}

func decisionQuestions(_ data: Data) -> [String: [String: Any]] {
    decisionQuestions(try! JSONSerialization.jsonObject(with: data) as! [String: Any])
}

/// A choice question's options as value → description.
func decisionChoices(_ question: [String: Any]) -> [String: String] {
    let list = question["choices"] as! [[String: Any]]
    return Dictionary(uniqueKeysWithValues: list.map { ($0["value"] as! String, $0["description"] as! String) })
}

/// A choice question's option values, in the order they're offered.
func decisionChoiceOrder(_ question: [String: Any]) -> [String] {
    (question["choices"] as! [[String: Any]]).map { $0["value"] as! String }
}

/// The structured evidence a request shares with every question.
func decisionState(_ body: [String: Any]) -> [String: Any] {
    let message = (body["input"] as! [[String: Any]])[0]
    return (message["content"] as! [[String: Any]])[0]["data"] as! [String: Any]
}

@MainActor
final class DecisionsTests: XCTestCase {
    func testOnlyCompatibleEnabledControlsAreOffered() {
        let controls = [control(1, "AXButton"), control(2, "AXTextField"), control(3, "AXTextField", enabled: false), control(4, "AXStaticText")]
        let targets = DecisionsClient.targets(controls)
        XCTAssertEqual(Set(targets["CLICK"]!.keys), ["1", "2"])
        XCTAssertEqual(Set(targets["TYPE_TEXT"]!.keys), ["2"])
        XCTAssertTrue(DecisionsClient.targets([control(1, "AXWebArea")]).isEmpty)
    }

    func testGroundRequestAsksOnlyForATargetWithNoneOption() throws {
        let candidates = [control(1, "AXButton", "Play"), control(2, "AXButton", "Pause")]
        let prepared = try DecisionsClient.groundRequest(action: "click", target: "Play", role: "button", candidates: candidates, appName: "Spotify")
        let questions = decisionQuestions(prepared.data)
        XCTAssertEqual(Set(questions.keys), ["target"], "The Decisions API never chooses the kind of action")
        XCTAssertEqual(questions["target"]?["type"] as? String, "choice")
        XCTAssertEqual(decisionChoiceOrder(questions["target"]!), ["1", "2", DecisionsClient.noneKey], "Most relevant first, none last")
        let serialized = String(decoding: prepared.data, as: UTF8.self)
        for forbidden in ["image_url", "base64", "screenshot", "data:image"] { XCTAssertFalse(serialized.contains(forbidden)) }
    }

    func testEveryGroundRequestRespectsChoiceLimitAndKeepsRelevantLateTarget() throws {
        for count in [254, 255, 536] {
            var candidates = (1...count).map { control($0, "AXButton") }
            candidates.append(control(9000, "AXButton", "Export"))
            let prepared = try DecisionsClient.groundRequest(action: "click", target: "Export", role: nil, candidates: candidates, appName: "App")
            let choices = decisionChoices(decisionQuestions(prepared.data)["target"]!)
            XCTAssertLessThanOrEqual(choices.count, DecisionsClient.maxChoices)
            XCTAssertNotNil(choices[DecisionsClient.noneKey])
            XCTAssertNotNil(prepared.offered["9000"])
        }
    }

    func testOversizedGroundRequestIsBounded() throws {
        var candidates = (1...554).map { control($0, "AXButton", String(repeating: "🎵", count: 1000), value: String(repeating: "long", count: 1000)) }
        candidates.append(control(900, "AXTextField", "Search", focused: true))
        let prepared = try DecisionsClient.groundRequest(action: "type", target: "Search", role: "textField", candidates: candidates, appName: "Spotify")
        XCTAssertLessThanOrEqual(prepared.data.count, DecisionsClient.maxRequestBytes)
        XCTAssertNotNil(prepared.offered["900"])
    }

    func testDecodeGroundReturnsOfferedTargetOrNilForNone() throws {
        let offered = ["2": control(2, "AXButton", "Save")]
        func reply(_ choice: String) -> Data {
            Data(#"{"answers":[{"type":"choice","name":"target","choice":"\#(choice)","confidence":0.9}]}"#.utf8)
        }
        XCTAssertEqual(try DecisionsClient.decodeGround(reply("2"), offered: offered)?.id, 2)
        XCTAssertNil(try DecisionsClient.decodeGround(reply("__none__"), offered: offered))
        XCTAssertThrowsError(try DecisionsClient.decodeGround(reply("7"), offered: offered))
        for payload in ["{}", "not json", #"{"answers":{}}"#, #"{"answers":[]}"#, #"{"answers":[{"type":"refusal","name":"target"}]}"#] {
            XCTAssertThrowsError(try DecisionsClient.decodeGround(Data(payload.utf8), offered: offered))
        }
    }

    func testGroundCallIsTextOnlyAndReturnsOCRRegion() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GroundProtocol.self]
        let client = DecisionsClient(apiKey: "selector-key", session: URLSession(configuration: config))
        let ocr = control(2, "AXStaticText", "Save", source: "ocr")
        let chosen = try await client.ground(action: "click", target: "Save", role: nil, candidates: [ocr], appName: "Test")
        XCTAssertEqual(chosen?.id, 2)
    }

    func testHTTP400RetainsValidationReasonAsServiceError() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RejectedRequestProtocol.self]
        let client = DecisionsClient(apiKey: "fixture-key", session: URLSession(configuration: config))
        do {
            _ = try await client.ground(action: "click", target: "Save", role: nil, candidates: [control(1, "AXButton")], appName: "Test")
            XCTFail("A rejected request must not become an action")
        } catch let error as DecisionsServiceError {
            XCTAssertEqual(error.status, 400)
            XCTAssertTrue(error.detail.contains("255"))
        } catch { XCTFail("Expected a non-recoverable service error") }
    }

    func testValidationArrayPreservesReasonWithoutEchoingInput() {
        let data = Data(#"{"detail":[{"msg":"Context limit exceeded","input":"private input"}]}"#.utf8)
        XCTAssertEqual(DecisionsClient.errorDetail(data, redacting: "key"), "Context limit exceeded")
    }

    func testServiceDiagnosticIsBoundedAndRedactsCredential() {
        let data = Data(#"{"error":{"message":"Too many choices for fixture-key"}}"#.utf8)
        XCTAssertEqual(DecisionsClient.errorDetail(data, redacting: "fixture-key"), "Too many choices for [redacted]")
        XCTAssertFalse(DecisionsClient.errorDetail(Data("not json".utf8), redacting: "").isEmpty)
    }
}

@MainActor
final class PlanStepTests: XCTestCase {
    func testActionsRequireTheirOwnFields() {
        XCTAssertEqual(try PlanStep.parse(["action": "type", "target": "Search", "role": "textField", "text": " Adele "]).get().text, " Adele ",
                       "Text is kept verbatim")
        XCTAssertThrowsError(try PlanStep.parse(["action": "type", "target": "Search"]).get())
        XCTAssertThrowsError(try PlanStep.parse(["action": "type", "text": "x"]).get())
        XCTAssertThrowsError(try PlanStep.parse(["action": "click", "target": NSNull()]).get())
        XCTAssertThrowsError(try PlanStep.parse(["action": "scroll", "direction": "left"]).get())
        XCTAssertThrowsError(try PlanStep.parse(["action": "drag"]).get())
        XCTAssertEqual(try PlanStep.parse(["action": "wait"]).get().action, "wait")
    }

    func testKeysAndShortcutsParseWithAliases() throws {
        let press = try PlanStep.parse(["action": "press", "key": "Cmd+Shift+Z"]).get()
        XCTAssertEqual(press.key, "z")
        XCTAssertEqual(press.modifiers, ["command", "shift"])
        XCTAssertEqual(try PlanStep.parse(["action": "press", "key": "return"]).get().modifiers, [])
        XCTAssertThrowsError(try PlanStep.parse(["action": "press", "key": "hyper+q"]).get())
        XCTAssertThrowsError(try PlanStep.parse(["action": "press", "key": "command+command+q"]).get())
        XCTAssertThrowsError(try PlanStep.parse(["action": "press", "key": "pageup"]).get())
    }

    func testExactMatchIgnoresCaseAndSpacingAndUsesRoleOnlyToBreakTies() {
        let pool = [control(1, "AXButton", "Play"), control(2, "AXRow", "Play"), control(3, "AXTextField", "What do you want to play?")]
        XCTAssertEqual(StepMatcher.exact(target: "what do  you want to play?", role: "textField", in: pool).map(\.id), [3])
        XCTAssertEqual(StepMatcher.exact(target: "Play", role: nil, in: pool).map(\.id), [1, 2], "Duplicates go to the Decisions API")
        XCTAssertEqual(StepMatcher.exact(target: "Play", role: "row", in: pool).map(\.id), [2])
        XCTAssertEqual(StepMatcher.exact(target: "What do you want to play?", role: "button", in: pool).map(\.id), [3],
                       "A wrong role never hides the only label match")
        XCTAssertTrue(StepMatcher.exact(target: "Pla", role: nil, in: pool).isEmpty, "Near misses go to the Decisions API")
    }

    func testNearTextSeparatesIdenticalControls() {
        func play(_ id: Int, _ row: String?) -> AccessibilityElement {
            var element = control(id, "AXButton", "Play")
            element.context = row
            return element
        }
        let pool = [play(1, "Hello · Adele"), play(2, "Skyfall · Adele"), play(3, nil)]
        XCTAssertEqual(StepMatcher.exact(target: "Play", role: "button", near: "skyfall", in: pool).map(\.id), [2])
        XCTAssertEqual(StepMatcher.exact(target: "Play", role: nil, near: "Rolling in the Deep", in: pool).map(\.id), [1, 2, 3],
                       "Unmatched nearby text never hides label matches")
        let prepared = try! DecisionsClient.groundRequest(action: "click", target: "Play", role: "button", near: "Skyfall",
                                                          candidates: Array(pool.prefix(2)), appName: "Spotify")
        let target = decisionQuestions(prepared.data)["target"]!
        XCTAssertTrue(decisionChoices(target)["2"]!.contains("Skyfall · Adele"), "The Decisions API sees each duplicate's context")
        XCTAssertTrue((target["instructions"] as! String).contains("near \"Skyfall\""))
    }

    func testPlannerScreenShowsContextForDuplicates() {
        var a = control(1, "AXButton", "Play"); a.context = "Hello · Adele"
        var b = control(2, "AXButton", "Play"); b.context = "Skyfall · Adele"
        let screen = CodexAgent.describe([a, b])
        XCTAssertTrue(screen.contains("button \"Play\" in \"Skyfall · Adele\""))
        XCTAssertEqual(screen.components(separatedBy: "\n").count, 2, "Context keeps duplicates distinct")
    }

    func testContextOnlyForRepeatedLabels() {
        var unique = control(3, "AXButton", "Shuffle"); unique.context = "Now playing bar"
        XCTAssertFalse(CodexAgent.describe([unique]).contains(" in \""), "A unique label needs no context")
    }

    func testIdenticalLabelsAskDecisionsToPickNotReject() throws {
        var a = control(1, "AXButton", "Play"); a.context = "Hello · Adele"
        var b = control(2, "AXButton", "Play"); b.context = "Skyfall · Adele"
        let prepared = try DecisionsClient.groundRequest(action: "click", target: "Play", role: "button", candidates: [a, b],
                                                         allExact: true, appName: "Spotify")
        let instructions = decisionQuestions(prepared.data)["target"]!["instructions"] as! String
        XCTAssertTrue(instructions.contains("Every element below has exactly that label"))
    }

    func testContainmentFindsPlannedTargetsOnNewScreens() {
        var row = control(1, "AXRow", "Skyfall"); row.context = "Skyfall Adele 4:46"
        let play = control(2, "AXButton", "Play Skyfall by Adele")
        let other = control(3, "AXButton", "Play Hello by Adele")
        let search = control(4, "AXTextField", "What do you want to play?", value: "Skyfall Adele")
        XCTAssertEqual(StepMatcher.containing(target: "Play Skyfall", near: "Adele", in: [row, play, other, search]).map(\.id), [2])
        XCTAssertEqual(StepMatcher.containing(target: "Skyfall", near: "Adele", in: [row, play, other, search]).map(\.id), [1, 2],
                       "Several containing matches go to the Decisions API as a short list")
        XCTAssertTrue(StepMatcher.containing(target: "Skyfall", near: nil, in: [search]).isEmpty, "A field's typed value isn't its label")
        XCTAssertTrue(StepMatcher.containing(target: "", near: "Adele", in: [row]).isEmpty)
    }

    func testFieldMatchesByLabelEvenWhenItShowsAValue() {
        let field = control(1, "AXTextField", "Search", value: "Frank Ocean")
        XCTAssertEqual(StepMatcher.exact(target: "Search", role: "textField", in: [field]).map(\.id), [1])
    }
}

private final class GroundProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        XCTAssertEqual(request.url?.host, "api.openai.com")
        XCTAssertEqual(request.url?.path, "/v1/decisions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer selector-key")
        let body = requestBody(request)
        XCTAssertEqual(Set(body.keys), ["model", "input", "questions"])
        XCTAssertEqual(body["model"] as? String, "gpt-6-luna")
        XCTAssertEqual(decisionState(body)["target"] as? String, "Save")
        XCTAssertTrue(decisionChoices(decisionQuestions(body)["target"]!)["2"]!.contains("(ocr text)"))
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"answers":[{"type":"choice","name":"target","choice":"2","confidence":0.9}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class RejectedRequestProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"error":{"message":"Choice accepts at most 255 options"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
