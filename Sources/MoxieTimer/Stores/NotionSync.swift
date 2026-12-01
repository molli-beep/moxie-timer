import Foundation
import Observation

/// Keeps Notion's Projects, Task Tracker and Time Tracker databases in step with Moxie.
///
/// Projects and task details (name, due date, priority, description, links) flow Moxie → Notion. Only the
/// properties listed in `TaskFields`/`ProjectFields` are ever written, so everything added in Notion for
/// planning (Area, Owner, Effort, Launch phase…) survives every sync. Time logged from this widget is
/// mirrored into the Time Tracker as one row per entry, linked to its task. Time on the built-in Internal
/// client never goes to Moxie: it links to a Task Tracker task on Notion's Internal client (and project, when
/// one was picked), creating that task when the entry wasn't on one.
///
/// Task **Status** is different: Notion is the source of truth, and a Make scenario pushes it to Moxie
/// (complete/reopen). The sync never writes a task's Status and never maps Moxie's state onto it. The app
/// writes Status in exactly two places, both reading the page fresh from Notion first:
/// - `markInProgressIfToDo`: a timer starts on a task → "To Do" becomes "In progress", nothing else.
/// - `markDoneFromWidget`: you press Done in the widget → "Done", unless it's already Done/Delivered/Cancelled.
/// The Checkbox property is never written.
@MainActor @Observable
final class NotionSync {
    enum State: Equatable {
        case idle, syncing
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var lastSynced: Date?
    /// What the last sync did, e.g. "3 tasks updated, 1 created · 2 time entries".
    private(set) var summary: String?
    /// Last connection test result, for Settings.
    var testResult: (text: String, isError: Bool)?
    /// Moxie task id → its Notion status as last read from Notion. Display only: never written back.
    private(set) var statuses: [String: String] = [:]

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let history: HistoryStore
    @ObservationIgnored private let catalog: Catalog
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var myUserId: Int?
    @ObservationIgnored private var myUserEmail: String?

    /// Notion page ids for the Moxie records already synced, plus a fingerprint of what was last written
    /// so unchanged records cost no requests.
    private struct Links: Codable {
        struct Link: Codable {
            var page: String
            var fingerprint: String
        }
        var projects: [String: Link] = [:]
        var tasks: [String: Link] = [:]
        /// LoggedEntry id → Time Tracker page id.
        var entries: [String: String] = [:]
        /// Internal work with no Notion task picked: "label|project page" → the Task Tracker page made for it,
        /// so repeat entries for the same thing share one task. Optional so older files still decode.
        var internalTasks: [String: String]? = nil
        /// Moxie task id → Notion status last read, so the widget can show it between syncs. Display only.
        /// (Older versions also saved "statusOverrides" here and wrote them on the next sync; that key is
        /// now ignored when the file is read and dropped the next time it's saved.)
        var statuses: [String: String]? = nil
    }

    @ObservationIgnored private var links = Links()
    @ObservationIgnored private let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "MoxieTimer", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appending(path: "notion-sync.json")
    }()

    init(settings: AppSettings, history: HistoryStore, catalog: Catalog) {
        self.settings = settings
        self.history = history
        self.catalog = catalog
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode(Links.self, from: data) {
            links = saved
            statuses = saved.statuses ?? [:]
        }
        schedule()
        log("launch: enabled=\(settings.notionEnabled) token=\(settings.makeNotion() != nil) moxie=\(settings.isConfigured) configured=\(settings.notionIsConfigured)")
        if settings.notionIsConfigured {
            requestSoon(after: 15)
        }
    }

    var isSyncing: Bool { state == .syncing }

    /// The task's status in Notion, when known (as last read; for display only).
    func status(for taskId: String) -> String? { statuses[taskId] }

    // MARK: The one Status write

    static let toDoStatus = "To Do"
    static let inProgressStatus = "In progress"
    static let doneStatus = "Done"
    /// Finished statuses. Done from the widget never overwrites one of these.
    static let finishedStatuses: Set<String> = ["Done", "Delivered", "Cancelled"]

    enum DoneResult {
        /// Status was set to Done.
        case written
        /// Already finished in Notion (the status is attached); left as is.
        case alreadyFinished(String)
        /// No Notion page for the task, or Notion couldn't be reached; nothing written.
        case notWritten(String)
    }

