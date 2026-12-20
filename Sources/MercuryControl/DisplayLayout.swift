import AppKit

/// AppKit describes displays from the bottom left. AX, window captures and
/// synthetic mouse events use points from the top left of the primary display.
struct DisplayLayout: Equatable, Sendable {
    struct Display: Equatable, Sendable {
        let id: CGDirectDisplayID
        let frame: CGRect
        let scale: CGFloat
        var rotation: Double = 0
    }

    let displays: [Display]

    @MainActor static var current: Self {
        Self(displays: NSScreen.screens.map { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return Display(id: id, frame: screen.frame, scale: screen.backingScaleFactor,
                           rotation: id == 0 ? 0 : CGDisplayRotation(id))
        })
    }

    // The capture has already been converted to points. Applying the backing
    // scale again would shift the marker when dragging across a Retina display.
    func globalFrame(of display: Display) -> CGRect {
        CGRect(x: display.frame.minX, y: (displays.first?.frame.maxY ?? 0) - display.frame.maxY,
               width: display.frame.width, height: display.frame.height)
    }

    func canShowWindow(_ bounds: CGRect) -> Bool {
        displays.contains { $0.id != 0 && !globalFrame(of: $0).intersection(bounds).isEmpty }
    }

    func supportsPreview(at point: CGPoint) -> Bool {
        displays.contains { $0.id != 0 && globalFrame(of: $0).contains(point) }
    }
}
