import CryptoKit
import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

@Suite struct ModelInstallerTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let bytes = Data("fixture".utf8)
    private var catalog: ModelCatalog {
        func file(_ name: String) -> ModelCatalog.File {
            .init(path: name, bytes: bytes.count,
                  sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        }
        return .init(source: URL(string: "https://example.invalid")!, revision: "test",
                     shards: [file("text/a"), file("text/b")], projector: file("vision"))
    }

    private func installer(space: Int = .max, fetch: @escaping ModelInstaller.Fetch) -> ModelInstaller {
        ModelInstaller(root: root, catalog: catalog, chunk: 4, capacity: { _ in space }, fetch: fetch)
    }

    @Test func projectorConsentNeverDownloadsText() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = installer { _,_,_ in Issue.record("Unexpected download"); return Data() }
        await #expect(throws: ModelInstaller.Failure.changed) {
            try await model.install(.projector) { _,_,_ in }
        }
    }

    @Test func secondInstallerCannotDeleteActiveDownload() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let other = installer { _,_,_ in Issue.record("Unexpected download"); return Data() }
        let first = installer { _,range,_ in
            await #expect(throws: ModelInstaller.Failure.busy) { try await other.remove() }
            return bytes.subdata(in: range)
        }
        try await first.install(.text) { _,_,_ in }
        #expect(await other.status().installed)
        try await other.remove()
    }

    @Test func detectReplacedFileEvenAtSameSize() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = installer { _,range,_ in bytes.subdata(in: range) }
        try await model.install(.text) { _,_,_ in }
        let path = root.appending(path: "test/a")
        try Data(repeating: 1, count: bytes.count).write(to: path, options: .atomic)
        #expect(await model.status().damaged)
        #expect(!(await model.status().installed))
        try await model.remove()
        #expect(!(await model.status().damaged))
    }

    @Test func rejectLinkedPartial() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "test.partial")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let unrelated = root.appending(path: "unrelated")
        try Data([1]).write(to: unrelated)
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "a"), withDestinationURL: unrelated)
        let model = installer { _,_,_ in Issue.record("Unexpected download"); return Data() }
        await #expect(throws: ModelInstaller.Failure.unsafeFile) { try await model.install(.text) { _,_,_ in } }
        #expect(try Data(contentsOf: unrelated) == Data([1]))
    }

    @Test func changedShardPreventsPublication() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = installer { url,range,_ in
            if url.lastPathComponent == "b", range.lowerBound == 0 {
                try Data(repeating: 1, count: bytes.count).write(to: root.appending(path: "test.partial/a"), options: .atomic)
            }
            return bytes.subdata(in: range)
        }
        await #expect(throws: ModelInstaller.Failure.changed) { try await model.install(.text) { _,_,_ in } }
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "test").path))
    }

    @Test func corruptedProjectorPreservesVerifiedText() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = installer { url, range, _ in
            url.lastPathComponent == "vision" ? Data(repeating: 1, count: range.count) : bytes.subdata(in: range)
        }
        await #expect(throws: ModelInstaller.Failure.checksum) {
            try await model.install(.textAndVision) { _,_,_ in }
        }
        let status = await model.status()
        #expect(status.installed)
        #expect(!status.vision)
        #expect(!status.partial)
        #expect(status.textBytesOnDisk == bytes.count * 2)
        let flags = try root.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(flags.isExcludedFromBackup == true)
    }

    @Test func resumeCreditsOnlyUsablePartialBytes() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "test.partial")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try bytes.prefix(4).write(to: folder.appending(path: "a"))
        try (bytes + bytes).write(to: folder.appending(path: "b"))
        let remaining = 2 * bytes.count - 4
        let model = installer(space: (4 << 30) + remaining) { url, range, _ in
            if url.lastPathComponent == "a" { #expect(range.lowerBound == 4) }
            return bytes.subdata(in: range)
        }
        #expect(await model.status().textBytesOnDisk == 4)
        try await model.install(.text) { _,_,_ in }
        #expect(await model.status().installed)
    }

    @Test func runningServerLocksVerifiedFiles() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = installer { _,range,_ in bytes.subdata(in: range) }
        await #expect(throws: ModelInstaller.Failure.changed) { try await model.acquireWeights() }
        try await model.install(.textAndVision) { _,_,_ in }
        let files = try await model.acquireWeights()
        #expect(files.model.lastPathComponent == "a")
        #expect(files.projector?.lastPathComponent == "vision")
        await #expect(throws: ModelInstaller.Failure.busy) { try await model.remove() }
        // Model a concurrently launched child holding a duplicate until exec.
        let lease = try #require(files.lease)
        let duplicate = dup(lease.fileDescriptor)
        try #require(duplicate >= 0)
        defer { close(duplicate) }
        ModelInstaller.unlock(lease)
        try await model.remove()
    }

    @Test func localTiers() {
        for (gb, choice) in [(16, LocalModel.compact), (24, .compact), (32, .iq4), (36, .iq4), (48, .standard), (64, .standard)] {
            let physical = UInt64(gb) << 30
            #expect(LocalModel.suggested(physical: physical) == choice)
            #expect(ModelCapacity.recommend(appleSilicon: true, physical: physical, available: physical,
                                            disk: .max, textBytes: choice.textBytes, residentBytes: choice.residentBytes) == .fits)
        }
        // The standard text shard alone would fit this budget. Adding the projector puts it over.
        #expect(ModelCapacity.recommend(appleSilicon: true, physical: 36 << 30, available: .max,
                                        disk: .max, residentBytes: LocalModel.standard.residentBytes) == .lowMemory)
        #expect(ModelInstaller.Selection.textAndVision.bytes(in: .compact) == 6_598_688_544)
        #expect(ModelInstaller.Selection.textAndVision.bytes(in: .iq4) == 32_935_823_904)
    }

    @Test func compactFileAndProjectorAreIndependentOfOtherModels() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let compact = ModelCatalog(source: catalog.source, revision: catalog.revision,
                                   shards: [catalog.shards[0]], projector: catalog.projector)
        let first = ModelInstaller(root: root.appending(path: "compact"), catalog: compact, capacity: { _ in .max },
                                   fetch: { _, range, _ in bytes.subdata(in: range) })
        let second = ModelInstaller(root: root.appending(path: "standard"), catalog: catalog, capacity: { _ in .max },
                                    fetch: { _, range, _ in bytes.subdata(in: range) })
        try await first.install(.textAndVision) { _,_,_ in }
        #expect(!(await second.status().installed))
        try await second.install(.text) { _,_,_ in }
        try await second.remove()
        let files = try await first.acquireWeights()
        defer { if let lease = files.lease { ModelInstaller.unlock(lease) } }
        #expect(files.model.lastPathComponent == "a")
        #expect(files.projector?.lastPathComponent == "vision")
    }

    @Test func manifest() {
        #expect(ModelCatalog.qwen.shards.reduce(0) { $0 + $1.bytes } == ModelCapacity.qwenBytes)
    }

    @Test func resumeAfterRestartAndAddVision() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = installer { url, range, _ in
            if url.lastPathComponent == "b", range.lowerBound > 0 { throw URLError(.networkConnectionLost) }
            return bytes.subdata(in: range)
        }
        await #expect(throws: URLError.self) { try await first.install(.text) { _,_,_ in } }
        #expect(await first.status().partial)
        #expect(!(await first.status().installed))
        let resumed = installer { url, range, _ in
            #expect(url.lastPathComponent == "b" && range == 4..<7)
            return bytes.subdata(in: range)
        }
        try await resumed.install(.text) { _,_,_ in }
        #expect(await resumed.status().installed)
        #expect(!(await resumed.status().vision))
        let missing = installer { _,_,_ in throw URLError(.fileDoesNotExist) }
        await #expect(throws: URLError.self) { try await missing.install(.projector) { _,_,_ in } }
        #expect(await missing.status().installed)
        let completed = installer { url, range, _ in
            #expect(url.lastPathComponent == "vision")
            return bytes.subdata(in: range)
        }
        try await completed.install(.projector) { _,_,_ in }
        #expect(await completed.status().vision)
        #expect(!(await completed.status().partial))
        try await completed.remove()
        #expect(!(await completed.status().installed))
    }

    @Test func rejectCorruptionAndLowDisk() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let full = installer(space: 1) { _,_,_ in Issue.record("Unexpected download"); return Data() }
        await #expect(throws: ModelInstaller.Failure.storage) { try await full.install(.text) { _,_,_ in } }
        let corrupt = installer { _,range,_ in Data(repeating: 1, count: range.count) }
        await #expect(throws: ModelInstaller.Failure.checksum) { try await corrupt.install(.textAndVision) { _,_,_ in } }
        #expect(!(await corrupt.status().installed))
        let retry = installer { _,range,_ in bytes.subdata(in: range) }
        try await retry.install(.textAndVision) { _,_,_ in }
        #expect(await retry.status().vision)
        #expect(await retry.status().installed)
    }

    @Test func shortRangeNeverAppended() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = installer { _,_,_ in Data([1]) }
        await #expect(throws: ModelInstaller.Failure.invalidRange) { try await model.install(.text) { _,_,_ in } }
        let retry = installer { _,range,_ in
            #expect(range.lowerBound.isMultiple(of: 4))
            return bytes.subdata(in: range)
        }
        try await retry.install(.text) { _,_,_ in }
        #expect(await retry.status().installed)
    }

    @Test func cancellationDoesNotPublish() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let model = installer { _,range,_ in
            withUnsafeCurrentTask { $0?.cancel() }
            return bytes.subdata(in: range)
        }
        let task = Task { try await model.install(.text) { _,_,_ in } }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!(await model.status().installed))
        try await model.remove()
        #expect(!(await model.status().partial))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MERCURY_TEST_HF"] == "1"), arguments: LocalModel.allCases)
    func publishedRange(_ choice: LocalModel) async throws {
        let model = choice.catalog
        for file in model.shards + [model.projector] {
            let url = model.source.appending(path: "resolve/\(model.revision)/\(file.path)")
            let prefix = try await ModelInstaller.download(url, 0..<32, file.bytes)
            #expect(prefix.prefix(4) == Data("GGUF".utf8))
            let tail = try await ModelInstaller.download(url, (file.bytes - 32)..<file.bytes, file.bytes)
            #expect(tail.count == 32)
        }
    }
}
