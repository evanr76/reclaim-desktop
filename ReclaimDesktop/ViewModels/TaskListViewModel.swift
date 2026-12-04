import SwiftUI
import Observation
import Network

/// Which slice of tasks to show.
enum TaskFilter: String, CaseIterable, Identifiable {
    case active = "Active"
    case overdue = "Overdue"
    case completed = "Completed"
    case all = "All"

    var id: String { rawValue }
    var systemImage: String {
        switch self {
        case .active: return "circle"
        case .overdue: return "exclamationmark.triangle"
        case .completed: return "checkmark.circle"
        case .all: return "tray.full"
        }
    }
}

/// Owns app state: auth/token, the task list, filters, and every mutating
/// operation. Views bind to this and call its async methods.
@MainActor
@Observable
final class TaskListViewModel {
    // Auth
    private(set) var isConfigured: Bool = false
    private(set) var user: ReclaimUser?
    private var client: ReclaimAPIClient?

    // Data
    private(set) var allTasks: [ReclaimTask] = []
    private(set) var lastRefreshed: Date?

    // "Now & Next" scheduled blocks (best-effort; scope-limited keys may 403).
    private(set) var currentEvent: MomentEvent?
    private(set) var nextEvent: MomentEvent?

    /// Task-capable time schemes (custom hours) for the edit pickers.
    private(set) var timeSchemes: [TimeScheme] = []

    // Notification diff state.
    private var prevAtRisk = Set<Int>()
    private var prevUpNext = Set<Int>()
    private var notifSeeded = false

    private func notificationPrefs() -> NotificationPrefs {
        let d = UserDefaults.standard
        func flag(_ k: String) -> Bool { d.object(forKey: k) as? Bool ?? true }
        return NotificationPrefs(
            atRisk: flag("notifyAtRisk"), blockStarting: flag("notifyBlockStarting"),
            upNext: flag("notifyUpNext"), digest: flag("notifyDigest"),
            digestHour: d.object(forKey: "digestHour") as? Int ?? 8
        )
    }

    private func syncNotifications() async {
        let prefs = notificationPrefs()
        guard prefs.anyEnabled else { return }
        let (a, u) = await NotificationScheduler.sync(
            tasks: allTasks, nextEvent: nextEvent, prefs: prefs,
            previousAtRisk: prevAtRisk, previousUpNext: prevUpNext, seed: !notifSeeded)
        prevAtRisk = a; prevUpNext = u; notifSeeded = true
    }

    // UI state
    var filter: TaskFilter = .active
    var searchText: String = ""
    private(set) var isLoading = false
    private(set) var isBusy = false
    var errorMessage: String?
    var statusMessage: String?

    // Auto-refresh + connectivity
    private(set) var isOnline = true
    private let pathMonitor = NWPathMonitor()
    private var refreshTask: Task<Void, Never>?

    /// Which task backend to talk to, read from the shared setting (default v1).
    static func storedMode() -> ReclaimMode {
        ReclaimMode(rawValue: UserDefaults.standard.string(forKey: "reclaimMode") ?? "v1") ?? .v1
    }

    /// Rebuild the client for the current mode and reload. Call after the toggle flips.
    func applyMode() async {
        guard let token = KeychainStore.readToken() else { return }
        client = ReclaimAPIClient(token: token, mode: Self.storedMode())
        user = nil
        await loadTasks()
    }

