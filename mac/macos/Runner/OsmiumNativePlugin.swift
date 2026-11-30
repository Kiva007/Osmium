import AVFoundation
import ApplicationServices
import Cocoa
import CFNetwork
import CoreGraphics
import CoreHID
import FlutterMacOS
import GameController
import ImageIO
import IOKit.pwr_mgt
import ServiceManagement
import SystemConfiguration
import UniformTypeIdentifiers
import UserNotifications

@available(macOS 15.0, *)
private final class HostGamepadDelegate: HIDVirtualDeviceDelegate {
  func hidVirtualDevice(_ device: HIDVirtualDevice, receivedSetReportRequestOfType type: HIDReportType,
      id: HIDReportID?, data: Data) async throws {}

  func hidVirtualDevice(_ device: HIDVirtualDevice, receivedGetReportRequestOfType type: HIDReportType,
      id: HIDReportID?, maxSize: Int) async throws -> Data { Data() }
}

@available(macOS 15.0, *)
@MainActor private final class HostGamepads {
  private static let descriptor = Data([
    0x05, 0x01, 0x09, 0x05, 0xa1, 0x01, 0x05, 0x09, 0x19, 0x01, 0x29, 0x0b,
    0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x0b, 0x81, 0x02, 0x95, 0x05,
    0x81, 0x03, 0x05, 0x01, 0x09, 0x39, 0x15, 0x00, 0x25, 0x07, 0x75, 0x04,
    0x95, 0x01, 0x81, 0x42, 0x81, 0x03, 0x09, 0x30, 0x09, 0x31, 0x09, 0x33,
    0x09, 0x34, 0x16, 0x00, 0x80, 0x26, 0xff, 0x7f, 0x75, 0x10, 0x95, 0x04,
    0x81, 0x02, 0x09, 0x32, 0x09, 0x35, 0x15, 0x00, 0x26, 0xff, 0x00, 0x75,
    0x08, 0x95, 0x02, 0x81, 0x02, 0xc0,
  ])
  private let delegate = HostGamepadDelegate()
  private var devices: [UInt8: HIDVirtualDevice] = [:]
  private var pending: [UInt8: Data] = [:]
  private var tasks: [UInt8: Task<Void, Never>] = [:]

  func update(_ bytes: Data) {
    guard let index = bytes.first, index < 4 else { return }
    if bytes.count == 1 {
      tasks.removeValue(forKey: index)?.cancel()
      pending[index] = nil
      devices[index] = nil
      return
    }
    guard bytes.count == 14 else { return }
    pending[index] = Data(bytes.dropFirst())
    guard tasks[index] == nil else { return }
    tasks[index] = Task { [weak self] in
      guard let self, !Task.isCancelled else { return }
      if devices[index] == nil {
        let properties = HIDVirtualDevice.Properties(descriptor: Self.descriptor, vendorID: 0,
          productID: UInt32(index) + 1, product: "Osmium Gamepad")
        if let device = HIDVirtualDevice(properties: properties) {
          await device.activate(delegate: delegate)
          if Task.isCancelled { return }
          devices[index] = device
        }
      }
      while let report = pending.removeValue(forKey: index), let device = devices[index] {
        try? await device.dispatchInputReport(data: report, timestamp: SuspendingClock.now)
        if Task.isCancelled { return }
      }
      tasks[index] = nil
    }
  }

