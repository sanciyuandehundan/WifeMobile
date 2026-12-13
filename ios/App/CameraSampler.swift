import AVFoundation
import UIKit
import WifeLink

/// Low-power single-frame camera sampler: grabs one upright JPEG in memory on speech or every 25 s, never writes to disk.
final class CameraSampler: NSObject, AVCapturePhotoCaptureDelegate {
    var onFrame: ((_ jpeg: Data, _ trigger: String, _ facing: String, _ ts: Int64) -> Void)?
    var position: AVCaptureDevice.Position = .front

    private let queue = DispatchQueue(label: "wife.camera", qos: .utility)
    private var session: AVCaptureSession?
    private var output: AVCapturePhotoOutput?
    private var timer: DispatchSourceTimer?
    private var active = false
    private var desiredActive = false
    private var authGeneration: UInt64 = 0
    private var inFlight = false
    private var pendingTrigger = "periodic"
    private var lastCaptureAt: TimeInterval = 0
    private var warmup: DispatchWorkItem?

    private var facingName: String { position == .front ? "front" : "back" }

    func setActive(_ on: Bool, onDenied: (() -> Void)? = nil) {
        authGeneration &+= 1
        let gen = authGeneration
        desiredActive = on
        guard on else { stop(); return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.desiredActive, self.authGeneration == gen else { return }
                    if granted { self.start() } else { onDenied?() }
                }
            }
        default:
            onDenied?()
        }
    }

    func captureNow(trigger: String = "speech") {
        queue.async { [weak self] in
            self?.shoot(trigger: trigger)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.active = false
            self.warmup?.cancel()
            self.warmup = nil
            self.timer?.cancel()
            self.timer = nil
            self.session?.stopRunning()
            self.session = nil
            self.output = nil
            self.inFlight = false
        }
    }

    private func start() {
        queue.async { [weak self] in
            guard let self, !self.active else { return }
            self.active = true
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 3, repeating: .seconds(25))
            timer.setEventHandler { [weak self] in self?.shoot(trigger: "periodic") }
            timer.resume()
            self.timer = timer
        }
    }

    private func prepareSession() -> (AVCaptureSession, AVCapturePhotoOutput)? {
        if let session, let output { return (session, output) }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
                ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .medium
        let output = AVCapturePhotoOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            return nil
        }
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()
        self.session = session
        self.output = output
        return (session, output)
    }

    private func shoot(trigger: String) {
        let now = ProcessInfo.processInfo.systemUptime
        guard active, !inFlight, now - lastCaptureAt >= 3.0 else { return }
        guard let (session, output) = prepareSession() else { return }
        inFlight = true
        pendingTrigger = trigger
        lastCaptureAt = now
        if !session.isRunning { session.startRunning() }
        let shot = DispatchWorkItem { [weak self] in
            guard let self, self.active, let output = self.output, self.session?.isRunning == true else {
                self?.finishCapture()
                return
            }
            let settings = AVCapturePhotoSettings()
            output.capturePhoto(with: settings, delegate: self)
        }
        warmup?.cancel()
        warmup = shot
        queue.asyncAfter(deadline: .now() + 0.25, execute: shot)
    }

    private func finishCapture() {
        warmup?.cancel()
        warmup = nil
        session?.stopRunning()
        inFlight = false
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let trigger = pendingTrigger
        let facing = facingName
        let raw = error == nil ? photo.fileDataRepresentation() : nil
        queue.async { [weak self] in
            self?.finishCapture()
            guard let self, let raw, let jpeg = Self.resizeJPEG(raw, shortSide: 512, quality: 0.65) else { return }
            let ts = Crypto.now()
            DispatchQueue.main.async { self.onFrame?(jpeg, trigger, facing, ts) }
        }
    }

    private static func resizeJPEG(_ data: Data, shortSide: CGFloat, quality: CGFloat) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let w = image.size.width, h = image.size.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, shortSide / min(w, h))
        let target = CGSize(width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let rendered = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return rendered.jpegData(compressionQuality: quality)
    }
}
