import SwiftUI
import EventKit
import UserNotifications
import BackgroundTasks
import CryptoKit
import SpeechSessionPersistence

struct AppointmentItem: Identifiable {
    let id: String
    let title: String
    let start: Date
    let suggested: Bool
}

@MainActor final class AppointmentReminders: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = AppointmentReminders()
    static let category = "cc.appointment"
    static let record = "cc.appointment.record"
    static let background = "com.CollectiveCare.pilot.appointment-refresh"
    private let events = EKEventStore()
    private let center = UNUserNotificationCenter.current()
    private let defaults = UserDefaults.standard
    private var ownerKey: String?
    private var store: SessionStore?
    private var revision = 0
    private var updating = false
    private var disconnectingTests = Set<String>()
    @Published private(set) var selection: Set<String> = []
    @Published private(set) var enabled = false
    @Published private(set) var overrides: [String:Bool] = [:]
    @Published var signal = 0
    @Published var notice = ""
    var readable: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }
    var calendars: [EKCalendar] { readable ? events.calendars(for: .event).sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending } : [] }
    private static func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format:"%02x",$0) }.joined()
    }

    func configure(store: SessionStore, owner: String?) {
        self.store = store
        let next = owner.map { "cc.visit." + Self.hash($0) }
        guard next != ownerKey else { return }
        ownerKey = next
        selection = Set(next.flatMap { defaults.stringArray(forKey:$0+".calendars") } ?? [])
        enabled = next.map { defaults.bool(forKey:$0+".enabled") } ?? false
        overrides = next.flatMap { defaults.dictionary(forKey:$0+".overrides") as? [String:Bool] } ?? [:]
        notice = ""
        changed()
    }

    func install() {
        center.delegate = self
        let action = UNNotificationAction(identifier: Self.record, title: "Open new record", options: [.foreground,.authenticationRequired])
        let category = UNNotificationCategory(identifier: Self.category, actions:[action], intentIdentifiers:[])
        Task { var categories = await center.notificationCategories(); categories.update(with: category); center.setNotificationCategories(categories) }
        NotificationCenter.default.addObserver(self, selector:#selector(calendarChanged), name:.EKEventStoreChanged, object: events)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.background, using:.main) { task in
            Task { @MainActor in
                let work = Task { await self.refresh(); task.setTaskCompleted(success: !Task.isCancelled) }
                task.expirationHandler = { work.cancel() }
            }
        }
    }
    @objc private func calendarChanged() { changed() }

    func access() async {
        do {
            let allowed = try await events.requestFullAccessToEvents()
            notice = allowed ? "" : "Allow full calendar access in iPhone Settings to find appointments."
        } catch { notice = "Calendar access is unavailable. Check iPhone Settings." }
        objectWillChange.send()
        changed()
    }
    func select(_ id: String) {
        guard let ownerKey else { return }
        if !selection.insert(id).inserted { selection.remove(id) }
        defaults.set(Array(selection),forKey:ownerKey+".calendars")
        changed()
    }
    func setEnabled(_ value: Bool) async {
        guard let key = ownerKey else { return }
        if value {
            guard readable, !selection.isEmpty else { notice = "Choose a calendar first."; return }
            guard (try? await center.requestAuthorization(options:[.alert,.sound])) == true else { notice = "Allow notifications in iPhone Settings."; return }
        }
        guard key == ownerKey else { return }
        enabled = value; defaults.set(value,forKey:key+".enabled")
        notice = ""; changed()
    }
    func disconnect() {
        guard let key = ownerKey else { return }
        for suffix in [".enabled",".calendars",".overrides",".pending",".consumed"] { defaults.removeObject(forKey:key+suffix) }
        disconnectingTests.insert(key)
        selection = []; overrides = [:]; enabled = false; notice = ""; changed()
    }
    func setOverride(_ value: Bool?, for id: String) {
        guard let ownerKey else { return }
        overrides[id] = value; defaults.set(overrides,forKey:ownerKey+".overrides"); changed()
    }
    func preview(days: Int? = nil) async -> [AppointmentItem] {
        guard let key = ownerKey, readable, !selection.isEmpty else { return [] }
        let selected = calendars.filter { selection.contains($0.calendarIdentifier) }
        guard !selected.isEmpty else { return [] }
        let now = Date()
        guard let end = Calendar.current.date(byAdding: days == nil ? .year : .day, value: days ?? 1, to: now) else { return [] }
        let team = (try? await store?.healthSnapshot().careTeam.filter { $0.duplicateOf == nil }.map(\.name)) ?? []
        guard ownerKey == key else { return [] }
        let predicate = events.predicateForEvents(withStart:now,end:end,calendars:selected)
        return events.events(matching:predicate).compactMap { event in
            guard let start = event.startDate, start >= now, start < end, !event.isAllDay,
                  event.status != .canceled, event.attendees?.contains(where:{ $0.isCurrentUser && $0.participantStatus == .declined }) != true else { return nil }
            let occurrence = event.occurrenceDate ?? start
            let id = key + "." + Self.hash(event.calendar.calendarIdentifier + "|" + event.calendarItemIdentifier + "|" + String(Int(occurrence.timeIntervalSince1970)))
            let title = event.title ?? "Untitled event"
            return AppointmentItem(id:id,title:title,start:start,suggested:AppointmentClassifier.matches(title:title,location:event.location ?? "",team:team))
        }.sorted { $0.start < $1.start }
    }
    func changed() { revision += 1; Task { await refresh() } }
    private func refresh() async {
        if updating { return }
        updating = true
        defer { updating = false }
        repeat {
            let version = revision
            let active = enabled && readable && ownerKey != nil && !selection.isEmpty
            let desired = active ? await preview(days:7).filter { overrides[$0.id] ?? $0.suggested } : []
            let pending = await center.pendingNotificationRequests()
            guard !Task.isCancelled else { return }
            if version != revision { continue }
            let ours = pending.filter { $0.identifier.hasPrefix("cc.visit.") }
            let tests = ours.filter { $0.identifier.contains(".test.") && $0.identifier.hasPrefix((ownerKey ?? "none")+".") && !disconnectingTests.contains(ownerKey ?? "") }
            let capacity = max(0,60 - (pending.count - ours.count) - tests.count)
            let upcoming = Array(desired.prefix(capacity))
            let keep = Set(upcoming.map(\.id) + tests.map(\.identifier))
            center.removePendingNotificationRequests(withIdentifiers:ours.map(\.identifier).filter { !keep.contains($0) })
            let delivered = await center.deliveredNotifications()
            if version != revision { continue }
            center.removeDeliveredNotifications(withIdentifiers:delivered.map(\.request.identifier).filter { $0.hasPrefix("cc.visit.") && (!active || !$0.hasPrefix((ownerKey ?? "none")+".")) })
            for item in upcoming {
                if version != revision || Task.isCancelled { break }
                if ours.contains(where: { request in
                    request.identifier == item.id &&
                    (request.content.userInfo["start"] as? Double) == item.start.timeIntervalSince1970 &&
                    request.content.interruptionLevel == .timeSensitive
                }) { continue }
                do { try await schedule(id:item.id,start:item.start,test:false) }
                catch { notice = "Some reminders could not be scheduled. Reopen the app to try again." }
            }
            if version == revision {
                disconnectingTests.removeAll()
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier:Self.background)
                if active {
                    let request = BGAppRefreshTaskRequest(identifier:Self.background)
                    request.earliestBeginDate = Date().addingTimeInterval(24*3600)
                    try? BGTaskScheduler.shared.submit(request)
                }
                break
            }
        } while !Task.isCancelled
    }
    private func schedule(id:String,start:Date,test:Bool) async throws {
        let delay = start.timeIntervalSinceNow
        guard delay > 0 else { return }
        let content = UNMutableNotificationContent()
        content.title = test ? "Test appointment" : "Time for your appointment"
        content.body = "Open to record your visit."
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.categoryIdentifier = Self.category
        content.userInfo = ["start":start.timeIntervalSince1970]
        try await center.add(UNNotificationRequest(identifier:id,content:content,trigger:UNTimeIntervalNotificationTrigger(timeInterval:max(1,delay),repeats:false)))
    }
    func testReminder() async {
        guard let key = ownerKey else { return }
        do {
            guard try await center.requestAuthorization(options:[.alert,.sound]) else { notice = "Allow notifications in iPhone Settings."; return }
            guard ownerKey == key else { return }
            try await schedule(id:key+".test."+UUID().uuidString,start:Date().addingTimeInterval(15),test:true)
            notice = "Test reminder scheduled in 15 seconds. Lock your iPhone to try it."
        } catch { notice = "Couldn’t schedule the test reminder." }
    }
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let appointment = notification.request.content.categoryIdentifier == "cc.appointment"
        Task { @MainActor in completionHandler(appointment ? [.banner, .list, .sound] : []) }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let request = response.notification.request
        let id = request.identifier
        let appointment = request.content.categoryIdentifier == "cc.appointment"
        let start = request.content.userInfo["start"] as? Double
        let action = response.actionIdentifier
        // UIKit finishes the notification interaction inside this completion handler.
        Task { @MainActor in
            defer { completionHandler() }
            guard appointment, let start,
                  action == UNNotificationDefaultActionIdentifier || action == "cc.appointment.record" else { return }
            remember(id: id, start: start)
        }
    }
    private func remember(id:String,start:Double) {
        let fields = id.split(separator:".")
        guard fields.count >= 4, id.hasPrefix("cc.visit.") else { return }
        let key = fields.prefix(3).joined(separator:".")
        guard Date().timeIntervalSince1970 < start+3600 else { return }
        defaults.set(["id":id,"expires":start+3600],forKey:key+".pending")
        signal += 1
    }
    private func recentResponses(_ key:String) -> [String:Double] {
        let saved = defaults.dictionary(forKey:key+".consumed") as? [String:Double] ?? [:]
        return saved.filter { $0.value > Date().timeIntervalSince1970 }
    }
    private func pendingTap(owner: String?) -> (key: String, id: String, expiry: Double)? {
        guard let owner, let key = ownerKey, key == "cc.visit."+Self.hash(owner),
              let pending = defaults.dictionary(forKey: key+".pending") else { return nil }
        guard let id = pending["id"] as? String, let expiry = pending["expires"] as? Double,
              expiry > Date().timeIntervalSince1970, enabled || id.contains(".test."),
              recentResponses(key)[id] == nil else {
            defaults.removeObject(forKey: key+".pending")
            return nil
        }
        return (key, id, expiry)
    }

    func hasPendingTap(owner: String?) -> Bool { pendingTap(owner: owner) != nil }

    func consume(owner: String?) -> Bool {
        guard let pending = pendingTap(owner: owner) else { return false }
        var seen = recentResponses(pending.key)
        seen[pending.id] = pending.expiry
        defaults.set(seen, forKey: pending.key+".consumed")
        defaults.removeObject(forKey: pending.key+".pending")
        return true
    }
}

