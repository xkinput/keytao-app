import Foundation

/// Stands in for the Rust resolver and finds nothing, so the bundled theme has to do.
@_cdecl("keytao_resolve_theme_json_with_system_scheme")
func resolveNothing(
    _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?
) -> UnsafeMutablePointer<CChar>? { nil }

@_cdecl("keytao_resolve_keyboard_json")
func resolveNoKeyboard(_: UnsafePointer<CChar>?, _: UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>? { nil }

@_cdecl("keytao_free_string")
func freeString(_: UnsafeMutablePointer<CChar>?) {}

// Every start of the keyboard reads this one. A field that it lacks ends the process here.
precondition(KeyTaoImeTheme.fallback.mobile.keyboard.bubble != nil)

for path in CommandLine.arguments.dropFirst() {
    do {
        _ = try JSONDecoder().decode(KeyTaoImeTheme.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
    } catch {
        print("FAIL: \(path): \(error)")
        exit(1)
    }
}
print("The keyboard reads its bundled theme and \(CommandLine.arguments.count - 1) resolved themes")
