import CoreGraphics
import Foundation
import Testing
@testable import MercuryCore

@Suite struct GazeModelTests {
    private final class SeededNoise: RandomNumberGenerator {
        var state: UInt64 = 42
        func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
    }

    private var noiseGenerator = SeededNoise()
    private let screen = CGRect(x: 0, y: 0, width: 1800, height: 1100)

    /// Synthetic "eyes": features are a smooth nonlinear function of the screen point plus noise,
    /// like pupil offset and head pose are.
    private mutating func features(for p: CGPoint, noise: Double = 0) -> [Double] {
        let u = Double(p.x / screen.width) - 0.5, v = Double(p.y / screen.height) - 0.5
        func n() -> Double { noise == 0 ? 0 : Double.random(in: -noise...noise, using: &noiseGenerator) }
        return [0.2 * u + 0.05 * u * u + n(), 0.15 * v + n(), 0.3 * u + n(), -0.1 * v + 0.02 * v * v + n(), 1 + n()]
    }

    @Test mutating func recoversTheMappingFromNineTargets() throws {
        var samples: [[Double]] = [], targets: [CGPoint] = []
        for target in CalibrationLayout.calibrationPoints(in: screen) {
            for _ in 0..<20 {
                samples.append(features(for: target, noise: 0.002))
                targets.append(target)
            }
        }
        let model = try #require(GazeModel.fit(features: samples, targets: targets, screen: screen))
        // Generalises to points between the calibration targets.
        for check in CalibrationLayout.validationPoints(in: screen) {
            let predicted = try #require(model.predict(features(for: check)))
            #expect(hypot(predicted.x - check.x, predicted.y - check.y) < 40, "at \(check) got \(predicted)")
        }
    }

    /// Like the failed real calibration: mostly noise, one feature nearly constant during
    /// calibration and then shifted at prediction time. Predictions must stay sane.
    @Test mutating func noisyFeaturesDoNotExplode() throws {
        var samples: [[Double]] = [], targets: [CGPoint] = []
        for target in CalibrationLayout.calibrationPoints(in: screen) {
            for _ in 0..<37 {
                var f = features(for: target, noise: 0.05)
                f.append(0.3 + Double.random(in: -0.0005...0.0005, using: &noiseGenerator)) // near-constant during calibration
                samples.append(f)
                targets.append(target)
            }
        }
        let model = try #require(GazeModel.fit(features: samples, targets: targets, screen: screen))
        for check in CalibrationLayout.validationPoints(in: screen) {
            var f = features(for: check, noise: 0.05)
            f.append(0.36) // 120σ away
            let p = try #require(model.predict(f))
            #expect(p.x > -screen.width && p.x < 2 * screen.width && p.y > -screen.height && p.y < 2 * screen.height, "\(p)")
        }
        #expect(model.lambda != nil)
    }

    @Test mutating func selectedInputsIgnoreTheRest() throws {
        // The last feature tracks the target during calibration but not afterwards (like head
        // pose moving with the dots); a model told to ignore it is unaffected when it changes.
        var samples: [[Double]] = [], targets: [CGPoint] = []
        for target in CalibrationLayout.calibrationPoints(in: screen) {
            for _ in 0..<20 {
                samples.append(features(for: target, noise: 0.002) + [Double(target.y) / 1000])
                targets.append(target)
            }
        }
        let model = try #require(GazeModel.fit(features: samples, targets: targets, screen: screen, inputs: [0, 1, 2, 3], quadratic: false))
        let check = CalibrationLayout.validationPoints(in: screen)[0]
        let a = model.predict(features(for: check) + [0]), b = model.predict(features(for: check) + [5])
        #expect(a != nil && a == b)
        #expect(model.predict([]) == nil)
        #expect(model.predict([.nan, 0, 0, 0]) == nil)
        #expect(model.inputs == [0, 1, 2, 3])
        #expect(!model.quadratic)
    }