struct AppointmentReminderSettings: View {
    @ObservedObject var reminders = AppointmentReminders.shared

    var body: some View {
        Form {
            Group {
                Section {
                    if reminders.readable {
                        ForEach(reminders.calendars, id: \.calendarIdentifier) { calendar in
                            Toggle(calendar.title, isOn: Binding(
                                get: { reminders.selection.contains(calendar.calendarIdentifier) },
                                set: { _ in reminders.select(calendar.calendarIdentifier) }
                            ))
                        }
                        if reminders.calendars.isEmpty { Text("No calendars are available on this iPhone.") }
                    } else {
                        Button("Connect Apple Calendar") { Task { await reminders.access() } }
                        Link("Open iPhone settings", destination: URL(string: UIApplication.openSettingsURLString)!)
                    }
                } header: {
                    settingsHeading("Calendars")
                } footer: {
                    settingsHelp("Choose calendars to check for appointments. Event details stay on this iPhone.")
                }

                Section {
                    Toggle("Remind me at appointment time", isOn: Binding(
                        get: { reminders.enabled },
                        set: { value in Task { await reminders.setEnabled(value) } }
                    ))
                    .disabled(!reminders.enabled && (!reminders.readable || reminders.selection.isEmpty))
                    NavigationLink("Upcoming appointments") {
                        UpcomingAppointmentsView(reminders: reminders)
                    }
                    .disabled(!reminders.readable || reminders.selection.isEmpty)
                } header: {
                    settingsHeading("Reminders")
                } footer: {
                    settingsHelp("Review appointments from the next year and choose which ones you want reminders for.")
                }

                Section {
                    Button("Send test reminder in 15 seconds") { Task { await reminders.testReminder() } }
                } header: {
                    settingsHeading("Test notification")
                }

                if !reminders.notice.isEmpty {
                    Section {
                        Text(reminders.notice)
                            .font(.footnote)
                            .foregroundStyle(StoryDesignTokens.secondaryInk)
                    }
                }

                if !reminders.selection.isEmpty || reminders.enabled {
                    Section {
                        Button("Disconnect calendars", role: .destructive) { reminders.disconnect() }
                    }
                }
            }
            .listRowBackground(StoryDesignTokens.surface)
        }
        .formStyle(.grouped)
        .storyListCanvas()
        .foregroundStyle(StoryDesignTokens.ink, StoryDesignTokens.secondaryInk)
        .tint(StoryDesignTokens.action)
        .navigationTitle("Visit reminders")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func settingsHeading(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.headline.bold())
            .foregroundStyle(StoryDesignTokens.ink)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }
    private func settingsHelp(_ message: LocalizedStringKey) -> some View {
        Text(message)
            .font(.footnote)
            .foregroundStyle(StoryDesignTokens.secondaryInk)
    }

}

