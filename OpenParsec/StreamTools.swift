import AVFoundation
import SwiftUI
import Network
import ParsecSDK

final class StreamTools: NSObject, ObservableObject {
    static let shared = StreamTools()
    @Published private(set) var speaker = false
    @Published private(set) var manual = false
    @Published var notice = ""
    private var quality = AdaptiveRate()
    private(set) var deadline: Date?
    weak var controller: ParsecViewController?
    private let manager = ParsecBackgroundManager.shared
    private let prefs = UserDefaults.standard
    private var timer: Timer?
    private var monitor: NWPathMonitor?
    private var healthCheck: Timer?
    private var interrupted = false
    private var muted = false
    private(set) var offline = false
    private var wasIdleDisabled = false
    private var timedOut = false
    private var audioAllowed: Bool { prefs.bool(forKey: "backgroundSound") && !muted }
    private let log = PerformanceReport.shared

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(locking), name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        center.addObserver(self, selector: #selector(interruption(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(memoryWarning), name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    func configureAudio() {
        let session = AVAudioSession.sharedInstance()
        do {
            let mix = !prefs.bool(forKey: "exclusiveSound")
            try session.setCategory(.playback, mode: .default, options: mix ? [.mixWithOthers] : [])
            if !interrupted && !muted { try session.setActive(true) }
        } catch {
            notice = "오디오 설정을 적용할 수 없습니다"
            log.event("audio_session_error")
        }
    }

    func attach(_ vc: ParsecViewController, muted: Bool) {
        controller = vc
        self.muted = muted
        notice = ""
        configureAudio()
        if prefs.bool(forKey: "recordNextStream") {
            prefs.set(false, forKey: "recordNextStream")
            log.start()
        }
        monitor?.cancel()
        let path = NWPathMonitor()
        monitor = path
        path.pathUpdateHandler = { [weak self, weak path] update in
            guard let self = self, self.monitor === path, path != nil else { return }
            let down = update.status == .unsatisfied
            guard down != self.offline else { return }
            self.offline = down
            self.log.event(down ? "network_offline" : "network_online")
            if !down { self.manager.resumedAt = Date() }
        }
        path.start(queue: .main)
    }

    func setMuted(_ value: Bool) {
        muted = value
        CParsec.setMuted(value)
        if value { CParsec.pause(video: false, audio: true) }
        else { configureAudio(); CParsec.resume() }
    }

    func detach() {
        monitor?.cancel()
        monitor = nil
        healthCheck?.invalidate()
        healthCheck = nil
        offline = false
        timer?.invalidate()
        timer = nil
        deadline = nil
        speaker = false
        manual = false
        interrupted = false
        timedOut = false
        controller = nil
        manager.isPaused = false
        audio_speaker(false)
        UIApplication.shared.isIdleTimerDisabled = false
        log.stop()
        restoreQuality()
    }

