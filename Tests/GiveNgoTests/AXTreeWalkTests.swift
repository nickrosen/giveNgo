import XCTest
import ApplicationServices
@testable import GiveNgo

/// A window made of handles: application elements for made-up process ids, never messaged.
private final class FakeTree: AXNodeSource {
    private var nodes: [pid_t: AXNodeInfo] = [:]
    private var kids: [pid_t: [AXUIElement]] = [:]
    var visibleRows: [pid_t: [AXUIElement]] = [:]
    var silent: Set<pid_t> = []
    private(set) var reads = 0
    private(set) var childrenAskedWithRole: [String] = []
    private var next: pid_t = 900_000

    static func key(_ element: AXUIElement) -> pid_t { var pid: pid_t = 0; AXUIElementGetPid(element, &pid); return pid }

    func add(_ role: String, _ title: String, frame: CGRect? = nil) -> AXUIElement {
        let element = add(role, frame: frame)
        nodes[next]?.title = title
        return element
    }

    func add(_ role: String, value: String? = nil, roleDescription: String? = nil,
             frame: CGRect? = nil, _ children: [AXUIElement] = []) -> AXUIElement {
        next += 1
        nodes[next] = AXNodeInfo(role: role, roleDescription: roleDescription, value: value, frame: frame)
        kids[next] = children
        return AXUIElementCreateApplication(next)
    }

    func info(of element: AXUIElement, withChildren: Bool) -> AXNodeResult {
        reads += 1
        let key = Self.key(element)
        if silent.contains(key) { return .noAnswer }
        guard var info = nodes[key] else { return .gone }
        if withChildren { info.children = kids[key]; childrenAskedWithRole.append(info.role) }
        return .info(info)
    }
    func actions(of element: AXUIElement) -> [String] { [] }
    func visibleChildren(of element: AXUIElement) -> [AXUIElement]? { visibleRows[Self.key(element)] }
    func children(of element: AXUIElement) -> (elements: [AXUIElement], capped: Bool) { (kids[Self.key(element)] ?? [], false) }
}

final class AXTreeWalkTests: XCTestCase {
    private let window = CGRect(x: 0, y: 0, width: 1000, height: 800)

    private func row(_ tree: FakeTree, _ texts: [String], frame: CGRect? = nil) -> AXUIElement {
        tree.add("AXRow", roleDescription: "table row", frame: frame, [
            tree.add("AXCell", roleDescription: "cell", texts.map { tree.add("AXStaticText", value: $0, roleDescription: "text") })
        ])
    }

    private func mailWindow(_ tree: FakeTree, mailboxes: Int, messages: Int) -> AXUIElement {
        let sidebar = tree.add("AXScrollArea", [tree.add("AXOutline", (0..<mailboxes).map { row(tree, ["Mailbox \($0)"]) })])
        let list = tree.add("AXScrollArea", [tree.add("AXTable", (0..<messages).map { row(tree, ["Sender \($0)", "Subject \($0)"]) })])
        let body = tree.add("AXScrollArea", [tree.add("AXWebArea", [tree.add("AXStaticText", value: "Message body")])])
        return tree.add("AXWindow", frame: window, [tree.add("AXSplitGroup", [sidebar, tree.add("AXSplitGroup", [list, body])])])
    }

    private func finish(_ walk: inout AXTreeWalk) { walk.run(until: .distantFuture) }

    func testALongSidebarDoesNotStarveOtherPanes() {
        let tree = FakeTree()
        // Far more sidebar than the walk's limit lets it read.
        var walk = AXTreeWalk(roots: [mailWindow(tree, mailboxes: 2000, messages: 20)], window: window, source: tree)
        finish(&walk)
        XCTAssertFalse(walk.complete, "Reading stopped at the limit")
        let texts = walk.elements().compactMap(\.value) + walk.elements().compactMap(\.context)
        XCTAssertTrue(texts.contains { $0.contains("Sender 19") }, "The whole message list was read")
        XCTAssertTrue(texts.contains("Message body"))
        XCTAssertTrue(texts.contains { $0.contains("Mailbox 0") })
    }

    func testAWalkResumesWhereItStopped() {
        let tree = FakeTree()
        var walk = AXTreeWalk(roots: [mailWindow(tree, mailboxes: 5, messages: 5)], window: window, source: tree)
        walk.run(until: .distantPast)
        XCTAssertEqual(tree.reads, 0)
        XCTAssertFalse(walk.finished)
        XCTAssertFalse(walk.complete)
        finish(&walk)
        XCTAssertTrue(walk.finished)
        XCTAssertTrue(walk.complete)
        XCTAssertEqual(tree.reads, walk.visited, "Nothing is read twice")
    }

