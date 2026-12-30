import AppKit
import MaxwellNotifications
import SwiftUI

/// NotificationsWindow is where the owner keeps the rules for the phone's notifications, and
/// sees in Recent what each notification got and why. The menu bar opens it, and so does a
/// notification's "Make a Rule…", with that rule started.
@MainActor
final class NotificationsWindow: NSObject, NSWindowDelegate {
    private let window: NSWindow

    init(settings: NotificationSettings) {
        window = NSWindow(contentViewController: NSHostingController(rootView: NotificationsView(settings: settings)))
        super.init()
        window.title = "Notifications"
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 620, height: 520))
        window.center()
        window.setFrameAutosaveName("Notifications")
        window.delegate = self
    }

    func show() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

private struct NotificationsView: View {
    @Bindable var settings: NotificationSettings

    var body: some View {
        TabView {
            RulesView(settings: settings).tabItem { Text("Rules") }
            RecentView(settings: settings).tabItem { Text("Recent") }
        }
        .padding()
        .frame(minWidth: 520, minHeight: 420)
        .sheet(item: $settings.draftRule) { rule in
            RuleEditor(settings: settings, rule: rule, isNew: !settings.rules.contains { $0.id == rule.id })
        }
    }
}

private struct RulesView: View {
    @Bindable var settings: NotificationSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("The first rule that matches a notification decides how it arrives. Without one, it arrives as on the phone, and silently while you're away from the Mac.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List {
                ForEach(Array(settings.rules.enumerated()), id: \.element.id) { index, rule in
                    HStack {
                        Text("\(index + 1)").foregroundStyle(.secondary).frame(width: 20)
                        Text(summary(of: rule))
                        Spacer()
                        Text(outcomeName(rule.outcome)).bold()
                        Button("Edit") { settings.draftRule = rule }
                    }
                }
                .onMove { settings.rules.move(fromOffsets: $0, toOffset: $1) }
                .onDelete { settings.rules.remove(atOffsets: $0) }
            }
            HStack {
                Button("Add Rule") { settings.draftRule = NotificationRule(outcome: .silent) }
                Text("Drag to reorder. Select and press Delete to remove.").foregroundStyle(.secondary)
            }
        }
    }

    private func summary(of rule: NotificationRule) -> String {
        var parts = [String]()
        if let package = rule.package { parts.append(settings.appName(of: package)) }
        if let channel = rule.channel { parts.append("channel \"\(channel)\"") }
        if let category = rule.category { parts.append("type \(RuleEditor.categoryName(category))") }
        if let sender = rule.sender { parts.append("from \"\(sender)\"") }
        if let conversation = rule.conversation { parts.append("in \"\(conversation)\"") }
        if let words = rule.words, !words.isEmpty { parts.append("words " + words.map { "\"\($0)\"" }.joined(separator: " or ")) }
        if let from = rule.fromMinute, let to = rule.toMinute { parts.append("between \(RuleEditor.clock(from)) and \(RuleEditor.clock(to))") }
        if let weekdays = rule.weekdays, !weekdays.isEmpty {
            parts.append("on " + weekdays.map { Calendar.current.shortWeekdaySymbols[$0 - 1] }.joined(separator: ", "))
        }
        if let place = rule.place { parts.append(place == .away ? "while away" : "while at the Mac") }
        return parts.isEmpty ? "Every notification" : parts.joined(separator: ", ")
    }
}

func outcomeName(_ outcome: NotificationRule.Outcome) -> String {
    switch outcome {
    case .sound: return "Sound"
    case .silent: return "Silent"
    case .skip: return "Skip"
    case .alwaysSound: return "Always sound"
    }
}

private struct RecentView: View {
    let settings: NotificationSettings

