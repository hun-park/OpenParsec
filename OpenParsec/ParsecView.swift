import SwiftUI
import ParsecSDK
import Foundation
import AVFoundation

struct ParsecStatusBar: View {
	@AppStorage("leanControls") private var lean = false
	@Binding var showMenu: Bool
	@State var metricInfo: String = "Loading..."
	@Binding var showDCAlert: Bool
	@Binding var DCAlertText: String
	@Binding var isReconnecting: Bool
	@Binding var connectionLost: Bool
	@State var networkFailureSince: Date?
	@State var parsecViewController: ParsecViewController?
	@State private var didEnterBackground = false
	let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()
	let onSilentDisconnect: () -> Void

	init(showMenu: Binding<Bool>, showDCAlert: Binding<Bool>, DCAlertText: Binding<String>, parsecViewController: ParsecViewController, isReconnecting: Binding<Bool>, connectionLost: Binding<Bool>, onSilentDisconnect: @escaping () -> Void) {
		_showMenu = showMenu
		_showDCAlert = showDCAlert
		_DCAlertText = DCAlertText
		_isReconnecting = isReconnecting
		_connectionLost = connectionLost
		self.parsecViewController = parsecViewController
		self.onSilentDisconnect = onSilentDisconnect
	}

	var body: some View {
		// Overlay elements
		if showMenu || (SettingsHandler.alwaysShowStatus && !lean) {
			VStack {
				Text(metricInfo)
					.frame(minWidth: 200, maxWidth: .infinity, maxHeight: 20)
					.multilineTextAlignment(.leading)
					.font(.system(size: 10))
					.lineSpacing(20)
					.lineLimit(nil)
			}
			.background(Rectangle().fill(Color("BackgroundPrompt").opacity(0.75)))
			.foregroundColor(Color("Foreground"))
			.frame(maxHeight: .infinity, alignment: .top)
			.zIndex(1)

		}
		EmptyView()
			.onReceive(timer) { _ in
				poll()
			}
			.onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
				didEnterBackground = true
			}
			.onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
				ParsecBackgroundManager.shared.recovery.noteFailure()
			}
			.onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
				guard didEnterBackground else { return }
				didEnterBackground = false
				guard SettingsHandler.autoReconnect, !showDCAlert else { return }
				// Keep this outage's budget across rapid app switching. Only five
				// healthy foreground seconds replenish it; poll owns SDK retries.
				ParsecBackgroundManager.shared.resumedAt = Date()
			}
	}

	func poll() {
		if showDCAlert || ParsecBackgroundManager.shared.isPaused || UIApplication.shared.applicationState != .active {
			return
		}

		if StreamTools.shared.offline && SettingsHandler.autoReconnect {
			ParsecBackgroundManager.shared.recovery.noteFailure()
			connectionLost = true
			return
		}
		var pcs = ParsecClientStatus()
		var status = CParsec.getStatusEx(&pcs)

		var pipActive = false
		if #available(iOS 15.0, *) {
			pipActive = PictureInPictureManager.shared.isPiPActive
		}

		if status == PARSEC_OK && pcs.networkFailure && !pipActive {
			ParsecBackgroundManager.shared.recovery.noteFailure()
			if networkFailureSince == nil { networkFailureSince = Date() }
			let lost = Date().timeIntervalSince(networkFailureSince!)
			let justResumed = Date().timeIntervalSince(ParsecBackgroundManager.shared.resumedAt ?? .distantPast) < 10
			connectionLost = true
			if lost >= 3 || justResumed {
				networkFailureSince = nil
				connectionLost = false
				ParsecBackgroundManager.shared.resumedAt = nil
				status = NETWORK_ERR_INTERRUPTED
				appNote("[stream] network failure held, treating it as a lost connection")
			} else {
				return
			}
		} else {
			networkFailureSince = nil
			connectionLost = false
		}

		if status != PARSEC_OK {
			ParsecBackgroundManager.shared.recovery.noteFailure()
			if ParsecBackgroundManager.shared.isMarkedForReconnect {
				return
			}

			if status == PARSEC_CONNECTING && isReconnecting {
				if Date().timeIntervalSince(ParsecBackgroundManager.shared.reconnectStartTime) < 15 {
					return
				}
			}

			if status == CONNECT_WRN_APPROVAL && isReconnecting {
				if Date().timeIntervalSince(ParsecBackgroundManager.shared.reconnectStartTime) < 60 {
					return
				}
			}

			// PiP: connection died (screen lock killed GPU). Kill connection+audio once,
			// subsequent polls exit via isMarkedForReconnect above.
			if pipActive {
				appNote("[stream] lost during picture in picture, status \(status.rawValue), reconnect owed")
				CParsec.disconnect()
				try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
				ParsecBackgroundManager.shared.connectionDidEnd()
				ParsecBackgroundManager.shared.markForReconnect()
				return
			}

			if SettingsHandler.autoReconnect, !status.isPermanentFailure, let peerId = ParsecBackgroundManager.shared.lastPeerId {
				let mgr = ParsecBackgroundManager.shared
				if mgr.reconnectAttempts < 3 {
					let gap: TimeInterval = mgr.reconnectAttempts == 0 ? 0 : mgr.reconnectAttempts == 1 ? 2 : 5
					if Date().timeIntervalSince(mgr.reconnectStartTime) < gap {
						return
					}
					mgr.reconnectAttempts += 1
					PerformanceReport.shared.event("reconnect", ["attempt": mgr.reconnectAttempts, "status": status.rawValue])
					appNote("[reconnect] attempt \(mgr.reconnectAttempts) after status \(status.rawValue)")
					isReconnecting = true
					mgr.reconnectStartTime = Date()
					parsecViewController?.resetKeyState()
					CParsec.reconnect(peerId)
					return
				}
			}

			isReconnecting = false
			let silent = SettingsHandler.autoReconnect && !SettingsHandler.errorPrompts && !status.isPermanentFailure
			appNote("[stream] ended, status \(status.rawValue), \(silent ? "silent" : "alert")")
			if silent {
				// silent: auto-reconnect spent its retries, dont nag with an alert
				onSilentDisconnect()
			} else {
				DCAlertText = status.readable()
				showDCAlert = true
			}
			return
		}

		if !pcs.networkFailure {
			StreamTools.shared.adapt(pcs)
			ParsecBackgroundManager.shared.recovery.noteHealthy(at: ProcessInfo.processInfo.systemUptime)
		} else {
			ParsecBackgroundManager.shared.recovery.noteFailure()
		}
		if isReconnecting && !pcs.networkFailure {
			isReconnecting = false
			appNote("[reconnect] live again")
			ParsecView.getHostUserData()
			var pumping = false
			if #available(iOS 15.0, *) { pumping = PictureInPictureManager.shared.isPumping }
			if !pumping {
				ParsecBackgroundManager.shared.glkViewController?.isPaused = false
			}
			// SDK forgets stream dims on reconnect, re-send them so the frame fills not corners
			if let vc = parsecViewController {
				CParsec.setFrame(vc.view.bounds.width, vc.view.bounds.height, UIScreen.main.scale)
			}
		}

		if showMenu || (SettingsHandler.alwaysShowStatus && !lean) {
			let str = String.fromBuffer(&pcs.decoder.0.name.0, length: 16)
			metricInfo = "Decode \(String(format: "%.2f", pcs.`self`.metrics.0.decodeLatency))ms    Encode \(String(format: "%.2f", pcs.`self`.metrics.0.encodeLatency))ms    Network \(String(format: "%.2f", pcs.`self`.metrics.0.networkLatency))ms    Bitrate \(String(format: "%.2f", pcs.`self`.metrics.0.bitrate))Mbps    RTx \(pcs.`self`.metrics.0.fastRTs + pcs.`self`.metrics.0.slowRTs)    Queue \(pcs.`self`.metrics.0.queuedFrames)    Draw \(String(format: "%.0f", CParsec.drawRate))fps \(CParsec.rendererName)    \(pcs.decoder.0.h265 ? "H265" : "H264") \(pcs.decoder.0.width)x\(pcs.decoder.0.height) \(pcs.decoder.0.color444 ? "4:4:4" : "4:2:0") \(str)"
		}
	}


}

