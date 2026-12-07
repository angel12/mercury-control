@preconcurrency import AVFoundation
import AppKit
import MercuryCore
import Observation
import Vision

/// Webcam gaze tracking with Apple Vision: face landmarks → eye/head features → a calibrated
/// regression → fixation filter. Coarse by nature (a few percent of the screen at best), so
/// it's used to pick regions and break ties, never to aim at pixels.
@MainActor
@Observable
final class GazeTracker {
    enum State: Equatable {
        case off
        case needsCalibration
        case calibrating
        case tracking
        case failed(String)
    }

    private(set) var state: State = .off
    private(set) var model: GazeModel?
    /// Latest smoothed estimate; read through `current` to get only fresh ones.
    private(set) var latest: GazePoint?
    var enabled: Bool = UserDefaults.standard.bool(forKey: "gazeEnabled") {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "gazeEnabled")
            enabled ? start() : stop()
        }
    }

    /// A gaze estimate no older than `maxAge`, or nil (no face, eyes closed, tracking off).
    func current(maxAge: TimeInterval = 0.3) -> GazePoint? {
        guard state == .tracking, let latest, ProcessInfo.processInfo.systemUptime - latest.time < maxAge else { return nil }
        return latest
    }

    private let camera = GazeCamera()
    private var filter = FixationFilter()
    private var collecting: [[Double]]?
    private let log = Log("gaze")

    private static let modelURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/MercuryControl/gaze.json")

    init() {
        model = Self.loadModel()
        let (frames, sink) = AsyncStream<([Double]?, TimeInterval)>.makeStream(bufferingPolicy: .bufferingNewest(1))
        camera.onFeatures = { features, time in sink.yield((features, time)) }
        frameTask = Task { [weak self] in
            for await (features, time) in frames { self?.receive(features, at: time) }
        }
    }

    @ObservationIgnored nonisolated(unsafe) private var frameTask: Task<Void, Never>?

    deinit { frameTask?.cancel() }

    // MARK: - Lifecycle

    func start() {
        guard enabled else { state = .off; return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in Task { @MainActor [weak self] in self?.start() } }
            return
        default:
            state = .failed("Needs Camera permission")
            return
        }
        if let model, model.screen != Self.calibrationScreen() {
            log.info("Display changed since calibration; recalibration needed")
            self.model = nil
        }
        do {
            try camera.start()
        } catch {
            state = .failed(error.localizedDescription)
            log.error("Camera failed: \(error)")
            return
        }
        state = model == nil ? .needsCalibration : .tracking
        log.info("Gaze tracking started (\(state))")
    }

    func stop() {
        camera.stop()
        latest = nil
        state = .off
    }

    // MARK: - Frames

    /// Every camera frame processed, face or not (for the probe's frame rate).
    private var framesSeen = 0

    private func receive(_ features: [Double]?, at time: TimeInterval) {
        framesSeen += 1
        guard let features else { return } // no face / eyes closed: keep the last estimate until it ages out
        if collecting != nil { collecting?.append(features) }
        guard state == .tracking, let model else { return }
        guard let raw = model.predict(features) else {
            if !model.supports(featureCount: features.count) {
                log.error("Calibration is incompatible with the camera’s \(features.count) features")
                self.model = nil
                latest = nil
                filter.reset()
                state = .needsCalibration
            }
            return
        }
        let smoothed = filter.filter(raw)
        // Clamp to the calibrated display; the regression extrapolates badly past its edges.
        let s = model.screen
        let point = CGPoint(x: min(max(smoothed.x, s.minX), s.maxX), y: min(max(smoothed.y, s.minY), s.maxY))
        latest = GazePoint(point: point, radius: max(model.validationError ?? 120, 40), time: time)
    }

    // MARK: - Calibration

    /// The display gaze is calibrated on: the main one, in global top-left coordinates.
    static func calibrationScreen() -> CGRect {
        guard let screen = NSScreen.screens.first else { return .zero }
        return CGRect(origin: .zero, size: screen.frame.size)
    }

    /// Feature vectors seen during the next `seconds` (frames with a face only).
    func collect(for seconds: Double) async -> [[Double]] {
        collecting = []
        try? await Task.sleep(for: .seconds(seconds))
        defer { collecting = nil }
        return collecting ?? []
    }

    func beginCalibration() -> Bool {
        if !camera.isRunning {
            do { try camera.start() } catch { state = .failed(error.localizedDescription); return false }
        }
        state = .calibrating
        return true
    }

    /// Fits and validates a model. Returns the mean validation error in points, or nil on failure.
    func finishCalibration(samples: [(CGPoint, [[Double]])], validation: [(CGPoint, [[Double]])], saveSamples: Bool = true) async -> Double? {
        let screen = Self.calibrationScreen()
        let features = samples.flatMap { $0.1 }
        let targets = samples.flatMap { target, frames in frames.map { _ in target } }
        log.info("Calibration: \(features.count) frames over \(samples.count) targets")
        if saveSamples { Self.saveSamples(samples: samples, validation: validation) }
        // Cross-validation is a few seconds of maths: keep it off the main thread.
        let fit = await Task.detached { Self.fitModel(features: features, targets: targets, screen: screen) }.value
        guard var fitted = fit else {
            state = model == nil ? .needsCalibration : .tracking
            log.error("Calibration failed: not enough face frames (is the camera seeing you?)")
            return nil
        }
        var errors: [Double] = []
        for (target, frames) in validation where !frames.isEmpty {
            let predictions = frames.compactMap(fitted.predict)
            guard !predictions.isEmpty else { continue }
            // Median per axis: robust to blinks and glances mid-collection.
            let median = CGPoint(x: predictions.map(\.x).sorted()[predictions.count / 2],
                                 y: predictions.map(\.y).sorted()[predictions.count / 2])
            errors.append(hypot(median.x - target.x, median.y - target.y))
        }
        let meanError = errors.isEmpty ? nil : errors.reduce(0, +) / Double(errors.count)
        fitted.validationError = meanError
        model = fitted
        filter.reset()
        Self.save(fitted)
        state = enabled ? .tracking : .off
        if !enabled { camera.stop() }
        if let cv = fitted.crossValidationError, let lambda = fitted.lambda {
            log.info(String(format: "Fit: λ %.1f, leave-one-dot-out error %.0f pt", lambda, cv))
        }
        if let meanError {
            let diagonal = hypot(screen.width, screen.height)
            log.info(String(format: "Validation error %.0f pt (%.1f%% of the screen diagonal)", meanError, 100 * meanError / diagonal))
        }
        return meanError
    }

    /// `--gaze-probe`: run the camera for a few seconds and log whether faces and eyes are being
    /// read — the part of the pipeline that can be checked without a calibration.
    func probe(seconds: Double = 5) async {
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            log.error("Probe: no camera permission")
            return
        }
        do { try camera.start() } catch { log.error("Probe: \(error)"); return }
        try? await Task.sleep(for: .seconds(1)) // auto-exposure
        let before = framesSeen
        let samples = await collect(for: seconds)
        let frames = framesSeen - before
        if !enabled { camera.stop() }
        let usable = samples.count
        log.info("Probe: \(frames) frames in \(Int(seconds)) s (\(frames / Int(seconds)) fps), \(usable) with a usable face and open eyes")
        guard let first = samples.first else { return }
        let width = first.count
        let mean = (0..<width).map { i in samples.map { $0[i] }.reduce(0, +) / Double(usable) }
        let spread = (0..<width).map { i in sqrt(samples.map { pow($0[i] - mean[i], 2) }.reduce(0, +) / Double(usable)) }
        let names = ["L pupil x", "L pupil y", "L dark x", "L dark y", "R pupil x", "R pupil y", "R dark x", "R dark y",
                     "yaw", "pitch", "roll", "face x", "face y"]
        for (name, (m, sd)) in zip(names, zip(mean, spread)) {
            log.info(String(format: "  %@: mean %.3f, sd %.3f", name, m, sd))
        }
    }

    /// Forgets the calibration: gaze stops being used until the user calibrates again. The raw
    /// calibration recordings (gaze-samples-*.json) are kept.
    func clearCalibration() {
        model = nil
        latest = nil
        filter.reset()
        try? FileManager.default.removeItem(at: Self.modelURL)
        if state == .tracking { state = .needsCalibration }
        log.info("Calibration cleared")
    }

    func cancelCalibration() {
        collecting = nil
        state = enabled ? (model == nil ? .needsCalibration : .tracking) : .off
        if !enabled { camera.stop() }
    }

    /// Eye features only (Vision pupils and dark centroids, both eyes), linear. Measured on two
    /// real calibrations: head pose and face position let the fit learn from head movement
    /// during calibration, which then failed when the head sat differently (553 pt vs 67 pt on
    /// held-out dots); squared terms overfit too. Assumes the head stays roughly put.
    nonisolated static let eyeInputs = Array(0..<8)

    nonisolated static func fitModel(features: [[Double]], targets: [CGPoint], screen: CGRect) -> GazeModel? {
        GazeModel.fit(features: features, targets: targets, screen: screen, inputs: eyeInputs, quadratic: false)
    }

    /// `--refit-gaze <samples.json>`: rebuild the model from saved calibration frames (e.g. after
    /// changing the fit) without asking the user to calibrate again.
    func refit(from url: URL) async {
        guard let data = try? Data(contentsOf: url),
              let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let calibration = body["calibration"] as? [[String: Any]], let validation = body["validation"] as? [[String: Any]]
        else { log.error("Refit: can't read \(url.path)"); return }
        func decode(_ set: [[String: Any]]) -> [(CGPoint, [[Double]])] {
            set.compactMap { item in
                guard let x = item["x"] as? Double, let y = item["y"] as? Double, let frames = item["frames"] as? [[Double]] else { return nil }
                return (CGPoint(x: x, y: y), frames)
            }
        }
        log.info("Refitting from \(url.lastPathComponent)")
        _ = await finishCalibration(samples: decode(calibration), validation: decode(validation), saveSamples: false)
    }

    /// Raw calibration frames, kept so the fit can be tuned offline against real data.
    private static func saveSamples(samples: [(CGPoint, [[Double]])], validation: [(CGPoint, [[Double]])]) {
        func encode(_ set: [(CGPoint, [[Double]])]) -> [[String: Any]] {
            set.map { ["x": $0.0.x, "y": $0.0.y, "frames": $0.1] }
        }
        let body: [String: Any] = [
            "screen": [GazeTracker.calibrationScreen().width, GazeTracker.calibrationScreen().height],
            "calibration": encode(samples), "validation": encode(validation),
        ]
        let stamp = Date().formatted(.iso8601.year().month().day().dateSeparator(.dash).time(includingFractionalSeconds: false).timeSeparator(.omitted))
        let url = modelURL.deletingLastPathComponent().appendingPathComponent("gaze-samples-\(stamp).json")
        try? JSONSerialization.data(withJSONObject: body).write(to: url)
    }

    private static func loadModel() -> GazeModel? {
        guard let data = try? Data(contentsOf: modelURL) else { return nil }
        do { return try JSONDecoder().decode(GazeModel.self, from: data) }
        catch { Log("gaze").error("Could not read calibration: \(error.localizedDescription)"); return nil }
    }

    private static func save(_ model: GazeModel) {
        try? FileManager.default.createDirectory(at: modelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(model).write(to: modelURL)
    }
}

