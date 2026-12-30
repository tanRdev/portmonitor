// Tests the same panel that a menu-bar click opens; no accessibility access
// or other processes' window contents are needed. Only the child is stopped.
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 2 else { exit(2) }
let bundle = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let app = Process()
app.executableURL = bundle.appendingPathComponent("Contents/MacOS/PortMonitor")
app.arguments = ["--show-panel"]
try app.run()

func checkPanel() -> Bool {
    defer { if app.isRunning { app.terminate(); app.waitUntilExit() } }
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline && app.isRunning {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in windows where (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == app.processIdentifier {
            guard let bounds = w[kCGWindowBounds as String] as? [String: NSNumber],
                  let width = bounds["Width"]?.doubleValue,
                  let height = bounds["Height"]?.doubleValue,
                  width >= 335 && width <= 350, height >= 395 && height <= 420 else { continue }
            print("Show-panel startup displayed a \(Int(width)) x \(Int(height)) window.")
            return true
        }
        Thread.sleep(forTimeInterval: 0.2)
    }
    return false
}

guard checkPanel() else {
    FileHandle.standardError.write(Data("No visible Port Monitor panel detected.\n".utf8))
    exit(1)
}
