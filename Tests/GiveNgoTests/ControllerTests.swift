import XCTest
import ApplicationServices
@testable import GiveNgo

@MainActor
final class ControllerTests: XCTestCase {
    func testTerminalTextWithLineBreaksIsDetected() {
        XCTAssertTrue(TaskRunner.submitsLines("cd foo\nrm -rf build"))
        XCTAssertTrue(TaskRunner.submitsLines("ls\r"))
        XCTAssertTrue(TaskRunner.submitsLines("ls\u{2028}pwd"))
        XCTAssertFalse(TaskRunner.submitsLines("git status --short"))
        XCTAssertFalse(TaskRunner.submitsLines(nil))
    }

    private func element(enabled: Bool = true) -> AccessibilityElement {
        AccessibilityElement(id: 1, role: "AXTextField", label: "Search", value: "", enabled: enabled,
                             actions: [], axElement: AXUIElementCreateSystemWide())
    }

    func testUnicodeTypingEventsHaveNoShortcutModifiers() throws {
        for character: Character in ["a", "é", "🎵"] {
            let (down, up) = try InputController.textEvents(for: character)
            XCTAssertEqual(down.flags, [])
            XCTAssertEqual(up.flags, [])
            var buffer = [UniChar](repeating: 0, count: 8)
            var count = 0
            down.keyboardGetUnicodeString(maxStringLength: buffer.count, actualStringLength: &count, unicodeString: &buffer)
            XCTAssertEqual(String(utf16CodeUnits: buffer, count: count), String(character))
        }
    }

    func testWindowSelectionIgnoresFrontmostTemporaryWindow() {
        let main = CGRect(x: -1200, y: 25, width: 1200, height: 800)
        let popup = CGRect(x: -700, y: 80, width: 200, height: 30)
        let selected = WindowSnapshot.selectWindow([(2, popup), (1, main)], focusedFrame: main)
        XCTAssertEqual(selected?.id, 1)
        XCTAssertEqual(selected?.frame, main)
    }

    func testWindowSelectionRejectsUnrelatedWindowWhenFocusedWindowIsUnavailable() {
        let other = CGRect(x: 0, y: 0, width: 200, height: 100)
        let focused = CGRect(x: 500, y: 100, width: 1200, height: 800)
        XCTAssertNil(WindowSnapshot.selectWindow([(2, other)], focusedFrame: focused))
        XCTAssertEqual(WindowSnapshot.selectWindow([(2, other)], focusedFrame: nil)?.id, 2)
    }

    /// Measured on macOS 27: an alert's window is 75 points larger on every side than its accessibility frame.
    func testAnAlertIsMatchedToItsOwnWindowNotTheOneBehindIt() {
        let parent = CGRect(x: 200, y: 425, width: 700, height: 492)
        let alertWindow = CGRect(x: 345, y: 548, width: 410, height: 246)
        let alert = CGRect(x: 420, y: 623, width: 260, height: 96)
        XCTAssertEqual(WindowSnapshot.selectWindow([(2, alertWindow), (1, parent)], focusedFrame: alert)?.id, 2)
        // A parent barely larger than the alert also surrounds it.
        let small = alertWindow.insetBy(dx: -10, dy: -10)
        XCTAssertEqual(WindowSnapshot.selectWindow([(1, small), (2, alertWindow)], focusedFrame: alert)?.id, 2)
        XCTAssertNil(WindowSnapshot.selectWindow([(1, parent)], focusedFrame: alert))
    }

    @MainActor
    func testReadingStartsOverWhenTheWindowChanges() async throws {
        var reads = 0
        let result = try await WindowChanged.retrying(interval: 1, check: {}) { () async throws -> String in
            reads += 1
            if reads < 3 { throw WindowChanged(message: "changed") }
            return "alert"
        }
        XCTAssertEqual(result, "alert")
        XCTAssertEqual(reads, 3)
    }

    @MainActor
    func testReadingStopsForAWindowThatNeverSettlesAndForOtherErrors() async {
        var reads = 0
        do {
            _ = try await WindowChanged.retrying(limit: 0, interval: 1, check: {}) { () async throws -> Int in
                reads += 1; throw WindowChanged(message: "changed")
            }
            XCTFail("expected an error")
        } catch { XCTAssertTrue(error is WindowChanged) }
        XCTAssertEqual(reads, 3)

        reads = 0
        do {
            _ = try await WindowChanged.retrying(interval: 1, check: {}) { () async throws -> Int in
                reads += 1; throw ControllerError.invalid("focus lost")
            }
            XCTFail("expected an error")
        } catch { XCTAssertTrue(error is ControllerError) }
        XCTAssertEqual(reads, 1)
    }

