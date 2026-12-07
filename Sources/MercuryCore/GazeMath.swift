import CoreGraphics
import Foundation

/// Maps eye/head features to a screen point. Fit from calibration samples with ridge
/// regression on a quadratic feature expansion (a few hundred samples, ~10 raw features).
public struct GazeModel: Codable, Equatable, Sendable {
    /// Per-feature mean and scale from calibration, so the ridge penalty treats features evenly.
    public let mean: [Double]
    public let scale: [Double]
    /// Weights for x and y over the expanded features (bias first).
    public let weightsX: [Double]
    public let weightsY: [Double]
    /// Mean validation error in points, measured after calibration (nil until validated).
    public var validationError: Double?
    /// The display it was calibrated on (global top-left coordinates); gaze is only meaningful there.
    public let screen: CGRect
    /// Leave-one-dot-out error during fitting, and the ridge strength it chose (diagnostics).
    public var crossValidationError: Double?
    public var lambda: Double?
    /// Which raw features the model reads (nil: all), and whether it adds squared terms.
    public var inputs: [Int]?
    public var quadratic: Bool = true

    /// Fits with the ridge strength chosen by leave-one-target-out cross-validation: each
    /// calibration dot is predicted by a model that never saw it, so the choice reflects how well
    /// the fit generalises between dots rather than how well it memorises frame noise.
    public static func fit(
        features allFeatures: [[Double]], targets: [CGPoint], screen: CGRect, inputs: [Int]? = nil, quadratic: Bool = true
    ) -> GazeModel? {
        if let inputs, !allFeatures.allSatisfy({ row in inputs.allSatisfy(row.indices.contains) }) { return nil }
        let features = inputs.map { cols in allFeatures.map { f in cols.map { f[$0] } } } ?? allFeatures
        guard let first = features.first, features.count == targets.count, features.count > first.count * 2 else { return nil }
        let groups = Dictionary(grouping: features.indices, by: { "\(targets[$0].x),\(targets[$0].y)" }).values.map(Array.init)
        func finish(_ model: GazeModel?) -> GazeModel? {
            guard var model else { return nil }
            model.inputs = inputs
            return model
        }
        guard groups.count >= 4 else { return finish(fit(features: features, targets: targets, screen: screen, lambda: 1, quadratic: quadratic)) }

        let n = Double(features.count)
        var best: (lambda: Double, error: Double)?
        for factor in [0.001, 0.01, 0.1, 0.3, 1, 3, 10] {
            let lambda = factor * n // relative to sample count: XᵀX grows with n, so must λ
            var errors: [Double] = []
            for held in groups {
                let heldSet = Set(held)
                let train = features.indices.filter { !heldSet.contains($0) }
                guard let model = fit(features: train.map { features[$0] }, targets: train.map { targets[$0] }, screen: screen, lambda: lambda, quadratic: quadratic)
                else { continue }
                let predictions = held.compactMap { model.predict(features[$0]) }
                guard predictions.count == held.count else { continue }
                let mx = predictions.map(\.x).sorted()[predictions.count / 2], my = predictions.map(\.y).sorted()[predictions.count / 2]
                errors.append(hypot(mx - targets[held[0]].x, my - targets[held[0]].y))
            }
            guard !errors.isEmpty else { continue }
            let mean = errors.reduce(0, +) / Double(errors.count)
            if mean < (best?.error ?? .infinity) { best = (lambda, mean) }
        }
        guard let best, var model = fit(features: features, targets: targets, screen: screen, lambda: best.lambda, quadratic: quadratic)
        else { return nil }
        model.crossValidationError = best.error
        model.lambda = best.lambda
        return finish(model)
    }