/// Camera capture and per-frame feature extraction, off the main thread.
final class GazeCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    /// Features, or nil when there's no usable face; plus the frame's uptime timestamp.
    var onFeatures: (@Sendable ([Double]?, TimeInterval) -> Void)?

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.mercurycontrol.gaze", qos: .userInteractive)
    private let request = VNDetectFaceLandmarksRequest()
    /// Landmarks alone don't report head pose; the rectangles request does, and its faces carry
    /// that pose into the landmarks request.
    private let faceRequest = VNDetectFaceRectanglesRequest()
    private var configured = false
    private(set) var isRunning = false

    func start() throws {
        if !configured { try configure() }
        guard !isRunning else { return }
        isRunning = true
        queue.async { [session] in session.startRunning() }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        queue.async { [session] in session.stopRunning() }
    }

    private func configure() throws {
        // Prefer the built-in FaceTime camera: it sits at a known place above the screen.
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified
        )
        guard let device = discovery.devices.first(where: { $0.deviceType == .builtInWideAngleCamera }) ?? discovery.devices.first
        else { throw NSError(domain: "Gaze", code: 1, userInfo: [NSLocalizedDescriptionKey: "No camera found"]) }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        session.sessionPreset = .hd1280x720
        guard session.canAddInput(input) else { throw NSError(domain: "Gaze", code: 2, userInfo: [NSLocalizedDescriptionKey: "Can't use the camera"]) }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw NSError(domain: "Gaze", code: 3, userInfo: [NSLocalizedDescriptionKey: "Can't read camera frames"]) }
        session.addOutput(output)
        session.commitConfiguration()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        faceRequest.revision = VNDetectFaceRectanglesRequestRevision3
        configured = true
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let time = ProcessInfo.processInfo.systemUptime
        let handler = VNImageRequestHandler(cvPixelBuffer: pixels, orientation: .up)
        try? handler.perform([faceRequest])
        // The largest face is the user; others (someone walking past) are ignored.
        guard let nearest = faceRequest.results?.max(by: { $0.boundingBox.width < $1.boundingBox.width }) else {
            onFeatures?(nil, time)
            return
        }
        request.inputFaceObservations = [nearest]
        try? handler.perform([request])
        let face = request.results?.first
        onFeatures?(face.flatMap { Self.features(face: $0, pixels: pixels) }, time)
    }

    /// 13 features: for each eye, the Vision pupil and a darkest-pixel centroid, both relative to
    /// the eye's outline; head yaw/pitch/roll; face centre and size in the frame.
    static func features(face: VNFaceObservation, pixels: CVPixelBuffer) -> [Double]? {
        guard let landmarks = face.landmarks,
              let leftEye = landmarks.leftEye, let rightEye = landmarks.rightEye,
              let leftPupil = landmarks.leftPupil?.normalizedPoints.first,
              let rightPupil = landmarks.rightPupil?.normalizedPoints.first
        else { return nil }

        let width = CVPixelBufferGetWidthOfPlane(pixels, 0), height = CVPixelBufferGetHeightOfPlane(pixels, 0)
        let box = face.boundingBox
        func imagePoint(_ p: CGPoint) -> CGPoint { // landmark (face-relative, bottom-left) → image pixels (top-left)
            CGPoint(x: (box.minX + p.x * box.width) * Double(width), y: (1 - (box.minY + p.y * box.height)) * Double(height))
        }

        var values: [Double] = []
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        for (eye, pupil) in [(leftEye, leftPupil), (rightEye, rightPupil)] {
            let outline = eye.normalizedPoints.map(imagePoint)
            guard let minX = outline.map(\.x).min(), let maxX = outline.map(\.x).max(),
                  let minY = outline.map(\.y).min(), let maxY = outline.map(\.y).max()
            else { return nil }
            let eyeWidth = maxX - minX, eyeHeight = maxY - minY
            // Closed or squinting: the pupil isn't visible, so this frame says nothing.
            guard eyeWidth > 4, eyeHeight > eyeWidth * 0.12 else { return nil }
            let p = imagePoint(pupil)
            values += [(p.x - minX) / eyeWidth, (p.y - minY) / eyeHeight]
            // Inside the eye outline vertically: above it are lashes and brows, also dark.
            let dark = darkCentroid(pixels, CGRect(x: minX, y: minY, width: eyeWidth, height: eyeHeight).insetBy(dx: -eyeWidth * 0.05, dy: 0))
                ?? p
            values += [(dark.x - minX) / eyeWidth, (dark.y - minY) / eyeHeight]
        }
        let yaw = face.yaw?.doubleValue ?? 0, pitch = face.pitch?.doubleValue ?? 0, roll = face.roll?.doubleValue ?? 0
        values += [yaw, pitch, roll, box.midX, box.midY]
        return values.count == 13 ? values : nil
    }

    /// Centroid of the darkest ~8% of luma pixels in a region: the pupil and inner iris.
    static func darkCentroid(_ pixels: CVPixelBuffer, _ region: CGRect) -> CGPoint? {
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pixels, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(pixels, 0), height = CVPixelBufferGetHeightOfPlane(pixels, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let x0 = max(0, Int(region.minX)), x1 = min(width - 1, Int(region.maxX))
        let y0 = max(0, Int(region.minY)), y1 = min(height - 1, Int(region.maxY))
        guard x1 > x0 + 2, y1 > y0 + 2 else { return nil }
        let luma = base.assumingMemoryBound(to: UInt8.self)

        var histogram = [Int](repeating: 0, count: 256)
        for y in y0...y1 { for x in x0...x1 { histogram[Int(luma[y * stride + x])] += 1 } }
        let total = (x1 - x0 + 1) * (y1 - y0 + 1)
        var threshold = 0, cumulative = 0
        while threshold < 255, cumulative + histogram[threshold] < total * 8 / 100 {
            cumulative += histogram[threshold]
            threshold += 1
        }
        var sx = 0.0, sy = 0.0, n = 0.0
        for y in y0...y1 {
            for x in x0...x1 where Int(luma[y * stride + x]) <= threshold {
                sx += Double(x); sy += Double(y); n += 1
            }
        }
        return n > 0 ? CGPoint(x: sx / n, y: sy / n) : nil
    }
}
