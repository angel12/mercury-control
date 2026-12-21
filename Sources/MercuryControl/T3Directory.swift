import Foundation
import MercuryCore

struct T3Project: Decodable, Equatable {
    struct Selection: Decodable, Equatable {
        let instanceId: String?
        let model: String?
    }
    let id, title, workspaceRoot: String
    let deletedAt, archivedAt: String?
    let defaultModelSelection: Selection?
}

struct T3Thread: Decodable, Equatable {
    let threadId, projectId, title, status: String
    let providerInstanceId, model, runtimeMode: String
    let latestRunId, activeRunId, parentThreadId: String?
    let waitingForInput, blockedOnThreadWait, readOnly, archived: Bool?
    let pendingQuestionRequestIds: [String]?
    let pendingRequestCount: Int?

    var attention: Bool {
        waitingForInput == true || blockedOnThreadWait == true || (pendingRequestCount ?? 0) > 0 ||
        status == "waiting" || status == "failed"
    }
    var progress: String {
        if status == "failed" { return "failed" }
        if attention { return "blocked" }
        return status.replacingOccurrences(of: "_", with: " ")
    }
}

struct T3Detail: Decodable {
    struct Item: Decodable {
        let type: String
        let text: String?
    }
    let thread: T3Thread
    let items: [Item]
}

struct T3Ambiguous: Error {
    let choices: [String]
    var prompt: String { "Which one? Repeat with a project or ID.\n" + choices.joined(separator: "\n") }
}

struct T3Directory {
    let environment: String
    let projects: [T3Project]
    let threads: [T3Thread]

    private func matches(_ name: String, _ title: String, _ id: String) -> Bool {
        let words = CommandParser.normalizedWords(name)
        return !words.isEmpty && (words == CommandParser.normalizedWords(title) ||
            words == ["id", String(id.lowercased().prefix(8))])
    }

    func project(_ name: String) throws -> T3Project {
        let found = projects.filter { matches(name, $0.title, $0.id) }
        guard let first = found.first else { throw T3Failure.missing }
        guard found.count == 1 else {
            throw T3Ambiguous(choices: found.map { "\($0.title) · \($0.workspaceRoot) · ID \($0.id.prefix(8))" })
        }
        return first
    }

    func parent(_ thread: T3Thread) throws -> T3Project {
        guard let project = projects.first(where: { $0.id == thread.projectId }) else { throw T3Failure.missing }
        return project
    }

    func thread(_ name: String) throws -> T3Thread {
        let found = threads.filter { thread in
            if matches(name, thread.title, thread.threadId) { return true }
            guard let project = try? parent(thread) else { return false }
            return matches(name, thread.title + " in " + project.title, thread.threadId)
        }
        guard let first = found.first else { throw T3Failure.missing }
        guard found.count == 1 else {
            throw T3Ambiguous(choices: found.map {
                "\($0.title) in \((try? parent($0).title) ?? $0.projectId) · ID \($0.threadId.prefix(8))"
            })
        }
        return first
    }

    var summary: String {
        let active = threads.filter { ["running", "preparing", "queued", "starting"].contains($0.status) && !$0.attention }
        let done = threads.filter { $0.status == "completed" }
        let blocked = threads.filter(\.attention)
        return (["\(blocked.count) need attention, \(active.count) running or queued, \(done.count) completed."] +
            blocked.map { "\($0.title) · \($0.progress)" }
            ).joined(separator: "\n")
    }
}

extension T3Session {
    func environmentID() async throws -> String {
        struct Identity: Decodable { let environmentId: String }
        let identity: Identity = try await call(advertised.contains("t3_environment_read") ?
            "t3_environment_read" : "t3_environment_links")
        return identity.environmentId
    }

    func directory(projectsOnly: Bool = false) async throws -> T3Directory {
        struct Page: Decodable { let projects: [T3Project]; let nextCursor: Int? }
        let environment = try await environmentID()
        var projects = [T3Project]()
        var cursor = 0
        while true {
            let page: Page = try await call("t3_project_list", ["limit": 100, "cursor": cursor])
            projects += page.projects.filter { $0.deletedAt == nil && $0.archivedAt == nil }
            guard let next = page.nextCursor else { break }
            guard next > cursor, next <= 10000 else { throw T3Error.response }
            cursor = next
        }
        let threads = projectsOnly ? [] : try await listThreads(["allProjects": true, "includeSubagents": true])
        return T3Directory(environment: environment, projects: projects, threads: threads)
    }

    func listThreads(_ arguments: Object) async throws -> [T3Thread] {
        struct Page: Decodable { let threads: [T3Thread]; let nextCursor: Int? }
        var cursor = 0
        var result = [T3Thread]()
        while true {
            var args = arguments
            args["cursor"] = cursor
            args["limit"] = 100
            let page: Page = try await call("t3_thread_list", args)
            result += page.threads
            guard let next = page.nextCursor else { return result }
            guard next > cursor, next <= 20000 else { throw T3Error.response }
            cursor = next
        }
    }

    func detail(_ thread: T3Thread, messages: Bool = false) async throws -> T3Detail {
        let detail: T3Detail = try await call("t3_thread_read", ["threadId": thread.threadId,
            "limit": messages ? 10 : 1, "maxCharsPerItem": messages ? 2000 : 1])
        guard detail.thread.threadId == thread.threadId, detail.thread.projectId == thread.projectId,
              detail.thread.title == thread.title, detail.thread.archived == false else { throw T3Failure.changed }
        return detail
    }
}

/// Resynchronizing after a gap must not announce the entire backlog.
struct T3Progress {
    private struct Milestone: Equatable {
        let run: String?
        let progress: String
    }
    private var previous: [String: Milestone]?
    private var environment: String?

    mutating func update(_ directory: T3Directory) -> String? {
        var current = [String: Milestone]()
        var blocked = 0, completed = 0
        for thread in directory.threads {
            let milestone = Milestone(run: thread.latestRunId, progress: thread.progress)
            current[thread.threadId] = milestone
            guard let previous, environment == directory.environment,
                  previous[thread.threadId] != milestone else { continue }
            if thread.attention { blocked += 1 }
            else if thread.status == "completed" { completed += 1 }
        }
        previous = current
        environment = directory.environment
        guard blocked + completed > 0 else { return nil }
        return "Need attention: \(blocked). Completed: \(completed)."
    }
}
