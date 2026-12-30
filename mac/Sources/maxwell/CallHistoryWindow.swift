import AppKit
import MaxwellWire

/// CallHistoryWindow lists the phone's recent calls on the Mac, newest first, all of them or the
/// missed ones alone, and calls a row's number back. It shows the phone's own call log, so calls
/// from a time when the Mac was away are there too. MenuBar opens it.
final class CallHistoryWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    private static let rowColumnIdentifier = NSUserInterfaceItemIdentifier("row")
    private static let missedCallsSegment = 1

    private let window: NSPanel
    private let shownCallsControl = NSSegmentedControl(labels: ["All", "Missed"], trackingMode: .selectOne, target: nil, action: nil)
    private let tableView = NSTableView()
    private let callBackButton = NSButton(title: "Call Back", target: nil, action: nil)
    private let onDial: (String) -> Void
    private static let dateFormatter: DateFormatter = {
        let dateFormatter = DateFormatter()
        // "Today" and "Yesterday" where they fit, as the phone's own call log shows them.
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short
        dateFormatter.doesRelativeDateFormatting = true
        return dateFormatter
    }()
    private var shownCallRecords = [CallRecord]()

    /// The phone's recent calls, newest first. Set on the main thread whenever the agent sends them.
    var callRecords = [CallRecord]() {
        didSet { reloadRows() }
    }

    /// The phone's contacts, which name the numbers. Set on the main thread whenever the agent sends them.
    var contactBook = ContactBook() {
        didSet { reloadRows() }
    }

    /// Whether Maxwell is connected to the phone. Set on the main thread.
    var phoneConnected = false {
        didSet { updateCallBackButton() }
    }

    /// Whether the phone rings or is on a call, when it would refuse to dial. Set on the main thread.
    var phoneHasCall = false {
        didSet { updateCallBackButton() }
    }

    init(onDial: @escaping (String) -> Void) {
        self.onDial = onDial
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
                         styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        super.init()
        window.title = "Recent Calls on the Pixel"
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false

        shownCallsControl.selectedSegment = 0
        shownCallsControl.target = self
        shownCallsControl.action = #selector(changeShownCalls)

        tableView.addTableColumn(NSTableColumn(identifier: Self.rowColumnIdentifier))
        tableView.headerView = nil
        tableView.rowHeight = 40
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(dialSelectedRow)
        let scrollView = NSScrollView()
        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true

        callBackButton.target = self
        callBackButton.action = #selector(dialSelectedRow)
        callBackButton.keyEquivalent = "\r"

        let content = NSStackView(views: [shownCallsControl, scrollView, callBackButton])
        content.orientation = .vertical
        content.alignment = .centerX
        content.spacing = 10
        content.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        scrollView.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24).isActive = true
        // The list has no height of its own, so it is told never to shrink below a few rows.
        scrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        window.contentView = content
        reloadRows()
    }

    /// Opens the window in front, on all calls or on the missed ones alone. A click in the menu
    /// bar does not make Maxwell the active app, so it activates itself.
    func show(missedCallsOnly: Bool) {
        shownCallsControl.selectedSegment = missedCallsOnly ? Self.missedCallsSegment : 0
        reloadRows()
        window.center()
        NSApplication.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func reloadRows() {
        let selectedCallRecord = shownCallRecords.indices.contains(tableView.selectedRow) ? shownCallRecords[tableView.selectedRow] : nil
        let missedCallsOnly = shownCallsControl.selectedSegment == Self.missedCallsSegment
        shownCallRecords = missedCallsOnly ? callRecords.filter { $0.kind == .missed } : callRecords
        tableView.reloadData()
        tableView.deselectAll(nil)
        // A list that arrives while the owner picks must not move the selection to another call.
        if let selectedCallRecord, let selectedRow = shownCallRecords.firstIndex(of: selectedCallRecord) {
            tableView.selectRowIndexes([selectedRow], byExtendingSelection: false)
        }
        updateCallBackButton()
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateCallBackButton()
    }

    // The number of the selected call as the phone would dial it, or nil when no row is selected
    // or its caller withheld the number.
    private var selectedNumber: String? {
        guard shownCallRecords.indices.contains(tableView.selectedRow) else { return nil }
        return ContactBook.dialableNumber(shownCallRecords[tableView.selectedRow].number)
    }

    private func updateCallBackButton() {
        callBackButton.title = phoneConnected ? "Call Back" : "Looking for the Pixel…"
        callBackButton.isEnabled = phoneConnected && !phoneHasCall && selectedNumber != nil
    }

    @objc private func changeShownCalls() {
        reloadRows()
    }

    @objc private func dialSelectedRow() {
        guard phoneConnected, !phoneHasCall, let selectedNumber else { return }
        onDial(selectedNumber)
        window.close()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        shownCallRecords.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let callRecord = shownCallRecords[row]
        let party = contactBook.name(forNumber: callRecord.number) ?? callRecord.number
        let titleLabel = NSTextField(labelWithString: party.isEmpty ? "Unknown caller" : party)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        if callRecord.kind == .missed {
            titleLabel.textColor = .systemRed
        }
        let detailLabel = NSTextField(labelWithString: Self.detailText(callRecord))
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        let cell = NSStackView(views: [titleLabel, detailLabel])
        cell.orientation = .vertical
        cell.alignment = .leading
        cell.spacing = 1
        cell.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 4)
        return cell
    }

    /// How a call went and when, as a row of this window and of the menu's recent calls say it.
    static func detailText(_ callRecord: CallRecord) -> String {
        "\(kindText(callRecord))  ·  \(dateFormatter.string(from: callRecord.date))"
    }

    private static func kindText(_ callRecord: CallRecord) -> String {
        let minuteCount = max(1, (callRecord.durationSeconds + 30) / 60)
        let duration = callRecord.durationSeconds > 0 ? ", \(minuteCount) min" : ""
        switch callRecord.kind {
        case .incoming: return "↙ Incoming\(duration)"
        case .outgoing: return "↗ Outgoing\(duration)"
        case .missed: return "Missed"
        case .voicemail: return "Voicemail"
        case .rejected: return "Declined"
        case .blocked: return "Blocked"
        case .answeredElsewhere: return "Answered on another device\(duration)"
        case .other: return "Call"
        }
    }
}
