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
                let predictions = held.map { model.predict(features[$0]) }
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
        guard let width = features.first?.count, features.count == targets.count, features.count > width * 2 else { return nil }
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

    public func predict(_ allFeatures: [Double]) -> CGPoint {
        let features = inputs.map { cols in cols.map { allFeatures[$0] } } ?? allFeatures
        let row = Self.expand(Self.normalize(features, mean: mean, scale: scale), quadratic: quadratic)
        let x = zip(row, weightsX).reduce(0) { $0 + $1.0 * $1.1 }
        let y = zip(row, weightsY).reduce(0) { $0 + $1.0 * $1.1 }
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

/// One Euro filter (Casiez et al. 2012): heavy smoothing while the gaze rests, little lag when it
/// jumps — exactly the fixation/saccade pattern of eyes.
public struct OneEuroFilter: Sendable {
    public var minCutoff: Double
    public var beta: Double
    public var derivativeCutoff: Double
    private var last: (value: CGPoint, derivative: CGPoint, time: TimeInterval)?

    public init(minCutoff: Double = 0.8, beta: Double = 0.004, derivativeCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    public mutating func filter(_ point: CGPoint, at time: TimeInterval) -> CGPoint {
        guard let last, time > last.time else {
            self.last = (point, .zero, time)
            return point
        }
        let dt = time - last.time
        func alpha(_ cutoff: Double) -> Double {
            let tau = 1 / (2 * .pi * cutoff)
            return 1 / (1 + tau / dt)
        }
        let rawDerivative = CGPoint(x: (point.x - last.value.x) / dt, y: (point.y - last.value.y) / dt)
        let ad = alpha(derivativeCutoff)
        let derivative = CGPoint(
            x: ad * rawDerivative.x + (1 - ad) * last.derivative.x,
            y: ad * rawDerivative.y + (1 - ad) * last.derivative.y
        )
        let speed = hypot(derivative.x, derivative.y)
        let a = alpha(minCutoff + beta * speed)
        let value = CGPoint(x: a * point.x + (1 - a) * last.value.x, y: a * point.y + (1 - a) * last.value.y)
        self.last = (value, derivative, time)
        return value
    }

    public mutating func reset() { last = nil }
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
