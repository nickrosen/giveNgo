import ApplicationServices
import Foundation

/// One read of a window. `complete` is false when time or a limit ran out with parts of it still unread.
struct ScreenReading {
    let elements: [AccessibilityElement]
    var complete = true
}

/// What the walk needs to know about one element.
struct AXNodeInfo {
    var role = ""
    var title: String?
    var description: String?
    var roleDescription: String?
    var value: String?
    var enabled = true
    var focused = false
    /// Nil when the element reports no usable position or size.
    var frame: CGRect?
    /// Nil when they weren't asked for.
    var children: [AXUIElement]?
}

enum AXNodeResult {
    case info(AXNodeInfo)
    /// The element no longer exists; nothing is missing without it.
    case gone
    /// The app didn't answer in time, so this part of the window is unread.
    case noAnswer
}

/// Where the walk reads elements from: the running app, or a fake tree in tests.
protocol AXNodeSource {
    func info(of element: AXUIElement, withChildren: Bool) -> AXNodeResult
    func actions(of element: AXUIElement) -> [String]
    /// The rows or items a list has on screen; nil when it can't say.
    func visibleChildren(of element: AXUIElement) -> [AXUIElement]?
    /// Children read separately, `capped` when there were more than one read takes.
    func children(of element: AXUIElement) -> (elements: [AXUIElement], capped: Bool)
}

@MainActor
enum AXTreeWalker {
    /// For reads repeated while the screen settles.
    nonisolated static let quickBudget: TimeInterval = 0.8
    /// For screens the planner decides from, and for controls a quick read didn't reach.
    nonisolated static let fullBudget: TimeInterval = 3
    /// Once per task, before accepting that a screen read only in part can't be worked with.
    nonisolated static let recoveryBudget: TimeInterval = 6
    /// The walk runs on the main thread; it pauses this often so the interface, and Stop, stay responsive.
    private static let slice: TimeInterval = 0.1

    static func walk(target: AppTarget, timeBudget: TimeInterval = quickBudget) async throws -> ScreenReading {
        let start = Date()
        let deadline = start.addingTimeInterval(timeBudget)
        AXUIElementSetMessagingTimeout(target.appElement, 0.1)
        var focused: CFTypeRef?
        AXUIElementCopyAttributeValue(target.appElement, kAXFocusedWindowAttribute as CFString, &focused)
        let root: AXUIElement
        if let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() {
            root = focused as! AXUIElement
        } else { root = target.appElement }
        let window = WindowSnapshot.frontWindow(pid: target.pid)?.frame

        func read(_ roots: [AXUIElement]) async throws -> AXTreeWalk {
            var walk = AXTreeWalk(roots: roots, window: window, source: LiveAXSource())
            while true {
                walk.run(until: min(deadline, Date().addingTimeInterval(slice)))
                guard !walk.finished, Date() < deadline else { return walk }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
        }
        var walk = try await read([root])
        if walk.elementCount == 0 {
            let windows = WindowSnapshot.axWindows(of: target.appElement)
            if !windows.isEmpty { walk = try await read(windows) }
        }
        let elements = walk.elements()
        Log.info("AXWalk: \(elements.count) elements for \(target.name) visited=\(walk.visited) offscreen_skipped=\(walk.skipped) panes=\(walk.paneSizes) complete=\(walk.complete) ms=\(Int(Date().timeIntervalSince(start) * 1000))")
        return ScreenReading(elements: elements, complete: walk.complete)
    }
}

/// Reads what is on screen in a window. Its panes (sidebar, list, content) take turns, the least-read one next,
/// so when time runs out every pane has been read in part instead of the first one using it all.
/// Elements scrolled out of view are skipped along with everything inside them.
struct AXTreeWalk {
    private struct Item {
        let element: AXUIElement
        /// Child indices from the root: the element's place in reading order, whenever it is read.
        let path: [Int]
        let row: Int?
        let clip: CGRect?
        let parentRole: String
    }
    private struct Pane {
        /// Next item last.
        var stack: [Item]
        var visited = 0
    }

    static let maxDepth = 30
    static let maxVisited = 3000
    static let maxFound = 1200
    static let maxElements = 500

    private let window: CGRect?
    private let source: AXNodeSource
    private var panes: [Pane]
    private var found: [(path: [Int], row: Int?, element: AccessibilityElement)] = []
    private var rowTexts: [[String]] = []
    /// Part of the window went unread because the app didn't answer or a list was too long.
    private var missed = false
    private(set) var visited = 0
    private(set) var skipped = 0

    init(roots: [AXUIElement], window: CGRect?, source: AXNodeSource) {
        self.window = window
        self.source = source
        panes = roots.enumerated().map { index, root in
            Pane(stack: [Item(element: root, path: [index], row: nil, clip: window, parentRole: "")])
        }
    }

