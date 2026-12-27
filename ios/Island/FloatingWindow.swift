import AVKit
import UIKit

/// Timer and stopwatch values, in the page's own format (milliseconds since 1970).
struct ClockState {
    var end = 0.0, left = 0.0, acc = 0.0, start = 0.0
    var done = false

    init() {}
    init(_ m: [String: Any]) {
        end = m["end"] as? Double ?? 0
        left = m["left"] as? Double ?? 0
        acc = m["acc"] as? Double ?? 0
        start = m["start"] as? Double ?? 0
        done = m["done"] as? Bool ?? false
    }

    /// What to show right now, or nil when nothing is running.
    var display: (label: String, value: String)? {
        let now = Date().timeIntervalSince1970 * 1000
        if done || (end > 0 && end <= now) { return ("Timer", "Time’s up") }
        if end > 0 { return ("Timer", Self.format(((end - now) / 1000).rounded(.up))) }
        if left > 0 { return ("Timer paused", Self.format((left / 1000).rounded(.up))) }
        if start > 0 || acc > 0 { return ("Stopwatch", Self.format(((acc + (start > 0 ? now - start : 0)) / 1000).rounded(.down))) }
        return nil
    }

    private static func format(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// Draws the island into a Picture in Picture window, which iOS keeps on
/// screen over other apps.
@MainActor
final class FloatingWindow: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    let layer = AVSampleBufferDisplayLayer()
    var clock = ClockState()
    var song: () -> (SpotifyClient.Song, UIImage?)? = { nil }
    var onChange: ((Bool, String) -> Void)?
    private(set) var isOn = false

    private var controller: AVPictureInPictureController?
    private var frames: Task<Void, Never>?
    private var starting: Task<Void, Never>?
    private let size = CGSize(width: 640, height: 200)

    func start() {
        guard !isOn, starting == nil else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            onChange?(false, "Picture in Picture isn’t available here")
            return
        }
        do {
            let audio = AVAudioSession.sharedInstance()
            // Mixing keeps Spotify playing. Island itself makes no sound.
            try audio.setCategory(.playback, mode: .moviePlayback, options: .mixWithOthers)
            try audio.setActive(true)
        } catch {
            onChange?(false, "Couldn’t start: \(error.localizedDescription)")
            return
        }
        if controller == nil {
            let made = AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: layer, playbackDelegate: self))
            made.delegate = self
            made.requiresLinearPlayback = true
            controller = made
        }
        frames = Task { [weak self] in
            while !Task.isCancelled {
                self?.drawFrame()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        starting = Task { [weak self] in
            for _ in 0..<40 where self?.controller?.isPictureInPicturePossible != true {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self else { return }
            self.starting = nil
            if self.controller?.isPictureInPicturePossible == true {
                self.controller?.startPictureInPicture()
            } else {
                self.finish("iOS didn’t allow the floating window here")
            }
        }
    }

    func stop() { controller?.stopPictureInPicture() }

    private func finish(_ message: String = "") {
        frames?.cancel()
        frames = nil
        isOn = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        onChange?(false, message)
    }

    // MARK: Drawing

    private func drawFrame() {
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferCGImageCompatibilityKey: true,
                          kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA, attributes, &made)
        guard let pixels = made else { return }
        CVPixelBufferLockBaseAddress(pixels, [])
        if let context = CGContext(data: CVPixelBufferGetBaseAddress(pixels), width: Int(size.width), height: Int(size.height),
                                   bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(context)
            drawContent()
            UIGraphicsPopContext()
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])

        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let first = list.first {
            first[kCMSampleAttachmentKey_DisplayImmediately as NSString] = true
        }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding { layer.flush() }
        layer.enqueue(sample)
    }

    private func drawContent() {
        let amber = UIColor(red: 1, green: 0.702, blue: 0.251, alpha: 1), dim = UIColor(white: 0.65, alpha: 1)
        UIColor.black.setFill()
        UIRectFill(CGRect(origin: .zero, size: size))
        let time = clock.display

        guard let current = self.song() else {
            let shown = time ?? (label: "Island", value: DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .short))
            text(shown.label, 30, .medium, dim, CGRect(x: 40, y: 26, width: 560, height: 40), .center)
            text(shown.value, 92, .light, time == nil ? .white : amber, CGRect(x: 20, y: 66, width: 600, height: 114), .center)
            return
        }
        let (song, art) = current
        let cover = CGRect(x: 24, y: 24, width: 152, height: 152)
        UIColor(white: 0.15, alpha: 1).setFill()
        UIBezierPath(roundedRect: cover, cornerRadius: 10).fill()
        if let art, art.size.width > 0, art.size.height > 0 {
            // Fit, never crop: Spotify asks for covers to be shown whole.
            let scale = min(cover.width / art.size.width, cover.height / art.size.height)
            let fitted = CGSize(width: art.size.width * scale, height: art.size.height * scale)
            let frame = CGRect(x: cover.midX - fitted.width / 2, y: cover.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
            let context = UIGraphicsGetCurrentContext()
            context?.saveGState()
            UIBezierPath(roundedRect: frame, cornerRadius: 10).addClip()
            art.draw(in: frame)
            context?.restoreGState()
        }
        let x: CGFloat = 200, width = size.width - 200 - 24
        if let time {
            text(song.title, 34, .semibold, .white, CGRect(x: x, y: 22, width: width, height: 44))
            text(song.artist, 26, .regular, dim, CGRect(x: x, y: 64, width: width, height: 34))
            text(time.value, 58, .medium, amber, CGRect(x: x, y: 102, width: width, height: 74))
        } else {
            text(song.title, 40, .semibold, .white, CGRect(x: x, y: 50, width: width, height: 52))
            text(song.artist, 30, .regular, dim, CGRect(x: x, y: 104, width: width, height: 40))
        }
    }

    private func text(_ string: String, _ points: CGFloat, _ weight: UIFont.Weight, _ color: UIColor, _ rect: CGRect,
                      _ alignment: NSTextAlignment = .natural) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = alignment
        (string as NSString).draw(in: rect, withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: points, weight: weight),
                                                             .foregroundColor: color, .paragraphStyle: style])
    }

    // MARK: Picture in Picture

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isOn = true
        onChange?(true, "")
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) { finish() }

    func pictureInPictureController(_ controller: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        finish("Couldn’t start: \(error.localizedDescription)")
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler done: @escaping (Bool) -> Void) { done(true) }

    // There is no video to pause or skip, so it always reports live playback.
    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) { controller.invalidatePlaybackState() }
    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool { false }
    func pictureInPictureController(_ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) { completionHandler() }
}
