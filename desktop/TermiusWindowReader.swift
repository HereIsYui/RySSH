import AppKit
import ApplicationServices
import Foundation

private struct TermiusReadError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@MainActor
enum TermiusWindowReader {
    private(set) static var lastWarnings: [String] = []
    private static var capturing = false

    static func capture() async throws -> URL {
        guard !capturing else { throw TermiusReadError("正在读取 Termius。") }
        capturing = true
        defer { capturing = false }
        lastWarnings = []
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else {
            throw TermiusReadError("请在「系统设置 → 隐私与安全性 → 辅助功能」允许 RySSH，再重试。也可以直接选择 CSV 或 OpenSSH 文件。")
        }
        let matching = NSWorkspace.shared.runningApplications.filter {
            ["com.termius-dmg.mac", "com.termius.mac"].contains($0.bundleIdentifier ?? "")
        }
        guard matching.count == 1, let target = matching.first else {
            throw TermiusReadError("请先打开并解锁一个 Termius 窗口，进入 Hosts 列表。也可以选择文件导入。")
        }
        target.activate(options: [])
        defer {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                NSRunningApplication.current.activate(options: [])
            }
        }
        let (rows, warnings) = try await VisibleHostCapture(pid: target.processIdentifier).run()
        try Task.checkCancellation()
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("ryssh-termius-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("hosts.csv")
        do {
            let quote: (String) -> String = { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
            let csv = ([["Label", "Address", "Port", "Username", "Group", "KeyLabel", "Auth"]] + rows)
                .map { $0.map(quote).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
            guard fm.createFile(atPath: file.path, contents: Data(csv.utf8), attributes: [.posixPermissions: 0o600]) else {
                throw TermiusReadError("无法创建本次导入用的临时清单。")
            }
            try Task.checkCancellation()
            lastWarnings = warnings
            return file
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }
}

private func axAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

private func axElement(_ value: CFTypeRef?) -> AXUIElement? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

// Build a semantic tree from role/name/children metadata. AXValue is deliberately
// absent from this request; it is read separately only for selected public fields.
private final class TermiusNode {
    let element: AXUIElement
    weak var parent: TermiusNode?
    var children: [TermiusNode] = []
    let role, subrole, roleText, title, detail, identifier, placeholder: String
    let sensitive: Bool

    init(_ element: AXUIElement, parent: TermiusNode? = nil, budget: inout Int, depth: Int = 0) {
        self.element = element
        self.parent = parent
        budget -= 1
        let attrs = ["AXRole", "AXSubrole", "AXRoleDescription", "AXTitle", "AXDescription", "AXIdentifier", "AXPlaceholderValue", "AXChildren"]
        var result: CFArray?
        AXUIElementCopyMultipleAttributeValues(element, attrs as CFArray, [], &result)
        let values = result as? [Any] ?? []
        func string(_ i: Int) -> String { values.indices.contains(i) ? (values[i] as? String ?? "") : "" }
        role = string(0); subrole = string(1); roleText = string(2); title = string(3)
        detail = string(4); identifier = string(5); placeholder = string(6)
        let lower = [role, subrole, roleText, placeholder, title, detail].joined(separator: " ").lowercased()
        sensitive = lower.contains("secure text") || lower.contains("securetext") || lower.contains("password")
            || lower.contains("passphrase") || lower.contains("密码")
        guard !sensitive, budget > 0, depth < 50, values.count == attrs.count,
              let items = values[7] as? [AXUIElement] else { return }
        for item in items where budget > 0 {
            children.append(TermiusNode(item, parent: self, budget: &budget, depth: depth + 1))
        }
    }

    var nodes: [TermiusNode] { [self] + children.flatMap(\.nodes) }
    var names: [String] { [title, detail, placeholder, identifier] }
    var isInput: Bool { ["AXTextField", "AXTextArea", "AXComboBox", "AXIncrementor"].contains(role) }
    func named(_ name: String) -> Bool { names.contains { $0.caseInsensitiveCompare(name) == .orderedSame } }
    func publicValue() -> String {
        guard !sensitive, isInput || role == "AXStaticText" else { return "" }
        let value = axAttribute(element, "AXValue")
        return ((value as? String) ?? (value as? NSNumber)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func staticText() -> String { role == "AXStaticText" && !sensitive ? (title.isEmpty ? publicValue() : title) : "" }
    func perform(_ action: String) -> Bool { AXUIElementPerformAction(element, action as CFString) == .success }
}

private struct VisibleHost: Hashable {
    let label, username: String
}

private actor VisibleHostCapture {
    let pid: pid_t
    private let app: AXUIElement
    private var window: AXUIElement?
    private var hitLimit = false
    init(pid: pid_t) {
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
    }

    private func snapshot() throws -> TermiusNode {
        guard let window else { throw TermiusReadError("找不到 Termius 窗口。") }
        var budget = 6000
        let root = TermiusNode(window, budget: &budget)
        hitLimit = hitLimit || budget <= 0
        guard !root.role.isEmpty else { throw TermiusReadError("无法读取 Termius 窗口。请核对辅助功能权限，并保持 Hosts 窗口打开。") }
        return root
    }

    private func identified(_ node: TermiusNode) -> VisibleHost? {
        guard node.roleText.lowercased().contains("draggable") || node.named("draggable") else { return nil }
        let pattern = #"^(.+?)\s+ssh(?:\s*,\s*(.*))?$"#
        let descriptions = [node.title, node.detail, node.nodes.map { $0.staticText() }.filter { !$0.isEmpty }.joined(separator: " ")]
        for text in descriptions {
            let fields = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard let range = fields.range(of: pattern, options: [.regularExpression, .caseInsensitive]) else { continue }
            let ssh = fields[range].range(of: #"\s+ssh(?:\s*,|$)"#, options: [.regularExpression, .caseInsensitive])!
            let label = String(fields[..<ssh.lowerBound])
            let user = String(fields[ssh.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return VisibleHost(label: label, username: user)
        }
        return nil
    }

    private func closeButton(in root: TermiusNode) -> TermiusNode? {
        root.nodes.first { $0.role == "AXButton" && $0.named("close-form") }
    }

    private func delay() async throws { try await Task.sleep(nanoseconds: 130_000_000) }

    private func waitFor<T>(_ select: (TermiusNode) -> T?) async throws -> T? {
        for _ in 0..<7 {
            try Task.checkCancellation()
            if let result = select(try snapshot()) { return result }
            try await delay()
        }
        return nil
    }

    // Refuse coordinate-based actions if the row is scrolled out, obscured,
    // belongs to another app, or has moved since it was identified.
    private func verifiedRowPoint(_ node: TermiusNode) -> CGPoint? {
        guard let p = axAttribute(node.element, "AXPosition"), let s = axAttribute(node.element, "AXSize"),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue((p as! AXValue), .cgPoint, &point), AXValueGetValue((s as! AXValue), .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        point.x += size.width / 2; point.y += size.height / 2
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit) == .success else { return nil }
        var current = hit
        for _ in 0..<16 {
            guard let el = current else { return nil }
            var owner: pid_t = 0
            guard AXUIElementGetPid(el, &owner) == .success, owner == pid else { return nil }
            if CFEqual(el, node.element) { return point }
            current = axElement(axAttribute(el, "AXParent"))
        }
        return nil
    }

    private func menuLabels(_ node: TermiusNode) -> [String] {
        let text = node.nodes.map { $0.staticText() }.filter { !$0.isEmpty }.joined(separator: " ")
        return (node.names + [text]).map {
            $0.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
    }

    private func isContextList(_ node: TermiusNode) -> Bool {
        guard node.role == "AXList" || node.roleText.lowercased().contains("content list") else { return false }
        let texts = Set(node.nodes.flatMap { [$0.title.lowercased(), $0.staticText().lowercased()] })
        return texts.contains("edit host details") && !texts.isDisjoint(with: ["duplicate", "quick connect", "copy link", "remove"])
    }

    private func editItem(in menu: TermiusNode) -> (TermiusNode, Bool)? {
        let names: Set = ["edit", "edit e", "edit host details", "edit host details e"]
        var matches = [(TermiusNode, Bool)]()
        for node in menu.nodes where node !== menu {
            let labels = Set(menuLabels(node))
            if !labels.isDisjoint(with: names) {
                let shortcut = labels.contains("edit host details e") || labels.contains("edit e")
                matches.append((node, shortcut))
            }
        }
        return matches.first { $0.1 } ?? matches.first
    }

    private func contextMenus(_ window: TermiusNode) -> [TermiusNode] {
        var menus = window.nodes.filter { $0.role == "AXMenu" || isContextList($0) }
        // A native macOS contextual menu can live outside the window AX tree.
        var focused = axElement(axAttribute(app, "AXFocusedUIElement"))
        for _ in 0..<8 {
            guard let el = focused else { break }
            let role = axAttribute(el, "AXRole") as? String
            if role == "AXMenu" || role == "AXList" {
                var budget = 250
                let node = TermiusNode(el, budget: &budget)
                if role == "AXMenu" || isContextList(node) {
                    menus.append(node)
                    break
                }
            }
            if role == "AXMenuBar" || role == "AXWindow" || role == "AXApplication" { break }
            focused = axElement(axAttribute(el, "AXParent"))
        }
        return menus
    }

    private func chooseContextEdit() async throws -> Bool {
        let choice: (TermiusNode, Bool)? = try await waitFor { root in contextMenus(root).compactMap { editItem(in: $0) }.first }
        if let (item, shortcut) = choice, axAttribute(app, "AXFrontmost") as? Bool == true {
            if item.perform("AXPress") { return true }
            // Termius 10.4.1 may expose the popup as a content list. Only
            // click an exact Edit row, or use E when that row advertises E.
            if let point = verifiedRowPoint(item),
               let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
               let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
                for event in [down, up] { event.setIntegerValueField(.mouseEventClickState, value: 1); event.postToPid(pid) }
                return true
            }
            if shortcut, contextMenus(try snapshot()).contains(where: { editItem(in: $0)?.1 == true }) {
                for pressed in [true, false] {
                    CGEvent(keyboardEventSource: nil, virtualKey: 14, keyDown: pressed)?.postToPid(pid)
                }
                return true
            }
        }
        for menu in contextMenus(try snapshot()) { _ = menu.perform("AXCancel") }
        return false
    }

    private func edit(_ row: TermiusNode, matching host: VisibleHost) async throws -> Bool {
        if let button = row.nodes.first(where: { $0.role == "AXButton" && $0.named("edit-button") }),
           button.perform("AXPress") { return true }
        if let point = verifiedRowPoint(row) {
            CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            let button: TermiusNode? = try await waitFor { root in
                root.nodes.first { identified($0) == host }?.nodes.first { $0.role == "AXButton" && $0.named("edit-button") }
            }
            if button?.perform("AXPress") == true { return true }
        }
        if row.perform("AXShowMenu"), try await chooseContextEdit() { return true }
        guard let point = verifiedRowPoint(row),
              let down = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right),
              let up = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right) else { return false }
        for event in [down, up] {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.postToPid(pid)
        }
        return try await chooseContextEdit()
    }

    private func sshForm(_ tree: TermiusNode) -> TermiusNode? {
        tree.nodes.first { $0.named("Ssh config form") }
    }

    private func selectedValue(_ combo: TermiusNode, placeholders: [String]) -> String {
        let placeholders = Set(placeholders.map { $0.lowercased() })
        let value = combo.publicValue()
        if !value.isEmpty, !placeholders.contains(value.lowercased()) { return value }
        for node in [combo, combo.parent].compactMap({ $0 }) {
            let texts = Set(node.nodes.map { $0.staticText() }.filter { !$0.isEmpty && !placeholders.contains($0.lowercased()) })
            if texts.count == 1, let text = texts.first { return text }
        }
        for text in [combo.title, combo.detail] where !text.isEmpty && !placeholders.contains(text.lowercased()) { return text }
        return ""
    }

    private func rowFields(_ root: TermiusNode, host: VisibleHost) -> [String]? {
        let nodes = root.nodes
        guard let addr = nodes.first(where: { $0.isInput && $0.placeholder == "IP or Hostname" }),
              let label = nodes.first(where: { $0.isInput && $0.placeholder == "Label" }),
              let ssh = sshForm(root) else { return nil }
        let address = addr.publicValue(), name = label.publicValue()
        guard !address.isEmpty, (name.isEmpty ? address : name) == host.label else { return nil }
        let fields = ssh.nodes
        guard let portLabel = fields.firstIndex(where: { $0.staticText().lowercased() == "port" }) else { return nil }
        let portFields = fields.prefix(portLabel).filter { $0.isInput && !$0.sensitive && $0.role != "AXComboBox" }
        guard portFields.count == 1, let field = portFields.first, let port = Int(field.publicValue()), (1...65535).contains(port) else { return nil }

        var username = host.username
        let secureIndex = fields.firstIndex { $0.sensitive && $0.isInput }
        if username.isEmpty, let credentials = fields.firstIndex(where: { $0.staticText() == "Credentials" }),
           let secureIndex, credentials < secureIndex {
            let inputs = fields[(credentials + 1)..<secureIndex].filter { $0.role == "AXTextField" && !$0.sensitive }
            if inputs.count == 1 { username = inputs[0].publicValue() }
        }
        let sshIDs = Set(fields.map(ObjectIdentifier.init))
        let groupBox = nodes.first { $0.role == "AXComboBox" && !sshIDs.contains(ObjectIdentifier($0)) && $0.named("Parent Group") }
        // A populated group's name can replace its placeholder. In 10.4.1 the
        // first combo after Label in its General card is the group, before Tags.
        var general: TermiusNode? = label.parent
        var generalGroup = groupBox
        for _ in 0..<5 {
            guard generalGroup == nil, let ancestor = general, !ancestor.nodes.contains(where: { $0 === ssh }) else { break }
            let combos = ancestor.nodes.filter { $0.role == "AXComboBox" }
            if ancestor.nodes.contains(where: { $0.staticText() == "General" }), let first = combos.first,
               !first.named("Tags") { generalGroup = first; break }
            general = ancestor.parent
        }
        let group = generalGroup.map { selectedValue($0, placeholders: ["Parent Group", "Group", "Open"]) } ?? ""
        var key = ""
        if let secureIndex, let end = fields[(secureIndex + 1)...].firstIndex(where: { $0.role == "AXButton" && $0.names.contains(where: { $0.localizedCaseInsensitiveContains("FIDO2") }) }) {
            let boxes = fields[(secureIndex + 1)..<end].filter { $0.role == "AXComboBox" }
            if boxes.count == 1 { key = selectedValue(boxes[0], placeholders: ["SSH key", "Key", "Open"]) }
        }
        return [host.label, address, String(port), username, group, key, key.isEmpty ? "" : "key"]
    }

    private func directlyConnectable(_ form: TermiusNode) -> Bool {
        // An empty routing control contains its icon and placeholder. A selected
        // route replaces the placeholder with its label and adds a clear icon.
        func emptyRoute(_ title: String) -> Bool {
            form.nodes.contains { text in
                guard text.staticText() == title, let line = text.parent else { return false }
                var block = line
                while let ancestor = block.parent, ancestor !== form,
                      ancestor.nodes.map({ $0.staticText() }).filter({ !$0.isEmpty }) == [title] {
                    block = ancestor
                }
                let nodes = block.nodes
                return nodes.filter { $0.role == "AXImage" }.count == 1 &&
                    !nodes.contains { $0.isInput || ($0 !== block && $0.role == "AXButton") }
            }
        }
        return emptyRoute("Host Chaining") && emptyRoute("Proxy")
    }

    private func expandMore(_ form: TermiusNode) -> Bool {
        guard let text = form.nodes.first(where: { $0.named("Show more") || $0.staticText() == "Show more" }) else { return false }
        var candidate: TermiusNode? = text
        for _ in 0..<4 {
            guard let node = candidate, node !== form else { break }
            let otherText = node.nodes.contains { let s = $0.staticText(); return !s.isEmpty && s != "Show more" }
            if otherText { break }
            if node.perform("AXPress") { return true }
            candidate = node.parent
        }
        return false
    }

    func run() async throws -> ([[String]], [String]) {
        // Chromium exposes its web accessibility tree on demand. This changes
        // only Electron's accessibility support, not the vault or its filters.
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        try await delay()
        window = axElement(axAttribute(app, "AXFocusedWindow")) ?? axElement(axAttribute(app, "AXMainWindow"))
        if let window, axAttribute(window, "AXMinimized") as? Bool == true {
            throw TermiusReadError("请先展开 Termius 的 Hosts 窗口。")
        }
        let initial = try await waitFor { root in root.nodes.contains(where: { identified($0) != nil }) ? root : nil } ?? snapshot()
        guard closeButton(in: initial) == nil else { throw TermiusReadError("请先完成或关闭 Termius 当前的编辑面板，再打开 Hosts 列表重试。") }
        let rowNodes = initial.nodes.filter { identified($0) != nil }
        let rows = rowNodes.compactMap(identified)
        var listScrolls = false
        var ancestor = rowNodes.first?.parent
        while let node = ancestor, node !== initial {
            let scrollbar = axElement(axAttribute(node.element, "AXVerticalScrollBar"))
            if scrollbar != nil || node.children.contains(where: { $0.role == "AXScrollBar" && (axAttribute($0.element, "AXOrientation") as? String) == "AXVerticalOrientation" }) {
                listScrolls = true
                break
            }
            ancestor = node.parent
        }
        guard !rows.isEmpty else { throw TermiusReadError("当前窗口没有可识别的 SSH 主机行。请解锁 Termius 并打开包含主机的 Hosts 分组，或选择文件导入。") }
        let counts = Dictionary(grouping: rows, by: { $0 }).mapValues(\.count)
        var collected = [[String]](), skipped = 0
        var ownForm = false
        defer {
            if ownForm, let root = try? snapshot() { _ = closeButton(in: root)?.perform("AXPress") }
        }
        for host in rows {
            try Task.checkCancellation()
            if axAttribute(app, "AXFrontmost") as? Bool == false {
                throw TermiusReadError("Termius 已离开前台，已停止。请重试并保持 Hosts 窗口在前台。")
            }
            let root = try snapshot()
            guard closeButton(in: root) == nil else { throw TermiusReadError("当前编辑面板无法确认，已停止。请关闭面板后重试。") }
            guard counts[host] == 1, let row = root.nodes.first(where: { identified($0) == host }),
                  try await edit(row, matching: host) else { skipped += 1; continue }
            ownForm = true
            let pane: TermiusNode? = try await waitFor { closeButton(in: $0) != nil && sshForm($0) != nil ? $0 : nil }
            if let pane, let fields = rowFields(pane, host: host), let form = sshForm(pane) {
                var direct = directlyConnectable(form)
                if !direct, expandMore(form) {
                    let checked: Bool? = try await waitFor { root in sshForm(root).flatMap { directlyConnectable($0) ? true : nil } }
                    direct = checked == true
                }
                if direct { collected.append(fields) } else { skipped += 1 }
            } else { skipped += 1 }
            if let button = closeButton(in: try snapshot()) {
                guard button.perform("AXPress"), try await waitFor({ closeButton(in: $0) == nil ? true : nil }) == true else {
                    throw TermiusReadError("Termius 编辑面板无法关闭，已停止。请手动关闭面板后重试。")
                }
            }
            ownForm = false
        }
        guard !collected.isEmpty else {
            throw TermiusReadError("未取得可确认直连的 SSH 主机。请将包含主机行的 Hosts 列表放在前台，或改用 CSV／OpenSSH 文件。")
        }
        var warnings = ["本次读取当前 Hosts 列表中可识别的 \(collected.count) 台 SSH 主机。可在 Termius 回到 All hosts 并清除筛选，或打开其他分组继续。",
                        "分组按编辑面板显示的名称记录，请在预览中核对层级。密码需在 RySSH 中重新填写，SSH 密钥需选择本机文件。"]
        if skipped > 0 { warnings.append("另有 \(skipped) 行同名、无法读取或无法确认直连，已跳过。请人工检查跳板和代理设置。") }
        if hitLimit { warnings.append("当前窗口内容较多，已达到界面读取上限。请按分组分别读取。") }
        if listScrolls { warnings.append("当前主机列表有纵向滚动条。请核对预览数量；屏幕外的行可能尚未加载，可滚动后再次读取。") }
        let unconfirmed = collected.filter { $0[5].isEmpty && $0[6].isEmpty }.count
        if unconfirmed > 0 { warnings.append("有 \(unconfirmed) 台主机未显示已选 SSH 密钥，登录方式待确认。若使用密码，请导入后将认证方式改为账号密码并重新录入。") }
        return (collected, warnings)
    }
}