    var elementCount: Int { found.count }
    var paneSizes: [Int] { panes.map(\.visited) }
    private var exhausted: Bool { panes.allSatisfy(\.stack.isEmpty) }
    private var atLimit: Bool { found.count >= Self.maxFound || visited >= Self.maxVisited }
    var finished: Bool { exhausted || atLimit }
    var complete: Bool { exhausted && !missed }

    mutating func run(until deadline: Date) {
        while !atLimit, Date() < deadline {
            guard let next = panes.indices.filter({ !panes[$0].stack.isEmpty }).min(by: { panes[$0].visited < panes[$1].visited }) else { return }
            let item = panes[next].stack.removeLast()
            panes[next].visited += 1
            visited += 1
            visit(item, pane: next)
        }
    }

    private mutating func visit(_ item: Item, pane: Int) {
        // A long list can take seconds to hand over every row, and lists sit in scroll areas: there, ask for the
        // role first and for only the visible rows after.
        let withChildren = item.parentRole != "AXScrollArea"
        let info: AXNodeInfo
        switch source.info(of: item.element, withChildren: withChildren) {
        case .info(let read): info = read
        case .gone: return
        case .noAnswer: missed = true; return
        }
        let role = info.role

        var clip = item.clip
        if Self.floatingRoles.contains(role) {
            clip = window
        } else if let area = clip, let frame = info.frame {
            // An edge shared with the visible area shows nothing, so it doesn't count as overlap.
            let visible = area.intersection(frame)
            if item.path.count > 1, visible.isNull || visible.width <= 0 || visible.height <= 0 { skipped += 1; return }
            if Self.clippingRoles.contains(role), !visible.isNull { clip = visible }
        }

        func filled(_ text: String?) -> String? { text?.isEmpty == false ? text : nil }
        let name = filled(info.title) ?? filled(info.description)
        let label = name ?? filled(info.roleDescription)
        let outcomeLabel = label?.lowercased().hasPrefix("now playing") == true

        var row = item.row
        if Self.rowRoles.contains(role), row == nil { row = rowTexts.count; rowTexts.append([]) }
        // What the row says, not what its parts are: "text" and "cell" don't tell rows apart.
        if let row, let text = name ?? filled(info.value), rowTexts[row].count < 6 {
            rowTexts[row].append(String(text.prefix(60)))
        }

        if !Self.skipRoles.contains(role), label != nil || filled(info.value) != nil {
            let actions = source.actions(of: item.element)
            let anonymousGroup = role == "AXGroup" && actions.isEmpty && !outcomeLabel
            if !anonymousGroup, !actions.isEmpty || Self.interactiveRoles.contains(role) || role == "AXStaticText" || outcomeLabel {
                found.append((item.path, row, AccessibilityElement(
                    id: 0, role: role, label: label, value: info.value, enabled: info.enabled, actions: actions,
                    axElement: item.element, frame: info.frame, focused: info.focused, pane: pane)))
            }
        }

        var children = info.children ?? []
        if Self.listRoles.contains(role), let rows = source.visibleChildren(of: item.element), !rows.isEmpty {
            children = rows
        } else if info.children == nil {
            let read = source.children(of: item.element)
            children = read.elements
            if read.capped { missed = true }
        }
        guard !children.isEmpty, item.path.count < Self.maxDepth else { return }
        let items = children.enumerated().map { index, child in
            Item(element: child, path: item.path + [index], row: row, clip: clip, parentRole: role)
        }
        if role == "AXSplitGroup" {
            panes += items.map { Pane(stack: [$0]) }
        } else if role == "AXScrollArea", row == nil {
            panes.append(Pane(stack: items.reversed()))
        } else {
            panes[pane].stack += items.reversed()
        }
    }

    /// What was read so far, numbered in reading order, with controls ahead of plain text.
    func elements() -> [AccessibilityElement] {
        let ordered = found.sorted { $0.path.lexicographicallyPrecedes($1.path) }
        var elements: [AccessibilityElement] = []
        for (index, item) in ordered.enumerated() {
            if let window, let frame = item.element.frame, !window.intersects(frame) { continue }
            var element = item.element
            element.id = index + 1
            // The text of an element's row or cell tells repeated controls apart, like DOM row context.
            if let row = item.row {
                let context = rowTexts[row].filter { $0 != element.displayLabel }.joined(separator: " · ")
                if !context.isEmpty { element.context = String(context.prefix(100)) }
            }
            elements.append(element)
        }
        // Prioritize actual controls over static labels when the model's window is full.
        func priority(_ element: AccessibilityElement) -> Int {
            if element.focused || element.isOutcomeEvidence { return 0 }
            if ["AXTextField", "AXTextArea", "AXComboBox"].contains(element.role) { return 1 }
            return element.role == "AXStaticText" ? 3 : 2
        }
        elements.sort {
            let lhs = priority($0), rhs = priority($1)
            return lhs == rhs ? $0.id < $1.id : lhs < rhs
        }
        let kept = AccessibilityElement.share(of: elements, limit: Self.maxElements)
        return elements.filter { kept.contains($0.id) }
    }

