import AVFoundation
import Photos
import SwiftUI
import UIKit

enum BlackCamLens: String, CaseIterable, Identifiable {
    case ultraWide = "0.5x"
    case wide = "1x"
    case front = "SELF"

    var id: String { rawValue }

    var device: AVCaptureDevice? {
        switch self {
        case .ultraWide: return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .wide: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .front: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    static var available: [BlackCamLens] { allCases.filter { $0.device != nil } }

    var next: BlackCamLens {
        let avail = Self.available
        guard !avail.isEmpty, let i = avail.firstIndex(of: self) else { return .wide }
        return avail[(i + 1) % avail.count]
    }
}

enum BlackVideoQuality: Int, CaseIterable, Identifiable {
    case uhd4k30 = 0
    case uhd4k60 = 1
    case hd1080p30 = 2
    case hd1080p60 = 3

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .uhd4k30: return "4K · 30 fps (Recommended)"
        case .uhd4k60: return "4K · 60 fps"
        case .hd1080p30: return "1080p · 30 fps (Longest Battery)"
        case .hd1080p60: return "1080p · 60 fps"
        }
    }

    var targetWidth: Int32 { (self == .uhd4k30 || self == .uhd4k60) ? 3840 : 1920 }
    var targetHeight: Int32 { (self == .uhd4k30 || self == .uhd4k60) ? 2160 : 1080 }
    var targetFPS: Int { (self == .uhd4k60 || self == .hd1080p60) ? 60 : 30 }
}

enum ScreenCoverMode: Int, CaseIterable, Identifiable {
    case pureBlack = 0
    case minimalClock = 1

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .pureBlack: return "Pure Black (OLED Off)"
        case .minimalClock: return "Dim Clock Overlay"
        }
    }
}

final class BlackCamEngine: NSObject, ObservableObject, AVCapturePhotoCaptureDelegate, AVCaptureFileOutputRecordingDelegate {
    @Published var isVideoMode: Bool = UserDefaults.standard.object(forKey: "bc_isVideo") as? Bool ?? true {
        didSet { UserDefaults.standard.set(isVideoMode, forKey: "bc_isVideo"); stopInterval(); reconfigureSession() }
    }
    @Published var lens: BlackCamLens = BlackCamLens(rawValue: UserDefaults.standard.string(forKey: "bc_lens") ?? "1x") ?? .wide {
        didSet { UserDefaults.standard.set(lens.rawValue, forKey: "bc_lens"); reconfigureSession() }
    }
    @Published var quality: BlackVideoQuality = BlackVideoQuality(rawValue: UserDefaults.standard.integer(forKey: "bc_quality")) ?? .uhd4k30 {
        didSet { UserDefaults.standard.set(quality.rawValue, forKey: "bc_quality"); reconfigureSession() }
    }
    @Published var recordAudio: Bool = UserDefaults.standard.object(forKey: "bc_audio") as? Bool ?? true {
        didSet { UserDefaults.standard.set(recordAudio, forKey: "bc_audio"); reconfigureSession() }
    }
    @Published var stabilizeVideo: Bool = UserDefaults.standard.object(forKey: "bc_stab") as? Bool ?? true {
        didSet { UserDefaults.standard.set(stabilizeVideo, forKey: "bc_stab"); reconfigureSession() }
    }
    @Published var hapticsEnabled: Bool = UserDefaults.standard.object(forKey: "bc_haptics") as? Bool ?? true {
        didSet { UserDefaults.standard.set(hapticsEnabled, forKey: "bc_haptics") }
    }

    @Published var photoFormat: PhotoFormat = PhotoFormat(rawValue: UserDefaults.standard.integer(forKey: "bc_photoFormat")) ?? .heif {
        didSet { UserDefaults.standard.set(photoFormat.rawValue, forKey: "bc_photoFormat") }
    }

    @Published var isRecording = false
    @Published var elapsedSeconds = 0
    @Published var photoCount = 0
    @Published var lastNotice: String?
    @Published var permissionDenied = false
    @Published var rawAvailable = false

    private let session = AVCaptureSession()
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let photoCollector = PhotoResultCollector()
    private var observers: [NSObjectProtocol] = []
    private let queue = DispatchQueue(label: "blackcam.session", qos: .userInitiated)
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var isConfigured = false
    private var isActive = false
    private var timer: Timer?
    private var recStart: Date?
    private var lastTrigger = Date.distantPast
    private var intervalTimer: Timer?