    func testElementsKeepReadingOrderAcrossPanes() {
        let tree = FakeTree()
        let left = tree.add("AXScrollArea", [tree.add("AXButton", "A"), tree.add("AXButton", "B")])
        let right = tree.add("AXScrollArea", [tree.add("AXButton", "C"), tree.add("AXButton", "D")])
        var walk = AXTreeWalk(roots: [tree.add("AXWindow", [tree.add("AXSplitGroup", [left, right]), tree.add("AXButton", "E")])],
                              window: window, source: tree)
        finish(&walk)
        XCTAssertEqual(walk.elements().map(\.displayLabel), ["A", "B", "C", "D", "E"])
        XCTAssertEqual(walk.elements().map(\.id), [1, 2, 3, 4, 5])
    }

    func testRowsScrolledOutOfViewAreSkippedWithTheirContents() {
        let tree = FakeTree()
        let area = CGRect(x: 0, y: 100, width: 200, height: 100)
        let rows = (0..<50).map { row(tree, ["Row \($0)"], frame: CGRect(x: 0, y: 100 + Double($0) * 25, width: 200, height: 25)) }
        let scroll = tree.add("AXScrollArea", frame: area, [tree.add("AXOutline", frame: CGRect(x: 0, y: 100, width: 200, height: 1250), rows)])
        var walk = AXTreeWalk(roots: [tree.add("AXWindow", frame: window, [scroll])], window: window, source: tree)
        finish(&walk)
        XCTAssertEqual(walk.elements().filter { $0.role == "AXRow" }.count, 4, "Clipped to the scroll area, not just the window")
        XCTAssertEqual(walk.skipped, 46)
        XCTAssertTrue(walk.complete, "Skipping what isn't visible doesn't make a read partial")
    }

    func testSheetsOutsideTheirParentAreStillRead() {
        let tree = FakeTree()
        let sheet = tree.add("AXSheet", frame: CGRect(x: 300, y: 300, width: 200, height: 100),
                             [tree.add("AXButton", "Save", frame: CGRect(x: 310, y: 310, width: 50, height: 20))])
        let scroll = tree.add("AXScrollArea", frame: CGRect(x: 0, y: 0, width: 100, height: 100), [sheet])
        var walk = AXTreeWalk(roots: [tree.add("AXWindow", frame: window, [scroll])], window: window, source: tree)
        finish(&walk)
        XCTAssertEqual(walk.elements().map(\.displayLabel), ["Save"])
    }

    func testListsReadOnlyTheirVisibleRows() {
        let tree = FakeTree()
        let rows = (0..<500).map { row(tree, ["Row \($0)"]) }
        let table = tree.add("AXTable", rows)
        tree.visibleRows[FakeTree.key(table)] = Array(rows[100..<110])
        var walk = AXTreeWalk(roots: [tree.add("AXWindow", [tree.add("AXScrollArea", [table])])], window: window, source: tree)
        finish(&walk)
        XCTAssertEqual(walk.elements().filter { $0.role == "AXRow" }.count, 10)
        XCTAssertFalse(tree.childrenAskedWithRole.contains("AXTable"), "A long list isn't asked for every row")
    }

    func testRowContextIsTheRowsTextNotItsRoleNames() {
        let tree = FakeTree()
        var walk = AXTreeWalk(roots: [tree.add("AXWindow", [tree.add("AXTable", [row(tree, ["Ada", "Lunch?"])])])], window: window, source: tree)
        finish(&walk)
        XCTAssertEqual(walk.elements().first { $0.role == "AXRow" }?.context, "Ada · Lunch?")
    }

    func testAnUnansweredPartMakesTheReadIncomplete() {
        let tree = FakeTree()
        let slow = tree.add("AXGroup")
        tree.silent = [FakeTree.key(slow)]
        var walk = AXTreeWalk(roots: [tree.add("AXWindow", [slow, tree.add("AXButton", "OK")])], window: window, source: tree)
        finish(&walk)
        XCTAssertTrue(walk.finished)
        XCTAssertFalse(walk.complete)
        XCTAssertEqual(walk.elements().map(\.displayLabel), ["OK"])
    }
}