    var body: some View {
        List(settings.recent) { item in
            VStack(alignment: .leading) {
                HStack {
                    Text(item.app).bold()
                    Text(item.title).lineLimit(1)
                    Spacer()
                    Text(item.date, style: .time).foregroundStyle(.secondary)
                }
                Text(item.reason).foregroundStyle(.secondary)
            }
        }
        .overlay {
            if settings.recent.isEmpty {
                Text("The phone's notifications show here as they arrive, with why each sounded, went silent or was skipped.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            }
        }
    }
}

private struct RuleEditor: View {
    static let categories = ["msg": "Message", "email": "Email", "reminder": "Reminder", "event": "Event", "alarm": "Alarm",
                             "promo": "Promotion", "social": "Social", "sys": "System", "status": "Status",
                             "recommendation": "Recommendation", "err": "Error"]

    static func categoryName(_ category: String) -> String { categories[category] ?? category }

    static func clock(_ minute: Int) -> String { String(format: "%02d:%02d", minute / 60, minute % 60) }

    static func minute(_ clock: String) -> Int? {
        let parts = clock.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, (0..<24).contains(parts[0]), (0..<60).contains(parts[1]) else { return nil }
        return parts[0] * 60 + parts[1]
    }

    let settings: NotificationSettings
    @State var rule: NotificationRule
    let isNew: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var words = ""
    @State private var from = ""
    @State private var to = ""

    init(settings: NotificationSettings, rule: NotificationRule, isNew: Bool) {
        self.settings = settings
        self._rule = State(initialValue: rule)
        self.isNew = isNew
        self._words = State(initialValue: (rule.words ?? []).joined(separator: ", "))
        self._from = State(initialValue: rule.fromMinute.map(Self.clock) ?? "")
        self._to = State(initialValue: rule.toMinute.map(Self.clock) ?? "")
    }

    var body: some View {
        Form {
            Picker("App", selection: $rule.package) {
                Text("Any app").tag(String?.none)
                ForEach(settings.seenApps) { Text($0.name).tag(Optional($0.package)) }
            }
            Picker("Channel", selection: $rule.channel) {
                Text("Any channel").tag(String?.none)
                ForEach(channels, id: \.self) { Text($0).tag(Optional($0)) }
            }
            Picker("Type", selection: $rule.category) {
                Text("Any type").tag(String?.none)
                ForEach(Self.categories.sorted { $0.value < $1.value }, id: \.key) { Text($0.value).tag(Optional($0.key)) }
            }
            TextField("Sender's name has", text: optional($rule.sender))
            TextField("Conversation or group has", text: optional($rule.conversation))
            TextField("Text has any of (comma between)", text: $words)
            HStack {
                TextField("From (22:00)", text: $from)
                TextField("To (08:00)", text: $to)
            }
            LabeledContent("On days") {
                HStack(spacing: 4) {
                    // Calendar's weekdays: 1 is Sunday. No day picked means every day.
                    ForEach(1...7, id: \.self) { weekday in
                        Toggle(Calendar.current.veryShortWeekdaySymbols[weekday - 1], isOn: day(weekday))
                            .toggleStyle(.button)
                    }
                }
            }
            Picker("Where you are", selection: $rule.place) {
                Text("Anywhere").tag(NotificationRule.Place?.none)
                Text("At the Mac").tag(Optional(NotificationRule.Place.atMac))
                Text("Away").tag(Optional(NotificationRule.Place.away))
            }
            Picker("Then", selection: $rule.outcome) {
                ForEach(NotificationRule.Outcome.allCases, id: \.self) { Text(outcomeName($0)).tag($0) }
            }
            HStack {
                if !isNew {
                    Button("Delete Rule", role: .destructive) {
                        settings.rules.removeAll { $0.id == rule.id }
                        settings.draftRule = nil
                    }
                }
                Spacer()
                Button("Cancel") { settings.draftRule = nil }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 440)
    }

    private func day(_ weekday: Int) -> Binding<Bool> {
        Binding(
            get: { rule.weekdays?.contains(weekday) ?? false },
            set: { picked in
                var weekdays = Set(rule.weekdays ?? [])
                if picked { weekdays.insert(weekday) } else { weekdays.remove(weekday) }
                rule.weekdays = weekdays.isEmpty ? nil : weekdays.sorted()
            }
        )
    }

    private var channels: [String] {
        settings.seenApps.first { $0.package == rule.package }?.channels ?? []
    }

    private func save() {
        let wordList = words.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        rule.words = wordList.isEmpty ? nil : wordList
        (rule.fromMinute, rule.toMinute) = (Self.minute(from), Self.minute(to))
        if rule.fromMinute == nil || rule.toMinute == nil {
            (rule.fromMinute, rule.toMinute) = (nil, nil)
        }
        if let index = settings.rules.firstIndex(where: { $0.id == rule.id }) {
            settings.rules[index] = rule
        } else {
            settings.rules.append(rule)
        }
        settings.draftRule = nil
    }

    private func optional(_ binding: Binding<String?>) -> Binding<String> {
        Binding(get: { binding.wrappedValue ?? "" }, set: { binding.wrappedValue = $0.isEmpty ? nil : $0 })
    }
}