  func reset() {
    for task in tasks.values { task.cancel() }
    tasks.removeAll()
    pending.removeAll()
    devices.removeAll()
  }
}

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
  private var systemKeyTap: CFMachPort?
  private var systemKeySource: CFRunLoopSource?
  private var interceptedKeys: [Int64: Int] = [:]
  private var sleepAssertion: IOPMAssertionID = 0
  private var gamepadTimer: Timer?
  private var hostGamepads: AnyObject?
  private var remoteClipboardRevision: Int?
  private var pads: [GCController] = []
  private var lastStates: [Int: [String: Int]] = [:]
  private var swapFaceButtons = false
  private var backgroundGamepad = false
  private var hostAttention = 0
  private var hostNotification: UUID?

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
    NotificationCenter.default.addObserver(self, selector: #selector(clearHostAttention),
      name: NSApplication.didBecomeActiveNotification, object: NSApp)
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
    case "setSystemKeyCapture": result(setSystemKeyCapture(enabled))
    case "isAccessibilityTrusted":
      if args["prompt"] as? Bool == true {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        result(AXIsProcessTrustedWithOptions(options as CFDictionary))
      } else { result(AXIsProcessTrusted()) }
    case "isFullScreen": result(NSApp.keyWindow?.styleMask.contains(.fullScreen) ?? false)
    case "setFullScreen":
      if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.styleMask.contains(.fullScreen) != enabled {
        window.toggleFullScreen(nil)
      }
      result(nil)
    case "setPreventSleep": setPreventSleep(enabled); result(nil)
    case "getComputerName": result(Host.current().localizedName ?? ProcessInfo.processInfo.hostName)
    case "showMainWindow":
      (NSApp.delegate as? AppDelegate)?.showWindow()
      result(nil)
    case "hostSessionStarted":
      (NSApp.delegate as? AppDelegate)?.setHostWindowLocked(args["lockWindow"] as? Bool == true)
      if args["dockAttention"] as? Bool == true && !NSApp.isActive {
        hostAttention = NSApp.requestUserAttention(.criticalRequest)
      }
      if args["notify"] as? Bool == true {
        postHostNotification(args["controllerName"] as? String ?? "")
      }
      result(nil)
    case "hostSessionEnded":
      clearHostAttention()
      hostNotification = nil
      (NSApp.delegate as? AppDelegate)?.setHostWindowLocked(false)
      result(nil)
    case "choosePrivacyWallpaper":
      let panel = NSOpenPanel()
      panel.allowedContentTypes = [.jpeg, .png, .bmp]
      panel.canChooseDirectories = false
      panel.begin { response in
        guard response == .OK, let url = panel.url else { result(nil); return }
        DispatchQueue.global(qos: .userInitiated).async {
          let imported = Self.importPrivacyWallpaper(url)
          DispatchQueue.main.async { result(imported) }
        }
      }
    case "privacyWallpaperPath":
      let url = Self.privacyWallpaperURL()
      result(url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0.path : nil })
    case "desktopWallpaperPath":
      result(NSScreen.main.flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }?.path)
    case "systemProxyForUrl":
      guard let raw = args["url"] as? String, let url = URL(string: raw),
            let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
            let choices = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]]
      else { result(nil); return }
      for choice in choices {
        let type = choice[kCFProxyTypeKey as String] as? String
        if type == kCFProxyTypeNone as String { break }
        guard type == kCFProxyTypeHTTP as String || type == kCFProxyTypeHTTPS as String,
              let host = choice[kCFProxyHostNameKey as String] as? String,
              let port = choice[kCFProxyPortNumberKey as String] as? Int,
              !host.isEmpty, (1...65535).contains(port) else { continue }
        result("PROXY \(host):\(port)")
        return
      }
      result(nil)
    case "hostGamepadReports":
      if #available(macOS 15.0, *), let reports = args["reports"] as? [FlutterStandardTypedData] {
        Task { @MainActor in
          let gamepads = self.hostGamepads as? HostGamepads ?? HostGamepads()
          self.hostGamepads = gamepads
          if reports.isEmpty { gamepads.reset() }
          for report in reports { gamepads.update(report.data) }
          result(nil)
        }
      } else { result(nil) }
    case "supportsHostAudio":
      if #available(macOS 13.0, *) { result(true) } else { result(false) }
    case "readSessionClipboard":
      let board = NSPasteboard.general
      let revision = board.changeCount
      var snapshot: [String: Any] = ["revision": revision]
      let manual = args["manual"] as? Bool == true
      guard manual || ((args["previousRevision"] as? Int).map {
        $0 != revision && remoteClipboardRevision != revision
      } ?? false) else { result(snapshot); return }
      if args["includeFiles"] as? Bool == true,
         let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
         !urls.isEmpty {
        snapshot["paths"] = urls.map(\.path)
      } else if args["includeTextAndImage"] as? Bool == true {
        if let text = board.string(forType: .string), !text.isEmpty {
          if text.utf8.count <= 16 * 1024 * 1024 { snapshot["text"] = text }
        } else if let image = NSImage(pasteboard: board),
                  let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let bmp = bitmap.representation(using: .bmp, properties: [:]), bmp.count <= 64 * 1024 * 1024 {
          snapshot["bmp"] = FlutterStandardTypedData(bytes: bmp)
        }
      }
      result(board.changeCount == revision ? snapshot : ["revision": revision])
    case "writeSessionClipboard":
      let objects: [NSPasteboardWriting]
      switch args["value"] {
      case let text as String:
        objects = [text as NSString]
      case let bmp as FlutterStandardTypedData:
        guard bmp.data.count <= 64 * 1024 * 1024,
              let image = NSImage(data: bmp.data) else { result(false); return }
        objects = [image]
      case let paths as [String] where !paths.isEmpty:
        objects = paths.map { NSURL(fileURLWithPath: $0) }
      default:
        result(false)
        return
      }
      let board = NSPasteboard.general
      board.clearContents()
      let written = board.writeObjects(objects)
      remoteClipboardRevision = board.changeCount
      result(written)
    case "launchApplication":
      guard let path = args["path"] as? String, path.hasPrefix("/"),
            path.lowercased().hasSuffix(".app") else { result(nil); return }
      NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: .init()) { app, _ in
        DispatchQueue.main.async { result(app?.processIdentifier) }
      }
    case "ethernetWakeAddresses":
      guard let store = SCDynamicStoreCreate(nil, "Osmium" as CFString, nil, nil) else {
        result(nil)
        return
      }
      var macs: [String] = []
      var broadcasts: [String] = []
      for interface in SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? [] {
        guard SCNetworkInterfaceGetInterfaceType(interface) as String? == kSCNetworkInterfaceTypeEthernet as String,
              let name = SCNetworkInterfaceGetBSDName(interface) as String?,
              let mac = SCNetworkInterfaceGetHardwareAddressString(interface) as String?,
              let ipv4 = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(name)/IPv4" as CFString)
                as? [String: Any],
              let addresses = ipv4["Addresses"] as? [String], !addresses.isEmpty else { continue }
        macs.append(mac)
        for (address, mask) in zip(addresses, ipv4["SubnetMasks"] as? [String] ?? []) {
          var ip = in_addr(), subnet = in_addr()
          guard inet_pton(AF_INET, address, &ip) == 1, inet_pton(AF_INET, mask, &subnet) == 1,
                subnet.s_addr != 0, (~UInt32(bigEndian: subnet.s_addr)) > 1 else { continue }
          var broadcast = in_addr(s_addr: ip.s_addr | ~subnet.s_addr)
          var bytes = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
          if inet_ntop(AF_INET, &broadcast, &bytes, socklen_t(INET_ADDRSTRLEN)) != nil {
            broadcasts.append(String(cString: bytes))
          }
        }
      }
      result(["macs": macs, "broadcasts": broadcasts])
    case "desktopOptions":
      var options = ["menuBar": (NSApp.delegate as? AppDelegate)?.keepsMenuBarItem == true]
      if #available(macOS 13.0, *) {
        let status = SMAppService.mainApp.status
        options["login"] = status == .enabled || status == .requiresApproval
        options["loginRequiresApproval"] = status == .requiresApproval
      }
      result(options)
    case "setMenuBarEnabled":
      guard let delegate = NSApp.delegate as? AppDelegate else { result(false); return }
      delegate.setMenuBarEnabled(enabled)
      result(true)
    case "setLaunchAtLogin":
      guard #available(macOS 13.0, *) else { result(false); return }
      do {
        let service = SMAppService.mainApp
        if enabled {
          try service.register()
        } else {
          try service.unregister()
        }
        result(true)
      } catch { result(false) }
    case "openLoginItemsSettings":
      if #available(macOS 13.0, *) { SMAppService.openSystemSettingsLoginItems() }
      result(nil)
    case "requestPowerAuthorization":
      result(runSystemEvents("get name"))
    case "performPowerAction":
      switch args["action"] as? String {
      case "restart": _ = runSystemEvents("restart")
      case "shutdown": _ = runSystemEvents("shut down")
      default: break
      }
      result(nil)
    case "hostDisplays":
      let displayKey = NSDeviceDescriptionKey("NSScreenNumber")
      let primary = CGMainDisplayID()
      let displays = NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, String)? in
        guard let id = screen.deviceDescription[displayKey] as? NSNumber else { return nil }
        return (id.uint32Value, screen.localizedName)
      }.sorted { lhs, rhs in
        if lhs.0 == rhs.0 { return false }
        if lhs.0 == primary || rhs.0 == primary { return lhs.0 == primary }
        let a = CGDisplayBounds(lhs.0).origin, b = CGDisplayBounds(rhs.0).origin
        if a.x != b.x { return a.x < b.x }
        if a.y != b.y { return a.y < b.y }
        return lhs.0 < rhs.0
      }
      result(displays.map { $0.1 })
    case "hostPermissionStatus":
      result([
        "screen": CGPreflightScreenCaptureAccess(),
        "input": CGPreflightPostEventAccess(),
        "microphone": AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
      ])
    case "openHostPermissionSettings":
      let panes = [
        "screen": "Privacy_ScreenCapture",
        "input": "Privacy_Accessibility",
        "microphone": "Privacy_Microphone",
      ]
      if let key = args["permission"] as? String, let pane = panes[key],
         let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
        result(NSWorkspace.shared.open(url))
      } else { result(false) }
    case "hostPermissions":
      guard #available(macOS 12.3, *) else { result("unsupported"); return }
      let request = args["request"] as? Bool ?? false
      if !CGPreflightScreenCaptureAccess() {
        if request { _ = CGRequestScreenCaptureAccess() }
        result("screen")
      } else if !CGPreflightPostEventAccess() {
        if request { _ = CGRequestPostEventAccess() }
        result("input")
      } else { result("ready") }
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
                                      "vendor": $0.element.productCategory, "profile": gamepadProfile($0.element)] })
    case "configureGamepad":
      swapFaceButtons = args["swapFaceButtons"] as? Bool ?? false
      backgroundGamepad = args["background"] as? Bool ?? false
      GCController.shouldMonitorBackgroundEvents = backgroundGamepad
      result(nil)
    default: result(FlutterMethodNotImplemented)
    }
  }

  private static func privacyWallpaperURL() -> URL? {
    guard let identifier = Bundle.main.bundleIdentifier,
          let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return nil }
    return support.appendingPathComponent(identifier, isDirectory: true)
      .appendingPathComponent("privacy-wallpaper.jpg")
  }

  private static func importPrivacyWallpaper(_ url: URL) -> Bool {
    guard let file = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
          file.isRegularFile == true, let size = file.fileSize, size > 0, size <= 64 * 1024 * 1024,
          let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096,
          ] as CFDictionary), let target = privacyWallpaperURL() else { return false }
    let data = NSMutableData()
    guard let output = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
    else { return false }
    CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    guard CGImageDestinationFinalize(output) else { return false }
    do {
      try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
      try (data as Data).write(to: target, options: .atomic)
      return true
    } catch {
      return false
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

  private func releaseSystemKeys() {
    for usage in interceptedKeys.values {
      events.sink?(["kind": "system_key", "usage": usage, "isDown": false])
    }
    interceptedKeys.removeAll()
  }

  private func setSystemKeyCapture(_ enabled: Bool) -> Bool {
    if !enabled {
      releaseSystemKeys()
      if let source = systemKeySource { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
      if let tap = systemKeyTap { CFMachPortInvalidate(tap) }
      systemKeySource = nil
      systemKeyTap = nil
      return false
    }
    if systemKeyTap != nil { return true }
    guard AXIsProcessTrusted() else { return false }
    let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.keyUp.rawValue)
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
      options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let plugin = Unmanaged<OsmiumNativePlugin>.fromOpaque(context).takeUnretainedValue()
        return plugin.interceptSystemKey(type, event) ? nil : Unmanaged.passUnretained(event)
      }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
      let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return false }
    systemKeyTap = tap
    systemKeySource = source
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    return true
  }

  private func interceptSystemKey(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      releaseSystemKeys()
      if let tap = systemKeyTap, AXIsProcessTrusted() { CGEvent.tapEnable(tap: tap, enable: true) }
      return false
    }
    guard NSApp.isActive, NSApp.keyWindow != nil, let sink = events.sink else { return false }
    let key = event.getIntegerValueField(.keyboardEventKeycode)
    if type == .keyUp {
      guard let usage = interceptedKeys.removeValue(forKey: key) else { return false }
      sink(["kind": "system_key", "usage": usage, "isDown": false])
      return true
    }
    guard type == .keyDown else { return false }
    if interceptedKeys[key] != nil { return true }
    let usage: Int
    switch key {
    case 48 where event.flags.contains(.maskCommand): usage = 0x2B // Tab
    case 49 where event.flags.contains(.maskCommand): usage = 0x2C // Space
    case 126 where event.flags.contains(.maskControl): usage = 0x52 // Up
    case 125 where event.flags.contains(.maskControl): usage = 0x51 // Down
    case 123 where event.flags.contains(.maskControl): usage = 0x50 // Left
    case 124 where event.flags.contains(.maskControl): usage = 0x4F // Right
    default: return false
    }
    interceptedKeys[key] = usage
    sink(["kind": "system_key", "usage": usage, "isDown": true])
    return true
  }

  @objc private func clearHostAttention() {
    guard hostAttention != 0 else { return }
    NSApp.cancelUserAttentionRequest(hostAttention)
    hostAttention = 0
  }

  private func postHostNotification(_ peer: String) {
    let id = UUID()
    hostNotification = id
    let center = UNUserNotificationCenter.current()
    center.requestAuthorization(options: [.alert]) { [weak self] granted, _ in
      guard granted else { return }
      DispatchQueue.main.async {
        guard self?.hostNotification == id else { return }
        let content = UNMutableNotificationContent()
        content.title = "收到远程控制连接"
        content.body = "\(peer) 已连接到此 Mac。"
        center.add(UNNotificationRequest(identifier: id.uuidString, content: content, trigger: nil),
          withCompletionHandler: nil)
      }
    }
  }

  @objc private func lostFocus() {
    releaseSystemKeys()
    if mouseMonitor != nil {
      _ = setPointerCapture(false)
      events.sink?(["kind": "pointer_capture_lost"])
    }
  }

  private func runSystemEvents(_ command: String) -> Bool {
    var error: NSDictionary?
    let script = NSAppleScript(source: "tell application \"System Events\" to \(command)")
    return script?.executeAndReturnError(&error) != nil && error == nil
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
    let connected = Array(GCController.controllers().filter { $0.extendedGamepad != nil }.prefix(4))
    if pads != connected {
      for i in lastStates.keys { sendPadDisconnect(i) }
      lastStates.removeAll()
      pads = connected
    }
  }

  private func gamepadProfile(_ controller: GCController) -> String {
    "\(controller.productCategory):\(controller.vendorName ?? "")"
  }

  private func sendPadDisconnect(_ index: Int) {
    events.sink?(["kind": "gamepad", "controllerIndex": index, "connected": 0])
  }

  private func pollGamepads() {
    syncControllers()
    let count = NSApp.isActive || backgroundGamepad ? pads.count : 0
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
        payload["profile"] = gamepadProfile(pads[index])
        events.sink?(payload)
      }
    }
  }

  deinit {
    NotificationCenter.default.removeObserver(self)
    gamepadTimer?.invalidate()
    _ = setSystemKeyCapture(false)
    video?.close()
    _ = setPointerCapture(false)
    setPreventSleep(false)
  }
}
