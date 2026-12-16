import MercuryPluginKit
import Testing
@testable import AeroSpacePlugin

@Suite struct AeroSpaceWindowTests {
    @Test func parsesListWindows() {
        let output = "604\tSafari\t812\t2\tApple — Start Page\n13465\tSafari\t812\t2\tTabs\tin\ttitle\nbad line\n779\tTerminal\t90\t1\t\n"
        #expect(AeroSpaceWindowProvider.parseWindows(output) == [
            PluginWindow(id: "604", app: "Safari", pid: 812, title: "Apple — Start Page", space: "2", nativeWindowID: 604),
            PluginWindow(id: "13465", app: "Safari", pid: 812, title: "Tabs\tin\ttitle", space: "2", nativeWindowID: 13465),
            PluginWindow(id: "779", app: "Terminal", pid: 90, title: "", space: "1", nativeWindowID: 779),
        ])
    }

    @Test func focusesAndReportsFocus() async {
        let cli = FakeCLI(["list-windows": "604\n", "list-workspaces": "2\n"])
        let provider = AeroSpaceWindowProvider(cli: cli)
        #expect(await provider.focus(windowID: "604"))
        #expect(await cli.calls.last == ["focus", "--window-id", "604"])
        #expect(await provider.focusedWindowID() == "604")
        #expect(await provider.focusedSpace() == "2")
    }

    @Test func providerOnlyWithTheCLI() {
        #expect(AeroSpacePlugin(cli: nil).windowProvider == nil)
        #expect(AeroSpacePlugin(cli: FakeCLI()).windowProvider != nil)
    }
}