    public static func fit(features: [[Double]], targets: [CGPoint], screen: CGRect, lambda: Double, quadratic: Bool = true) -> GazeModel? {
        guard let width = features.first?.count, features.count == targets.count, features.count > width * 2, width > 0,
              features.allSatisfy({ $0.count == width && $0.allSatisfy(\.isFinite) }) else { return nil }
        var mean = [Double](repeating: 0, count: width)
        var scale = [Double](repeating: 0, count: width)
        for f in features { for i in 0..<width { mean[i] += f[i] } }
        mean = mean.map { $0 / Double(features.count) }
        for f in features { for i in 0..<width { scale[i] += pow(f[i] - mean[i], 2) } }
        scale = scale.map { max(sqrt($0 / Double(features.count)), 1e-6) }

        let rows = features.map { expand(normalize($0, mean: mean, scale: scale), quadratic: quadratic) }
        guard let wx = Ridge.solve(rows, targets.map { Double($0.x) }, lambda: lambda),
              let wy = Ridge.solve(rows, targets.map { Double($0.y) }, lambda: lambda)
        else { return nil }
        var model = GazeModel(mean: mean, scale: scale, weightsX: wx, weightsY: wy, validationError: nil, screen: screen)
        model.quadratic = quadratic
        return model
    }

    public func supports(featureCount: Int) -> Bool {
        let width = inputs?.count ?? featureCount
        let terms = 1 + width * (quadratic ? 2 : 1)
        return mean.count == width && scale.count == width && weightsX.count == terms && weightsY.count == terms
            && (inputs?.allSatisfy { (0..<featureCount).contains($0) } ?? true)
    }

    public func predict(_ allFeatures: [Double]) -> CGPoint? {
        if let inputs, !inputs.allSatisfy(allFeatures.indices.contains) { return nil }
        let features = inputs.map { cols in cols.map { allFeatures[$0] } } ?? allFeatures
        guard features.count == mean.count, scale.count == mean.count, features.allSatisfy(\.isFinite),
              mean.allSatisfy(\.isFinite), scale.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil }
        let row = Self.expand(Self.normalize(features, mean: mean, scale: scale), quadratic: quadratic)
        guard row.count == weightsX.count, row.count == weightsY.count else { return nil }
        let x = zip(row, weightsX).reduce(0) { $0 + $1.0 * $1.1 }
        let y = zip(row, weightsY).reduce(0) { $0 + $1.0 * $1.1 }
        guard x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: x, y: y)
    }

    /// Standardised and clamped to ±4σ: one bad frame (a blink half-detected, a glare on glasses)
    /// must not swing a squared term across the screen.
    static func normalize(_ f: [Double], mean: [Double], scale: [Double]) -> [Double] {
        zip(f, zip(mean, scale)).map { min(max(($0 - $1.0) / $1.1, -4), 4) }
    }

    /// Bias and linear terms, plus squares when `quadratic` (more curvature, more overfitting
    /// risk on ~9 calibration targets).
    static func expand(_ f: [Double], quadratic: Bool) -> [Double] {
        quadratic ? [1] + f + f.map { $0 * $0 } : [1] + f
    }
}

extension GazeModel {
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        mean = try fields.decode([Double].self, forKey: .mean)
        scale = try fields.decode([Double].self, forKey: .scale)
        weightsX = try fields.decode([Double].self, forKey: .weightsX)
        weightsY = try fields.decode([Double].self, forKey: .weightsY)
        screen = try fields.decode(CGRect.self, forKey: .screen)
        validationError = try fields.decodeIfPresent(Double.self, forKey: .validationError)
        crossValidationError = try fields.decodeIfPresent(Double.self, forKey: .crossValidationError)
        lambda = try fields.decodeIfPresent(Double.self, forKey: .lambda)
        inputs = try fields.decodeIfPresent([Int].self, forKey: .inputs)
        quadratic = try fields.decodeIfPresent(Bool.self, forKey: .quadratic) ?? true
    }
}

