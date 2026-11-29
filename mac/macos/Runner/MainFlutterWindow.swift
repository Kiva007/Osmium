import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    OsmiumNativePlugin.register(with: flutterViewController.registrar(forPlugin: "OsmiumNativePlugin"))
    contentMinSize = NSSize(width: 760, height: 520)
    acceptsMouseMovedEvents = true

    super.awakeFromNib()
  }
}
