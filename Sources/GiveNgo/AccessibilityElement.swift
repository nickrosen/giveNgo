import ApplicationServices

struct AccessibilityElement {
    var id: Int
    let role: String
    let label: String?
    let value: String?
    let enabled: Bool
    let actions: [String]
    let axElement: AXUIElement?
    var frame: CGRect? = nil
    var focused: Bool = false
    var source: String = "accessibility"
    /// Text around the element (its row or list item) that tells identical controls apart.
    var context: String? = nil
    /// A stable page selector (e.g. data-testid) when read through a debugging connection.
    var selector: String? = nil
    /// "window/element" for an element arc-cua read: arc's element ids are stable while the element exists,
    /// within one window. `actions` then holds arc's action names (CLICK, TYPE_TEXT…), not accessibility actions.
    var driverID: String? = nil
    /// The part of the window it was read from (sidebar, list, content), so one part's text can't crowd out another's.
    var pane: Int? = nil

    /// The ids of up to `limit` elements, taken from each pane in turn, in order within a pane.
    static func share(of elements: [AccessibilityElement], limit: Int) -> Set<Int> {
        guard elements.count > limit else { return Set(elements.map(\.id)) }
        var panes: [Int?: ArraySlice<AccessibilityElement>] = [:]
        var order: [Int?] = []
        for element in elements {
            if panes[element.pane] == nil { order.append(element.pane) }
            panes[element.pane, default: []].append(element)
        }
        var chosen: Set<Int> = []
        while chosen.count < limit, !order.isEmpty {
            for pane in order where chosen.count < limit {
                if let element = panes[pane]?.popFirst() { chosen.insert(element.id) }
            }
            order.removeAll { panes[$0]?.isEmpty != false }
        }
        return chosen
    }

    /// The id arc-cua's tools take for this element ("ax_14").
    var driverElementID: String? { driverID.map { String($0.split(separator: "/").last ?? Substring($0)) } }

    /// Preserve outcome evidence alongside actionable controls when trimming a screen.
    var isOutcomeEvidence: Bool {
        let text = displayLabel.lowercased()
        return text.hasPrefix("now playing") || text == "pause" ||
            ["AXProgressIndicator", "AXStatus"].contains(role)
    }

    var displayRole: String {
        let clean = role.replacingOccurrences(of: "AX", with: "")
        return clean.prefix(1).lowercased() + clean.dropFirst()
    }

    var displayLabel: String {
        label ?? value ?? "(unlabeled)"
    }

    func compactDescription() -> String {
        var parts = "[\(id)] \(displayRole) \"\(displayLabel)\""
        if let v = value, v != label, !v.isEmpty {
            parts += " · \(v)"
        }
        return parts
    }

    func screenFrame() -> CGRect? {
        if let frame { return frame }
        guard let ax = axElement else { return nil }
        var pos: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXPositionAttribute as CFString, &pos) == .success,
              AXUIElementCopyAttributeValue(ax, kAXSizeAttribute as CFString, &size) == .success,
              let pos, let size,
              CFGetTypeID(pos) == AXValueGetTypeID(),
              CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(pos as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: point, size: dimensions)
    }
}
