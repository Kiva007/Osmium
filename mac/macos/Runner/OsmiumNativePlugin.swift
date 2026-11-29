import AVFoundation
import Cocoa
import FlutterMacOS
import GameController
import ImageIO
import IOKit.pwr_mgt
import UniformTypeIdentifiers

private final class VideoTexture: NSObject, FlutterTexture {
  private typealias Create = @convention(c) (UnsafeMutableRawPointer, @convention(c) (UnsafeMutableRawPointer?) -> Void) -> Int64
  private typealias Destroy = @convention(c) (Int64) -> Void
  private typealias Copy = @convention(c) (Int64) -> UnsafeMutableRawPointer?

  private let registry: FlutterTextureRegistry
  private let engine: UnsafeMutableRawPointer
  private let destroy: Destroy
  private let copy: Copy
  private let frameLock = NSLock()
  private var framePending = false
  private(set) var textureId: Int64 = 0
  private(set) var surfaceId: Int64 = 0

  init?(registry: FlutterTextureRegistry) {
    guard let url = Bundle.main.privateFrameworksURL?.appendingPathComponent("libosmium_mac_engine.dylib"),
          let engine = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else { return nil }
    guard let make = dlsym(engine, "OsmiumMac_CreateFrameSink"),
          let drop = dlsym(engine, "OsmiumMac_DestroyFrameSink"),
          let read = dlsym(engine, "OsmiumMac_CopyPixelBuffer") else {
      dlclose(engine)
      return nil
    }
    self.registry = registry
    self.engine = engine
    destroy = unsafeBitCast(drop, to: Destroy.self)
    copy = unsafeBitCast(read, to: Copy.self)
    super.init()
    surfaceId = unsafeBitCast(make, to: Create.self)(Unmanaged.passUnretained(self).toOpaque()) { ctx in
      if let ctx { Unmanaged<VideoTexture>.fromOpaque(ctx).takeUnretainedValue().frameReady() }
    }
    textureId = registry.register(self)
    if textureId == 0 { close(); return nil }
  }

  private func frameReady() {
    frameLock.lock()
    if framePending { frameLock.unlock(); return }
    framePending = true
    frameLock.unlock()
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.frameLock.lock()
      self.framePending = false
      self.frameLock.unlock()
      if self.textureId != 0 { self.registry.textureFrameAvailable(self.textureId) }
    }
  }

  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
    // The registry may make one last raster-thread call during unregister.
    // The native mailbox lookup is synchronized and returns nil once removed.
    guard let pixelBuffer = copy(surfaceId) else { return nil }
    return Unmanaged<CVPixelBuffer>.fromOpaque(pixelBuffer)
  }

  func close() {
    if textureId != 0 { registry.unregisterTexture(textureId); textureId = 0 }
    destroy(surfaceId)
  }

  deinit { dlclose(engine) }
}

private final class InputEvents: NSObject, FlutterStreamHandler {
  var sink: FlutterEventSink?
  var onChange: (() -> Void)?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    onChange?()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    onChange?()
    return nil
  }
}

final class OsmiumNativePlugin: NSObject, FlutterPlugin {
  private let registry: FlutterTextureRegistry
  private let events = InputEvents()
  private var video: VideoTexture?
  private var mouseMonitor: Any?
  private var sleepAssertion: IOPMAssertionID = 0
  private var gamepadTimer: Timer?
  private var pads: [GCController] = []
  private var lastStates: [Int: [String: Int]] = [:]
  private var multiController = false
  private var swapFaceButtons = false
  private var backgroundGamepad = false