enum Ridge {
    /// Solves (XᵀX + λI) w = Xᵀy (bias unpenalised) by Gaussian elimination with partial pivoting.
    static func solve(_ x: [[Double]], _ y: [Double], lambda: Double) -> [Double]? {
        guard let n = x.first?.count else { return nil }
        var a = [[Double]](repeating: [Double](repeating: 0, count: n + 1), count: n)
        for (row, target) in zip(x, y) {
            for i in 0..<n {
                for j in 0..<n { a[i][j] += row[i] * row[j] }
                a[i][n] += row[i] * target
            }
        }
        for i in 1..<n { a[i][i] += lambda }
        for col in 0..<n {
            guard let pivot = (col..<n).max(by: { abs(a[$0][col]) < abs(a[$1][col]) }), abs(a[pivot][col]) > 1e-12 else { return nil }
            a.swapAt(col, pivot)
            for r in 0..<n where r != col {
                let factor = a[r][col] / a[col][col]
                if factor == 0 { continue }
                for c in col...n { a[r][c] -= factor * a[col][c] }
            }
        }
        return (0..<n).map { a[$0][n] / a[$0][$0] }
    }
}

/// Holds the gaze still while the eyes fixate and jumps when they move — eyes do one or the
/// other, so this beats a generic smoother. A short moving average feeds a fixation centre that
/// averages everything within `radius`; `confirm` consecutive samples outside it start a new
/// fixation there. On real calibration data (raw jitter ~160 pt RMS at 30 fps) the defaults gave
/// ~30 pt jitter and ~230 ms to follow a jump; a One Euro filter only reached ~105 pt.
public struct FixationFilter: Sendable {
    public var window: Int
    public var radius: Double
    public var confirm: Int
    /// Samples a fixation centre averages at most (~1.5 s), so slow drift still shows.
    public var memory: Int

    private var recent: [CGPoint] = []
    private var fixation: [CGPoint] = []
    private var outside: [CGPoint] = []
    public private(set) var center: CGPoint?

    public init(window: Int = 5, radius: Double = 140, confirm: Int = 4, memory: Int = 45) {
        self.window = window
        self.radius = radius
        self.confirm = confirm
        self.memory = memory
    }

    public mutating func filter(_ point: CGPoint) -> CGPoint {
        recent = Array((recent + [point]).suffix(max(1, window)))
        let averaged = Self.mean(recent)
        guard let current = center else {
            fixation = [averaged]
            center = averaged
            return averaged
        }
        if hypot(averaged.x - current.x, averaged.y - current.y) <= radius {
            fixation = Array((fixation + [averaged]).suffix(max(1, memory)))
            outside = []
        } else {
            outside.append(averaged)
            guard outside.count >= confirm else { return current }
            // A saccade: start fresh where the eyes went.
            fixation = outside
            outside = []
            recent = Array(recent.suffix(1))
        }
        let next = Self.mean(fixation)
        center = next
        return next
    }

    public mutating func reset() {
        recent = []; fixation = []; outside = []; center = nil
    }

    private static func mean(_ points: [CGPoint]) -> CGPoint {
        let n = Double(points.count)
        return CGPoint(x: points.map(\.x).reduce(0, +) / n, y: points.map(\.y).reduce(0, +) / n)
    }
}

/// Where the user is looking, in global top-left coordinates.
public struct GazePoint: Equatable, Sendable {
    public let point: CGPoint
    /// Expected error in points (from validation); candidates further than ~2× this are not
    /// "being looked at".
    public let radius: Double
    public let time: TimeInterval

    public init(point: CGPoint, radius: Double, time: TimeInterval) {
        self.point = point
        self.radius = radius
        self.time = time
    }
}

/// Calibration targets: a 3×3 grid inset from the edges, then validation points between them.
public enum CalibrationLayout {
    public static func calibrationPoints(in screen: CGRect, inset: Double = 0.1) -> [CGPoint] {
        let xs = [inset, 0.5, 1 - inset], ys = [inset, 0.5, 1 - inset]
        return ys.flatMap { y in xs.map { x in point(x, y, in: screen) } }
    }

    public static func validationPoints(in screen: CGRect) -> [CGPoint] {
        [(0.3, 0.3), (0.7, 0.3), (0.3, 0.7), (0.7, 0.7)].map { point($0.0, $0.1, in: screen) }
    }

    private static func point(_ x: Double, _ y: Double, in screen: CGRect) -> CGPoint {
        CGPoint(x: screen.minX + x * screen.width, y: screen.minY + y * screen.height)
    }
}
