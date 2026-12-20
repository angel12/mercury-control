// Only used by the opt-in Cua Driver test. Never activate or read any other app.
import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let window = NSPanel(contentRect: NSRect(x: 50, y: 140, width: 480, height: 320),
                      styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
window.title = "Mercury input test"
let scroll = NSScrollView(frame: window.contentView!.bounds)
scroll.hasVerticalScroller = true
let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 460, height: 5000))
text.string = (1...250).map { "Row \($0)" }.joined(separator: "\n")
text.isEditable = false
scroll.documentView = text
scroll.frame.size.height = 260
window.contentView!.addSubview(scroll)
let button = NSButton(checkboxWithTitle: "Test switch", target: nil, action: nil)
button.frame = NSRect(x: 12, y: 275, width: 135, height: 28)
window.contentView!.addSubview(button)
let field = NSTextView(frame: NSRect(x: 156, y: 275, width: 300, height: 28))
field.string = "Hello old friend"
field.setSelectedRange(NSRange(location: 6, length: 3))
window.contentView!.addSubview(field)
window.initialFirstResponder = field
window.animationBehavior = .none
window.hidesOnDeactivate = false
window.orderBack(nil)

_ = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
    MainActor.assumeIsolated {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() { fputs("fixture became frontmost\n", stderr); exit(2) }
        let state = "\(getpid()) \(window.windowNumber) \(scroll.contentView.bounds.minY) \(button.state.rawValue) \(field.string)"
        try? state.write(toFile: CommandLine.arguments[1], atomically: true, encoding: .utf8)
    }
}
_ = Timer.scheduledTimer(withTimeInterval: 45, repeats: false) { _ in exit(0) }
app.run()
