import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  private func unhandled(
    _ contexts: Set<UIOpenURLContext>,
    in windowScene: UIWindowScene?
  ) -> Set<UIOpenURLContext> {
    guard let app = UIApplication.shared.delegate as? AppDelegate else { return contexts }
    return contexts.filter { !app.receiveAppUrl($0.url, in: windowScene) }
  }

  override func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    let windowScene = scene as? UIWindowScene
    let hasDictateURL = connectionOptions.urlContexts.contains { KeyTaoVoiceURL.isDictateURL($0.url) }
    KeyTaoVoiceService.shared.startIfNeeded(expectingDictateURL: hasDictateURL)
    KeyTaoVoiceService.shared.attachScene(windowScene)
    _ = unhandled(connectionOptions.urlContexts, in: windowScene)
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    let windowScene = scene as? UIWindowScene
    KeyTaoVoiceService.shared.attachScene(windowScene)
    let remaining = unhandled(URLContexts, in: windowScene)
    if !remaining.isEmpty { super.scene(scene, openURLContexts: remaining) }
  }

  override func sceneWillEnterForeground(_ scene: UIScene) {
    super.sceneWillEnterForeground(scene)
    KeyTaoVoiceService.shared.handleSceneWillEnterForeground(scene as? UIWindowScene)
  }

  override func sceneDidEnterBackground(_ scene: UIScene) {
    super.sceneDidEnterBackground(scene)
    KeyTaoVoiceService.shared.handleSceneDidEnterBackground()
  }
}
