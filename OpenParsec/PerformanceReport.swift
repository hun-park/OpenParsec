import Foundation
import UIKit
import ParsecSDK

final class PerformanceReport: ObservableObject {
    static let shared = PerformanceReport()
    @Published private(set) var recording = false
    @Published var message = ""
    private var file: FileHandle?
    private var timer: Timer?
    private var startTime = 0.0
    private var batteryWasEnabled = false
    private var peakMemory: UInt64 = 0
    private var peakThermal = 0
    private var count = 0
    private var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OpenParsecDiagnostics", isDirectory: true)
    }

    var files: [URL] {
        let list = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return list.filter { $0.pathExtension == "log" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    func start() {
        guard file == nil else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "yyyyMMdd-HHmmss"
            let url = directory.appendingPathComponent("OpenParsec-\(format.string(from: Date()))-\(UUID().uuidString.prefix(6)).log")
            try Data().write(to: url, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
            file = try FileHandle(forWritingTo: url)
        } catch { message = "로그 파일을 만들 수 없습니다"; return }
        startTime = ProcessInfo.processInfo.systemUptime
        peakMemory = 0
        peakThermal = 0
        count = 0
        message = ""
        batteryWasEnabled = UIDevice.current.isBatteryMonitoringEnabled
        UIDevice.current.isBatteryMonitoringEnabled = true
        recording = true
        event("start", ["build": Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
                        "os": UIDevice.current.systemVersion, "device": UIDevice.current.model,
                        "requested_fps": SettingsHandler.preferredFramesPerSecond,
                        "requested_bitrate_mbps": SettingsHandler.bitrate,
                        "requested_width": SettingsHandler.resolution.width,
                        "requested_height": SettingsHandler.resolution.height])
        reschedule()
    }

    func reschedule() {
        guard recording else { return }
        timer?.invalidate()
        sample()
        guard recording else { return }
        let interval = StreamTools.shared.speaker ? 30.0 : 2.0
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.sample() }
        timer?.tolerance = interval / 8
    }

    func event(_ name: String, _ fields: [String: Any] = [:]) {
        guard let file = file else { return }
        var row = fields
        row["event"] = name
        row["elapsed_s"] = ProcessInfo.processInfo.systemUptime - startTime
        row["unix_time"] = Date().timeIntervalSince1970
        do {
            guard JSONSerialization.isValidJSONObject(row) else { message = "일부 통계 값이 유효하지 않습니다"; return }
            var bytes = try JSONSerialization.data(withJSONObject: row, options: .sortedKeys)
            bytes.append(10)
            try file.write(contentsOf: bytes)
        } catch {
            message = "로그 기록이 중단됐습니다"
            close()
        }
    }

    private func sample() {
        guard recording else { return }
        if ProcessInfo.processInfo.systemUptime - startTime >= 21600 { stop(); return }
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        let memory = stream_footprint()
        peakMemory = max(peakMemory, memory)
        peakThermal = max(peakThermal, thermal)
        count += 1
        var row: [String: Any] = ["memory_bytes": memory, "thermal_state": thermal,
            "battery": UIDevice.current.batteryLevel, "charging_state": UIDevice.current.batteryState.rawValue,
            "cpu_seconds": stream_cpu_seconds(), "low_power": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "audio_underruns": audio_underruns(), "audio_drops": audio_drops(), "audio_errors": audio_errors(),
            "audio_peak_ms": audio_peak_ms(), "audio_only": StreamTools.shared.speaker,
            "pip": ParsecBackgroundManager.shared.isPiPActive, "draw_fps": CParsec.drawRate,
            "renderer": CParsec.rendererName, "bitrate_cap_mbps": DataManager.model.bitrate]
        row["audio_buffer_ms"] = audio_depth_ms()
        row["audio_reprime_ms"] = audio_prime_ms()
        row["audio_missing_frames"] = audio_missing_frames()
        row["audio_silence_frames"] = audio_silence_frames()
        row["audio_adjusted_frames"] = audio_adjusted_frames()
        if CParsec.rendererName == "Metal" {
            row["metal_texture_slots"] = CParsec.textureSlots
            row["metal_uploaded_frames"] = CParsec.uploadedFrames
            row["metal_idle_skips"] = CParsec.idleDrawsSaved
            row["metal_gpu_busy_skips"] = CParsec.gpuBusySkips
        }
        if let view = StreamTools.shared.controller?.viewIfLoaded {
            row["safe_area"] = NSCoder.string(for: view.safeAreaInsets)
            row["bounds"] = NSCoder.string(for: view.bounds)
        }
        var pcs = ParsecClientStatus()
        if ParsecBackgroundManager.shared.hasActiveConnection && CParsec.getStatusEx(&pcs) == PARSEC_OK {
            let metric = pcs.`self`.metrics.0
            row["network_ms"] = metric.networkLatency
            row["decode_ms"] = metric.decodeLatency
            row["encode_ms"] = metric.encodeLatency
            row["bitrate_mbps"] = metric.bitrate
            row["video_packets_sent"] = metric.packetsSent
            row["fast_retries"] = metric.fastRTs
            row["slow_retries"] = metric.slowRTs
            row["queued_frames"] = metric.queuedFrames
            row["width"] = pcs.decoder.0.width
            row["height"] = pcs.decoder.0.height
            row["codec"] = pcs.decoder.0.h265 ? "HEVC" : "H264"
        }
        event("sample", row)
    }

    func stop() {
        guard recording else { return }
        event("end", ["samples": count, "peak_memory_bytes": peakMemory, "peak_thermal": peakThermal,
                      "audio_underruns": audio_underruns(), "audio_drops": audio_drops(), "audio_errors": audio_errors()])
        if recording { close() }
    }

    private func close() {
        timer?.invalidate()
        timer = nil
        do { try file?.synchronize(); try file?.close() } catch { message = "파일 저장 상태를 확인해 주세요" }
        file = nil
        UIDevice.current.isBatteryMonitoringEnabled = batteryWasEnabled
        recording = false
    }
}