    @Test func rejectsOutOfRangeInputColumns() {
        let frames = Array(repeating: [1.0, 2.0], count: 8)
        for column in [-1, 2] {
            #expect(GazeModel.fit(features: frames, targets: Array(repeating: .zero, count: frames.count),
                                  screen: screen, inputs: [column]) == nil)
        }
    }

    @Test func refusesTooFewSamples() {
        let samples = [[0.1, 0.2], [0.3, 0.4]]
        #expect(GazeModel.fit(features: samples, targets: [.zero, .zero], screen: screen) == nil)
    }

    @Test mutating func roundTripsThroughJSON() throws {
        var samples: [[Double]] = [], targets: [CGPoint] = []
        for target in CalibrationLayout.calibrationPoints(in: screen) {
            for _ in 0..<5 { samples.append(features(for: target, noise: 0.001)); targets.append(target) }
        }
        let model = try #require(GazeModel.fit(features: samples, targets: targets, screen: screen))
        let decoded = try JSONDecoder().decode(GazeModel.self, from: JSONEncoder().encode(model))
        #expect(decoded == model)
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(model)) as? [String: Any])
        legacy.removeValue(forKey: "quadratic")
        let restored = try JSONDecoder().decode(GazeModel.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(restored == model)
        #expect(!restored.supports(featureCount: model.mean.count - 1))
    }

    @Test mutating func calibrationGridCoversTheScreen() {
        let points = CalibrationLayout.calibrationPoints(in: screen)
        #expect(points.count == 9)
        #expect(points.first == CGPoint(x: 180, y: 110))
        #expect(points.last == CGPoint(x: 1620, y: 990))
    }
}

@Suite struct FixationFilterTests {
    @Test func zeroWindowAndMemoryRetainOneSample() {
        var filter = FixationFilter(window: 0, memory: 0)
        #expect(filter.filter(.zero) == .zero)
        #expect(filter.filter(CGPoint(x: 1, y: 2)) == CGPoint(x: 1, y: 2))
    }

    @Test func holdsStillDuringAFixation() {
        var filter = FixationFilter()
        var outputs: [CGPoint] = []
        // ±120 pt noise around (800, 500), like the real per-frame estimates.
        for i in 0..<90 {
            let noise = CGPoint(x: Double((i * 37) % 241) - 120, y: Double((i * 53) % 241) - 120)
            outputs.append(filter.filter(CGPoint(x: 800 + noise.x, y: 500 + noise.y)))
        }
        let settled = outputs.suffix(60)
        let spread = settled.map { hypot($0.x - 800, $0.y - 500) }.max() ?? .infinity
        #expect(spread < 60)
    }

    @Test func jumpsToANewFixationQuickly() {
        var filter = FixationFilter()
        for _ in 0..<30 { _ = filter.filter(CGPoint(x: 200, y: 200)) }
        var frames = 0
        var out = CGPoint.zero
        while frames < 30 {
            out = filter.filter(CGPoint(x: 1400, y: 900))
            frames += 1
            if hypot(out.x - 1400, out.y - 900) < 50 { break }
        }
        #expect(frames <= 8) // ≲ 270 ms at 30 fps
    }

    @Test func ignoresASingleStrayFrame() {
        var filter = FixationFilter()
        for _ in 0..<30 { _ = filter.filter(CGPoint(x: 500, y: 500)) }
        let afterStray = filter.filter(CGPoint(x: 1800, y: 100))
        #expect(hypot(afterStray.x - 500, afterStray.y - 500) < 1)
    }
}

@Suite struct GazeArbitrationTests {
    private func element(_ id: Int, _ label: String, role: String = "AXButton", x: Double, y: Double, w: Double = 70, h: Double = 30) -> ScreenElement {
        ScreenElement(id: id, role: role, label: label, frame: CGRect(x: x, y: y, width: w, height: h))
    }

