import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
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
