import SwiftUI
import UIKit

private struct ReportSelection: Identifiable {
    let id: URL
}

private struct ReportExport: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }
    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}
}

struct ReportControls: View {
    @ObservedObject private var log = PerformanceReport.shared
    @AppStorage("recordNextStream") private var next = false
    @State private var selected: ReportSelection?
    let streaming: Bool

    var body: some View {
        VStack(spacing: 12) {
            if streaming {
                Button(log.recording ? "테스트 기록 종료" : "성능 테스트 기록 시작") {
                    if log.recording { log.stop() } else { log.start() }
                }
                if log.recording {
                    Button("문제 발생 시점 표시") { log.event("issue_marker"); log.message = "시점을 기록했습니다" }
                }
            } else {
                Toggle("다음 연결부터 테스트 기록", isOn: $next)
            }
            if log.recording {
                Button("기록 종료 및 로그 다운로드") {
                    log.stop()
                    if let url = log.files.first { selected = ReportSelection(id: url) }
                }
            } else if !log.files.isEmpty {
                Menu("로그 다운로드 · 파일에 저장") {
                    ForEach(log.files, id: \.self) { url in
                        Button(url.lastPathComponent) { selected = ReportSelection(id: url) }
                    }
                }
            }
            if !log.message.isEmpty { Text(log.message).font(.caption) }
        }
        .padding(10)
        .sheet(item: $selected) { report in
            ReportExport(url: report.id)
        }
    }
}

struct PlaybackOptions: View {
    @AppStorage("backgroundSound") private var background = UIDevice.current.userInterfaceIdiom == .pad
    @AppStorage("soundWhenLocked") private var lock = true
    @AppStorage("exclusiveSound") private var exclusive = false
    @AppStorage("speakerMinutes") private var minutes = 0
    @AppStorage("adaptiveBitrate") private var adaptive = false
    @AppStorage("leanControls") private var lean = false
    @ObservedObject private var settings = SettingsStore.shared
    let streaming: Bool

    var body: some View {
        VStack(spacing: 10) {
            Toggle("백그라운드 오디오", isOn: $background)
            Toggle("잠금 중 재생 유지", isOn: $lock)
            Toggle("다른 앱 소리와 함께 재생", isOn: Binding(get: { !exclusive }, set: {
                exclusive = !$0
                if streaming { StreamTools.shared.configureAudio() }
            }))
            Menu {
                ForEach([0, 30, 60, 120], id: \.self) { value in
                    Button(value == 0 ? "무제한" : "\(value)분") { minutes = value }
                }
            } label: {
                Label("자동 종료 · " + (minutes == 0 ? "무제한" : "\(minutes)분"), systemImage: "timer")
            }
            if settings.enablePiP && background {
                Text("PiP를 먼저 시작하고, 사용할 수 없으면 소리만 재생합니다.").font(.caption)
            }
            Divider()
            Toggle("경량 오버레이", isOn: $lean)
            Toggle("자동 비트레이트", isOn: $adaptive)
                .onChange(of: adaptive) { value in if !value { StreamTools.shared.restoreQuality() } }
            if adaptive {
                Text("네트워크가 불안정하면 전송량을 줄이고, 회복되면 설정한 한도까지 올립니다.").font(.caption)
            }
        }
        .font(.subheadline)
        .padding(10)
    }
}

struct StreamOptions: View {
    @ObservedObject private var tools = StreamTools.shared
    @State private var expanded = false
    let start: () -> Void
    let muted: Bool
    var body: some View {
        VStack(spacing: 10) {
            Button(action: start) {
                Label(muted ? "소리를 켜고 스피커 모드" : "스피커 모드", systemImage: "hifispeaker.fill")
            }
            if !tools.notice.isEmpty { Text(tools.notice).font(.caption) }
            DisclosureGroup("오디오 및 최적화", isExpanded: $expanded) {
                PlaybackOptions(streaming: true)
            }
            DisclosureGroup("성능 테스트 및 로그") { ReportControls(streaming: true) }
        }.padding(10)
    }
}

struct SpeakerPanel: View {
    @ObservedObject private var tools = StreamTools.shared
    let stop: () -> Void
    var body: some View {
        ZStack {
            Color.black.edgesIgnoringSafeArea(.all)
            VStack(spacing: 14) {
                Image(systemName: "hifispeaker.fill").font(.system(size: 40)).foregroundColor(.blue)
                Text("PC 오디오 재생 중").font(.title2.bold())
                if let deadline = tools.deadline {
                    Text("연결 종료 \(deadline, style: .time)").foregroundColor(.gray)
                }
                Button(action: tools.resume) {
                    Text("화면으로 복귀").padding(.horizontal, 26).padding(.vertical, 13)
                        .background(Color.blue).clipShape(Capsule())
                }
                Button("연결 종료", action: stop).foregroundColor(.red).padding(8)
            }.foregroundColor(.white)
        }
    }
}
