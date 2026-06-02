import AppKit

// The Tish compiler emits `tish_ios_launch` as the C entry point for all staticlib builds,
// regardless of target platform. The name is a legacy artifact from the iOS origin.
@_silgen_name("tish_ios_launch")
func tish_ios_launch()

@main
class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Launch the Tish runtime — it installs the Metal scene view factory and
        // then enters the Lattish macOS component tree (tish:macos host).
        tish_ios_launch()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool {
        return true
    }
}
