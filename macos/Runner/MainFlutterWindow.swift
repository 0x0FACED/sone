import Cocoa
import Darwin
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    // On failed exec, Dart can write to a closed exit pipe. Let it handle
    // EPIPE instead of terminating Sone (dart-lang/sdk#62679).
    signal(SIGPIPE, SIG_IGN)

    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let shareChannel = FlutterMethodChannel(
      name: "dev.sone.sone/desktop_share",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    shareChannel.setMethodCallHandler { call, result in
      guard call.method == "copyFileToClipboard",
            let path = call.arguments as? String,
            FileManager.default.isReadableFile(atPath: path) else {
        result(false)
        return
      }
      let pasteboard = NSPasteboard.general
      pasteboard.clearContents()
      result(pasteboard.writeObjects([URL(fileURLWithPath: path) as NSURL]))
    }

    super.awakeFromNib()
  }
}