    @Test func gazePicksAmongIdenticalButtons() {
        // Three "Follow" buttons 40 pt apart; gaze error ~25 pt, looking at the middle row.
        let follows = (0..<3).map { Resolution(element: element($0, "Follow", x: 1700, y: Double(430 + 40 * $0)), score: 0.85, anchor: nil) }
        let gaze = GazePoint(point: CGPoint(x: 1730, y: 482), radius: 25, time: 0)
        #expect(Arbiter.judge(follows, gaze: gaze) == .confident(follows[1]))
    }

    @Test func gazeTooVagueFallsBackToReadingOrder() {
        // Same buttons, but the gaze error (120 pt) is bigger than their spacing.
        let follows = (0..<3).map { Resolution(element: element($0, "Follow", x: 1700, y: Double(430 + 40 * $0)), score: 0.85, anchor: nil) }
        let gaze = GazePoint(point: CGPoint(x: 1730, y: 482), radius: 120, time: 0)
        #expect(Arbiter.lookedAt(follows, gaze: gaze) == nil)
        #expect(Arbiter.judge(follows, gaze: gaze) == .confident(follows[0]))
    }

    @Test func gazeFarFromEverythingIsIgnored() {
        let a = Resolution(element: element(1, "M5 Ultra vs 2 DGX Sparks", role: "AXLink", x: 100, y: 400, w: 300), score: 0.81, anchor: nil)
        let b = Resolution(element: element(2, "M5 Max review", role: "AXLink", x: 100, y: 700, w: 300), score: 0.78, anchor: nil)
        let gaze = GazePoint(point: CGPoint(x: 1600, y: 100), radius: 80, time: 0)
        #expect(Arbiter.judge([a, b], gaze: gaze) == .ambiguous([a, b]))
    }

    @Test func gazeSettlesDistantDifferentCandidates() {
        let a = Resolution(element: element(1, "M5 Ultra vs 2 DGX Sparks", role: "AXLink", x: 100, y: 400, w: 300), score: 0.81, anchor: nil)
        let b = Resolution(element: element(2, "M5 Max review", role: "AXLink", x: 100, y: 700, w: 300), score: 0.78, anchor: nil)
        let gaze = GazePoint(point: CGPoint(x: 260, y: 690), radius: 80, time: 0)
        #expect(Arbiter.judge([a, b], gaze: gaze) == .confident(b))
    }

    @Test func clickThisPicksTheButtonUnderTheGaze() {
        let row = element(1, "Paula Wehmeyer post", role: "AXRow", x: 600, y: 400, w: 600, h: 120)
        let like = element(2, "Like", x: 850, y: 480)
        let reply = element(3, "Reply", x: 620, y: 480)
        let text = element(4, "Some text", role: "AXStaticText", x: 860, y: 482)
        let gaze = GazePoint(point: CGPoint(x: 880, y: 492), radius: 40, time: 0)
        #expect(Arbiter.elementAtGaze([row, like, reply, text], gaze: gaze) == like)
        let away = GazePoint(point: CGPoint(x: 100, y: 1000), radius: 40, time: 0)
        #expect(Arbiter.elementAtGaze([row, like, reply], gaze: away) == nil)
    }
}

@Suite struct DeicticCommandTests {
    @Test(arguments: [
        ("Click this.", Command.clickGaze),
        ("click on that", .clickGaze),
        ("Click here.", .clickGaze),
        ("press this one", .clickGaze),
        ("open it", .clickGaze),
        ("Focus this window.", .focusGazeWindow),
        ("switch to that window", .focusGazeWindow),
        ("Focus here.", .focusGazeWindow),
    ])
    func deictic(_ input: String, _ expected: Command) {
        #expect(CommandParser.parse(input, plugins: []) == expected)
    }

    @Test func existingThisPhrasesKeepTheirMeaning() {
        #expect(CommandParser.parse("Close this tab.", plugins: []) == .closeTab)
        #expect(CommandParser.parse("click this video", plugins: []) == .other("click this video"))
        #expect(CommandParser.parse("Switch to Safari", plugins: []) == .switchToApp("safari"))
    }
}
