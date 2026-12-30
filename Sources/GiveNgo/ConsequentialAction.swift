import Foundation

/// What an action does that can't be taken back.
enum Consequence: String, CaseIterable {
    case send, delete, purchase

    var verb: String {
        switch self {
        case .send: return "send or post something"
        case .delete: return "delete something"
        case .purchase: return "spend money"
        }
    }
}

/// An action the user must allow before it runs.
struct ApprovalAsk: Equatable {
    let consequence: Consequence
    let appName: String
    /// The input about to be sent, e.g. `Click “Send”`.
    let action: String
    /// What the user needs to judge it: nearby text, and what the task typed.
    let details: [String]
    /// This exact action already ran once in the task, without a visible result.
    let mayHaveHappened: Bool
}

struct ApprovalDeclined: LocalizedError {
    let ask: ApprovalAsk
    var errorDescription: String? { "Stopped: you didn't allow “\(ask.action)” in \(ask.appName), so it wasn't done." }
}

/// Decides, from the control and key actually about to be used, whether an action sends, deletes or buys.
/// The planner may flag more (`effect` on a step), but nothing it says can clear an action found here.
enum ConsequentialAction {
    /// Words that name the effect wherever they are in a short button label ("Confirm and Pay", "Move to Trash").
    private static let anywhere: [Consequence: Set<String>] = [
        .send: ["send", "resend", "publish", "tweet"],
        .delete: ["delete", "erase", "trash", "uninstall"],
        .purchase: ["buy", "purchase", "pay"],
    ]
    /// Words that are often something else ("New post", "How to subscribe"), so they only count at the start.
    private static let leading: [Consequence: Set<String>] = [
        .send: ["post", "submit"],
        .delete: ["remove", "discard"],
        .purchase: ["subscribe", "donate"],
    ]
    private static let phrases: [Consequence: [String]] = [
        .delete: ["move to bin", "empty bin"],
        .purchase: ["place order", "place your order", "order now", "complete order", "confirm order"],
    ]
    /// Labels that back out of the effect they name.
    private static let negations: Set<String> = ["don't", "dont", "cancel", "undo", "keep", "stop", "never", "not"]
    /// Content and navigation, not commands: a message titled "Send invoice" or a mailbox called "Trash".
    private static let contentRoles: Set<String> = [
        "AXRow", "AXCell", "AXOutlineRow", "AXTableRow", "AXOutline", "AXTable", "AXList", "AXWebArea", "AXTextField", "AXTextArea",
        "AXComboBox", "AXTab", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXDisclosureTriangle", "AXSwitch", "AXSlider",
    ]
    private static let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]
    /// Apps where Return in the message field sends it.
    private static let messaging: Set<String> = [
        "com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "net.whatsapp.WhatsApp", "ru.keepcoder.Telegram", "com.tdesktop.Telegram",
        "com.hnc.Discord", "org.whispersystems.signal-desktop", "com.microsoft.teams2", "com.facebook.archon",
    ]

    static func consequence(ofLabel label: String) -> Consequence? {
        let words = label.lowercased().replacingOccurrences(of: "’", with: "'")
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
        guard let first = words.first, words.count <= 6, !negations.contains(first) else { return nil }
        let text = words.joined(separator: " ")
        // Arranging objects in a drawing.
        guard !["send to back", "send backward", "send backwards"].contains(text) else { return nil }
        // The costliest reading wins: "Send Payment" and "Pay and Send" both buy.
        for consequence in [Consequence.purchase, .delete, .send] {
            if !anywhere[consequence, default: []].isDisjoint(with: words) || leading[consequence, default: []].contains(first)
                || phrases[consequence, default: []].contains(where: text.contains) { return consequence }
        }
        return nil
    }

    /// `typedCommand` is what the task typed into a terminal and hasn't run yet.
    static func consequence(of decision: AgentDecision, target: AccessibilityElement?, focused: AccessibilityElement?, bundleID: String?,
                            isTerminal: Bool, typedCommand: String?, planned: String?) -> Consequence? {
        switch decision.operation {
        case "CLICK", "CLICK_TEXT", "DOUBLE_CLICK":
            // A link just called "Trash" opens that folder.
            let opensTrash = target?.role == "AXLink" && target?.displayLabel.lowercased() == "trash"
            if let target, !contentRoles.contains(target.role), !opensTrash, let found = consequence(ofLabel: target.displayLabel) { return found }
        case "KEY_PRESS":
            let key = decision.key?.lowercased() ?? "", modifiers = Set(decision.modifiers ?? [])
            if isTerminal {
                if key == "return", let typedCommand, deletes(command: typedCommand) { return .delete }
            } else {
                let editing = focused.map { editableRoles.contains($0.role) } ?? false
                if key == "delete", !editing { return .delete }
                if key == "return", modifiers.contains("command") { return .send }
                if key == "return", modifiers.isEmpty, messaging.contains(bundleID ?? ""), !isSearch(focused) { return .send }
                if key == "d", modifiers == ["command", "shift"], bundleID == "com.apple.mail" { return .send }
                if key == "return", let focused, !contentRoles.contains(focused.role), let found = consequence(ofLabel: focused.displayLabel) { return found }
            }
        default: return nil
        }
        return planned.flatMap(Consequence.init(rawValue:))
    }

    private static func isSearch(_ field: AccessibilityElement?) -> Bool {
        guard let label = field?.label?.lowercased() else { return false }
        return ["search", "find", "filter", "jump to"].contains { label.contains($0) }
    }

    static func deletes(command: String) -> Bool {
        let words = command.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" }.map(String.init)
        if !Set(words).isDisjoint(with: ["rm", "rmdir", "unlink", "shred", "dd", "mkfs", "srm", "-delete"]) { return true }
        let text = words.joined(separator: " ")
        return ["git clean", "git reset --hard", "diskutil erase", "drop table", "drop database"].contains { text.contains($0) }
    }
}
