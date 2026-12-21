import Foundation
import Testing
@testable import MercuryControl

/// Opt in explicitly. Never target an existing thread, even if the server returns a duplicate title.
@MainActor @Suite struct T3LiveTests {
    nonisolated private static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["MERCURY_T3_LIVE_URL"] != nil))
    func discovery() async throws {
        let server = try T3Discovery(Self.environment["MERCURY_T3_LIVE_URL"]!)
        let client = T3Client(server)
        defer { client.close() }
        let endpoints = try await server.discover()
        let project = Self.environment["MERCURY_T3_DISPOSABLE_PROJECT"]
        let grant = try await T3Browser.signIn(client, endpoints: endpoints, operate: project != nil)
        do {
            let session = T3Session(client: client, grant: grant)
            _ = try await session.discover()
            print("T3 discovery succeeded. Events advertised:", session.events)
            let directory = try await session.directory()
            print("Read project and thread metadata.")
            if let project {
                let target = try directory.project(project)
                try await exercise(session, project: target, existing: Set(directory.threads.map(\.threadId)))
            }
        } catch {
            try? await client.revoke(grant.token)
            throw error
        }
        try await client.revoke(grant.token)
    }

    private func exercise(_ session: T3Session, project: T3Project, existing: Set<String>) async throws {
        let options = T3LaunchOptions(provider: try #require(Self.environment["MERCURY_T3_PROVIDER"]),
                                      model: try #require(Self.environment["MERCURY_T3_MODEL"]))
        let launch = try await session.prepare(.launch(project.title, "Reply only READY. Do not use tools or change files."), options: options)
        guard launch.project == project else { throw T3Failure.changed }
        let outcome = try await session.confirm(T3Review(proposal: launch), options: options, spokenAt: .now)
        let id = try #require(outcome.threadID)
        guard !existing.contains(id) else { throw T3Failure.changed }
        print("Confirmed test launch.")
        func waitFor(_ statuses: Set<String>) async throws -> T3Thread {
            let deadline = ContinuousClock.now + .seconds(90)
            repeat {
                let threads = try await session.listThreads(["projectId": project.id])
                if let thread = threads.first(where: { $0.threadId == id && $0.projectId == project.id }),
                   statuses.contains(thread.status) { return thread }
                try await Task.sleep(for: .seconds(1))
            } while ContinuousClock.now < deadline
            throw T3Failure.inactive
        }
        let completed = try await waitFor(["completed"])
        print("Observed completion.")
        func verified(_ command: T3Command) async throws -> T3Outcome {
            let proposal = try await session.prepare(command, options: options)
            guard proposal.thread?.threadId == id, proposal.project.id == project.id else { throw T3Failure.changed }
            return try await session.confirm(T3Review(proposal: proposal), options: options, spokenAt: .now)
        }
        let follow = try await verified(.send(completed.title, "Wait 60 seconds before replying READY. Do not change files."))
        print("Confirmed follow-up.")
        let running = try await waitFor(["running"])
        guard running.latestRunId == follow.runID else { throw T3Failure.changed }
        let stopped = try await verified(.stop(running.title))
        #expect(stopped.runID == follow.runID)
        _ = try await waitFor(["interrupted", "cancelled"])
        print("Verified interruption.")
    }
}