    @discardableResult
    func listen(manually: Bool) -> Bool {
        if speaker { return true }
        guard let vc = controller, manager.hasActiveConnection, !muted,
              manually || audioAllowed, !manager.isMarkedForReconnect else { return false }
        if !prefs.bool(forKey: "soundWhenLocked") && !UIApplication.shared.isProtectedDataAvailable { return false }
        if #available(iOS 15.0, *), PictureInPictureManager.shared.isPumping { return false }
        configureAudio()
        vc.resetKeyState()
        vc.stopMomentum()
        vc.setKeyboardVisible(false)
        CParsec.sendReleaseMessage()
        let status = CParsec.pause(video: true, audio: false)
        log.event("pause_video", ["status": status.rawValue, "manual": manually])
        guard status == PARSEC_OK else {
            notice = "영상 일시 정지에 실패했습니다"
            return false
        }
        manager.glkViewController?.isPaused = true
        manager.isPaused = true
        (vc.glkView as? ParsecMetalViewController)?.metalRenderer?.reset()
        CParsec.drawRate = 0
        audio_speaker(true)
        wasIdleDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = false
        let minutes = prefs.integer(forKey: "speakerMinutes")
        if minutes > 0 {
            deadline = Date().addingTimeInterval(Double(minutes) * 60)
            timer = Timer.scheduledTimer(withTimeInterval: Double(minutes) * 60, repeats: false) { [weak self] _ in self?.expire() }
        }
        // No foreground status view is running in speaker mode. Avoid
        // keeping an orphaned audio queue alive after a host disconnect.
        healthCheck = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self = self, self.speaker, CParsec.getStatus() != PARSEC_OK else { return }
            self.log.event("speaker_connection_lost")
            if UIApplication.shared.applicationState == .active {
                self.resume()
            } else {
                self.resumeOnActivation()
            }
        }
        healthCheck?.tolerance = 1
        manual = manually
        speaker = true
        log.reschedule()
        return true
    }

    func foreground() {
        if timedOut {
            timedOut = false
            NotificationCenter.default.post(name: .speakerEnded, object: nil)
            return
        }
        guard speaker else { return }
        if let deadline = deadline, deadline <= Date() { expire(); return }
        if manual && CParsec.getStatus() == PARSEC_OK {
            manager.glkViewController?.isPaused = true
            return
        }
        resume()
    }

    private func resumeOnActivation() {
        healthCheck?.invalidate()
        healthCheck = nil
        manual = false
        audio_hold_for_disconnect()
    }

    func resume() {
        guard speaker else { return }
        healthCheck?.invalidate()
        healthCheck = nil
        timer?.invalidate()
        timer = nil
        deadline = nil
        speaker = false
        manual = false
        audio_speaker(false)
        configureAudio()
        let result = CParsec.resume()
        log.event("resume_video", ["status": result.rawValue])
        manager.glkViewController?.isPaused = false
        manager.isPaused = false
        manager.resumedAt = Date()
        UIApplication.shared.isIdleTimerDisabled = wasIdleDisabled
        log.reschedule()
    }

    private func expire() {
        guard speaker else { return }
        log.event("speaker_timeout")
        manager.endSession()
        if UIApplication.shared.applicationState == .active {
            NotificationCenter.default.post(name: .speakerEnded, object: nil)
        } else {
            detach()
            timedOut = true
            CParsec.disconnect()
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    @objc private func locking() {
        guard !prefs.bool(forKey: "soundWhenLocked"), controller != nil else { return }
        if speaker {
            expire()
        } else if #available(iOS 15.0, *), manager.isPiPActive || PictureInPictureManager.shared.isStarting {
            PictureInPictureManager.shared.stopFramePump()
            PictureInPictureManager.shared.stopPiP()
            CParsec.pause()
            manager.isPaused = true
        }
    }

    @objc private func interruption(_ notification: Notification) {
        guard controller != nil, let info = notification.userInfo,
              let type = info[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        interrupted = type == AVAudioSession.InterruptionType.began.rawValue
        log.event("audio_interruption", ["active": interrupted])
        let flags = (info[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
        if !interrupted && AVAudioSession.InterruptionOptions(rawValue: flags).contains(.shouldResume) {
            configureAudio()
            audio_reactivate()
        }
    }

    @objc private func memoryWarning() {
        (controller?.glkView as? ParsecMetalViewController)?.metalRenderer?.trim()
        log.event("memory_warning")
    }

    func adapt(_ pcs: ParsecClientStatus) {
        guard prefs.bool(forKey: "adaptiveBitrate"), !speaker, !offline, !DataManager.model.isBlocked else { return }
        let model = DataManager.model
        let ceiling = SettingsHandler.bitrate > 0 ? SettingsHandler.bitrate : model.hostDefaultBitrate
        let m = pcs.`self`.metrics.0
        guard let next = quality.sample(current: model.bitrate, ceiling: ceiling,
            latency: Double(m.networkLatency), retries: UInt64(m.fastRTs) + UInt64(m.slowRTs),
            now: ProcessInfo.processInfo.systemUptime) else { return }
        model.bitrate = next
        CParsec.updateHostVideoConfig()
        log.event("bitrate_change", ["mbps": next])
    }

    func restoreQuality() {
        defer { quality = AdaptiveRate() }
        let model = DataManager.model
        guard quality.adjusted, manager.hasActiveConnection, !model.isBlocked else { return }
        let cap = SettingsHandler.bitrate > 0 ? SettingsHandler.bitrate : model.hostDefaultBitrate
        if cap > 0 && cap != model.bitrate {
            model.bitrate = cap
            CParsec.updateHostVideoConfig()
        }
    }
}

extension Notification.Name {
    static let speakerEnded = Notification.Name("OpenParsecSpeakerEnded")
}
