import CryptoKit
import Foundation
import Darwin

struct ModelCatalog: Sendable {
    struct File: Sendable {
        let path: String
        let bytes: Int
        let sha256: String
        var name: String { (path as NSString).lastPathComponent }
    }

    let source: URL
    let revision: String
    let shards: [File]
    let projector: File

    static let compact = ModelCatalog(
        source: URL(string: "https://huggingface.co/unsloth/Qwen3.5-9B-GGUF")!,
        revision: "3885219b6810b007914f3a7950a8d1b469d598a5",
        shards: [File(path: "Qwen3.5-9B-Q4_K_M.gguf", bytes: 5_680_522_464,
                      sha256: "03b74727a860a56338e042c4420bb3f04b2fec5734175f4cb9fa853daf52b7e8")],
        projector: File(path: "mmproj-F16.gguf", bytes: 918_166_080,
                        sha256: "f70dc3509053962b0d0d3ee8a7eacebf5d60aa560cad78254ae8698516ae029f"))

    static let iq4 = ModelCatalog(
        source: qwen.source, revision: qwen.revision,
        shards: [
            File(path: "UD-IQ4_XS/Qwen4-35B-A3B-UD-IQ4_XS-00001-of-00002.gguf", bytes: 20_516_282_464,
                 sha256: "9ac1d6d207656af457571f7acd06896f0af1a71c40cd14ea1c99d2c1d2bd1832"),
            File(path: "UD-IQ4_XS/Qwen4-35B-A3B-UD-IQ4_XS-00002-of-00002.gguf", bytes: 11_520_258_240,
                 sha256: "419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4")
        ], projector: qwen.projector)

    static let qwen = ModelCatalog(
        source: URL(string: "https://huggingface.co/unsloth/Qwen4-35B-A3B-GGUF")!,
        revision: "3260a77d6f04ad2a5b227b1915b6a1d148140fad",
        shards: [
            File(path: "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf", bytes: 24_719_106_144,
                 sha256: "df7f699db92f4950ec820c89925eb40d912ea6a4c3f0388610b37ffe8a9421e6"),
            File(path: "UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00002-of-00002.gguf", bytes: 11_520_258_240,
                 sha256: "419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4")
        ],
        projector: File(path: "mmproj-F16.gguf", bytes: 899_283_200,
                        sha256: "3805de49141d2695d7d399ec67766b9f9d9b5f7b00050c1f3e78b3793be77ac6"))
}

enum LocalModel: String, CaseIterable, Sendable {
    // These identifiers also name the installation folders. Preserve existing downloads.
    case compact = "Qwen3.5-9B-Q4_K_M"
    case iq4 = "Qwen4-35B-A3B-UD-IQ4_XS"
    case standard = "Qwen4-35B-A3B-UD-Q4_K_XL"

    var catalog: ModelCatalog {
        switch self {
        case .compact: .compact
        case .iq4: .iq4
        case .standard: .qwen
        }
    }

    // Qwen4's second shard contains CPU-mapped token tables. Budget the
    // first shard for GPU residency, but both shards for storage.
    // Reserve the projector even for text-only installs so adding vision
    // later doesn't invalidate the recommendation.
    var residentBytes: UInt64 { UInt64(catalog.shards[0].bytes + catalog.projector.bytes) }
    var textBytes: UInt64 { UInt64(ModelInstaller.Selection.text.bytes(in: catalog)) }

    static func suggested(physical: UInt64) -> Self {
        if physical >= 48 << 30 { return .standard }
        if physical >= 32 << 30 { return .iq4 }
        return .compact
    }

    var installer: ModelInstaller { Self.installers[self]! }
    private static let installers = Dictionary(uniqueKeysWithValues: allCases.map { model in
        (model, ModelInstaller(root: URL.applicationSupportDirectory
            .appending(path: "MercuryControl/models/\(model.rawValue)"), catalog: model.catalog))
    })
}