private struct UpcomingAppointmentsView: View {
    @ObservedObject var reminders: AppointmentReminders
    @Environment(\.scenePhase) private var phase
    @State private var items: [AppointmentItem] = []
    @State private var adding = false
    @State private var loading = true
    @State private var refreshID = UUID()

    private func hasReminder(_ item: AppointmentItem) -> Bool {
        reminders.overrides[item.id] ?? item.suggested
    }

    private func removeReminder(for item: AppointmentItem) {
        withAnimation {
            reminders.setOverride(item.suggested ? false : nil, for: item.id)
        }
    }

    var body: some View {
        let days = Dictionary(grouping: items.filter(hasReminder)) { Calendar.current.startOfDay(for: $0.start) }
        List {
            if !reminders.enabled {
                Section {
                    Label("Reminders are off", systemImage: "bell.slash")
                } footer: {
                    Text("You can choose appointments now. Alerts start when you turn on appointment reminders.")
                }
                .listRowBackground(StoryDesignTokens.surface)
            }

            if loading && items.isEmpty {
                ProgressView("Finding appointments…")
                    .listRowBackground(StoryDesignTokens.surface)
            } else if days.isEmpty {
                ContentUnavailableView("No appointment reminders", systemImage: "calendar",
                                       description: Text("Tap Add to find an event in your selected calendars."))
                    .listRowBackground(Color.clear)
            } else {
                ForEach(days.keys.sorted(), id: \.self) { day in
                    Section {
                        ForEach(days[day] ?? []) { item in
                            HStack(spacing: 8) {
                                AppointmentEventLabel(item: item)
                                Button(role: .destructive) {
                                    removeReminder(for: item)
                                } label: {
                                    Image(systemName: "minus.circle")
                                        .font(.title3)
                                        .foregroundStyle(StoryDesignTokens.action)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove reminder for " + item.title)
                            }
                            .listRowSeparator(.visible)
                            .swipeActions(allowsFullSwipe: false) {
                                Button("Remove reminder", systemImage: "bell.slash", role: .destructive) {
                                    removeReminder(for: item)
                                }
                            }
                        }
                    } header: {
                        Text(day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .textCase(nil)
                    }
                    .listRowBackground(StoryDesignTokens.surface)
                }
            }
        }
        .listStyle(.insetGrouped)
        .storyListCanvas()
        .foregroundStyle(StoryDesignTokens.ink, StoryDesignTokens.secondaryInk)
        .tint(StoryDesignTokens.action)
        .navigationTitle("Upcoming appointments")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Add appointment", systemImage: "plus") { adding = true }
                    .labelStyle(.iconOnly)
                    .disabled(!reminders.readable || reminders.selection.isEmpty)
            }
        }
        .sheet(isPresented: $adding) {
            AddAppointmentReminderView(items: items.filter { !hasReminder($0) }) { item in
                reminders.setOverride(item.suggested ? nil : true, for: item.id)
                adding = false
            }
        }
        .task(id: refreshID) {
            loading = true
            let upcoming = await reminders.preview()
            guard !Task.isCancelled else { return }
            items = upcoming
            loading = false
        }
        .onChange(of: reminders.selection) { _, _ in
            items = []
            refreshID = UUID()
        }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
            refreshID = UUID()
        }
        .onChange(of: phase) { _, phase in
            if phase == .active { refreshID = UUID() }
        }
    }

}

private struct AddAppointmentReminderView: View {
    let items: [AppointmentItem]
    let add: (AppointmentItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        let matches = query.isEmpty ? [] : items.filter { $0.title.localizedStandardContains(query) }
        NavigationStack {
            List {
                if query.isEmpty {
                    ContentUnavailableView("Find a calendar event", systemImage: "calendar",
                                           description: Text("Search your selected calendars for events in the next year."))
                        .listRowBackground(Color.clear)
                } else if matches.isEmpty {
                    ContentUnavailableView.search(text: query)
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(matches) { item in
                        Button {
                            add(item)
                        } label: {
                            AppointmentEventLabel(item: item, showsDate: true)
                        }
                        .buttonStyle(.plain)
                        .listRowSeparator(.visible)
                        .listRowBackground(StoryDesignTokens.surface)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .storyListCanvas()
            .navigationTitle("Add appointment")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search calendar events")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

private struct AppointmentEventLabel: View {
    let item: AppointmentItem
    var showsDate = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.title)
                .font(.headline)
                .foregroundStyle(StoryDesignTokens.ink)
            Text(showsDate ? item.start.formatted(date: .abbreviated, time: .shortened)
                 : item.start.formatted(.dateTime.hour().minute()))
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