  static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = OsmiumNativePlugin(registry: registrar.textures)
    registrar.addMethodCallDelegate(plugin, channel: FlutterMethodChannel(
      name: "com.osmium.mac/native", binaryMessenger: registrar.messenger))
    FlutterEventChannel(name: "com.osmium.mac/input_events", binaryMessenger: registrar.messenger)
      .setStreamHandler(plugin.events)
  }

  private init(registry: FlutterTextureRegistry) {
    self.registry = registry
    super.init()
    events.onChange = { [weak self] in self?.updateGamepadTimer() }
    NotificationCenter.default.addObserver(self, selector: #selector(lostFocus),
      name: NSWindow.didResignKeyNotification, object: nil)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let enabled = args["enabled"] as? Bool ?? false
    switch call.method {
    case "createSurface":
      video?.close()
      video = VideoTexture(registry: registry)
      result(video.map { ["textureId": $0.textureId, "surfaceHandleId": $0.surfaceId] })
    case "rebindSurface": result(video?.surfaceId ?? 0)
    case "destroySurface":
      video?.close()
      video = nil
      result(nil)
    case "setPointerCapture": result(setPointerCapture(enabled))
    case "isFullScreen": result(NSApp.keyWindow?.styleMask.contains(.fullScreen) ?? false)
    case "setFullScreen":
      if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.styleMask.contains(.fullScreen) != enabled {
        window.toggleFullScreen(nil)
      }
      result(nil)
    case "setPreventSleep": setPreventSleep(enabled); result(nil)
    case "requestMicrophonePermission":
      AVCaptureDevice.requestAccess(for: .audio) { granted in DispatchQueue.main.async { result(granted) } }
    case "getAppVersion": result(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString"))
    case "openExternalUrl":
      guard let text = args["url"] as? String, let url = URL(string: text),
            url.scheme == "https", url.host != nil, url.user == nil else { result(false); return }
      result(NSWorkspace.shared.open(url))
    case "revealInFinder":
      if let path = args["path"] as? String { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
      result(nil)
    case "compressAvatar":
      guard let data = (args["bytes"] as? FlutterStandardTypedData)?.data else { result(nil); return }
      DispatchQueue.global(qos: .userInitiated).async {
        let avatar = Self.compressAvatar(data)
        DispatchQueue.main.async { result(avatar) }
      }
    case "listGamepads":
      syncControllers()
      result(pads.enumerated().map { ["index": $0.offset, "name": $0.element.vendorName ?? $0.element.productCategory,
                                      "vendor": $0.element.productCategory] })
    case "configureGamepad":
      swapFaceButtons = args["swapFaceButtons"] as? Bool ?? false
      multiController = args["multiController"] as? Bool ?? false
      backgroundGamepad = args["background"] as? Bool ?? false
      GCController.shouldMonitorBackgroundEvents = backgroundGamepad
      result(nil)
    default: result(FlutterMethodNotImplemented)
    }
  }

  private static func compressAvatar(_ data: Data) -> String? {
    guard data.count <= 20 * 1024 * 1024,
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 512,
          ] as CFDictionary),
          let context = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
    let size = CGFloat(128)
    let scale = size / CGFloat(min(image.width, image.height))
    let width = CGFloat(image.width) * scale
    let height = CGFloat(image.height) * scale
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: (size - width) / 2, y: (size - height) / 2, width: width, height: height))
    guard let square = context.makeImage() else { return nil }
    let out = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(dest, square, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
    guard CGImageDestinationFinalize(dest), out.length <= 48 * 1024 else { return nil }
    return "data:image/jpeg;base64," + out.base64EncodedString()
  }

  private func setPointerCapture(_ enabled: Bool) -> Bool {
    if !enabled {
      guard let monitor = mouseMonitor else { return false }
      NSEvent.removeMonitor(monitor)
      mouseMonitor = nil
      CGAssociateMouseAndMouseCursorPosition(1)
      NSCursor.unhide()
      return false
    }
    if mouseMonitor != nil { return true }
    guard NSApp.keyWindow != nil, CGAssociateMouseAndMouseCursorPosition(0) == .success else { return false }
    NSCursor.hide()
    mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [
      .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .keyDown
    ]) { [weak self] event in
      guard let self else { return event }
      if event.type == .keyDown {
        if event.keyCode == 53 { self.lostFocus(); return nil }  // Escape
        return event
      }
      self.events.sink?(["kind": "pointer_delta", "dx": event.deltaX, "dy": event.deltaY])
      return event  // Flutter still receives mouse buttons and wheel separately.
    }
    if mouseMonitor == nil {
      CGAssociateMouseAndMouseCursorPosition(1)
      NSCursor.unhide()
    }
    return mouseMonitor != nil
  }

  @objc private func lostFocus() {
    if mouseMonitor != nil {
      _ = setPointerCapture(false)
      events.sink?(["kind": "pointer_capture_lost"])
    }
  }

  private func setPreventSleep(_ enabled: Bool) {
    if enabled && sleepAssertion == 0 {
      IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Osmium remote session" as CFString, &sleepAssertion)
    } else if !enabled && sleepAssertion != 0 {
      IOPMAssertionRelease(sleepAssertion)
      sleepAssertion = 0
    }
  }

  private func updateGamepadTimer() {
    gamepadTimer?.invalidate()
    gamepadTimer = nil
    lastStates.removeAll()
    if events.sink != nil {
      let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.pollGamepads() }
      RunLoop.main.add(timer, forMode: .common)
      gamepadTimer = timer
    }
  }

  private func syncControllers() {
    let connected = GCController.controllers().filter { $0.extendedGamepad != nil }
    if pads != connected {
      for i in lastStates.keys { sendPadDisconnect(i) }
      lastStates.removeAll()
      pads = connected
    }
  }

  private func sendPadDisconnect(_ index: Int) {
    events.sink?(["kind": "gamepad", "controllerIndex": index, "connected": 0])
  }

  private func pollGamepads() {
    syncControllers()
    let count = NSApp.isActive || backgroundGamepad ? min(pads.count, multiController ? 4 : 1) : 0
    for i in Array(lastStates.keys) where i >= count {
      lastStates.removeValue(forKey: i)
      sendPadDisconnect(i)
    }
    for index in 0..<count {
      guard let p = pads[index].extendedGamepad else { continue }
      let buttons: [(GCControllerButtonInput?, Int)] = [
        (p.dpad.up, 1), (p.dpad.down, 2), (p.dpad.left, 4), (p.dpad.right, 8),
        (p.buttonMenu, 0x10), (p.buttonOptions, 0x20), (p.leftThumbstickButton, 0x40),
        (p.rightThumbstickButton, 0x80), (p.leftShoulder, 0x100), (p.rightShoulder, 0x200),
        (p.buttonHome, 0x400), (p.buttonA, swapFaceButtons ? 0x2000 : 0x1000),
        (p.buttonB, swapFaceButtons ? 0x1000 : 0x2000), (p.buttonX, swapFaceButtons ? 0x8000 : 0x4000),
        (p.buttonY, swapFaceButtons ? 0x4000 : 0x8000),
      ]
      let mask = buttons.reduce(0) { $0 | ($1.0?.isPressed == true ? $1.1 : 0) }
      let state = ["controllerIndex": index, "connected": 1, "buttonsMask": mask,
                   "leftTrigger": Int(p.leftTrigger.value * 255), "rightTrigger": Int(p.rightTrigger.value * 255),
                   "leftThumbX": Int(p.leftThumbstick.xAxis.value * 32767),
                   "leftThumbY": Int(p.leftThumbstick.yAxis.value * 32767),
                   "rightThumbX": Int(p.rightThumbstick.xAxis.value * 32767),
                   "rightThumbY": Int(p.rightThumbstick.yAxis.value * 32767)]
      if lastStates[index] != state {
        lastStates[index] = state
        var payload: [String: Any] = state
        payload["kind"] = "gamepad"
        events.sink?(payload)
      }
    }
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    gamepadTimer?.invalidate()
    video?.close()
    _ = setPointerCapture(false)
    setPreventSleep(false)
  }
}
