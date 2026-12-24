import UIKit
import SwiftUI

class SceneDelegate: UIResponder, UIWindowSceneDelegate {
	var window: UIWindow?
	private var requestedInitialLandscape = false
	private var orientationBeforeInterruption: UIInterfaceOrientation?

	func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
		if connectionOptions.shortcutItem?.type == ParsecBackgroundManager.reconnectShortcut {
			ParsecBackgroundManager.shared.reconnectPending = true
		}
		ParsecBackgroundManager.shared.updateShortcut()
		let contentView = ContentView()

		if let windowScene = scene as? UIWindowScene {
		    let window = UIWindow(windowScene: windowScene)
		    window.rootViewController = UIHostingController(rootView: contentView)
		    self.window = window
		    window.makeKeyAndVisible()
		    ParsecResolution.updateClientResolution(for: window)
		}
	}

	func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {
		guard shortcutItem.type == ParsecBackgroundManager.reconnectShortcut, !ParsecBackgroundManager.shared.hasActiveConnection, !ParsecBackgroundManager.shared.isMarkedForReconnect, let reconnect = ParsecBackgroundManager.shared.onShortcutReconnect else {
			completionHandler(false)
			return
		}
		reconnect()
		completionHandler(true)
	}

	func sceneDidDisconnect(_ scene: UIScene) {
		StreamTools.shared.detach()
		if ParsecBackgroundManager.shared.hasActiveConnection {
			CParsec.sendReleaseMessage()
			CParsec.disconnect()
		}
	}

	private var pendingUnpause: DispatchWorkItem?

	func sceneDidBecomeActive(_ scene: UIScene) {
		if let windowScene = scene as? UIWindowScene { restorePhoneOrientation(in: windowScene) }
		if #available(iOS 15.0, *) {
			PictureInPictureManager.shared.stopPiP()
			if PictureInPictureManager.shared.stopFramePump() {
				ParsecBackgroundManager.shared.glkViewController?.isPaused = false
			}
		}
		StreamTools.shared.foreground()
		if StreamTools.shared.speaker { return }
		if ParsecBackgroundManager.shared.isPaused {
			ParsecBackgroundManager.shared.glkViewController?.isPaused = false
			CParsec.resume()
			ParsecBackgroundManager.shared.resumedAt = Date()
			pendingUnpause?.cancel()
			let unpause = DispatchWorkItem { ParsecBackgroundManager.shared.isPaused = false }
			pendingUnpause = unpause
			DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: unpause)
		}
		// drop any input the host still thinks is held, a stuck modifier survives the resume
		if ParsecBackgroundManager.shared.hasActiveConnection {
			CParsec.sendReleaseMessage()
		}
		ParsecBackgroundManager.shared.sceneDidBecomeActive()
	}

	func sceneWillResignActive(_ scene: UIScene) {
		// Capture before UIKit can adopt the orientation of the home screen or another app.
		if let windowScene = scene as? UIWindowScene,
		   windowScene.traitCollection.userInterfaceIdiom == .phone {
			switch windowScene.interfaceOrientation {
			case .portrait, .landscapeLeft, .landscapeRight:
				orientationBeforeInterruption = windowScene.interfaceOrientation
			default:
				break
			}
		}
		if ParsecBackgroundManager.shared.hasActiveConnection {
			CParsec.sendReleaseMessage()
		}
		pendingUnpause?.cancel()
		if !SettingsHandler.enablePiP {
			StreamTools.shared.listen(manually: false)
		}
		ParsecBackgroundManager.shared.sceneWillResignActive()
	}

	func sceneWillEnterForeground(_ scene: UIScene) {
	}

	private func restorePhoneOrientation(in scene: UIWindowScene) {
		guard scene.traitCollection.userInterfaceIdiom == .phone else { return }
		let target: UIInterfaceOrientationMask
		if !requestedInitialLandscape {
			requestedInitialLandscape = true
			target = .landscapeRight
		} else {
			switch orientationBeforeInterruption {
			case .portrait?: target = .portrait
			case .landscapeLeft?: target = .landscapeLeft
			case .landscapeRight?: target = .landscapeRight
			default: return
			}
		}
		orientationBeforeInterruption = nil
		// One request on activation; the normal supported orientations remain unrestricted.
		// Read the interface orientation, not UIDevice.orientation, to preserve the actual UI.
		if #available(iOS 16.0, *) {
			scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
				appNote("[display] restore orientation request: \(error.localizedDescription)")
			}
		}
	}

	func sceneDidEnterBackground(_ scene: UIScene) {
		pendingUnpause?.cancel()
		pendingUnpause = nil
		if StreamTools.shared.speaker { return }
		var pipAttempted = false
		if #available(iOS 15.0, *) {
			if ParsecBackgroundManager.shared.hasActiveConnection && SettingsHandler.enablePiP {
				PictureInPictureManager.shared.startPiP()
				pipAttempted = PictureInPictureManager.shared.isPiPActive || PictureInPictureManager.shared.isStarting
			}
		}

		if pipAttempted {
			ParsecBackgroundManager.shared.isPaused = false
			if #available(iOS 15.0, *) {
				ParsecBackgroundManager.shared.glkViewController?.isPaused = true
				PictureInPictureManager.shared.startFramePump()
			}
		}

		if !pipAttempted && StreamTools.shared.listen(manually: false) { return }
		if !pipAttempted && ParsecBackgroundManager.shared.hasActiveConnection {
			ParsecBackgroundManager.shared.glkViewController?.isPaused = true
			CParsec.sendReleaseMessage()
			CParsec.pause()
			ParsecBackgroundManager.shared.isPaused = true
		}

		if ParsecBackgroundManager.shared.hasActiveConnection {
			appNote("[background] picture in picture \(pipAttempted ? "starting" : "off"), stream \(pipAttempted ? "running" : "paused")")
		}
		ParsecBackgroundManager.shared.sceneDidEnterBackground()
	}
}
