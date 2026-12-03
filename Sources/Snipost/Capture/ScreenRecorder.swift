import AVFoundation
import AppKit
import CoreImage
import Metal
import ScreenCaptureKit

/// Records one screen region to an H.264 .mp4 with ScreenCaptureKit +
/// AVAssetWriter. Snipost's own windows (border, HUD) are excluded from the
/// stream, so the chrome never ends up in the video.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let outputURL: URL

    private let queue = DispatchQueue(label: "app.snipost.recorder", qos: .userInitiated)
    private var stream: SCStream?
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var audioInput: AVAssetWriterInput?
    private let effects: CursorEffects?

    // Touched only on `queue`.
    private var sessionStarted = false
    private var lastPTS = CMTime.invalid
    private var lastSourceBuffer: CVPixelBuffer?
    private var lastSourceArrival: Double = 0
    private var idleTimer: DispatchSourceTimer?
    private lazy var ciContext: CIContext = {
        // No color management: frames pass through in the display's own space.
        let options: [CIContextOption: Any] = [
            .workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false,
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }()

    init(region: CaptureService.PickedRegion, outputURL: URL, effects: CursorEffects?, microphone: Bool) async throws {
        self.outputURL = outputURL
        self.effects = effects

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownApps = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let display = content.displays.first { $0.displayID == region.display.displayID } ?? region.display
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        // H.264 wants even dimensions.
        let scale = region.pointPixelScale
        let width = Int(region.sourceRect.width * scale) & ~1
        let height = Int(region.sourceRect.height * scale) & ~1

        let config = SCStreamConfiguration()
        config.sourceRect = region.sourceRect
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = 6
        if #available(macOS 15.0, *) {
            config.showMouseClicks = false // CursorEffects draws richer ones
            config.captureMicrophone = microphone
        }

        try? FileManager.default.removeItem(at: outputURL)
        writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(width * height * 6, 2_000_000),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: 60,
            ] as [String: Any],
        ])
        videoInput.expectsMediaDataInRealTime = true
        writer.add(videoInput)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])

        super.init()

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if #available(macOS 15.0, *), microphone {
            let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 128_000,
            ])
            audio.expectsMediaDataInRealTime = true
            if writer.canAdd(audio) {
                writer.add(audio)
                audioInput = audio
                try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: queue)
            }
        }
        self.stream = stream
    }

    func start() async throws {
        guard writer.startWriting() else {
            throw writer.error ?? CaptureService.CaptureUnavailable()
        }
        try await stream?.startCapture()
        if effects != nil {
            queue.async { self.startIdleTimer() }
        }
    }

    /// Stops capture and finalizes the file. Returns nil if no frame arrived.
    func stop() async -> URL? {
        try? await stream?.stopCapture()
        stream = nil
        let (started, lastPTS): (Bool, CMTime) = await withCheckedContinuation { continuation in
            queue.async {
                self.stopIdleTimer()
                continuation.resume(returning: (self.sessionStarted, self.lastPTS))
            }
        }
        var endTime = CMClockGetTime(CMClockGetHostTimeClock())
        if lastPTS.isValid, endTime <= lastPTS {
            endTime = lastPTS + CMTime(value: 1, timescale: 600)
        }
        guard started else {
            writer.cancelWriting()
            return nil
        }
        // Idle screens deliver no frames; ending the session "now" holds the
        // last frame so the video is as long as the recording was.
        writer.endSession(atSourceTime: endTime)
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        await writer.finishWriting()
        return writer.status == .completed ? outputURL : nil
    }

    func cancel() async {
        try? await stream?.stopCapture()
        stream = nil
        await withCheckedContinuation { continuation in
            queue.async {
                self.stopIdleTimer()
                continuation.resume()
            }
        }
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: outputURL)
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, writer.status == .writing else { return }

        if type == .screen {
            // Idle/blank frames carry no pixels — only complete frames go in.
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let rawStatus = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: rawStatus) == .complete
            else { return }
            guard let pixelBuffer = sampleBuffer.imageBuffer else { return }

            lastSourceBuffer = pixelBuffer
            lastSourceArrival = CACurrentMediaTime()
            appendFrame(pixelBuffer, at: sampleBuffer.presentationTimeStamp)
            return
        }

        if #available(macOS 15.0, *), type == .microphone,
           sessionStarted, let audioInput, audioInput.isReadyForMoreMediaData {
            audioInput.append(sampleBuffer)
        }
    }

    // MARK: Frames (on `queue`)

    /// Appends one frame, with cursor effects composited on top when any are
    /// visible. Timestamps are kept strictly increasing, since synthesized
    /// idle frames can run ahead of a capture still in flight.
    private func appendFrame(_ source: CVPixelBuffer, at pts: CMTime) {
        var time = pts
        if lastPTS.isValid, time <= lastPTS {
            time = lastPTS + CMTime(value: 1, timescale: 600)
        }
        if !sessionStarted {
            writer.startSession(atSourceTime: time)
            sessionStarted = true
        }
        guard videoInput.isReadyForMoreMediaData else { return }

        var output = source
        if let overlay = effects?.overlay(at: time.seconds), let pool = adaptor.pixelBufferPool {
            var target: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(nil, pool, &target) == kCVReturnSuccess, let target {
                let frame = CIImage(cvPixelBuffer: source, options: [.colorSpace: NSNull()])
                ciContext.render(overlay.composited(over: frame).cropped(to: frame.extent), to: target)
                CVBufferPropagateAttachments(source, target)
                output = target
            }
        }
        if adaptor.append(output, withPresentationTime: time) {
            lastPTS = time
        }
    }

    /// ScreenCaptureKit sends nothing while the screen is still, so a click on
    /// an idle screen would freeze mid-ripple. While effects animate, re-emit
    /// the last captured frame at 60 fps.
    private func startIdleTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / 60, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in self?.idleTick() }
        timer.resume()
        idleTimer = timer
    }

    private func stopIdleTimer() {
        idleTimer?.cancel()
        idleTimer = nil
        lastSourceBuffer = nil
    }

    private func idleTick() {
        guard let effects, let source = lastSourceBuffer, sessionStarted, writer.status == .writing else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        guard CACurrentMediaTime() - lastSourceArrival > 0.025,
              !lastPTS.isValid || (now - lastPTS).seconds >= 0.9 / 60,
              effects.needsFrames(at: now.seconds)
        else { return }
        appendFrame(source, at: now)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("Snipost recording stopped: \(error.localizedDescription)")
    }
}