    /// Called when you press Done on a task in the widget (Finish → Done, or the complete button on a
    /// row). Reads the page from Notion right now and sets Status to "Done", unless it's already Done,
    /// Delivered or Cancelled, so a finished status is never overwritten or moved backward. Only Status
    /// is written; Checkbox is not touched. Make then sees Done and completes the task in Moxie.
    func markDoneFromWidget(taskId: String) async -> DoneResult {
        guard settings.notionIsConfigured, let notion = settings.makeNotion() else {
            return .notWritten("Notion isn't connected")
        }
        do {
            guard let page = try await freshTaskPage(for: taskId, notion: notion, action: "done") else {
                return .notWritten("no Notion task carries this Moxie Task ID")
            }
            let current = page.status(TaskFields.status)
            statuses[taskId] = current
            if let current, Self.finishedStatuses.contains(current) {
                log("done: task \(taskId) is already “\(current)” in Notion; Status not touched")
                persist()
                return .alreadyFinished(current)
            }
            try await notion.updatePage(page.id, properties: [TaskFields.status: NotionAPI.status(Self.doneStatus)])
            statuses[taskId] = Self.doneStatus
            persist()
            log("done: task \(taskId) “\(current ?? "no status")” → Done (from the widget)")
            return .written
        } catch {
            log("done: couldn't read/write Status for task \(taskId): \(error.localizedDescription); Status not touched")
            return .notWritten(error.localizedDescription)
        }
    }

    /// Called when a timer starts on a task. Reads the task's page from Notion right now and, only if its
    /// Status is exactly "To Do", sets it to "In progress". Any other status (Done, Delivered, Cancelled,
    /// Waiting on…, Ready for Approval, In progress, empty) is left exactly as it is. Nothing cached is
    /// ever written, and no other property is touched. Returns true only when the write happened.
    @discardableResult
    func markInProgressIfToDo(taskId: String) async -> Bool {
        guard settings.notionIsConfigured, let notion = settings.makeNotion() else { return false }
        do {
            guard let page = try await freshTaskPage(for: taskId, notion: notion, action: "start") else { return false }
            let current = page.status(TaskFields.status)
            statuses[taskId] = current
            guard current == Self.toDoStatus else {
                log("start: task \(taskId) is “\(current ?? "no status")” in Notion; Status not touched")
                persist()
                return false
            }
            try await notion.updatePage(page.id, properties: [TaskFields.status: NotionAPI.status(Self.inProgressStatus)])
            statuses[taskId] = Self.inProgressStatus
            persist()
            log("start: task \(taskId) To Do → In progress")
            return true
        } catch {
            log("start: couldn't read/write Status for task \(taskId): \(error.localizedDescription); Status not touched")
            return false
        }
    }

    /// The task's Notion page, read fresh (never from cache), or nil when there's no single page for it or
    /// the saved link now points at a page with a different Moxie Task ID. `action` labels the log lines.
    private func freshTaskPage(for taskId: String, notion: NotionAPI, action: String) async throws -> NotionAPI.Page? {
        // Internal tasks live only in Notion: the id is the page itself.
        if let page = InternalNotion.pageId(from: taskId) { return try await notion.page(page) }
        guard let pageId = try await taskPageId(for: taskId, notion: notion) else {
            log("\(action): no single Notion task carries Moxie Task ID \(taskId); Status not touched")
            return nil
        }
        let page = try await notion.page(pageId)
        // A stale link (page re-pointed at another Moxie task) is never written.
        guard page.text(TaskFields.moxieId)?.trimmingCharacters(in: .whitespaces) == taskId else {
            log("\(action): page \(pageId) no longer carries Moxie Task ID \(taskId); Status not touched")
            links.tasks[taskId] = nil
            persist()
            return nil
        }
        return page
    }

    /// The Notion page for a Moxie task: the saved link, else a lookup by Moxie Task ID (exactly one match).
    private func taskPageId(for taskId: String, notion: NotionAPI) async throws -> String? {
        if let page = links.tasks[taskId]?.page { return page }
        let matches = try await notion.queryAll(
            dataSource: settings.notionTasksDB,
            filter: ["property": TaskFields.moxieId, "rich_text": ["equals": taskId]]
        )
        guard matches.count == 1 else {
            if matches.count > 1 { log("start: \(matches.count) Notion tasks carry Moxie Task ID \(taskId); Status not touched") }
            return nil
        }
        return matches[0].id
    }