    private static let rowRoles: Set<String> = ["AXRow", "AXCell", "AXOutlineRow", "AXTableRow"]
    private static let listRoles: Set<String> = ["AXTable", "AXOutline", "AXList", "AXBrowser", "AXGrid"]
    private static let clippingRoles: Set<String> = ["AXScrollArea", "AXWebArea"]
    /// Drawn over the window, wherever their parent is.
    private static let floatingRoles: Set<String> = ["AXSheet", "AXDialog", "AXPopover", "AXMenu"]
    private static let skipRoles: Set<String> = [
        "AXScrollArea", "AXSplitGroup", "AXLayoutArea",
        "AXScrollBar", "AXWindow", "AXSheet", "AXDrawer",
    ]
    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXCheckBox",
        "AXRadioButton", "AXPopUpButton", "AXMenuItem", "AXMenuBarItem",
        "AXRow", "AXCell", "AXLink", "AXTab", "AXSlider",
        "AXComboBox", "AXDisclosureTriangle", "AXIncrementor",
        "AXOutlineRow", "AXTableRow", "AXOutline",
        "AXToolbarButton", "AXMenuButton", "AXSwitch",
        "AXWebArea", "AXList", "AXTable",
    ]
}

/// Reads the running app through the accessibility API, fetching attributes together: each call is a round trip.
struct LiveAXSource: AXNodeSource {
    private static let keys = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXRoleDescriptionAttribute,
                               kAXValueAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXPositionAttribute, kAXSizeAttribute]
    private static let maxChildren = 400

    func info(of element: AXUIElement, withChildren: Bool) -> AXNodeResult {
        let keys = withChildren ? Self.keys + [kAXChildrenAttribute] : Self.keys
        var batch: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &batch)
        if result == .cannotComplete { return .noAnswer }
        if result == .invalidUIElement { return .gone }
        let values = result == .success ? batch as? [AnyObject] : nil
        func attribute(_ key: String) -> AnyObject? {
            if let values, let index = keys.firstIndex(of: key), index < values.count { return values[index] }
            var value: AnyObject?
            AXUIElementCopyAttributeValue(element, key as CFString, &value)
            return value
        }
        let value = attribute(kAXValueAttribute)
        return .info(AXNodeInfo(
            role: attribute(kAXRoleAttribute) as? String ?? "",
            title: attribute(kAXTitleAttribute) as? String,
            description: attribute(kAXDescriptionAttribute) as? String,
            roleDescription: attribute(kAXRoleDescriptionAttribute) as? String,
            value: (value as? String) ?? (value as? NSNumber)?.stringValue,
            enabled: (attribute(kAXEnabledAttribute) as? Bool) ?? true,
            focused: (attribute(kAXFocusedAttribute) as? Bool) ?? false,
            frame: Self.frame(position: attribute(kAXPositionAttribute), size: attribute(kAXSizeAttribute)),
            children: withChildren ? attribute(kAXChildrenAttribute) as? [AXUIElement] ?? [] : nil))
    }

    func actions(of element: AXUIElement) -> [String] {
        var names: CFArray?
        AXUIElementCopyActionNames(element, &names)
        return (names as? [String]) ?? []
    }

    func visibleChildren(of element: AXUIElement) -> [AXUIElement]? {
        for key in [kAXVisibleRowsAttribute, kAXVisibleChildrenAttribute] {
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success,
                  let rows = value as? [AXUIElement], !rows.isEmpty else { continue }
            // Rows leave out the column headings, which are the controls for sorting.
            var header: AnyObject?
            if key == kAXVisibleRowsAttribute,
               AXUIElementCopyAttributeValue(element, kAXHeaderAttribute as CFString, &header) == .success,
               let header, CFGetTypeID(header) == AXUIElementGetTypeID() {
                return [header as! AXUIElement] + rows
            }
            return rows
        }
        return nil
    }

    func children(of element: AXUIElement) -> (elements: [AXUIElement], capped: Bool) {
        var values: CFArray?
        let result = AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, Self.maxChildren, &values)
        let elements = (values as? [AXUIElement]) ?? []
        return (elements, result == .cannotComplete || elements.count >= Self.maxChildren)
    }

    private static func frame(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions), dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: point, size: dimensions)
    }
}