/// Owns the region-recording flow: pick → border + HUD → stop → file.
@MainActor
final class RecordingController: ObservableObject {
    static let shared = RecordingController()

    @Published private(set) var startedAt: Date?
    var isRecording: Bool { startedAt != nil }

    /// Called with the finished .mp4.
    var onFinished: ((URL) -> Void)?

    private var recorder: ScreenRecorder?
    private var effects: CursorEffects?
    private var chrome: RegionChrome?

    static var recordingsDirectory: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        let dir = movies.appendingPathComponent("Snipost", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func toggle() {
        if isRecording { stop() } else { begin() }
    }

    func begin() {
        guard !isRecording, recorder == nil else { return }
        CaptureService.pickRegion(hint: "Drag an area to record — Esc to cancel") { [weak self] region in
            guard let self, let region else { return }
            Task { @MainActor in await self.start(region) }
        }
    }

    private func start(_ region: CaptureService.PickedRegion) async {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = Self.recordingsDirectory
            .appendingPathComponent("Snipost Recording \(formatter.string(from: Date())).mp4")
        let prefs = Preferences.shared
        let effects = CursorEffects(
            region: region.globalRect,
            scale: region.pointPixelScale,
            options: .init(clicks: prefs.recordCursorClicks, halo: prefs.recordCursorHalo,
                           color: prefs.clickEffectColor)
        )
        do {
            let recorder = try await ScreenRecorder(
                region: region,
                outputURL: url,
                effects: effects.isEnabled ? effects : nil,
                microphone: prefs.recordMicrophone
            )
            self.recorder = recorder
            if effects.isEnabled {
                effects.startMonitoring()
                self.effects = effects
            }
            chrome = RegionChrome(region: region.globalRect, tint: .systemRed, dashed: false) { [weak self] in
                RecordingHUD(
                    controller: RecordingController.shared,
                    onStop: { self?.stop() },
                    onCancel: { self?.cancel() }
                )
            }
            try await recorder.start()
            startedAt = Date()
        } catch {
            chrome?.close()
            chrome = nil
            recorder = nil
            stopEffects()
            Toast.show("Recording failed: \(error.localizedDescription)")
        }
    }

    func stop() {
        guard let recorder else { return }
        self.recorder = nil
        startedAt = nil
        chrome?.close()
        chrome = nil
        stopEffects()
        Task { @MainActor in
            if let url = await recorder.stop() {
                onFinished?(url)
            } else {
                Toast.show("Nothing was recorded")
            }
        }
    }

    func cancel() {
        guard let recorder else { return }
        self.recorder = nil
        startedAt = nil
        chrome?.close()
        chrome = nil
        stopEffects()
        Task { await recorder.cancel() }
        Toast.show("Recording discarded")
    }

    private func stopEffects() {
        effects?.stopMonitoring()
        effects = nil
    }
}