    /// Seconds between photos while interval shooting is running (0 = one photo per tap).
    @Published var intervalSeconds: Int = UserDefaults.standard.integer(forKey: "bc_interval") {
        didSet {
            UserDefaults.standard.set(intervalSeconds, forKey: "bc_interval")
            stopInterval()
        }
    }
    @Published var isIntervalRunning = false
    private let haptic = UIImpactFeedbackGenerator(style: .rigid)

    override init() {
        super.init()
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] note in
            guard let self else { return }
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            DebugLog.log("Stealth runtime error: \(err?.localizedDescription ?? "unknown")")
            self.queue.async {
                if self.isActive, !self.session.isRunning { self.session.startRunning() }
            }
        })
        observers.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, ProcessInfo.processInfo.thermalState == .critical, self.isRecording else { return }
            DebugLog.log("Umbra stopping: thermal critical")
            self.warnHaptic()
            self.postNotice("Stopped to protect your iPhone. It's too hot.")
            self.queue.async { if self.movieOutput.isRecording { self.movieOutput.stopRecording() } }
            self.stopTimer()
            self.isRecording = false
        })
        observers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] _ in
            guard let self else { return }
            DebugLog.log("Stealth session interrupted")
            if self.isRecording {
                self.queue.async {
                    if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
                }
                self.stopTimer()
                self.isRecording = false
            }
        })
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func start() {
        queue.async { self.isActive = true }
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { _ in }
        AVCaptureDevice.requestAccess(for: .audio) { _ in
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { self.permissionDenied = !granted }
                guard granted else {
                    self.postNotice("Camera access is off — turn it on in Settings")
                    return
                }
                self.queue.async {
                    guard self.isActive else { return }
                    if !self.isConfigured {
                        self.configureOnQueue()
                    }
                    if !self.session.isRunning {
                        self.session.startRunning()
                    }
                    self.refreshRawAvailability()
                }
            }
        }
    }

    func stop() {
        stopInterval()
        queue.async {
            self.isActive = false
            if self.movieOutput.isRecording {
                self.movieOutput.stopRecording()
            }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            DispatchQueue.main.async {
                self.stopTimer()
                self.isRecording = false
            }
        }
    }

    /// Three quick taps you can feel without looking: something went wrong.
    private func warnHaptic() {
        guard hapticsEnabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    func triggerAction() {
        // A double tap on a black screen shouldn't start and instantly stop a clip.
        let now = Date()
        guard now.timeIntervalSince(lastTrigger) > 0.45 else { return }
        lastTrigger = now
        haptic.prepare()
        if isVideoMode {
            let stopping = isRecording
            if hapticsEnabled {
                haptic.impactOccurred()
                if stopping {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) {
                        self.haptic.impactOccurred()
                    }
                }
            }
            toggleVideo()
        } else {
            if hapticsEnabled { haptic.impactOccurred() }
            if intervalSeconds > 0 {
                if isIntervalRunning { stopInterval() } else { startInterval() }
            } else {
                takePhoto()
            }
        }
    }

    private func startInterval() {
        isIntervalRunning = true
        takePhoto()
        intervalTimer?.invalidate()
        intervalTimer = Timer.scheduledTimer(withTimeInterval: Double(max(1, intervalSeconds)), repeats: true) { [weak self] _ in
            self?.takePhoto()
        }
    }

    func stopInterval() {
        intervalTimer?.invalidate()
        intervalTimer = nil
        if isIntervalRunning { isIntervalRunning = false }
    }

    func toggleCaptureMode() {
        guard !isRecording else { return }
        if hapticsEnabled { haptic.impactOccurred() }
        isVideoMode.toggle()
    }

    func cycleLens() {
        guard !isRecording else { return }
        if hapticsEnabled { haptic.impactOccurred() }
        lens = lens.next
    }

    private func reconfigureSession() {
        guard !isRecording else { return }
        queue.async {
            guard self.isConfigured else { return }
            self.configureOnQueue()
            self.refreshRawAvailability()
        }
    }

    private func refreshRawAvailability() {
        let ok = !isVideoMode
            && lens != .front
            && session.outputs.contains(photoOutput)
            && PhotoSettingsFactory.bayerRawType(for: photoOutput) != nil
        DispatchQueue.main.async { self.rawAvailable = ok }
    }

    private func configureOnQueue() {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if let oldV = videoInput { session.removeInput(oldV); videoInput = nil }
        if let oldA = audioInput { session.removeInput(oldA); audioInput = nil }

        session.sessionPreset = isVideoMode ? .inputPriority : .photo

        guard let dev = lens.device ?? BlackCamLens.wide.device,
              let vIn = try? AVCaptureDeviceInput(device: dev),
              session.canAddInput(vIn) else {
            return
        }
        session.addInput(vIn)
        videoInput = vIn

        if isVideoMode && recordAudio && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
           let mic = AVCaptureDevice.default(for: .audio),
           let aIn = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(aIn) {
            session.addInput(aIn)
            audioInput = aIn
        }

        if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
            photoOutput.maxPhotoQualityPrioritization = .balanced
        }
        if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
        }

        if isVideoMode {
            applyVideoFormat(on: dev)
        }

        if let pConn = photoOutput.connection(with: .video) {
            if pConn.isVideoRotationAngleSupported(90) { pConn.videoRotationAngle = 90 }
            if pConn.isVideoMirroringSupported { pConn.isVideoMirrored = (lens == .front) }
        }

        if let mConn = movieOutput.connection(with: .video) {
            if mConn.isVideoRotationAngleSupported(90) { mConn.videoRotationAngle = 90 }
            if mConn.isVideoMirroringSupported { mConn.isVideoMirrored = (lens == .front) }
            if mConn.isVideoStabilizationSupported {
                mConn.preferredVideoStabilizationMode = stabilizeVideo ? .standard : .off
            }
            if movieOutput.availableVideoCodecTypes.contains(.hevc) {
                movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: mConn)
            }
        }

        isConfigured = true
    }

    private func applyVideoFormat(on dev: AVCaptureDevice) {
        let wantW = quality.targetWidth
        let wantH = quality.targetHeight
        let wantFPS = Double(quality.targetFPS)

        func find(_ w: Int32, _ h: Int32, _ fps: Double) -> AVCaptureDevice.Format? {
            dev.formats.first { f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                let okFPS = f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && fps <= $0.maxFrameRate }
                return d.width == w && d.height == h && okFPS
            }
        }

        let chosen = find(wantW, wantH, wantFPS)
            ?? find(wantW, wantH, 30)
            ?? find(1920, 1080, wantFPS)
            ?? find(1920, 1080, 30)

        guard let format = chosen else { return }
        do {
            try dev.lockForConfiguration()
            defer { dev.unlockForConfiguration() }
            dev.activeVideoMinFrameDuration = .invalid
            dev.activeVideoMaxFrameDuration = .invalid
            dev.activeFormat = format
            let actualFPS = format.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= wantFPS && wantFPS <= $0.maxFrameRate }) ? wantFPS : 30.0
            if let range = format.videoSupportedFrameRateRanges.first(where: { $0.minFrameRate <= actualFPS && actualFPS <= $0.maxFrameRate }) {
                var dur = CMTime(value: 1, timescale: CMTimeScale(Int(actualFPS)))
                if CMTimeCompare(dur, range.minFrameDuration) < 0 { dur = range.minFrameDuration }
                if CMTimeCompare(dur, range.maxFrameDuration) > 0 { dur = range.maxFrameDuration }
                dev.activeVideoMinFrameDuration = dur
                dev.activeVideoMaxFrameDuration = dur
            }
        } catch {}
    }

    private func takePhoto() {
        if let free = StorageGuard.freeBytes(), free < 80_000_000 {
            postNotice("Not enough free storage")
            warnHaptic()
            stopInterval()
            return
        }
        let format = photoFormat
        let isFront = (lens == .front)
        queue.async {
            guard self.session.isRunning else { return }
            let plan = PhotoSettingsFactory.make(for: self.photoOutput, format: format)
            if format.wantsRaw && !plan.includesRaw {
                self.postNotice(isFront ? "No RAW on the selfie camera — saved as HEIF" : "RAW isn't available — saved as HEIF")
            }
            self.photoOutput.capturePhoto(with: plan.settings, delegate: self)
        }
    }

    private func toggleVideo() {
        queue.async {
            guard self.session.isRunning else { return }
            if !self.movieOutput.isRecording, let free = StorageGuard.freeBytes(), free < 400_000_000 {
                self.postNotice("Not enough free storage to record")
                DispatchQueue.main.async { self.warnHaptic() }
                return
            }
            if self.movieOutput.isRecording {
                self.movieOutput.stopRecording()
                DispatchQueue.main.async {
                    self.stopTimer()
                    self.isRecording = false
                }
            } else {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("BLK_\(Int(Date().timeIntervalSince1970)).mov")
                try? FileManager.default.removeItem(at: url)
                if let conn = self.movieOutput.connection(with: .video) {
                    if conn.isVideoRotationAngleSupported(90) { conn.videoRotationAngle = 90 }
                    if conn.isVideoMirroringSupported { conn.isVideoMirrored = (self.lens == .front) }
                    if conn.isVideoStabilizationSupported {
                        conn.preferredVideoStabilizationMode = self.stabilizeVideo ? .standard : .off
                    }
                }
                self.movieOutput.startRecording(to: url, recordingDelegate: self)
                DispatchQueue.main.async {
                    self.isRecording = true
                    self.elapsedSeconds = 0
                    self.recStart = Date()
                    self.timer?.invalidate()
                    self.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                        guard let self, let s = self.recStart else { return }
                        self.elapsedSeconds = Int(Date().timeIntervalSince(s))
                        // Stop cleanly before the disk fills up and corrupts the clip.
                        if self.elapsedSeconds % 2 == 0, let free = StorageGuard.freeBytes(), free < 150_000_000 {
                            self.warnHaptic()
                            self.postNotice("Stopped: storage almost full")
                            self.queue.async { if self.movieOutput.isRecording { self.movieOutput.stopRecording() } }
                            self.stopTimer()
                            self.isRecording = false
                        }
                    }
                }
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            DebugLog.log("Stealth photo error: \(error.localizedDescription)")
            return
        }
        photoCollector.add(photo: photo, id: photo.resolvedSettings.uniqueID)
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        let result = photoCollector.take(id: resolvedSettings.uniqueID)
        guard result.raw != nil || result.processed != nil else {
            postNotice("Couldn't take that photo")
            DispatchQueue.main.async { self.warnHaptic() }
            return
        }
        PhotoSaver.save(raw: result.raw, processed: result.processed, baseName: PhotoSaver.makeBaseName()) { outcome in
            switch outcome {
            case .photos, .files:
                DispatchQueue.main.async { self.photoCount += 1 }
                if outcome == .files { self.postNotice("Saved to Files › Umbra › RAW") }
            case .failed:
                self.postNotice("Couldn't save the photo")
                DispatchQueue.main.async { self.warnHaptic() }
            }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        // The system can end a recording on its own (call, low storage, overheating). Keep the UI honest…
        DispatchQueue.main.async {
            if self.isRecording {
                self.stopTimer()
                self.isRecording = false
            }
        }
        // …and keep the clip: many of those "errors" still leave a perfectly playable file.
        var usable = (error == nil)
        if let nsError = error as NSError?,
           let finished = nsError.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool,
           finished {
            usable = true
        }
        guard usable else {
            DebugLog.log("Stealth recording failed: \(error?.localizedDescription ?? "unknown")")
            try? FileManager.default.removeItem(at: outputFileURL)
            postNotice("Recording failed")
            DispatchQueue.main.async { self.warnHaptic() }
            return
        }
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: outputFileURL)
        }) { ok, _ in
            if ok {
                try? FileManager.default.removeItem(at: outputFileURL)
            } else {
                self.saveToFilesFallback(from: outputFileURL)
            }
        }
    }

    private func saveToFilesFallback(from sourceURL: URL) {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            try? FileManager.default.removeItem(at: sourceURL)
            return
        }
        let dir = docs.appendingPathComponent("SavedVideos", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(sourceURL.lastPathComponent)
            if FileManager.default.fileExists(atPath: dest.path) { try FileManager.default.removeItem(at: dest) }
            try FileManager.default.moveItem(at: sourceURL, to: dest)
        } catch {
            try? FileManager.default.removeItem(at: sourceURL)
        }
    }

    private func postNotice(_ msg: String) {
        DispatchQueue.main.async {
            self.lastNotice = msg
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                if self.lastNotice == msg { self.lastNotice = nil }
            }
        }
    }
}
