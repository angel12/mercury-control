import Foundation

struct T3LaunchOptions: Equatable {
    var provider = ""
    var model = ""
    var worktree = false
    var base = "origin/main"
}

struct T3Question: Decodable, Equatable {
    struct Item: Decodable, Equatable { let id, question: String }
    let requestId: String
    let questions: [Item]
}

/// An immutable preview. Re-resolving the original spoken names also catches new ambiguity.
struct T3Proposal: Equatable {
    enum Action: Equatable {
        case message(String)
        case answer(T3Question, String)
        case launch(T3LaunchOptions, String)
        case stop(String)
    }
    let command: T3Command
    let environment: String
    let project: T3Project
    let thread: T3Thread?
    let action: Action

    var preview: String {
        var lines = ["Environment \(environment)", "\(project.title) · \(project.workspaceRoot) · \(project.id)"]
        if let thread {
            lines += ["\(thread.title) · \(thread.threadId)", "\(thread.status) · \(thread.providerInstanceId) · \(thread.model) · \(thread.runtimeMode)"]
        }
        switch action {
        case .message(let text): lines += ["Send as a new turn (queue if busy)", text]
        case .answer(let request, let text): lines += ["Answer pending question", request.questions[0].question, text]
        case .stop(let run): lines += ["Stop active run \(run)"]
        case .launch(let options, let text):
            lines += ["Launch supervised · \(options.provider) · \(options.model)",
                      options.worktree ? "New worktree from \(options.base)" : "Project checkout", text]
        }
        return lines.joined(separator: "\n\n")
    }
}

struct T3Review {
    let proposal: T3Proposal
    let requestID = UUID().uuidString
    let created = ContinuousClock.now
    var deadline: ContinuousClock.Instant { created + .seconds(45) }
}

struct T3Outcome {
    let message: String
    var threadID: String?
    var runID: String?
}

extension T3Session {
    func prepare(_ command: T3Command, options: T3LaunchOptions) async throws -> T3Proposal {
        guard grant.operate == true else { throw T3Failure.upgrade }
        if case .launch(let name, let message) = command {
            let directory = try await directory(projectsOnly: true)
            let project = try directory.project(name)
            var choice = options
            if choice.provider.isEmpty && choice.model.isEmpty {
                choice.provider = project.defaultModelSelection?.instanceId ?? ""
                choice.model = project.defaultModelSelection?.model ?? ""
            }
            guard !choice.provider.isEmpty, !choice.model.isEmpty, !choice.worktree || !choice.base.isEmpty else {
                throw T3Failure.model
            }
            return T3Proposal(command: command, environment: directory.environment, project: project,
                              thread: nil, action: .launch(choice, message))
        }
        let name: String
        switch command {
        case .send(let target, _), .answer(let target, _), .stop(let target): name = target
        default: throw T3Failure.invalid
        }
        let directory = try await directory()
        let match = try directory.thread(name)
        guard match.readOnly != true, match.parentThreadId == nil else { throw T3Failure.rejected }
        let thread = try await detail(match).thread
        guard thread.readOnly != true, thread.parentThreadId == nil else { throw T3Failure.rejected }
        let action: T3Proposal.Action
        switch command {
        case .send(_, let message):
            guard thread.pendingRequestCount == 0, thread.pendingQuestionRequestIds?.isEmpty != false,
                  thread.status != "waiting" else { throw T3Failure.question }
            action = .message(message)
        case .answer(_, let message):
            guard let ids = thread.pendingQuestionRequestIds, ids.count == 1,
                  thread.pendingRequestCount == 1 else { throw T3Failure.question }
            let question: T3Question = try await call("t3_pending_request", [
                "action": "read", "threadId": thread.threadId, "requestId": ids[0]])
            guard question.requestId == ids[0], question.questions.count == 1 else { throw T3Failure.question }
            action = .answer(question, message)
        case .stop:
            guard let run = thread.activeRunId else { throw T3Failure.inactive }
            action = .stop(run)
        default: throw T3Failure.invalid
        }
        return T3Proposal(command: command, environment: directory.environment, project: try directory.parent(match),
                          thread: thread, action: action)
    }

    func confirm(_ review: T3Review, options: T3LaunchOptions, spokenAt: ContinuousClock.Instant,
                 permitted: @MainActor () -> Bool = { true },
                 willDispatch: @MainActor () -> Void = {}) async throws -> T3Outcome {
        let proposal = review.proposal
        guard spokenAt >= review.created, spokenAt <= .now, .now < review.deadline,
              try await prepare(proposal.command, options: options) == proposal, permitted() else { throw T3Failure.changed }
        try Task.checkCancellation()
        let id = review.requestID
        let project = proposal.project.id
        var args: Object = ["clientRequestId": id]
        let tool: String
        if let thread = proposal.thread { args["threadId"] = thread.threadId }
        switch proposal.action {
        case .launch(let options, let text):
            tool = "t3_thread_launch"
            args["projectId"] = project
            args["title"] = "Mercury " + String(id.prefix(8))
            args["message"] = text
            args["runtimeMode"] = "approval-required"
            args["modelSelection"] = ["instanceId": options.provider, "model": options.model]
            var strategy: Object = ["type": options.worktree ? "worktree" : "root"]
            if options.worktree {
                strategy["baseRef"] = options.base
                strategy["startFromOrigin"] = options.base.hasPrefix("origin/")
            }
            args["workspaceStrategy"] = strategy
        case .message(let text):
            tool = "t3_thread_send"
            args["message"] = text
            args["mode"] = "queue"
        case .answer(let question, let text):
            tool = "t3_pending_request"
            args.removeValue(forKey: "clientRequestId")
            args["action"] = "respond"
            args["requestId"] = question.requestId
            args["answers"] = [question.questions[0].id: text]
        case .stop(let run):
            tool = "t3_thread_interrupt"
            args["runId"] = run
        }
        struct Reply: Decodable {
            let threadId, projectId, runId, delivery, status, messageId: String?
            let sequence: Int?
        }
        do {
            willDispatch()
            let reply: Reply = try await call(tool, args, deadline: review.deadline)
            switch proposal.action {
            case .launch:
                guard reply.projectId == project, let thread = reply.threadId else { throw T3Failure.uncertain }
                return T3Outcome(message: "Launched Mercury \(id.prefix(8)).", threadID: thread, runID: reply.runId)
            case .message:
                guard reply.threadId == proposal.thread?.threadId, reply.messageId != nil,
                      let delivery = reply.delivery else { throw T3Failure.uncertain }
                return T3Outcome(message: "Message \(delivery).", threadID: reply.threadId, runID: reply.runId)
            case .answer:
                guard reply.sequence != nil else { throw T3Failure.uncertain }
                return T3Outcome(message: "Answer submitted.")
            case .stop(let run):
                guard reply.threadId == proposal.thread?.threadId, let status = reply.status,
                      reply.runId == run || status == "no_active_run" else { throw T3Failure.uncertain }
                return T3Outcome(message: status.replacingOccurrences(of: "_", with: " "), runID: reply.runId)
            }
        } catch {
            try Task.checkCancellation()
            if let failure = error as? T3Failure, failure != .uncertain { throw failure }
            if let failure = error as? T3Error, failure == .expired { throw failure }
            // Never repeat a write. A missing launch may still be in flight.
            if case .launch = proposal.action,
               let matches = try? await listThreads(["clientRequestId": id, "projectId": project]),
               matches.count == 1, let thread = matches.first, thread.projectId == project {
                return T3Outcome(message: "Found launched thread \(thread.title).", threadID: thread.threadId)
            }
            throw T3Failure.uncertain
        }
    }
}
