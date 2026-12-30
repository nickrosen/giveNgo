import XCTest
@testable import GiveNgo

final class ConsequentialActionTests: XCTestCase {
    private func element(_ role: String, _ label: String?, focused: Bool = false) -> AccessibilityElement {
        AccessibilityElement(id: 1, role: role, label: label, value: nil, enabled: true, actions: [], axElement: nil, focused: focused)
    }
    private func click(_ role: String, _ label: String, planned: String? = nil) -> Consequence? {
        ConsequentialAction.consequence(of: AgentDecision(operation: "CLICK", targetIndex: "1"), target: element(role, label), focused: nil,
                                        bundleID: nil, isTerminal: false, typedCommand: nil, planned: planned)
    }
    private func press(_ key: String, _ modifiers: [String] = [], focused: AccessibilityElement? = nil, bundleID: String? = nil,
                       terminal: Bool = false, typed: String? = nil, planned: String? = nil) -> Consequence? {
        ConsequentialAction.consequence(of: AgentDecision(operation: "KEY_PRESS", key: key, modifiers: modifiers), target: nil, focused: focused,
                                        bundleID: bundleID, isTerminal: terminal, typedCommand: typed, planned: planned)
    }

    func testButtonsThatSendDeleteOrBuy() {
        for label in ["Send", "Send Message", "Post", "Publish", "Submit"] { XCTAssertEqual(click("AXButton", label), .send, label) }
        for label in ["Delete", "Move to Trash", "Yes, delete", "Empty Trash…", "Remove", "Delete 3 Items"] { XCTAssertEqual(click("AXMenuItem", label), .delete, label) }
        for label in ["Buy Now", "Confirm and Pay", "Place your order", "Send Payment and Pay"] { XCTAssertEqual(click("AXButton", label), .purchase, label) }
        XCTAssertEqual(ConsequentialAction.consequence(of: AgentDecision(operation: "CLICK_TEXT", targetIndex: "1"), target: element("AXStaticText", "Send"),
                                                       focused: nil, bundleID: nil, isTerminal: false, typedCommand: nil, planned: nil), .send, "OCR text counts too")
    }

    func testOrdinaryControlsDoNotAsk() {
        for label in ["Inbox", "Sent", "New Post", "Reply", "Forward", "Cancel", "Don't Send", "Don’t Delete", "Undo Send", "Recently Deleted", "Search",
                      "Send to Back", "Play", "Display", "Order by date", "How to delete a file you no longer need"] {
            XCTAssertNil(click("AXButton", label), label)
        }
        XCTAssertNil(click("AXRow", "Send invoice to Ada"), "A message about sending isn't a command")
        XCTAssertNil(click("AXCell", "Trash"))
        XCTAssertNil(click("AXLink", "Trash"))
    }

    func testThePlannerCanAddAConfirmationButNotRemoveOne() {
        XCTAssertEqual(click("AXButton", "Go", planned: "send"), .send)
        XCTAssertEqual(click("AXButton", "Delete", planned: nil), .delete)
        XCTAssertEqual(click("AXButton", "Delete", planned: "none"), .delete)
        XCTAssertNil(ConsequentialAction.consequence(of: AgentDecision(operation: "SCROLL_DOWN"), target: nil, focused: nil, bundleID: nil,
                                                     isTerminal: false, typedCommand: nil, planned: "send"))
    }

    func testKeysThatSendOrDelete() {
        let messages = "com.apple.MobileSMS"
        XCTAssertEqual(press("return", focused: element("AXTextArea", "Message", focused: true), bundleID: messages), .send)
        XCTAssertNil(press("return", focused: element("AXTextField", "Search", focused: true), bundleID: messages))
        XCTAssertNil(press("return", focused: element("AXTextField", "Search"), bundleID: "com.spotify.client"))
        XCTAssertEqual(press("return", ["command"]), .send)
        XCTAssertEqual(press("d", ["command", "shift"], bundleID: "com.apple.mail"), .send)
        XCTAssertEqual(press("delete", ["command"]), .delete)
        XCTAssertNil(press("delete", focused: element("AXTextField", "Name", focused: true)), "Editing text")
        XCTAssertEqual(press("return", focused: element("AXButton", "Delete", focused: true)), .delete)
        XCTAssertNil(press("f", ["command"]))
    }

    func testTerminalCommandsThatDelete() {
        for command in ["rm -rf build", "cd x && rm a", "find . -name a -delete", "git reset --hard HEAD", "sudo rm a"] {
            XCTAssertEqual(press("return", terminal: true, typed: command), .delete, command)
        }
        for command in ["ls -la", "git status", "npm run format", "echo farm"] { XCTAssertNil(press("return", terminal: true, typed: command), command) }
    }

    func testStepsCarryOnlyKnownEffects() throws {
        func effect(_ value: Any) throws -> String? {
            try PlanStep.parse(["action": "press", "key": "return", "effect": value]).get().effect
        }
        XCTAssertEqual(try effect("send"), "send")
        XCTAssertNil(try effect("harmless"))
        XCTAssertNil(try effect(NSNull()))
    }

    @MainActor func testWithoutAnyoneToAskNothingIsAllowed() async throws {
        let target = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first.flatMap(AppTarget.make))
        let runner = TaskRunner(target: target, goal: "g", apiKey: "")
        let ask = ApprovalAsk(consequence: .send, appName: "Mail", action: "Click “Send”", details: [], mayHaveHappened: false)
        let allowed = try await runner.requestApproval(ask)
        XCTAssertFalse(allowed)
        XCTAssertTrue(ApprovalDeclined(ask: ask).localizedDescription.contains("wasn't done"))
    }
}
