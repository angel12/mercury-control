import Foundation
import MercuryCore
import Testing
@testable import MercuryControl

private final class LoaderTestBundle: NSObject {}

@Test func realLoaderReportsEntryPointFailures() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let binaries = folder.appending(path: "Contents/MacOS")
    try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let loader = InProcessPluginLoader()
    func manifest(_ name: String) throws -> PluginManifest {
        try PluginManifest(infoPlist: ["CFBundleExecutable": name, "CFBundleShortVersionString": "1",
                                       "MercuryPlugin": ["Name": "Fixture", "ID": "fixture", "Summary": "", "SDKVersion": 1]],
                           bundleURL: folder)
    }
    for (name, source, expected) in [("missing", "int fixture(void) { return 0; }", PluginLoadError.missingEntryPoint),
                                     ("refused", "void *mercury_plugin_entry(int version) { return 0; }", .refused)] {
        let file = folder.appending(path: name + ".c")
        try source.write(to: file, atomically: true, encoding: .utf8)
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
        compiler.arguments = ["-dynamiclib", file.path, "-o", binaries.appending(path: name).path]
        try compiler.run()
        compiler.waitUntilExit()
        try #require(compiler.terminationStatus == 0)
        #expect(throws: expected) { _ = try loader.load(manifest(name)) }
    }
    let products = Bundle(for: LoaderTestBundle.self).bundleURL.deletingLastPathComponent()
    try FileManager.default.copyItem(at: products.appending(path: "libAeroSpacePlugin.dylib"), to: binaries.appending(path: "aero"))
    #expect(throws: PluginLoadError.idMismatch(manifest: "fixture", plugin: "aerospace")) { _ = try loader.load(manifest("aero")) }
    #expect(InProcessPluginLoader.reason("code signature invalid") == "it isn't signed by the same developer as Mercury Control")
    #expect(InProcessPluginLoader.reason("missing file") == "missing file")
}
