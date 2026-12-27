import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  private func unhandled(_ contexts: Set<UIOpenURLContext>) -> Set<UIOpenURLContext> {
    guard let app = UIApplication.shared.delegate as? AppDelegate else { return contexts }
    return contexts.filter { !app.receiveAppUrl($0.url) }
  }

  override func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    _ = unhandled(connectionOptions.urlContexts)
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    let remaining = unhandled(URLContexts)
    if !remaining.isEmpty { super.scene(scene, openURLContexts: remaining) }
  }
}