/// Shows part of its screen until asked for a fuller one.
@MainActor
private final class PartialLayer: ActionLayer {
    var recovery: ScreenReading?
    var stepComplete = true
    private(set) var recoveries = 0
    private(set) var screens = 0
    private func text(_ value: String) -> [AccessibilityElement] {
        [AccessibilityElement(id: 1, role: "AXStaticText", label: value, value: nil, enabled: true, actions: [], axElement: nil)]
    }
    init(recovers: Bool) {
        if recovers { recovery = ScreenReading(elements: text("Full window")) }
    }
    func currentElements() async throws -> [AccessibilityElement] { text("Part") }
    func currentScreen() async throws -> ScreenReading {
        screens += 1
        return ScreenReading(elements: text("Part \(screens)"), complete: false)
    }
    func recoverScreen() async throws -> ScreenReading? { recoveries += 1; return recovery }
    func perform(step: PlanStep) async throws -> StepOutcome {
        StepOutcome(status: "verified", detail: "ok", elements: text("Quick read"), complete: stepComplete)
    }
}

@MainActor
private final class Script: Planner {
    var turns: [(String, String)]
    private(set) var inputs: [String] = []
    private(set) var tools: [[String]] = []
    init(_ turns: [(String, String)]) { self.turns = turns }
    func respond(model: String, instructions: String, input: [[String: Any]], tools: [[String: Any]], effort: String) async throws -> CodexResponse {
        self.tools.append(tools.compactMap { $0["name"] as? String })
        inputs.append(String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self))
        guard !turns.isEmpty else { throw URLError(.notConnectedToInternet) }
        let (name, arguments) = turns.removeFirst()
        return CodexResponse(output: [["type": "function_call", "call_id": "c\(inputs.count)", "name": name, "arguments": arguments]])
    }
}