// CRITICAL: This class exists to PERSIST the ParsecViewController instance across SwiftUI view updates.
// Do not remove or change to a struct. If ParsecViewController is recreated, the keyboard responder chain breaks.
class ParsecSession: ObservableObject {
    let controller: ParsecViewController

    init() {
        self.controller = ParsecViewController()
    }
}

struct ParsecView: View {
	var controller: ContentView?

	@State var showDCAlert: Bool = false
	@State var DCAlertText: String = "Disconnected (reason unknown)"

	@ObservedObject private var tools = StreamTools.shared
	@AppStorage("leanControls") private var lean = false
	@State var hideOverlay: Bool = false
	@State var hideKeyboardButton: Bool = false
	@AppStorage("keyboardHintShown") var keyboardHintShown: Bool = false
	@AppStorage("keyboardPanHintShown") var keyboardPanHintShown: Bool = false
	@State var hint: String?
	@State var showMenu: Bool = false
	@AppStorage("menuSwipeHintShown") var menuSwipeHintShown: Bool = false

	@State var showKeyboard: Bool = false
	@State var zoomEnabled: Bool = false

	@State var muted: Bool = false
	@State var preferH265: Bool = true
	@State var isReconnecting: Bool = false
	@State var connectionLost: Bool = false
	@State private var editingQuickKeys = false
	@AppStorage("streamQuickPreset") private var streamPreset = ""

