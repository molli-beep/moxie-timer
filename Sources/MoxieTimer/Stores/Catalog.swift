import Foundation
import Observation

/// Cached clients / projects / tasks / tickets fetched from Moxie for the pickers.
@MainActor @Observable
final class Catalog {
    /// Moxie's clients, sorted. `clients` adds the built-in Internal client on top.
    private(set) var moxieClients: [MoxieClient] = []
    /// Every client the pickers offer: Internal first, then Moxie's.
    var clients: [MoxieClient] { [.internalClient] + moxieClients }
    private(set) var projectsByClient: [String: [MoxieProject]] = [:]
    private(set) var tasksByProject: [String: [MoxieTask]] = [:]
    private(set) var ticketsByClient: [String: [MoxieTicket]] = [:]
    private(set) var loading: Set<String> = []
    var lastError: String?

    @ObservationIgnored private let settings: AppSettings

    init(settings: AppSettings) {
        self.settings = settings
    }

    func isLoading(_ key: String) -> Bool { loading.contains(key) }

    func reset() {
        moxieClients = []
        projectsByClient = [:]
        tasksByProject = [:]
        ticketsByClient = [:]
    }

    func loadClients(force: Bool = false) async {
        guard force || moxieClients.isEmpty else { return }
        await fetch("clients") { api in
            let result = try await api.clients()
            self.moxieClients = result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    func loadProjects(for client: Ref, force: Bool = false) async {
        // Internal lives in Notion, not Moxie: its projects are the ones linked to the Internal client there.
        if client.isInternal {
            await fetchNotion("projects:\(client.id)") { notion in
                self.projectsByClient[client.id] = try await notion.projects()
                    .sorted { ($0.isActive ? 0 : 1, $0.name.lowercased()) < ($1.isActive ? 0 : 1, $1.name.lowercased()) }
            }
            return
        }
        guard force || projectsByClient[client.id] == nil else { return }
        await fetch("projects:\(client.id)") { api in
            let result = try await api.projects(clientName: client.name)
            self.projectsByClient[client.id] = result
                .filter { $0.clientId == nil || $0.clientId == client.id }
                .sorted { ($0.isActive ? 0 : 1, $0.name.lowercased()) < ($1.isActive ? 0 : 1, $1.name.lowercased()) }
        }
    }

    func loadTasks(for project: Ref, force: Bool = false) async {
        guard force || tasksByProject[project.id] == nil else { return }
        if InternalNotion.pageId(from: project.id) != nil {
            await fetchNotion("tasks:\(project.id)") { notion in
                self.tasksByProject[project.id] = try await notion.tasks(in: project)
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            }
            return
        }
        await fetch("tasks:\(project.id)") { api in
            let result = try await api.tasks(projectId: project.id)
            self.tasksByProject[project.id] = result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
    }

    func loadTickets(for client: Ref, force: Bool = false) async {
        if client.isInternal { ticketsByClient[client.id] = []; return }
        guard force || ticketsByClient[client.id] == nil else { return }
        await fetch("tickets:\(client.id)") { api in
            let result = try await api.tickets(clientId: client.id)
            self.ticketsByClient[client.id] = result.sorted { ($0.ticketNumber ?? 0) > ($1.ticketNumber ?? 0) }
        }
    }

    /// Creates a ticket (optionally for a client) and adds it to that client's cached list.
    func createTicket(subject: String, comment: String, type: String, client: Ref?) async throws -> MoxieTicket {
        guard let api = settings.makeAPI() else { throw LogError.notConfigured }
        let request = TicketCreateRequest(
            userEmail: settings.userEmail.trimmingCharacters(in: .whitespaces),
            subject: subject,
            comment: comment.isEmpty ? nil : comment,
            ticketType: type.isEmpty ? nil : type,
            formData: client.map { .init(clientId: $0.id) }
        )
        guard let ticket = try await api.createTicket(request) else {
            throw UpdateError("Moxie created the ticket but didn't return it — refresh the ticket list.")
        }
        if let client {
            ticketsByClient[client.id, default: []].insert(ticket, at: 0)
        }
        return ticket
    }

    private func fetchNotion(_ key: String, _ work: (InternalNotion) async throws -> Void) async {
        guard let notion = InternalNotion(settings: settings) else {
            lastError = "Internal projects come from Notion: add the Notion token in Settings → Notion."
            return
        }
        guard !loading.contains(key) else { return }
        loading.insert(key)
        defer { loading.remove(key) }
        do {
            try await work(notion)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func fetch(_ key: String, _ work: (MoxieAPI) async throws -> Void) async {
        guard let api = settings.makeAPI() else {
            lastError = "Add your Moxie API key in Settings."
            return
        }
        guard !loading.contains(key) else { return }
        loading.insert(key)
        defer { loading.remove(key) }
        do {
            try await work(api)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }
}