    init() {
        if let token = KeychainStore.readToken() {
            client = ReclaimAPIClient(token: token, mode: Self.storedMode())
            isConfigured = true
        }
        // Refresh when the Siri/Shortcuts/Spotlight intent adds a task in-process.
        NotificationCenter.default.addObserver(
            forName: .reclaimTaskCreated, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.loadTasks() }
        }
        // Track connectivity so auto-refresh only fires when online.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.isOnline = (path.status == .satisfied) }
        }
        pathMonitor.start(queue: DispatchQueue.global(qos: .utility))
        // Start the periodic refresh from the saved interval (default hourly).
        let stored = UserDefaults.standard.object(forKey: "refreshIntervalMinutes") as? Int ?? 60
        configureAutoRefresh(intervalMinutes: stored)
    }

    /// Restart the periodic background refresh. `0` (Off) stops it.
    func configureAutoRefresh(intervalMinutes: Int) {
        refreshTask?.cancel()
        guard intervalMinutes > 0 else { refreshTask = nil; return }
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Double(intervalMinutes) * 60))
                guard let self, !Task.isCancelled else { break }
                if self.isOnline && self.isConfigured {
                    await self.loadTasks(silent: true)
                }
            }
        }
    }

    /// Up Next tasks plus the highest-priority unfinished tasks, capped at 5 —
    /// the menu-bar glance view.
    var menuBarTasks: [ReclaimTask] {
        let unfinished = allTasks.filter { !$0.isFinished }
        let upNext = unfinished.filter { $0.onDeck == true }.sorted(by: Self.defaultSort)
        let others = unfinished.filter { !($0.onDeck ?? false) }.sorted { a, b in
            let pa = a.priorityEnum ?? .p3, pb = b.priorityEnum ?? .p3
            if pa != pb { return pa < pb }
            return Self.defaultSort(a, b)
        }
        return Array((upNext + others).prefix(5))
    }

    // MARK: - Derived list

    var filteredTasks: [ReclaimTask] {
        let base: [ReclaimTask]
        switch filter {
        case .active: base = allTasks.filter { !$0.isFinished }
        case .overdue: base = allTasks.filter { $0.isOverdue }
        case .completed: base = allTasks.filter { $0.isFinished }
        case .all: base = allTasks
        }

        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let searched = query.isEmpty ? base : base.filter {
            $0.displayTitle.lowercased().contains(query)
                || ($0.notes?.lowercased().contains(query) ?? false)
                || String($0.id).contains(query)
        }

        return searched.sorted(by: Self.defaultSort)
    }

    /// Count badges for the filter picker.
    func count(for filter: TaskFilter) -> Int {
        switch filter {
        case .active: return allTasks.filter { !$0.isFinished }.count
        case .overdue: return allTasks.filter { $0.isOverdue }.count
        case .completed: return allTasks.filter { $0.isFinished }.count
        case .all: return allTasks.count
        }
    }

    /// Overdue first, then by due date (soonest first, undated last),
    /// then by priority.
    private static func defaultSort(_ a: ReclaimTask, _ b: ReclaimTask) -> Bool {
        switch (a.due, b.due) {
        case let (da?, db?) where da != db: return da < db
        case (nil, .some): return false
        case (.some, nil): return true
        default: break
        }
        let pa = a.priorityEnum ?? .p3
        let pb = b.priorityEnum ?? .p3
        if pa != pb { return pa < pb }
        return a.id < b.id
    }

    func task(withID id: Int) -> ReclaimTask? { allTasks.first { $0.id == id } }

    // MARK: - Auth lifecycle

    /// Save a token, verify it against the API, then load tasks.
    func saveToken(_ raw: String) async {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Please enter your Reclaim API key."
            return
        }
        let candidate = ReclaimAPIClient(token: trimmed, mode: Self.storedMode())
        isBusy = true
        defer { isBusy = false }
        do {
            let me = try await candidate.currentUser()
            guard KeychainStore.saveToken(trimmed) else {
                errorMessage = "Could not save the key to the Keychain."
                return
            }
            client = candidate
            user = me
            isConfigured = true
            errorMessage = nil
            statusMessage = "Connected as \(me.displayName)."
            await loadTasks()
        } catch {
            errorMessage = (error as? ReclaimAPIError)?.localizedDescription ?? error.localizedDescription
        }
    }

    /// Forget the token and reset state.
    func signOut() {
        KeychainStore.deleteToken()
        client = nil
        user = nil
        isConfigured = false
        allTasks = []
        lastRefreshed = nil
        statusMessage = "Signed out."
    }

    // MARK: - Loading

    /// Load tasks. `silent` background refreshes don't show the spinner or
    /// surface transient errors (used by the auto-refresh timer).
    func loadTasks(silent: Bool = false) async {
        guard let client else { isConfigured = false; return }
        if !silent { isLoading = true }
        defer { if !silent { isLoading = false } }
        do {
            if user == nil { user = try await client.currentUser() }
            guard let userId = user?.id else {
                if !silent { errorMessage = "Could not determine the current user." }
                return
            }
            allTasks = try await client.fetchTasks(userId: userId)
            lastRefreshed = Date()
            errorMessage = nil
            currentEvent = (try? await client.currentMoment())?.event
            nextEvent = (try? await client.nextMoment())?.event
            if timeSchemes.isEmpty {
                timeSchemes = ((try? await client.fetchTimeSchemes()) ?? []).filter { $0.supportsTasks }
            }
            await syncNotifications()
        } catch let apiError as ReclaimAPIError {
            // Always act on a dead session, even during a silent background refresh.
            if case .unauthorized = apiError {
                signOut()
                if !silent { errorMessage = apiError.localizedDescription }
                return
            }
            guard !silent else { return }   // ignore other transient background failures
            errorMessage = apiError.localizedDescription
        } catch {
            if !silent { errorMessage = error.localizedDescription }
        }
    }

    // MARK: - Bulk mutations

    // Complete/delete apply their result locally and skip the immediate refetch:
    // Reclaim's archive/delete is eventually-consistent, so a refetch right after
    // would return stale rows and the tasks would visibly reappear.

    func bulkComplete(ids: [Int]) async {
        await mutate("Completed \(ids.count) task(s).",
                     optimistic: { self.applyArchived(ids: ids) },
                     reload: false) { try await $0.bulkComplete(ids: ids) }
    }

    func bulkDelete(ids: [Int]) async {
        await mutate("Deleted \(ids.count) task(s).",
                     optimistic: { self.removeTasks(ids: ids) },
                     reload: false) { try await $0.bulkDelete(ids: ids) }
    }

    func bulkReprioritize(ids: [Int], to priority: Priority) async {
        await mutate("Set \(ids.count) task(s) to \(priority.short).",
                     optimistic: { self.apply(ids: ids) { $0.priority = priority.rawValue } }) {
            try await $0.bulkReprioritize(ids: ids, to: priority)
        }
    }

    /// Set priority on the selected tasks and reset the due date to today + the
    /// priority's default window (P1 +7 … P4 +90), in one PATCH.
    func applyPriorityRule(ids: [Int], priority: Priority) async {
        let due = Calendar.current.date(byAdding: .day, value: priority.defaultDueDays, to: Date()) ?? Date()
        await mutate("Set \(ids.count) task(s) to \(priority.short).",
                     optimistic: { self.apply(ids: ids) { $0.priority = priority.rawValue; $0.due = due } }) { client in
            let patch: [String: Any] = ["priority": priority.rawValue, "due": ReclaimAPIClient.isoString(due)]
            for id in ids { try await client.updateTask(id: id, patch: patch) }
        }
    }

    /// Snooze: push each task's due out by its priority's window, from its
    /// current due (or today if none).
    func snoozeByPriority(ids: [Int]) async {
        let updates: [(id: Int, due: Date)] = ids.compactMap { id in
            guard let t = task(withID: id) else { return nil }
            let base = t.due ?? Date()
            guard let due = Calendar.current.date(byAdding: .day, value: (t.priorityEnum ?? .p3).defaultDueDays, to: base) else { return nil }
            return (id, due)
        }
        guard !updates.isEmpty else { return }
        await mutate("Snoozed \(updates.count) task(s).",
                     optimistic: { for u in updates { self.apply(ids: [u.id]) { $0.due = u.due } } }) { client in
            for u in updates { try await client.updateTask(id: u.id, patch: ["due": ReclaimAPIClient.isoString(u.due)]) }
        }
    }

    func bulkReschedule(ids: [Int], due: Date?) async {
        let verb = due == nil ? "Cleared due date on" : "Rescheduled"
        await mutate("\(verb) \(ids.count) task(s).",
                     optimistic: { self.apply(ids: ids) { $0.due = due } }) {
            try await $0.bulkReschedule(ids: ids, due: due)
        }
    }

    func bulkSnooze(ids: [Int], until: Date?) async {
        let verb = until == nil ? "Cleared snooze on" : "Snoozed"
        await mutate("\(verb) \(ids.count) task(s).",
                     optimistic: { self.apply(ids: ids) { $0.snoozeUntil = until } }) {
            try await $0.bulkSnooze(ids: ids, until: until)
        }
    }

    /// Move tasks into / out of "Up Next" (Reclaim's `onDeck` flag).
    func bulkSetUpNext(ids: [Int], onDeck: Bool) async {
        let verb = onDeck ? "Moved \(ids.count) task(s) to Up Next." : "Removed \(ids.count) task(s) from Up Next."
        await mutate(verb,
                     optimistic: { self.apply(ids: ids) { $0.onDeck = onDeck } }) {
            try await $0.bulkSetUpNext(ids: ids, onDeck: onDeck)
        }
    }

    // MARK: - Single-task mutations

    func markComplete(id: Int) async {
        await mutate("Completed task.",
                     optimistic: { self.applyArchived(ids: [id]) },
                     reload: false) { try await $0.markComplete(id: id) }
    }

    func markIncomplete(id: Int) async {
        await mutate("Reopened task.",
                     optimistic: { self.apply(ids: [id]) { $0.status = TaskStatus.scheduled.rawValue; $0.finished = nil } }) {
            try await $0.markIncomplete(id: id)
        }
    }

    /// Apply an edit sheet's field changes to a single task.
    func updateTask(id: Int, patch: [String: Any]) async {
        guard !patch.isEmpty else { return }
        await mutate("Saved changes.") { try await $0.updateTask(id: id, patch: patch) }
    }
    func startTask(id: Int) async {
        await mutate("Started working.", optimistic: { self.apply(ids: [id]) { $0.status = TaskStatus.inProgress.rawValue } }) { try await $0.startTask(id: id) }
    }
    func stopTask(id: Int) async {
        await mutate("Stopped.") { try await $0.stopTask(id: id) }
    }
    func autoPrioritizeByDue() async {
        await mutate("Reprioritized by due date.") { try await $0.reindexByDue() }
    }
    func createTask(title: String, priority: Priority, durationHours: Double, due: Date?) async {
        await mutate("Added task.") {
            _ = try await $0.createTask(title: title, priority: priority, durationHours: durationHours, due: due)
        }
    }

    // MARK: - Optimistic local edits

    /// Mutate the matching tasks in `allTasks` in place.
    private func apply(ids: [Int], _ transform: (inout ReclaimTask) -> Void) {
        let set = Set(ids)
        for i in allTasks.indices where set.contains(allTasks[i].id) {
            transform(&allTasks[i])
        }
    }

    private func applyArchived(ids: [Int]) {
        apply(ids: ids) { $0.status = TaskStatus.archived.rawValue; $0.onDeck = false; $0.finished = Date() }
    }

    private func removeTasks(ids: [Int]) {
        let set = Set(ids)
        allTasks.removeAll { set.contains($0.id) }
    }

    /// Shared wrapper: optimistically update, run the call, optionally refetch,
    /// and revert on failure.
    private func mutate(
        _ successMessage: String,
        optimistic: (() -> Void)? = nil,
        reload: Bool = true,
        _ op: (ReclaimAPIClient) async throws -> Void
    ) async {
        guard let client else { errorMessage = ReclaimAPIError.noToken.localizedDescription; return }
        isBusy = true
        defer { isBusy = false }
        let snapshot = allTasks
        optimistic?()
        do {
            try await op(client)
            statusMessage = successMessage
            errorMessage = nil
            if reload { await loadTasks() }
        } catch let apiError as ReclaimAPIError {
            allTasks = snapshot
            errorMessage = apiError.localizedDescription
        } catch {
            allTasks = snapshot
            errorMessage = error.localizedDescription
        }
    }
}