    // MARK: Scheduling

    /// (Re)starts the periodic sync from the interval in Settings.
    func schedule() {
        timer?.invalidate()
        timer = nil
        let minutes = max(settings.notionSyncMinutes, 5)
        let timer = Timer(timeInterval: TimeInterval(minutes * 60), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.settings.notionIsConfigured else { return }
                Task { await self.sync(userInitiated: false) }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Syncs shortly, coalescing bursts (a finished task, then its time entry a second later) into one run.
    func requestSoon(after seconds: Double = 20) {
        guard settings.notionIsConfigured else { return }
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            await self.sync(userInitiated: false)
        }
    }

    // MARK: Connection test

    func testConnection() async {
        guard let notion = settings.makeNotion() else {
            testResult = ("Paste the integration token first.", true)
            return
        }
        var names: [String] = []
        for (label, id) in [("tasks", settings.notionTasksDB), ("projects", settings.notionProjectsDB),
                            ("clients", settings.notionClientsDB), ("time", settings.notionTimeDB)] {
            do {
                names.append(try await notion.dataSourceTitle(id))
            } catch {
                testResult = ("The \(label) database: \(error.localizedDescription)", true)
                return
            }
        }
        testResult = ("Connected: \(names.joined(separator: ", ")).", false)
    }

    // MARK: Sync

    func sync(userInitiated: Bool) async {
        guard state != .syncing else { return }
        guard let notion = settings.makeNotion(), let moxie = settings.makeAPI() else {
            if userInitiated { state = .failed("Add the Notion token (and your Moxie key) in Settings first.") }
            return
        }
        state = .syncing
        log("sync start\(userInitiated ? " (user)" : "")")
        do {
            var counts = Counts()
            let clientPages = try await loadClientPages(notion)
            log("clients: \(clientPages.count) Notion client names")
            let projects = try await syncProjects(notion: notion, moxie: moxie, clientPages: clientPages, counts: &counts)
            log("projects: \(projects.pageByMoxieId.count) linked (\(counts.projectsCreated) created, \(counts.projectsUpdated) updated)")
            let taskPages = try await syncTasks(notion: notion, moxie: moxie, clientPages: clientPages, projects: projects, counts: &counts)
            log("tasks: \(taskPages.count) linked (\(counts.tasksCreated) created, \(counts.tasksUpdated) updated)")
            try await syncTimeEntries(notion: notion, taskPages: taskPages, clientPages: clientPages, counts: &counts)
            persist()
            lastSynced = .now
            summary = counts.description
            state = .idle
            log("sync done: \(counts.description)")
        } catch {
            persist()
            state = .failed(error.localizedDescription)
            log("sync failed: \(error.localizedDescription)")
        }
    }

    /// Appends to `notion-sync.log` next to the links file, for diagnosing failures after the fact.
    nonisolated private func log(_ line: String) {
        let url = fileURL.deletingLastPathComponent().appending(path: "notion-sync.log")
        let stamp = Date.now.formatted(.iso8601)
        let text = "\(stamp) \(line)\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private struct Counts {
        var projectsCreated = 0, projectsUpdated = 0
        var tasksCreated = 0, tasksUpdated = 0
        var entries = 0

        var description: String {
            var parts: [String] = []
            if tasksCreated + tasksUpdated > 0 {
                parts.append("\(tasksUpdated) task\(tasksUpdated == 1 ? "" : "s") updated, \(tasksCreated) created")
            }
            if projectsCreated + projectsUpdated > 0 {
                parts.append("\(projectsUpdated) project\(projectsUpdated == 1 ? "" : "s") updated, \(projectsCreated) created")
            }
            if entries > 0 { parts.append("\(entries) time entr\(entries == 1 ? "y" : "ies")") }
            return parts.isEmpty ? "Everything already up to date." : parts.joined(separator: " · ")
        }
    }

    // MARK: Clients

    /// Notion client page ids keyed by lower-cased Client Name and Moxie Project Name.
    private func loadClientPages(_ notion: NotionAPI) async throws -> [String: String] {
        let pages = try await notion.queryAll(dataSource: settings.notionClientsDB)
        var map: [String: String] = [:]
        for page in pages {
            for key in [page.text("Client Name"), page.text("Moxie Project Name")] {
                if let key = key?.trimmingCharacters(in: .whitespaces).lowercased(), !key.isEmpty, map[key] == nil {
                    map[key] = page.id
                }
            }
        }
        return map
    }

    private func clientPage(named name: String?, in pages: [String: String]) -> String? {
        guard let name else { return nil }
        return pages[name.trimmingCharacters(in: .whitespaces).lowercased()]
    }

    // MARK: Projects

    private enum ProjectFields {
        static let name = "Project Name"
        static let status = "Status"
        static let clients = "🤝 Clients"
        static let moxieId = "Moxie Project ID"
        static let area = "Area"
        /// Self-relation: a sub-project page points at its parent project page.
        static let parent = "Parent project"
    }

    /// The Moxie custom field (a select on tasks) whose options are the sub-project page titles.
    static let subProjectField = "Sub-project"

    /// What one sync run knows about Notion's 💫 Projects, built from a single query so no task costs
    /// an extra lookup.
    struct ProjectIndex {
        /// Moxie project id → page id, only for ids that appear on exactly one page.
        var pageByMoxieId: [String: String] = [:]
        /// Moxie project ids that appear on more than one page, with those pages' titles.
        var duplicates: [String: [String]] = [:]
        /// Parent page id → (lower-cased, trimmed sub-project title → page id).
        var subProjects: [String: [String: String]] = [:]
        /// Page id → title, for messages.
        var titles: [String: String] = [:]
        /// Every page with a Moxie Project ID, by that id (all of them, duplicates included).
        var pagesByMoxieId: [String: [NotionAPI.Page]] = [:]
        /// Title → pages with that title and no Moxie Project ID yet, for matching projects never synced before.
        var unlinkedByTitle: [String: [NotionAPI.Page]] = [:]

        /// The page and every sub-project under it, however deep (ids normalised with `pageKey`).
        func family(of page: String) -> Set<String> {
            var result: Set<String> = [NotionSync.pageKey(page)]
            var queue = [page]
            while let next = queue.popLast() {
                let children = subProjects[next].map { Array($0.values) } ?? []
                for child in children where result.insert(NotionSync.pageKey(child)).inserted {
                    queue.append(child)
                }
            }
            return result
        }
    }

    /// Notion returns page ids with or without dashes depending on where they come from.
    nonisolated static func pageKey(_ id: String) -> String {
        id.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Names compared loosely: case, punctuation and spacing don't matter.
    nonisolated private static func matchKey(_ text: String) -> String {
        text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    private static func key(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func buildProjectIndex(_ pages: [NotionAPI.Page]) -> ProjectIndex {
        var index = ProjectIndex()
        for page in pages {
            let title = page.text(ProjectFields.name) ?? "Untitled"
            index.titles[page.id] = title
            if let id = page.text(ProjectFields.moxieId)?.trimmingCharacters(in: .whitespaces), !id.isEmpty {
                index.pagesByMoxieId[id, default: []].append(page)
            } else {
                index.unlinkedByTitle[matchKey(title), default: []].append(page)
            }
            for parent in page.relationIds(ProjectFields.parent) {
                index.subProjects[parent, default: [:]][key(title)] = page.id
            }
        }
        for (id, pages) in index.pagesByMoxieId {
            if pages.count == 1 {
                index.pageByMoxieId[id] = pages[0].id
            } else {
                index.duplicates[id] = pages.map { index.titles[$0.id] ?? $0.id }
            }
        }
        return index
    }

    /// Which 💫 Projects page a task's Related Project should point at: its sub-project page when the
    /// task's "Sub-project" names one under the parent, else the parent. `note` explains a fallback.
    struct ProjectLink {
        /// Pages for Related Project; usually one. Empty means leave Related Project alone.
        var pages: [String] = []
        var title: String?
        var note: String?

        var page: String? { pages.first }

        init(page: String? = nil, title: String? = nil, note: String? = nil) {
            pages = page.map { [$0] } ?? []
            self.title = title
            self.note = note
        }

        init(pages: [String], title: String?) {
            self.pages = pages
            self.title = title
        }
    }

    /// `current` is the task page's Related Project now. With no "Sub-project" value in Moxie, a link you
    /// set in Notion to the parent or any sub-project under it is kept rather than reset to the parent.
    static func resolveProject(for task: MoxieTask, in index: ProjectIndex, current: [String] = []) -> ProjectLink {
        guard let projectId = task.projectRef?.id ?? task.projectId else {
            return ProjectLink(note: "no Moxie project on the task")
        }
        if let titles = index.duplicates[projectId] {
            return ProjectLink(note: "Moxie project \(projectId) is on \(titles.count) Notion pages (\(titles.joined(separator: ", "))); Related Project left alone")
        }
        guard let parent = index.pageByMoxieId[projectId] else {
            return ProjectLink(note: "no Notion page carries Moxie Project ID \(projectId)")
        }
        let parentTitle = index.titles[parent]
        guard let sub = task.customValue(named: subProjectField) else {
            let family = index.family(of: parent)
            if !current.isEmpty, current.allSatisfy({ family.contains(pageKey($0)) }) {
                let titles = current.compactMap { id in index.titles.first { pageKey($0.key) == pageKey(id) }?.value }
                return ProjectLink(pages: current, title: titles.isEmpty ? parentTitle : titles.joined(separator: ", "))
            }
            return ProjectLink(page: parent, title: parentTitle)
        }
        if let page = index.subProjects[parent]?[key(sub)] {
            return ProjectLink(page: page, title: index.titles[page])
        }
        return ProjectLink(page: parent, title: parentTitle,
                           note: "Sub-project “\(sub)” has no page under “\(parentTitle ?? parent)”; linked to the parent")
    }

    /// Returns the project index, updated with any pages this run created.
    private func syncProjects(notion: NotionAPI, moxie: MoxieAPI, clientPages: [String: String], counts: inout Counts) async throws -> ProjectIndex {
        let existing = try await notion.queryAll(dataSource: settings.notionProjectsDB)
        var index = Self.buildProjectIndex(existing)
        for (id, titles) in index.duplicates {
            log("warning: Moxie project \(id) is on \(titles.count) Notion pages (\(titles.joined(separator: ", "))); neither is updated and its tasks keep their Related Project")
        }

        let clients = try await moxie.clients()
        var seen = Set<String>()
        var claimed = Set<String>()
        for client in clients {
            guard let projects = try? await moxie.projects(clientName: client.name) else { continue }
            let clientPage = clientPage(named: client.name, in: clientPages)
            // The search is by name, so it can return projects of other clients whose names contain this one.
            for project in projects where (project.clientId == nil || project.clientId == client.id) && seen.insert(project.id).inserted {
                if index.duplicates[project.id] != nil { continue }
                let page = index.pagesByMoxieId[project.id]?.first
                    ?? nameMatch(project.name, clientPage: clientPage, in: index, excluding: claimed)
                if let page { claimed.insert(page.id) }
                var properties: [String: Any] = [
                    ProjectFields.name: NotionAPI.title(project.name),
                    ProjectFields.moxieId: NotionAPI.richText(project.id),
                ]
                if let clientPage { properties[ProjectFields.clients] = NotionAPI.relation([clientPage]) }

                if let page {
                    // A project that ended in Moxie closes the Notion one, but only from "Active" so a
                    // deliberate On Hold / Planning / Cancelled set in Notion is kept.
                    if !project.isActive, page.status(ProjectFields.status) == "Active" {
                        properties[ProjectFields.status] = NotionAPI.status("Complete")
                    }
                    let fingerprint = Self.fingerprint(properties)
                    if links.projects[project.id]?.fingerprint != fingerprint || links.projects[project.id]?.page != page.id {
                        try await notion.updatePage(page.id, properties: properties)
                        counts.projectsUpdated += 1
                        await pace()
                    }
                    links.projects[project.id] = .init(page: page.id, fingerprint: fingerprint)
                    index.pageByMoxieId[project.id] = page.id
                    if index.titles[page.id] == nil { index.titles[page.id] = project.name }
                } else if project.isActive {
                    properties[ProjectFields.status] = NotionAPI.status("Active")
                    properties[ProjectFields.area] = NotionAPI.select("Client work")
                    let id = try await notion.createPage(dataSource: settings.notionProjectsDB, properties: properties)
                    counts.projectsCreated += 1
                    links.projects[project.id] = .init(page: id, fingerprint: Self.fingerprint(properties))
                    index.pageByMoxieId[project.id] = id
                    index.titles[id] = project.name
                    await pace()
                }
            }
        }
        return index
    }

    /// A Notion project with the same name and no Moxie ID yet. When several share the name (two clients
    /// can each have an "OBM Retainer"), only one linked to the same client counts; otherwise no match,
    /// so the wrong project is never linked.
    private func nameMatch(_ name: String, clientPage: String?, in index: ProjectIndex, excluding claimed: Set<String>) -> NotionAPI.Page? {
        let candidates = (index.unlinkedByTitle[Self.matchKey(name)] ?? []).filter { !claimed.contains($0.id) }
        let sameClient = candidates.filter { page in
            guard let clientPage else { return false }
            return page.relationIds(ProjectFields.clients).map(Self.pageKey).contains(Self.pageKey(clientPage))
        }
        if sameClient.count == 1 { return sameClient[0] }
        if candidates.count == 1, candidates[0].relationIds(ProjectFields.clients).isEmpty || clientPage == nil {
            return candidates[0]
        }
        return nil
    }

    // MARK: Dry run

    /// For every top-level task in one Moxie project: its name, its Sub-project value and the Notion
    /// project page it would be linked to. Reads only; nothing is written anywhere.
    func dryRunSubProjects(projectId: String) async -> String {
        guard let notion = settings.makeNotion(), let moxie = settings.makeAPI() else {
            return "Not configured: add the Moxie key and the Notion token in Settings first."
        }
        do {
            let index = Self.buildProjectIndex(try await notion.queryAll(dataSource: settings.notionProjectsDB))
            let tasks = try await moxie.allTasks().filter { ($0.projectRef?.id ?? $0.projectId) == projectId && $0.isSubTask != true }
            var lines = ["Dry run · Moxie project \(projectId) · \(tasks.count) task\(tasks.count == 1 ? "" : "s")"]
            if let parent = index.pageByMoxieId[projectId] {
                let subs = index.subProjects[parent]?.values.compactMap { index.titles[$0] }.sorted() ?? []
                lines.append("Parent page: \(index.titles[parent] ?? parent) · sub-projects: \(subs.isEmpty ? "none" : subs.joined(separator: ", "))")
            } else if let titles = index.duplicates[projectId] {
                lines.append("Parent page: AMBIGUOUS, \(titles.count) pages carry this Moxie Project ID: \(titles.joined(separator: ", "))")
            } else {
                lines.append("Parent page: none carries this Moxie Project ID")
            }
            lines.append("")
            for task in tasks.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
                let link = Self.resolveProject(for: task, in: index)
                var line = "• \(task.name)\(task.isOpen ? "" : " (done)")\n    Sub-project: \(task.customValue(named: Self.subProjectField) ?? "—")\n    → \(link.title ?? "no change")"
                if let note = link.note { line += "\n    ⚠︎ \(note)" }
                lines.append(line)
            }
            return lines.joined(separator: "\n")
        } catch {
            return "Dry run failed: \(error.localizedDescription)"
        }
    }

    /// Stops the periodic and pending syncs (used by the dry-run command so it exits without writing).
    func suspend() {
        timer?.invalidate()
        timer = nil
        pending?.cancel()
        pending = nil
    }

    // MARK: Tasks

    private enum TaskFields {
        static let name = "Task name"
        static let status = "Status"
        static let due = "Due date"
        static let priority = "Priority"
        /// Notion's property is literally "Description " with a trailing space.
        static let description = "Description "
        static let project = "Related Project"
        static let clients = "🤝 Clients"
        static let moxieId = "Moxie Task ID"
        static let owner = "Owner"
        // Never written by the sync: "Status" (Notion → Moxie via Make; see markInProgressIfToDo for the
        // one exception) and "Checkbox".
    }

    /// Returns Moxie task id → Notion page id for every synced task.
    private func syncTasks(notion: NotionAPI, moxie: MoxieAPI, clientPages: [String: String], projects: ProjectIndex, counts: inout Counts) async throws -> [String: String] {
        var warned: Set<String> = []
        let existing = try await notion.queryAll(
            dataSource: settings.notionTasksDB,
            filter: ["property": TaskFields.moxieId, "rich_text": ["is_not_empty": true]]
        )
        var byMoxieId: [String: NotionAPI.Page] = [:]
        for page in existing {
            if let id = page.text(TaskFields.moxieId)?.trimmingCharacters(in: .whitespaces), !id.isEmpty { byMoxieId[id] = page }
        }

        await resolveMe(moxie)
        let all = try await moxie.allTasks()
        var result: [String: String] = [:]
        for task in all where task.isSubTask != true && isMine(task) {
            let page = byMoxieId[task.id]
            // A task with no name in Moxie is an empty row, not work; don't create one in Notion for it.
            if page == nil, task.name == "Untitled task" { continue }
            var properties: [String: Any] = [
                TaskFields.name: NotionAPI.title(task.name),
                TaskFields.moxieId: NotionAPI.richText(task.id),
            ]
            if let due = task.dueDate, due.count >= 10 { properties[TaskFields.due] = NotionAPI.date(day: String(due.prefix(10))) }
            if let priority = Self.priorityName(task) { properties[TaskFields.priority] = NotionAPI.select(priority) }
            if let text = task.description?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                properties[TaskFields.description] = NotionAPI.richText(Self.plainText(text))
            }
            // Related Project: the sub-project page when the task's "Sub-project" names one, else the parent.
            // Runs on every update too, so changing the field in Moxie moves the task in Notion.
            let link = Self.resolveProject(for: task, in: projects, current: page?.relationIds(TaskFields.project) ?? [])
            if !link.pages.isEmpty {
                properties[TaskFields.project] = NotionAPI.relation(link.pages)
            }
            if let note = link.note, warned.insert(note).inserted {
                log("warning: \(note) (task “\(task.name)”)")
            }
            if let clientPage = clientPage(named: task.clientRef?.name, in: clientPages) {
                properties[TaskFields.clients] = NotionAPI.relation([clientPage])
            }

            if let page {
                // Status is read for display only. It is never written here, whatever Moxie says: Notion
                // owns Status and Make carries it to Moxie. (Mapping Moxie's open/closed state back onto
                // Notion is what flipped Done tasks to "To Do" before Make had completed them in Moxie.)
                statuses[task.id] = page.status(TaskFields.status)
                let fingerprint = Self.fingerprint(properties)
                if links.tasks[task.id]?.fingerprint != fingerprint || links.tasks[task.id]?.page != page.id {
                    try await notion.updatePage(page.id, properties: properties)
                    counts.tasksUpdated += 1
                    await pace()
                }
                links.tasks[task.id] = .init(page: page.id, fingerprint: fingerprint)
                result[task.id] = page.id
            } else if task.isOpen {
                // No Status on create either: the new page takes the Status property's default in Notion.
                properties[TaskFields.owner] = NotionAPI.select("Molli")
                let id = try await notion.createPage(dataSource: settings.notionTasksDB, properties: properties)
                counts.tasksCreated += 1
                links.tasks[task.id] = .init(page: id, fingerprint: Self.fingerprint(properties))
                result[task.id] = id
                await pace()
            }
            // Tasks already finished in Moxie that never reached Notion are left alone: no backfilling history.
        }
        return result
    }

    /// Moxie's default priority ("Normal") says nothing, so it leaves Notion's Priority alone for planning;
    /// only an explicit Urgent/High, Medium or Low is carried across.
    private static func priorityName(_ task: MoxieTask) -> String? {
        switch task.taskPriority {
        case "Urgent", "High": return "High"
        case "Medium": return "Medium"
        case "Low": return "Low"
        default: return nil
        }
    }

    /// Moxie descriptions are HTML; keep the words.
    private static func plainText(_ html: String) -> String {
        var text = html.replacingOccurrences(of: "<br\\s*/?>|</p>|</div>|</li>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func isMine(_ task: MoxieTask) -> Bool {
        guard settings.notionOnlyMine, let me = myUserId else { return true }
        let assignees = task.assignedToList ?? []
        return assignees.isEmpty || assignees.contains(me)
    }

    private func resolveMe(_ api: MoxieAPI) async {
        let email = settings.userEmail.trimmingCharacters(in: .whitespaces).lowercased()
        guard myUserId == nil || myUserEmail != email else { return }
        guard let users = try? await api.users() else { return }
        myUserId = users.first { $0.user.email?.lowercased() == email }?.user.userId
        myUserEmail = email
    }

    // MARK: Time entries

    private enum TimeFields {
        static let name = "Name"
        static let start = "Start Time"
        static let end = "End Time"
        static let minutes = "Total Time (in Minutes)"
        static let task = "Task"
    }

    /// Mirrors every entry sent to Moxie in the last 60 days whose task has a Notion page, once each.
    private func syncTimeEntries(notion: NotionAPI, taskPages: [String: String], clientPages: [String: String], counts: inout Counts) async throws {
        let cutoff = Date.now.addingTimeInterval(-60 * 86_400)
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        for entry in history.entries where !entry.isPending && entry.start >= cutoff {
            guard links.entries[entry.id] == nil else { continue }
            let minutes = (entry.duration / 60).rounded()
            guard minutes >= 1 else { continue }
            let day = formatter.string(from: entry.start)
            var properties: [String: Any] = [
                TimeFields.start: NotionAPI.date(entry.start, time: true),
                TimeFields.end: NotionAPI.date(entry.end, time: true),
                TimeFields.minutes: NotionAPI.number(minutes),
            ]
            if entry.isInternal {
                // Internal time never reaches Moxie. It links to a Task Tracker task on the Internal client (and
                // its project, if any), so the Time Tracker's Client rollup shows Internal.
                guard let taskPage = try await internalTaskPage(for: entry, notion: notion, clientPages: clientPages) else { continue }
                properties[TimeFields.name] = NotionAPI.title("\(Self.internalLabel(entry)) · \(day)")
                properties[TimeFields.task] = NotionAPI.relation([taskPage])
            } else {
                guard let task = entry.draft.task, let taskPage = taskPages[task.id] else { continue }
                properties[TimeFields.name] = NotionAPI.title("\(task.name) · \(day)")
                properties[TimeFields.task] = NotionAPI.relation([taskPage])
            }
            let id = try await notion.createPage(dataSource: settings.notionTimeDB, properties: properties)
            links.entries[entry.id] = id
            counts.entries += 1
            await pace()
        }
    }

    /// The Task Tracker page an Internal entry's time links to: the Notion task picked for it, else one
    /// made (once) from what the entry was, on the Internal client and its project when one was picked.
    private func internalTaskPage(for entry: LoggedEntry, notion: NotionAPI, clientPages: [String: String]) async throws -> String? {
        if let page = InternalNotion.pageId(from: entry.draft.task?.id) { return page }
        let label = Self.internalLabel(entry)
        let projectPage = InternalNotion.pageId(from: entry.draft.project?.id)
        let key = "\(label.lowercased())|\(projectPage ?? "")"
        if let page = links.internalTasks?[key] { return page }
        let clientPage = clientPage(named: InternalNotion.clientName, in: clientPages)
        if clientPage == nil { log("warning: no “\(InternalNotion.clientName)” page in Clients; Internal task “\(label)” has no client") }
        let internalNotion = InternalNotion(api: notion, clientsDB: settings.notionClientsDB,
                                      projectsDB: settings.notionProjectsDB, tasksDB: settings.notionTasksDB)
        let page = try await internalNotion.createTask(name: label, project: entry.draft.project, due: nil, clientPage: clientPage)
        links.internalTasks = (links.internalTasks ?? [:]).merging([key: page]) { _, new in new }
        log("internal: created Notion task “\(label)”\(projectPage == nil ? " (client only)" : " in its project")")
        await pace()
        return page
    }

    /// What an Internal entry was: its task, else the first line of its notes, else "Internal work".
    private static func internalLabel(_ entry: LoggedEntry) -> String {
        if let task = entry.draft.task?.name, !task.isEmpty { return task }
        let firstLine = entry.draft.notes.split(whereSeparator: \.isNewline).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return firstLine.isEmpty ? "Internal work" : String(firstLine.prefix(120))
    }

    // MARK: Helpers

    /// Stay under Notion's rate limit (about three requests a second).
    private func pace() async {
        try? await Task.sleep(for: .milliseconds(350))
    }

    private static func fingerprint(_ properties: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(properties),
              let data = try? JSONSerialization.data(withJSONObject: properties, options: [.sortedKeys]) else { return UUID().uuidString }
        return String(decoding: data, as: UTF8.self)
    }

    private func persist() {
        links.statuses = statuses
        guard let data = try? JSONEncoder().encode(links) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// Forgets which Notion pages belong to which Moxie records; the next sync re-matches by Moxie ID.
    func resetLinks() {
        links = Links()
        statuses = [:]
        persist()
    }
}
