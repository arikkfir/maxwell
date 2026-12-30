import AppKit
import MaxwellWire

/// DialWindow is where the owner starts a call at the Mac: a field that searches the phone's
/// contacts by name or number and takes a number typed or tapped on the dialpad, and the list
/// of what it matches, one row for each number of a contact. Nothing is dialled until the
/// owner picks a row, with Return, a double click or the Call button. MenuBar opens it.
final class DialWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private static let dialpadKeys = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "*", "0", "#"]
    private static let dialpadKeyWidth: CGFloat = 64
    private static let rowColumnIdentifier = NSUserInterfaceItemIdentifier("row")

    /// One thing the owner can call: a contact's number, or the number typed into the field.
    private struct Row {
        let title: String
        let detail: String
        let number: String
    }

    private let window: NSPanel
    private let searchField = NSSearchField()
    private let tableView = NSTableView()
    private let callButton = NSButton(title: "Call", target: nil, action: nil)
    private let onDial: (String) -> Void
    private var rows = [Row]()

    /// The phone's contacts. Set on the main thread whenever the agent sends them.
    var contactBook = ContactBook() {
        // A list that arrives while the owner picks must not move the selection to another number.
        didSet { reloadRows(keepingSelection: true) }
    }

    /// Whether Maxwell is connected to the phone. Nothing is dialled while it is not, so a number
    /// confirmed then is not lost without a word. Set on the main thread.
    var phoneConnected = false {
        didSet { updateCallButton() }
    }

    /// Whether the phone rings or is on a call, when it would refuse to dial. Set on the main thread.
    var phoneHasCall = false {
        didSet { updateCallButton() }
    }

    init(onDial: @escaping (String) -> Void) {
        self.onDial = onDial
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 520),
                         styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        super.init()
        window.title = "Call from the Pixel"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false

        searchField.placeholderString = "Name or number"
        // No action of its own: a search field sends its action at each keystroke, which would dial.
        searchField.delegate = self

        let column = NSTableColumn(identifier: Self.rowColumnIdentifier)
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = 40
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(dialSelectedRow)
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true

        let dialpadRows = stride(from: 0, to: Self.dialpadKeys.count, by: 3).map { firstKeyIndex in
            Self.dialpadKeys[firstKeyIndex..<firstKeyIndex + 3].map { key -> NSView in
                let button = NSButton(title: key, target: self, action: #selector(typeDialpadKey(_:)))
                button.bezelStyle = .rounded
                button.widthAnchor.constraint(equalToConstant: Self.dialpadKeyWidth).isActive = true
                return button
            }
        }
        let dialpad = NSGridView(views: dialpadRows)
        dialpad.rowSpacing = 4
        dialpad.columnSpacing = 4
        // The dialpad keeps its own width, so the stack centres it rather than stretching it.
        dialpad.setContentHuggingPriority(.required, for: .horizontal)

        callButton.target = self
        callButton.action = #selector(dialSelectedRow)
        callButton.keyEquivalent = "\r"

        let content = NSStackView(views: [searchField, scrollView, dialpad, callButton])
        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        searchField.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24).isActive = true
        scrollView.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24).isActive = true
        // The list has no height of its own, so it is told never to shrink below a few rows.
        scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        window.contentView = content
        reloadRows()
    }

    /// Opens the window in front, ready for typing, with a number already in its field, or none.
    /// A click in the menu bar does not make Maxwell the active app, so it activates itself.
    func show(number: String) {
        searchField.stringValue = number
        reloadRows()
        window.center()
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(searchField)
    }

    private func reloadRows(keepingSelection: Bool = false) {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        let selectedNumber = rows.indices.contains(tableView.selectedRow) ? rows[tableView.selectedRow].number : nil
        // A contact's number that the phone would refuse to dial, such as one with letters, is not offered.
        var matchedRows = contactBook.search(query).compactMap { contact -> Row? in
            guard let number = ContactBook.dialableNumber(contact.number) else { return nil }
            return Row(title: contact.name.isEmpty ? contact.number : contact.name,
                       detail: "\(Self.labelText(contact.label))  \(contact.number)", number: number)
        }
        if let typedNumber = ContactBook.dialableNumber(query) {
            matchedRows.insert(Row(title: "Call \(typedNumber)", detail: "The number you typed", number: typedNumber), at: 0)
        }
        rows = matchedRows
        tableView.reloadData()
        // Nothing is selected before the owner has typed, so Return in a window just opened dials nobody.
        // The table would otherwise keep the row selected before the reload.
        tableView.deselectAll(nil)
        let keptRow = keepingSelection ? rows.firstIndex(where: { $0.number == selectedNumber }) : nil
        if let selectedRow = keptRow ?? (rows.isEmpty || query.isEmpty ? nil : 0) {
            tableView.selectRowIndexes([selectedRow], byExtendingSelection: false)
        }
        updateCallButton()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateCallButton()
    }

    private func updateCallButton() {
        callButton.title = phoneConnected ? "Call" : "Looking for the Pixel…"
        callButton.isEnabled = phoneConnected && !phoneHasCall && tableView.selectedRow >= 0
    }

    private static func labelText(_ label: Contact.Label) -> String {
        switch label {
        case .home: return "Home"
        case .mobile: return "Mobile"
        case .work: return "Work"
        case .other: return "Other"
        }
    }

    @objc private func typeDialpadKey(_ sender: NSButton) {
        searchField.stringValue += sender.title
        reloadRows()
    }

    @objc private func dialSelectedRow() {
        guard phoneConnected, !phoneHasCall, rows.indices.contains(tableView.selectedRow) else { return }
        onDial(rows[tableView.selectedRow].number)
        window.close()
    }

    func controlTextDidChange(_ notification: Notification) {
        reloadRows()
    }

    // Return dials the selected row, and the arrow keys move the selection, while the field keeps the keyboard.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        let step: Int
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            dialSelectedRow()
            return true
        case #selector(NSResponder.moveDown(_:)): step = 1
        case #selector(NSResponder.moveUp(_:)): step = -1
        default: return false
        }
        let selectedRow = min(max(tableView.selectedRow + step, 0), rows.count - 1)
        if selectedRow >= 0 {
            tableView.selectRowIndexes([selectedRow], byExtendingSelection: false)
            tableView.scrollRowToVisible(selectedRow)
        }
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let titleLabel = NSTextField(labelWithString: rows[row].title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        let detailLabel = NSTextField(labelWithString: rows[row].detail)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        let cell = NSStackView(views: [titleLabel, detailLabel])
        cell.orientation = .vertical
        cell.alignment = .leading
        cell.spacing = 1
        cell.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        return cell
    }
}