actor ModelInstaller {
    enum Selection: Sendable {
        case text, textAndVision, projector

        func bytes(in catalog: ModelCatalog) -> Int {
            let text = self == .projector ? 0 : catalog.shards.reduce(0) { $0 + $1.bytes }
            return text + (self == .text ? 0 : catalog.projector.bytes)
        }
    }

    enum Failure: LocalizedError, Equatable {
        case busy, storage, invalidRange, checksum, changed, unsafeFile
        case server(Int)
        var errorDescription: String? {
            switch self {
            case .server(429): "The download server is rate limiting requests. Wait and resume later."
            case .server(let code): "The download server returned HTTP \(code). Resume later to retry."
            case .changed: "The model files changed. Check the download options again."
            case .unsafeFile: "Unexpected file in the model directory. Check the managed model files."
            case .busy: "Model files are in use by a local server or download."
            case .storage: "Insufficient storage. Leave at least 4 GiB free after downloading."
            case .invalidRange: "The server did not return the requested part of the model."
            case .checksum: "Verification failed. Resume to download the entire damaged file again."
            }
        }
    }

    struct Status: Sendable, Equatable {
        let textBytesOnDisk: Int
        let installed: Bool
        let vision: Bool
        let partial: Bool
        let damaged: Bool
    }

    typealias Fetch = @Sendable (URL, Range<Int>, Int) async throws -> Data
    private let catalog: ModelCatalog
    private let root: URL
    private let fetch: Fetch
    private let chunk: Int
    private let capacity: @Sendable (URL) throws -> Int
    private var active = false
    private var installed: URL { root.appending(path: catalog.revision) }
    private var staging: URL { root.appending(path: catalog.revision + ".partial") }
    private var projectorStage: URL { root.appending(path: catalog.revision + ".vision.partial") }
    private func staged(_ file: ModelCatalog.File) -> URL {
        (file.path == catalog.projector.path ? projectorStage : staging).appending(path: file.name)
    }
    private let fm = FileManager.default

    init(root: URL, catalog: ModelCatalog = .qwen, chunk: Int = 32 << 20,
         capacity: @escaping @Sendable (URL) throws -> Int = ModelInstaller.freeSpace,
         fetch: @escaping Fetch = ModelInstaller.download) {
        self.root = root
        self.catalog = catalog
        self.chunk = chunk
        self.capacity = capacity
        self.fetch = fetch
    }

    static func freeSpace(_ directory: URL) throws -> Int {
        let url = URL(fileURLWithPath: directory.path, isDirectory: true)
        let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return values.volumeAvailableCapacityForImportantUsage.map(Int.init) ?? values.volumeAvailableCapacity ?? 0
    }

    // Cheap change detection for Settings. Only the streaming hash establishes integrity.
    private struct Stamp: Equatable {
        let inode: UInt64
        let size: Int
        let modified: timespec

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1 else { return nil }
            inode = info.st_ino
            size = Int(info.st_size)
            modified = info.st_mtimespec
        }

        var value: String { "\(inode)-\(size)-\(modified.tv_sec)-\(modified.tv_nsec)" }
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.value == rhs.value }
    }

    private func verified(_ file: ModelCatalog.File) -> Bool {
        let path = installed.appending(path: file.name)
        let marker = path.appendingPathExtension("verified")
        guard let stamp = Stamp(path), stamp.size == file.bytes,
              let length = Stamp(marker)?.size, length < 256,
              let receipt = try? String(contentsOf: marker, encoding: .utf8)
        else { return false }
        return receipt == stamp.value + file.sha256
    }

    func status() -> Status {
        let text = catalog.shards.allSatisfy(verified)
        let credit = catalog.shards.reduce(0) { sum, file in
            let size = Stamp(staged(file))?.size ?? 0
            return sum + (text ? file.bytes : size <= file.bytes ? size : 0)
        }
        let partial = (catalog.shards + [catalog.projector]).contains { fm.fileExists(atPath: staged($0).path) }
        return Status(textBytesOnDisk: credit, installed: text, vision: text && verified(catalog.projector),
                      partial: partial,
                      damaged: !text && fm.fileExists(atPath: installed.path))
    }

    private func checkDirectory(_ folder: URL) throws {
        var info = stat()
        if lstat(folder.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafeFile }
        } else if errno != ENOENT { throw Failure.unsafeFile }
    }

    // Multiple copies of Mercury may share an Application Support directory.
    private func lockDirectory() throws -> FileHandle {
        guard !active else { throw Failure.busy }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try checkDirectory(root)
        let fd = open(root.appending(path: ".lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        return handle
    }

    struct Weights: Sendable {
        static let compactAlias = "mercury-qwen3.5"
        var alias: String { model.lastPathComponent.hasPrefix("Qwen3.5-") ? Self.compactAlias : "mercury-qwen4" }
        let model: URL
        let projector: URL?
        // Keep removal and installation locked while the server maps these files.
        let lease: FileHandle?
    }

    func acquireWeights() throws -> Weights {
        let lock = try lockDirectory()
        do {
            try checkDirectory(installed)
            let state = status()
            guard state.installed, let first = catalog.shards.first else { throw Failure.changed }
            return Weights(model: installed.appending(path: first.name),
                           projector: state.vision ? installed.appending(path: catalog.projector.name) : nil,
                           lease: lock)
        } catch {
            Self.unlock(lock)
            throw error
        }
    }

    // Release the operation lock explicitly. A concurrently launching helper
    // can briefly hold a duplicate of the descriptor until exec closes it.
    static func unlock(_ lock: FileHandle) {
        _ = flock(lock.fileDescriptor, LOCK_UN)
        try? lock.close()
    }

    func remove() throws {
        let lock = try lockDirectory()
        defer { Self.unlock(lock) }
        for folder in [installed, staging, projectorStage] where fm.fileExists(atPath: folder.path) {
            try fm.removeItem(at: folder)
        }
    }

    func install(_ selection: Selection, progress: @Sendable (Int, Int, Bool) async -> Void) async throws {
        let lock = try lockDirectory()
        defer { Self.unlock(lock) }
        active = true
        defer { active = false }
        try Task.checkCancellation()
        for folder in [staging, projectorStage, installed] { try checkDirectory(folder) }
        var directory = root
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try directory.setResourceValues(flags)
        let state = status()
        guard !state.damaged else { throw Failure.changed }
        guard selection != .projector || state.installed else { throw Failure.changed }
        let vision = selection != .text
        let shards = state.installed ? [] : catalog.shards
        let files = shards + (vision && !state.vision ? [catalog.projector] : [])
        guard !files.isEmpty else { return }
        let total = files.reduce(0) { $0 + $1.bytes }
        var done = 0
        for file in files {
            let path = staged(file)
            if let stamp = Stamp(path) {
                if stamp.size > file.bytes { try fm.removeItem(at: path) }
                else { done += stamp.size }
            }
        }
        guard try capacity(root) >= total - done + (4 << 30) else { throw Failure.storage }
        var checked: [URL: Stamp] = [:]
        for file in files {
            try Task.checkCancellation()
            let path = staged(file)
            try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            let fd = open(path.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Failure.unsafeFile }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            guard let initial = Stamp(path), initial.size <= file.bytes else { throw Failure.unsafeFile }
            var offset = Int(try handle.seekToEnd())
            let url = catalog.source.appending(path: "resolve/\(catalog.revision)/\(file.path)")
            while offset < file.bytes {
                await progress(done, total, false)
                try Task.checkCancellation()
                let range = offset..<min(offset + chunk, file.bytes)
                guard try capacity(root) >= total - done + (4 << 30) else { throw Failure.storage }
                let data = try await fetch(url, range, file.bytes)
                try Task.checkCancellation()
                guard data.count == range.count else { throw Failure.invalidRange }
                guard try capacity(root) >= data.count + (4 << 30) else { throw Failure.storage }
                try handle.write(contentsOf: data)
                offset += data.count
                done += data.count
            }
            await progress(done, total, true)
            try handle.synchronize()
            guard let stamp = Stamp(path), stamp.inode == initial.inode, stamp.size == file.bytes
            else { throw Failure.changed }
            try handle.seek(toOffset: 0)
            var hash = SHA256()
            while let block = try autoreleasepool(invoking: { try handle.read(upToCount: 4 << 20) }), !block.isEmpty {
                try Task.checkCancellation()
                hash.update(data: block)
            }
            guard Stamp(path) == stamp else { throw Failure.changed }
            guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256 else {
                try fm.removeItem(at: path)
                throw Failure.checksum
            }
            try Task.checkCancellation()
            checked[path] = stamp
            let projector = file.path == catalog.projector.path
            let target = projector ? installed.appending(path: file.name) : path
            try (stamp.value + file.sha256).write(to: target.appendingPathExtension("verified"),
                                                  atomically: true, encoding: .utf8)
            try Task.checkCancellation()
            if projector {
                guard status().installed, Stamp(path) == stamp else { throw Failure.changed }
                guard rename(path.path, target.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                try? fm.removeItem(at: projectorStage)
            } else if file.path == catalog.shards.last?.path {
                guard checked.allSatisfy({ Stamp($0.key) == $0.value }) else { throw Failure.changed }
                try fm.moveItem(at: staging, to: installed)
            }
        }
    }
}