	@State var resolutions: [ParsecResolution]
	@State var bitrates: [Int]

    // Persist the VC across view updates using StateObject.
    // CRITICAL: Changing this to @State or a simple var will break the keyboard after menu interactions.
	@StateObject var session = ParsecSession()

    // Observer shared state for updates
    @ObservedObject var dataModel = DataManager.model
	@ObservedObject var settingsStore = SettingsStore.shared
	@ObservedObject private var quickControls = QuickControlSettings.shared
	@ObservedObject private var keyboardDiagnostics = HardwareKeyboardDiagnostics.shared

    // Computed property for convenience refactoring
    var parsecViewController: ParsecViewController {
        return session.controller
    }

	// @State var showDisplays: Bool = false

	init(_ controller: ContentView?) {
		self.controller = controller

		_muted = State(initialValue: SettingsHandler.startMuted)
		_zoomEnabled = State(initialValue: SettingsHandler.zoomEnabled)
		_resolutions = State(initialValue: ParsecResolution.resolutions)
		_bitrates = State(initialValue: ParsecResolution.bitrates)

    }

    // We need to set up the callback somewhere safer than init.
    // 'onAppear' is a good place, or inside the init of ParsecSession if possible (but it doesn't have access to binding).
    // Let's use onAppear/post.

	var body: some View {
		ZStack {

			UIViewControllerWrapper(self.parsecViewController)
				.zIndex(1)
				.prefersPersistentSystemOverlaysHidden()

			if tools.speaker {
				SpeakerPanel { disconnect() }.zIndex(20)
			} else {
				ParsecStatusBar(showMenu: $showMenu, showDCAlert: $showDCAlert, DCAlertText: $DCAlertText, parsecViewController: parsecViewController, isReconnecting: $isReconnecting, connectionLost: $connectionLost, onSilentDisconnect: { disconnect() })
				.opacity(hideOverlay ? 0 : 1)
			}

			if !tools.speaker && !hideOverlay && (!lean || editingQuickKeys) {
				CustomQuickControls(enabled: !isReconnecting && !connectionLost && !showDCAlert && !dataModel.isBlocked,
				                   editing: $editingQuickKeys)
					.ignoresSafeArea(.keyboard)
					.zIndex(4)

				if !editingQuickKeys {
					HStack(spacing: 8) {
						Button(quickControls.active.title, action: switchControlProfile)
							.accessibilityLabel("현재 \(quickControls.active.title) 프로필, 눌러 전환")
							.disabled(isReconnecting || connectionLost || showDCAlert)
						Button(action: { settingsStore.windowsHardwareKeyboard.toggle() }) {
							Text(settingsStore.windowsHardwareKeyboard ? "키보드: Win" : "키보드: 기본")
						}
						.accessibilityLabel("Windows 외장 키보드 모드 \(settingsStore.windowsHardwareKeyboard ? "켜짐" : "꺼짐"), 눌러 전환")
						Button(action: toggleStreamPreset) {
							Label(presetTitle, systemImage: activePreset == "responsive" ? "bolt.fill" : "sparkles")
						}
						.disabled(isReconnecting || connectionLost || showDCAlert)
						Button(action: { editingQuickKeys = true; showMenu = false }) {
							Image(systemName: "slider.horizontal.3")
						}.accessibilityLabel("버튼 배치 편집")
					}
					.font(.system(size: 13, weight: .semibold))
					.padding(12)
					.foregroundColor(.white)
					.background(Color.black.opacity(0.65))
					.cornerRadius(10)
					.padding(10)
					.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
					.zIndex(5)
				}

			}
			if isReconnecting || connectionLost {
				VStack(spacing: 12) {
					ActivityIndicator(isAnimating: .constant(true), style: .large, tint: .white)
					Text(isReconnecting ? ParsecBackgroundManager.shared.lastHostname.map { "Reconnecting to \($0)..." } ?? "Reconnecting..." : "Connection lost...")
						.font(.system(size: 16, weight: .medium))
						.foregroundColor(.white)
					Button(action: { disconnect() }) {
						Text("Disconnect")
							.font(.system(size: 15, weight: .semibold))
							.foregroundColor(.white)
							.padding(.horizontal, 20)
							.padding(.vertical, 8)
							.background(Color.white.opacity(0.2))
							.cornerRadius(8)
					}
					.padding(.top, 4)
				}
				.frame(maxWidth: .infinity, maxHeight: .infinity)
				.background(Color.black.opacity(0.6))
				.zIndex(10)
			}

			if dataModel.isBlocked {
				Text("Host is using the machine")
					.foregroundColor(.white)
					.padding(.horizontal, 16)
					.padding(.vertical, 10)
					.background(Color("BackgroundPrompt").opacity(0.85))
					.cornerRadius(8)
					.zIndex(3)
			}

			if let hint = hint {
				Text(hint)
					.multilineTextAlignment(.center)
					.foregroundColor(.white)
					.padding(.horizontal, 16)
					.padding(.vertical, 10)
					.background(Color("BackgroundPrompt").opacity(0.85))
					.cornerRadius(8)
					.padding(.top, showKeyboard ? 100 : 0)
					.frame(maxHeight: .infinity, alignment: showKeyboard ? .top : .center)
					.allowsHitTesting(false)
					.zIndex(3)
			}

			VStack {
				if !hideOverlay {
					HStack {
						Button(action: {
							if showMenu {
								showMenu = false
							} else {
								showMenu = true
								ParsecView.getHostUserData()
							}
						}) {
							Image("IconTransparent")
								.resizable()
								.aspectRatio(contentMode: .fit)
								.frame(width: 48, height: 48)
								.background(Rectangle().fill(Color("BackgroundPrompt").opacity(showMenu ? 0.75 : 1)))
								.cornerRadius(8)
								.opacity(showMenu ? 1 : 0.25)
						}
						.padding()
						Spacer()
					}
				}
				if !hideKeyboardButton {
					HStack {
						Button(action: toggleKeyboard) {
							Image(systemName: "keyboard")
								.resizable()
								.aspectRatio(contentMode: .fit)
								.frame(width: 32, height: 32)
								.foregroundColor(Color("Foreground"))
								.padding(8)
								.background(Rectangle().fill(Color("BackgroundPrompt").opacity(showKeyboard ? 0.75 : 0.5)))
								.cornerRadius(8)
						}
						.padding(.leading)
						Spacer()
					}
					HStack {
						Button(action: cycleDisplay) {
							VStack(spacing: 2) {
								Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 22))
								Text("화면").font(.system(size: 10))
							}
							.frame(width: 48, height: 48)
							.foregroundColor(Color("Foreground"))
							.background(Color("BackgroundPrompt").opacity(0.5))
							.cornerRadius(8)
						}
						.disabled(!canCycleDisplays)
						.opacity(canCycleDisplays ? 1 : 0.4)
						.accessibilityLabel("다음 디스플레이")
						.padding(.leading)
						Spacer()
					}
				}
				if showMenu {
					HStack {
						ScrollView(.vertical) {
						VStack(spacing: 3) {
							StreamOptions(start: {
								if muted { toggleMute() }
								if tools.listen(manually: true) { showMenu = false }
							}, muted: muted)
							.disabled(isReconnecting || connectionLost)
							Button(action: disableOverlay) {
								Text("전체 화면 · 가장자리에서 복귀")
									.padding(8)
									.frame(maxWidth: .infinity)
									.multilineTextAlignment(.center)
							}
							Button(action: toggleMute) {
								Text("Sound: \(muted ? "OFF" : "ON")")
									.padding(8)
									.frame(maxWidth: .infinity)
									.multilineTextAlignment(.center)
							}
							Button(action: { keyboardDiagnostics.enabled.toggle() }) {
								Text(keyboardDiagnostics.enabled ? "키 입력 진단 끄기" : "키 입력 진단 켜기")
									.padding(8).frame(maxWidth: .infinity)
							}
							if keyboardDiagnostics.enabled {
								Text(settingsStore.windowsHardwareKeyboard ? keyboardDiagnostics.summary : "키보드: Win 모드를 켜 주세요")
									.font(.system(size: 11, design: .monospaced)).padding(8)
									.fixedSize(horizontal: false, vertical: true)
							}
							Menu {
								ForEach(resolutions, id: \.self) { resolution in
									Button(action: {
										changeResolution(res: resolution)
									}) {
										if resolution.width == dataModel.resolutionX && resolution.height == dataModel.resolutionY {
											Label(resolution.desc, systemImage: "checkmark")
										} else {
											Text(resolution.desc)
										}
									}
								}
							} label: {
								Text("Resolution")
									.padding(8)
									.frame(maxWidth: .infinity)
									.multilineTextAlignment(.center)
							}
							Menu {
								Button(action: {
									changeBitRate(bitrate: 0)
								}) {
									if settingsStore.bitrate == 0 {
										Label("Host Default", systemImage: "checkmark")
									} else {
										Text("Host Default")
									}
								}
								ForEach(bitrates, id: \.self) { bitrate in
									Button(action: {
										changeBitRate(bitrate: bitrate)
									}) {
                                        if bitrate == settingsStore.bitrate {
                                            Label("\(bitrate) Mbps", systemImage: "checkmark")
                                        } else {
                                            Text("\(bitrate) Mbps")
                                        }
									}
								}
							} label: {
								Text("Bitrate")
									.padding(8)
									.frame(maxWidth: .infinity)
									.multilineTextAlignment(.center)
							}
							if DataManager.model.displayConfigs.count > 1 {
								Menu {
									Button("Auto") {
										changeDisplay(displayId: "none")
									}
									ForEach(DataManager.model.displayConfigs, id: \.self) { config in
										Button("\(config.name) \(config.adapterName)") {
											changeDisplay(displayId: config.id)
										}
									}
								} label: {
									Text("Switch Display")
										.padding(8)
										.frame(maxWidth: .infinity)
										.multilineTextAlignment(.center)
								}
							}

							Button(action: toggleConstantFps) {
								Text("Constant Frame Rate: \(dataModel.constantFps ? "ON" : "OFF")")
									.padding(8)
									.frame(maxWidth: .infinity)
									.multilineTextAlignment(.center)
							}
							Button(action: toggleZoom) {
								Text("Pinch to Zoom: \(zoomEnabled ? "ON" : "OFF")")
									.padding(8)
									.frame(maxWidth: .infinity)
									.multilineTextAlignment(.center)
							}
							Rectangle()
								.fill(Color("Foreground"))
								.opacity(0.25)
								.frame(height: 1)
							Button(action: { disconnect()}) {
								Text("Disconnect")
									.foregroundColor(.red)
									.padding(8)
									.frame(maxWidth: .infinity)
									.multilineTextAlignment(.center)
							}
						}
						}
						.background(Rectangle().fill(Color("BackgroundPrompt").opacity(0.75)))
						.foregroundColor(Color("Foreground"))
						.frame(maxWidth: 230)
						.cornerRadius(8)
						.padding(.horizontal)
						// .edgesIgnoringSafeArea(.all)
						Spacer()
					}
				}
				Spacer()
			}
			.zIndex(2)
		}
		.statusBarHidden(SettingsHandler.hideStatusBar)
		.alert(isPresented: $showDCAlert) {
			Alert(title: Text(DCAlertText),
				  primaryButton: .default(Text("Reconnect"), action: {
					guard let peerId = ParsecBackgroundManager.shared.lastPeerId else {
						disconnect()
						return
					}
					showDCAlert = false
					isReconnecting = true
					ParsecBackgroundManager.shared.reconnectAttempts = 0
					ParsecBackgroundManager.shared.reconnectStartTime = Date()
					parsecViewController.resetKeyState()
					CParsec.reconnect(peerId)
				  }),
				  secondaryButton: .cancel(Text("Close"), action: {disconnect()}))
		}
		.onChange(of: isReconnecting) { reconnecting in
			if reconnecting { editingQuickKeys = false }
			if !reconnecting {
				CParsec.setMuted(muted)
				if muted { CParsec.pause(video: false, audio: true) }
			}
		}
		.onReceive(NotificationCenter.default.publisher(for: .speakerEnded)) { _ in disconnect() }
		.onAppear(perform: post)
		.onChange(of: hardwareInputSuspended) { suspended in parsecViewController.remoteKeyboardSuspended = suspended }
		.onDisappear { quickControls.captureStream() }
		.onChange(of: settingsStore.resolution) { _ in quickControls.captureStream() }
		.onChange(of: settingsStore.bitrate) { _ in quickControls.captureStream() }
		.onChange(of: settingsStore.constantFps) { _ in quickControls.captureStream() }
		.onChange(of: settingsStore.cursorMode) { _ in quickControls.captureStream() }
		.onChange(of: settingsStore.zoomEnabled) { _ in quickControls.captureStream() }
		.onChange(of: streamPreset) { _ in quickControls.captureStream() }
		.onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
			quickControls.captureStream()
		}
		.onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("ParsecBackgroundDisconnect"))) { _ in
			if #available(iOS 15.0, *) {
				if PictureInPictureManager.shared.isPiPActive {
					return
				}
			}
			disconnect(isBackgroundDisconnect: true)
		}
		.edgesIgnoringSafeArea(settingsStore.protectDisplayEdges ? [] : .all)

	}

	func post() {
		tools.attach(parsecViewController, muted: muted)
		parsecViewController.remoteKeyboardSuspended = hardwareInputSuspended
		parsecViewController.onCycleDisplay = { Self.cycleHostDisplay() }
		ParsecBackgroundManager.shared.onShouldDisconnect = {
			NotificationCenter.default.post(name: NSNotification.Name("ParsecBackgroundDisconnect"), object: nil)
		}
		if #available(iOS 15.0, *) {
			PictureInPictureManager.shared.onPiPStopped = { [self] in
				if UIApplication.shared.applicationState != .active {
					if StreamTools.shared.listen(manually: false) { return }
					ParsecBackgroundManager.shared.glkViewController?.isPaused = true
					CParsec.sendReleaseMessage()
					CParsec.pause()
					ParsecBackgroundManager.shared.isPaused = true
				} else {
					if ParsecBackgroundManager.shared.isReconnecting {
						return
					}
					// Check actual Parsec status — timers don't reliably fire in background
					var pcs = ParsecClientStatus()
					let currentStatus = CParsec.getStatusEx(&pcs)
					if currentStatus != PARSEC_OK || ParsecBackgroundManager.shared.isMarkedForReconnect {
						CParsec.disconnect()
						try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
						ParsecBackgroundManager.shared.markForReconnect()
						DispatchQueue.main.async {
							self.disconnect(isBackgroundDisconnect: true)
						}
					}
				}
			}
			PictureInPictureManager.shared.onPiPStartFailed = {
				if UIApplication.shared.applicationState != .active {
					if StreamTools.shared.listen(manually: false) { return }
					ParsecBackgroundManager.shared.glkViewController?.isPaused = true
					CParsec.sendReleaseMessage()
					CParsec.pause()
					ParsecBackgroundManager.shared.isPaused = true
				}
			}
		}

		CParsec.applyConfig()
		CParsec.setMuted(muted)
		if muted { CParsec.pause(video: false, audio: true) }
		parsecViewController.setZoomEnabled(zoomEnabled)

		DataManager.model.constantFps = SettingsHandler.constantFps

		if let window = self.parsecViewController.view.window {
			ParsecResolution.updateClientResolution(for: window)
		}

		ParsecView.getHostUserData()

		hideOverlay = SettingsHandler.noOverlay
		hideKeyboardButton = !SettingsHandler.showKeyboardButton
		parsecViewController.updateMenuEdgeSwipe(menuHidden: hideOverlay)
		offerHint()

		let overlayHidden = $hideOverlay
		let keyboardButtonHidden = $hideKeyboardButton
		let menuShown = $showMenu
		parsecViewController.onMenuEdgeSwipe = {
			overlayHidden.wrappedValue = false
			keyboardButtonHidden.wrappedValue = !SettingsHandler.showKeyboardButton
			menuShown.wrappedValue = true
			ParsecView.getHostUserData()
		}

        let keyboardShown = $showKeyboard
        parsecViewController.onKeyboardVisibilityChanged = { visible in
            keyboardShown.wrappedValue = visible
        }
		let hint = $hint
		let panHintShown = $keyboardPanHintShown
		parsecViewController.onKeyboardCoversPicture = {
			guard !panHintShown.wrappedValue else { return }
			panHintShown.wrappedValue = true
			withAnimation { hint.wrappedValue = "Part of the screen is under the keyboard\nDrag ↕\u{FE0E} to move it into view" }
			DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
				withAnimation { hint.wrappedValue = nil }
			}
		}

		parsecViewController.setKeyboardVisible(showKeyboard)
	}

	func disableOverlay() {
		hideOverlay = true
		hideKeyboardButton = true
		showMenu = false
		parsecViewController.updateMenuEdgeSwipe(menuHidden: true)
		offerHint(always: true)
	}

	func offerHint(always: Bool = false) {
		let menu = hideOverlay && (always || !menuSwipeHintShown)
		let keyboard = hideKeyboardButton && (always || !keyboardHintShown)
		guard menu || keyboard else { return }
		if menu { menuSwipeHintShown = true }
		if keyboard { keyboardHintShown = true }
		let text = [menu ? "좌우 가장자리에서 안쪽으로 밀어 메뉴 열기" : nil, keyboard ? "Tap with three fingers to show or hide the keyboard" : nil].compactMap { $0 }.joined(separator: "\n")
		withAnimation { hint = text }
		DispatchQueue.main.asyncAfter(deadline: .now() + (menu && keyboard ? 6 : 4)) {
			withAnimation { hint = nil }
		}
	}

	func toggleMute() {
		muted.toggle()
		tools.setMuted(muted)
	}

		/*func genDisplaySheet() -> ActionSheet
	{
		let len:Int = 16
		var outputs = [ParsecOutput?](repeating:nil, count:len)
		ParsecGetOutputs(&outputs, UInt32(len))
		print("Listing \(outputs.count) displays")

		func getDeviceName(_ output:ParsecOutput) -> String
		{
			return withUnsafePointer(to:output.device)
			{
				$0.withMemoryRebound(to: UInt8.self, capacity:MemoryLayout.size(ofValue:$0))
				{
					String(cString:$0)
				}
			}
		}

		let buttons = outputs.enumerated().map
		{ i, output in
			Alert.Button.default(Text("\(i) - \(getDeviceName(output))"), action:{print("Selected device \(i)")})
		}
		return ActionSheet(title: Text("Select a Display:"), buttons:buttons + [Alert.Button.cancel()])
	}*/

	func disconnect(isBackgroundDisconnect: Bool = false) {
		tools.detach()
		appNote("[stream] disconnect\(isBackgroundDisconnect ? " in the background" : "")")
		if !isBackgroundDisconnect {
			ParsecBackgroundManager.shared.endSession()
		}

		if #available(iOS 15.0, *) {
			PictureInPictureManager.shared.teardown()
		}

		CParsec.sendReleaseMessage()
		CParsec.disconnect()
		DataManager.model.output = "none"
		CParsec.drawRate = 0
		self.parsecViewController.glkView.cleanUp()

		parsecViewController.scrollView.zoomScale = 1.0
		parsecViewController.scrollView.contentOffset = .zero

		if let c = controller {
			c.setView(.main)
		}
	}

	private var hardwareInputSuspended: Bool {
		tools.speaker || editingQuickKeys || showDCAlert || isReconnecting || connectionLost || dataModel.isBlocked
	}

	private func switchControlProfile() {
		parsecViewController.resetKeyState()
		CParsec.sendReleaseMessage()
		let saved = quickControls.switchProfile()
		if let window = parsecViewController.view.window { ParsecResolution.updateClientResolution(for: window) }
		let resolution = ParsecResolution(rawValue: saved.resolution) ?? .client
		SettingsHandler.resolution = resolution
		SettingsHandler.bitrate = max(0, min(50, saved.bitrate))
		SettingsHandler.constantFps = saved.constantFps
		SettingsHandler.cursorMode = CursorMode(rawValue: saved.cursorMode) ?? .touchpad
		SettingsHandler.zoomEnabled = saved.zoomEnabled
		zoomEnabled = saved.zoomEnabled
		parsecViewController.setZoomEnabled(zoomEnabled)
		streamPreset = saved.preset
		DataManager.model.resolutionX = resolution.width
		DataManager.model.resolutionY = resolution.height
		DataManager.model.constantFps = saved.constantFps
		let bitrate = SettingsHandler.bitrate > 0 ? SettingsHandler.bitrate : DataManager.model.hostDefaultBitrate
		if bitrate > 0 { DataManager.model.bitrate = bitrate }
		CParsec.updateHostVideoConfig()
		quickControls.captureStream()
	}

	private var activePreset: String {
		guard settingsStore.constantFps else { return "" }
		if streamPreset == "responsive", settingsStore.resolution == .responsive, settingsStore.bitrate == 8 { return "responsive" }
		if streamPreset == "quality", settingsStore.resolution == .client, settingsStore.bitrate == 25 { return "quality" }
		return ""
	}

	private var presetTitle: String {
		activePreset == "responsive" ? "반응 우선" : activePreset == "quality" ? "화질 우선" : "화질 / 반응"
	}

	private func toggleStreamPreset() {
		let responsive = activePreset != "responsive"
		streamPreset = responsive ? "responsive" : "quality"
		if let window = parsecViewController.view.window { ParsecResolution.updateClientResolution(for: window) }
		let resolution: ParsecResolution = responsive ? .responsive : .client
		SettingsHandler.resolution = resolution
		SettingsHandler.bitrate = responsive ? 8 : 25
		SettingsHandler.constantFps = true
		DataManager.model.resolutionX = resolution.width
		DataManager.model.resolutionY = resolution.height
		DataManager.model.bitrate = SettingsHandler.bitrate
		DataManager.model.constantFps = true
		CParsec.updateHostVideoConfig()
		if UserDefaults.standard.object(forKey: "quickKeyHaptics") as? Bool != false {
			UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.45)
		}
	}

	func changeResolution(res: ParsecResolution) {
		streamPreset = ""
        SettingsHandler.resolution = res
		DispatchQueue.main.async {
			DataManager.model.resolutionX = res.width
			DataManager.model.resolutionY = res.height
			CParsec.updateHostVideoConfig()
		}
	}

	func changeBitRate(bitrate: Int) {
		streamPreset = ""
		SettingsHandler.bitrate = bitrate
		applyBitrate()
	}

	func applyBitrate() {
		let target = SettingsHandler.bitrate > 0 ? SettingsHandler.bitrate : DataManager.model.hostDefaultBitrate
		guard target > 0, target != DataManager.model.bitrate else { return }
		DataManager.model.bitrate = target
		CParsec.updateHostVideoConfig()
	}

	func toggleConstantFps() {
		streamPreset = ""
		DispatchQueue.main.async {
			DataManager.model.constantFps.toggle()
			CParsec.updateHostVideoConfig()
			SettingsHandler.constantFps = DataManager.model.constantFps
		}
	}

	func toggleKeyboard() {
		DispatchQueue.main.async {
			showKeyboard.toggle()
			parsecViewController.setKeyboardVisible(showKeyboard)
		}
	}

	func toggleZoom() {
		DispatchQueue.main.async {
			zoomEnabled.toggle()
			parsecViewController.setZoomEnabled(zoomEnabled)
			SettingsHandler.zoomEnabled = zoomEnabled
		}
	}

	private var canCycleDisplays: Bool {
		let ids = Set(dataModel.displayConfigs.map(\.id).filter { !$0.isEmpty && $0 != "none" })
		return ids.count > 1 && !isReconnecting && !connectionLost && !showDCAlert && !dataModel.isBlocked
	}

	private func cycleDisplay() {
		guard canCycleDisplays else { return }
		Self.cycleHostDisplay()
	}

	private static func cycleHostDisplay() {
		let model = DataManager.model
		let ids = model.displayConfigs.map(\.id)
		guard ParsecBackgroundManager.shared.hasActiveConnection, !model.isBlocked,
		      Set(ids.filter { !$0.isEmpty && $0 != "none" }).count > 1,
		      let next = DisplayCycle.next(ids: ids, current: model.output) else { return }
		PerformanceReport.shared.event("display_cycle")
		model.output = next
		CParsec.updateHostVideoConfig()
	}

	func changeDisplay(displayId: String) {
		PerformanceReport.shared.event("display_selection")
		DataManager.model.output = displayId
		CParsec.updateHostVideoConfig()
	}

	static func getHostUserData() {
		let data = Data()
		CParsec.sendUserData(type: .getVideoConfig, message: data)
		CParsec.sendUserData(type: .getAdapterInfo, message: data)
	}

}

// from https://github.com/utmapp/UTM/blob/117e3a962f2f46f7d847632d65fa7a85a2bb0cfa/Platform/iOS/VMWindowView.swift#L314
private extension View {
	func prefersPersistentSystemOverlaysHidden() -> some View {
		if #available(iOS 16, *) {
			return self.persistentSystemOverlays(.hidden)
		} else {
			return self
		}
	}
}