    func testRejectsMissingTextAndInvalidTargets() {
        XCTAssertThrowsError(try AgentDecision(operation: "TYPE_TEXT", targetIndex: "1").validate(elements: [element()], hasScreenshot: false))
        XCTAssertThrowsError(try AgentDecision(operation: "CLICK", targetIndex: "2").validate(elements: [element()], hasScreenshot: false))
        XCTAssertThrowsError(try AgentDecision(operation: "CLICK", targetIndex: "1").validate(elements: [element(enabled: false)], hasScreenshot: false))
    }

    func testTextCannotTargetNonEditableControls() {
        let button = AccessibilityElement(id: 1, role: "AXButton", label: "Play", value: nil,
            enabled: true, actions: [], axElement: AXUIElementCreateSystemWide())
        XCTAssertThrowsError(try AgentDecision(operation: "TYPE_TEXT", targetIndex: "1", textValue: "hello")
            .validate(elements: [button], hasScreenshot: false))
    }

    func testVisualActionsRequireImageAndBoundedCoordinates() throws {
        let decision = AgentDecision(operation: "CLICK", x: 0.2, y: 0.8)
        try decision.validate(elements: [], hasScreenshot: true)
        XCTAssertThrowsError(try decision.validate(elements: [], hasScreenshot: false))
        XCTAssertThrowsError(try AgentDecision(operation: "CLICK", x: 1.1, y: 0.8).validate(elements: [], hasScreenshot: true))
        XCTAssertThrowsError(try AgentDecision(operation: "CLICK", x: 0.5).validate(elements: [], hasScreenshot: true))
    }

    func testShortcutValidation() throws {
        try AgentDecision(operation: "KEY_PRESS", key: "f3").validate(elements: [], hasScreenshot: false)
        XCTAssertThrowsError(try AgentDecision(operation: "KEY_PRESS", key: "shell").validate(elements: [], hasScreenshot: false))
        XCTAssertThrowsError(try AgentDecision(operation: "KEY_PRESS", key: "a", modifiers: ["invalid"]).validate(elements: [], hasScreenshot: false))
    }

    func testOCRLabelsCannotBecomeClickTargetsWithoutVisualGrounding() {
        let label = AccessibilityElement(id: 1, role: "AXStaticText", label: "Search", value: nil, enabled: true, actions: [], axElement: nil)
        XCTAssertThrowsError(try AgentDecision(operation: "CLICK", targetIndex: "1").validate(elements: [label], hasScreenshot: false))
        XCTAssertThrowsError(try AgentDecision(operation: "CLICK", targetIndex: "1", x: 0.5, y: 0.5).validate(elements: [label], hasScreenshot: true))
    }

    func testCoordinatesOnDisplayLeftOfPrimary() {
        let snapshot = WindowSnapshot(windowID: 1, frame: CGRect(x: -1920, y: 100, width: 1000, height: 800), image: nil)
        XCTAssertEqual(snapshot.point(x: 0, y: 0), CGPoint(x: -1920, y: 100))
        XCTAssertEqual(snapshot.point(x: 1, y: 1), CGPoint(x: -921, y: 899))
        XCTAssertTrue(snapshot.frame.contains(snapshot.point(x: 1, y: 1)))
    }

    func testOCRTextUsesExplicitClickTextRatherThanPretendingToBeAButton() throws {
        let text = AccessibilityElement(id: 10, role: "AXStaticText", label: "Save", value: nil,
            enabled: true, actions: [], axElement: nil, frame: CGRect(x: 20, y: 20, width: 40, height: 20), source: "ocr")
        XCTAssertNil(DecisionsClient.targets([text])["CLICK"])
        XCTAssertNil(DecisionsClient.targets([text])["TYPE_TEXT"])
        XCTAssertNotNil(DecisionsClient.targets([text])["CLICK_TEXT"]?["10"])
        try AgentDecision(operation: "CLICK_TEXT", targetIndex: "10").validate(elements: [text], hasScreenshot: false)
        XCTAssertThrowsError(try AgentDecision(operation: "CLICK_TEXT", targetIndex: "1").validate(elements: [element()], hasScreenshot: false))
    }
}
