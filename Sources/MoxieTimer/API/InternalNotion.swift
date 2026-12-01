import Foundation

/// Internal work lives in Notion only, never in Moxie: the "Internal" page in Clients, the Projects linked
/// to it, and Task Tracker tasks. Projects and tasks from here use ids prefixed `notion-` + the page id, so
/// they can travel through the same pickers and drafts as Moxie records.
struct InternalNotion: Sendable {
    static let clientName = "Internal"
    static let idPrefix = "notion-"
    /// Statuses that mean a task is finished; those tasks aren't offered in the pickers.
    static let finishedStatuses: Set<String> = ["Done", "Delivered", "Cancelled"]
    static let finishedProjectStatuses: Set<String> = ["Complete", "Cancelled"]

    private enum Fields {
        static let clientName = "Client Name"
        static let projectName = "Project Name"
        static let projectStatus = "Status"
        static let clients = "🤝 Clients"
        static let taskName = "Task name"
        static let taskStatus = "Status"
        static let taskProject = "Related Project"
        static let due = "Due date"
        static let owner = "Owner"
    }

    let api: NotionAPI
    let clientsDB: String
    let projectsDB: String
    let tasksDB: String

    init(api: NotionAPI, clientsDB: String, projectsDB: String, tasksDB: String) {
        self.api = api
        self.clientsDB = clientsDB
        self.projectsDB = projectsDB
        self.tasksDB = tasksDB
    }

    @MainActor
    init?(settings: AppSettings) {
        guard let api = settings.makeNotion() else { return nil }
        self.api = api
        clientsDB = settings.notionClientsDB
        projectsDB = settings.notionProjectsDB
        tasksDB = settings.notionTasksDB
    }

    /// `notion-<page>` → `<page>`; nil for any other id.
    static func pageId(from id: String?) -> String? {
        guard let id, id.hasPrefix(idPrefix) else { return nil }
        return String(id.dropFirst(idPrefix.count))
    }

    static func id(forPage page: String) -> String { idPrefix + page }

    /// The Clients page named "Internal".
    func clientPage() async throws -> String? {
        let pages = try await api.queryAll(dataSource: clientsDB)
        return pages.first {
            $0.text(Fields.clientName)?.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(Self.clientName) == .orderedSame
        }?.id
    }

    /// Projects linked to the Internal client, open ones first.
    func projects() async throws -> [MoxieProject] {
        guard let client = try await clientPage() else { return [] }
        let pages = try await api.queryAll(
            dataSource: projectsDB,
            filter: ["property": Fields.clients, "relation": ["contains": client]]
        )
        return pages.map { page in
            let status = page.status(Fields.projectStatus)
            return MoxieProject(
                id: Self.id(forPage: page.id),
                name: page.text(Fields.projectName) ?? "Untitled",
                active: status.map { !Self.finishedProjectStatuses.contains($0) } ?? true,
                clientId: Ref.internalClientId,
                hexColor: nil
            )
        }
    }

    /// Open Task Tracker tasks in one Internal project.
    func tasks(in project: Ref) async throws -> [MoxieTask] {
        guard let projectPage = Self.pageId(from: project.id) else { return [] }
        let pages = try await api.queryAll(
            dataSource: tasksDB,
            filter: ["property": Fields.taskProject, "relation": ["contains": projectPage]]
        )
        return pages.compactMap { page in
            if let status = page.status(Fields.taskStatus), Self.finishedStatuses.contains(status) { return nil }
            return Self.task(id: page.id, name: page.text(Fields.taskName) ?? "Untitled task",
                             project: project, due: page.dateStart(Fields.due))
        }
    }

    /// Creates a Task Tracker task for the Internal client, in `project` when given (else client only).
    /// Returns the new page id.
    func createTask(name: String, project: Ref?, due: String?, clientPage knownClient: String? = nil) async throws -> String {
        var properties: [String: Any] = [
            Fields.taskName: NotionAPI.title(name),
            Fields.owner: NotionAPI.select("Molli"),
        ]
        let client: String?
        if let knownClient { client = knownClient } else { client = try await clientPage() }
        if let client { properties[Fields.clients] = NotionAPI.relation([client]) }
        if let projectPage = Self.pageId(from: project?.id) { properties[Fields.taskProject] = NotionAPI.relation([projectPage]) }
        if let due, due.count >= 10 { properties[Fields.due] = NotionAPI.date(day: String(due.prefix(10))) }
        return try await api.createPage(dataSource: tasksDB, properties: properties)
    }

    /// An Internal task as the app's task model.
    static func task(id page: String, name: String, project: Ref?, due: String?) -> MoxieTask {
        MoxieTask(
            id: Self.id(forPage: page), name: name, projectId: project?.id, status: nil, parentTaskId: nil,
            clientId: Ref.internalClientId,
            client: .init(id: Ref.internalClientId, name: clientName),
            project: project.map { .init(id: $0.id, name: $0.name) },
            dueDate: due.map { String($0.prefix(10)) }
        )
    }
}