@MainActor
final class IncompleteScreenTests: XCTestCase {
    private let tier = PlannerTier(model: "m", effort: "none")
    private let giveUp = ("fail", #"{"reason":"Not on screen."}"#)
    private let click = ("act", #"{"finishes_task":false,"summary":"s","steps":[{"action":"click","target":"Inbox"}]}"#)

    func testPlannerIsToldTheScreenIsIncomplete() async throws {
        let planner = Script([("done", #"{"summary":"ok"}"#)])
        _ = try await CodexAgent(planner: planner, tier: tier).run(goal: "g", appName: "Mail", layer: PartialLayer(recovers: true))
        XCTAssertTrue(planner.inputs[0].contains("Incomplete"))
        XCTAssertFalse(CodexAgent.describe([]).contains("Incomplete"))
    }

    func testGivingUpOnAPartialScreenGetsOneFullerRead() async throws {
        let planner = Script([giveUp, ("done", #"{"summary":"Found it."}"#)])
        let layer = PartialLayer(recovers: true)
        let outcome = try await CodexAgent(planner: planner, tier: tier).run(goal: "g", appName: "Mail", layer: layer)
        XCTAssertEqual(outcome, .done("Found it."))
        XCTAssertEqual(layer.recoveries, 1)
        XCTAssertTrue(planner.inputs[1].contains("Full window"))
        XCTAssertFalse(planner.inputs[1].contains("Part 1"), "The partial screen is replaced")
    }

    func testGivingUpAgainIsAccepted() async throws {
        let layer = PartialLayer(recovers: true)
        layer.recovery?.complete = false
        let outcome = try await CodexAgent(planner: Script([giveUp, giveUp]), tier: tier).run(goal: "g", appName: "Mail", layer: layer)
        XCTAssertEqual(outcome, .failed("Not on screen."))
        XCTAssertEqual(layer.recoveries, 1)
    }

    func testGivingUpOnACompleteScreenIsAcceptedImmediately() async throws {
        let layer = PartialLayer(recovers: true)
        let outcome = try await CodexAgent(planner: Script([click, giveUp]), tier: tier).run(goal: "g", appName: "Mail", layer: layer)
        XCTAssertEqual(outcome, .failed("Not on screen."))
        XCTAssertEqual(layer.recoveries, 0, "The step's own read covered the window")
    }

    func testPlannerGetsAFullerReadAfterAStepReadOnlyPart() async throws {
        let planner = Script([click, ("done", #"{"summary":"ok"}"#)])
        let layer = PartialLayer(recovers: true)
        layer.stepComplete = false
        _ = try await CodexAgent(planner: planner, tier: tier).run(goal: "g", appName: "Mail", layer: layer)
        XCTAssertTrue(planner.inputs[1].contains("Part 2"))
        XCTAssertFalse(planner.inputs[1].contains("Quick read"))
    }

    func testPanesShareTheTextBudget() {
        func text(_ id: Int, pane: Int) -> AccessibilityElement {
            AccessibilityElement(id: id, role: "AXStaticText", label: "Pane \(pane) text \(id)", value: nil, enabled: true, actions: [], axElement: nil, pane: pane)
        }
        let screen = CodexAgent.describe((1...100).map { text($0, pane: 0) } + (101...110).map { text($0, pane: 1) })
        XCTAssertEqual(screen.components(separatedBy: "Pane 1 text").count - 1, 10)
        XCTAssertEqual(screen.components(separatedBy: "Pane 0 text").count - 1, CodexAgent.maxContextLines - 10)
    }
}

@MainActor
final class PlannerMemoryTests: XCTestCase {
    private let tier = PlannerTier(model: "m", effort: "none")
    private func click(_ notes: String) -> (String, String) {
        ("act", #"{"notes":"\#(notes)","finishes_task":false,"summary":"s","steps":[{"action":"click","target":"Inbox"}]}"#)
    }

    func testNotesOutliveTheScreenTheyCameFrom() async throws {
        let planner = Script([click("Work: Ada"), click("Home: Bob"), ("done", #"{"summary":"Both."}"#)])
        let layer = PartialLayer(recovers: false)
        layer.stepComplete = false
        _ = try await CodexAgent(planner: planner, tier: tier).run(goal: "g", appName: "Mail", layer: layer)
        XCTAssertFalse(planner.inputs[2].contains("Part 1"), "Old screens are dropped")
        XCTAssertTrue(planner.inputs[2].contains("Work: Ada"))
        XCTAssertTrue(planner.inputs[2].contains("Home: Bob"))
    }

    func testRunningOutOfTurnsAsksForAnAnswerInsteadOfFailing() async throws {
        let turns = Array(repeating: click("n"), count: CodexAgent.maxTurns) + [("done", #"{"summary":"Two of three."}"#)]
        let planner = Script(turns)
        let outcome = try await CodexAgent(planner: planner, tier: tier).run(goal: "g", appName: "Mail", layer: PartialLayer(recovers: false))
        XCTAssertEqual(outcome, .done("Two of three."))
        XCTAssertEqual(planner.tools.last, ["done", "fail"], "Only a result can be reported at the end")
        XCTAssertTrue(planner.tools.dropLast().allSatisfy { $0.contains("act") })
    }

    func testNothingIsPerformedAfterTheLastTurn() async throws {
        let planner = Script(Array(repeating: click("n"), count: CodexAgent.maxTurns + 1))
        let outcome = try await CodexAgent(planner: planner, tier: tier).run(goal: "g", appName: "Mail", layer: PartialLayer(recovers: false))
        XCTAssertEqual(outcome, .failed("Stopped after \(CodexAgent.maxTurns) planning turns without finishing."))
    }

    func testLongAnswersAreNotCutShort() async throws {
        let answer = String(repeating: "a", count: 1500)
        let outcome = try await CodexAgent(planner: Script([("done", #"{"summary":"\#(answer)"}"#)]), tier: tier)
            .run(goal: "g", appName: "Mail", layer: PartialLayer(recovers: false))
        XCTAssertEqual(outcome, .done(answer))
    }
}

@MainActor
final class FinalCheckTests: XCTestCase {
    private let tier = PlannerTier(model: "m", effort: "none")
    private let finish = ("act", #"{"notes":"","finishes_task":true,"summary":"Dark mode is on.","steps":[{"action":"click","target":"Dark"}]}"#)

    func testAWrongResultCanBeFixedBeforeReporting() async throws {
        let planner = Script([finish, finish, ("done", #"{"summary":"Dark mode is on now."}"#)])
        let outcome = try await CodexAgent(planner: planner, tier: tier).run(goal: "g", appName: "App", layer: PartialLayer(recovers: false))
        XCTAssertEqual(outcome, .done("Dark mode is on now."))
        XCTAssertEqual(planner.inputs.count, 3)
    }

    func testAFailedCheckSaysSoInsteadOfClaimingSuccessOrFailure() async throws {
        let outcome = try await CodexAgent(planner: Script([finish]), tier: tier).run(goal: "g", appName: "App", layer: PartialLayer(recovers: false))
        guard case .done(let text) = outcome else { return XCTFail("The steps did run") }
        XCTAssertTrue(text.contains("couldn't check"))
        XCTAssertTrue(text.contains("Dark mode is on."))
    }

    func testAnErrorBeforeTheTaskFinishesIsStillAnError() async {
        do {
            _ = try await CodexAgent(planner: Script([]), tier: tier).run(goal: "g", appName: "App", layer: PartialLayer(recovers: false))
            XCTFail("Nothing ran")
        } catch {}
    }
}
