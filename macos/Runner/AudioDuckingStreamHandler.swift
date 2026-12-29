import CoreAudio
import Darwin
import FlutterMacOS
import Foundation

final class AudioDuckingStreamHandler: NSObject, FlutterStreamHandler {
  // Flutter invokes the stream handler on the platform (main) thread.
  private var generation: UInt64 = 0
  private var eventSink: FlutterEventSink?
  private var stopMonitoring: (() -> Void)?

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError? {
    stop()
    guard #available(macOS 14.2, *) else {
      events(false)
      return nil
    }

    let listeningGeneration = generation
    eventSink = events
    let monitor = AudioOutputActivityMonitor { [weak self] active in
      DispatchQueue.main.async { [weak self] in
        guard let self = self, self.generation == listeningGeneration else { return }
        self.eventSink?(active)
      }
    }
    stopMonitoring = monitor.stop
    monitor.start()
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stop()
    return nil
  }

  private func stop() {
    generation &+= 1
    eventSink = nil
    stopMonitoring?()
    stopMonitoring = nil
  }

  deinit {
    stopMonitoring?()
  }
}

@available(macOS 14.2, *)
private final class AudioOutputActivityMonitor {
  private typealias ProcessListeners = (running: Bool, output: Bool)

  // Serialize HAL calls, including cleanup and setup across successive subscriptions.
  private static let queue = DispatchQueue(label: "dev.sone.sone.audio-ducking")
  private static let systemObject = AudioObjectID(kAudioObjectSystemObject)
  private static let processList = kAudioHardwarePropertyProcessObjectList
  private static let running = kAudioProcessPropertyIsRunning
  private static let runningOutput = kAudioProcessPropertyIsRunningOutput

  // The C callback has stable identity for removal. Its context is an opaque token,
  // not a Swift object pointer, so even an in-flight callback after removal is safe.
  private static var nextToken: UInt = 0
  private static var subscriptions: [UInt: AudioOutputActivityMonitor] = [:]
  private static let propertyChanged: AudioObjectPropertyListenerProc = { _, count, addresses, context in
    guard let context = context else { return noErr }
    let token = UInt(bitPattern: context)
    let listChanged = UnsafeBufferPointer(start: addresses, count: Int(count)).contains {
      $0.mSelector == AudioOutputActivityMonitor.processList
    }
    AudioOutputActivityMonitor.queue.async {
      AudioOutputActivityMonitor.subscriptions[token]?.updateActivity(refreshingProcesses: listChanged)
    }
    return noErr
  }

  private let onActivity: (Bool) -> Void
  private var listenerContext: UnsafeMutableRawPointer?
  private var watched: [AudioObjectID: ProcessListeners] = [:]
  private var activityCheck: DispatchSourceTimer?
  private var lastActivity: Bool?

  init(onActivity: @escaping (Bool) -> Void) {
    self.onActivity = onActivity
  }

  func start() {
    Self.queue.async {
      Self.nextToken += 1
      let context = UnsafeMutableRawPointer(bitPattern: Self.nextToken)!
      guard Self.addListener(context, to: Self.systemObject, for: Self.processList) else {
        self.onActivity(false)
        return
      }
      self.listenerContext = context
      Self.subscriptions[Self.nextToken] = self
      self.updateActivity(refreshingProcesses: true)
    }
  }

  func stop() {
    Self.queue.async {
      self.activityCheck?.cancel()
      self.activityCheck = nil
      guard let context = self.listenerContext else { return }
      self.listenerContext = nil
      Self.subscriptions.removeValue(forKey: UInt(bitPattern: context))
      Self.removeListener(context, from: Self.systemObject, for: Self.processList)
      for (process, registrations) in self.watched {
        Self.removeProcessListeners(context, from: process, registrations: registrations)
      }
      self.watched.removeAll()
    }
  }

  private func updateActivity(refreshingProcesses: Bool = false) {
    guard let context = listenerContext else { return }
    if refreshingProcesses {
      refreshProcesses(context)
    }
    var active = watched.keys.contains { Self.isActive($0, Self.runningOutput) }
    if !active && lastActivity == true && !refreshingProcesses {
      // A new target can connect before its process-list notification reaches this queue.
      refreshProcesses(context)
      active = watched.keys.contains { Self.isActive($0, Self.runningOutput) }
    }
    setActivityCheck(needed: active || watched.keys.contains { Self.isActive($0, Self.running) })
    if active != lastActivity {
      lastActivity = active
      onActivity(active)
    }
  }

  private func setActivityCheck(needed: Bool) {
    // Some releases don't notify for IsRunningOutput. IsRunning wakes us when I/O starts;
    // only check known targets while I/O is open (e.g. output can change during microphone use).
    if needed && activityCheck == nil {
      let timer = DispatchSource.makeTimerSource(queue: Self.queue)
      timer.schedule(deadline: .now() + .milliseconds(150), repeating: .milliseconds(150),
                     leeway: .milliseconds(30))
      timer.setEventHandler { [weak self] in self?.updateActivity() }
      activityCheck = timer
      timer.resume()
    } else if !needed {
      activityCheck?.cancel()
      activityCheck = nil
    }
  }

  private func refreshProcesses(_ context: UnsafeMutableRawPointer) {
    guard let processes = Self.readProcessList() else { return }
    let removed = watched.keys.filter { !processes.contains($0) }
    for process in removed {
      if let registrations = watched.removeValue(forKey: process) {
        Self.removeProcessListeners(context, from: process, registrations: registrations)
      }
    }
    for process in processes where watched[process] == nil && Self.isDuckingSource(process) {
      let running = Self.addListener(context, to: process, for: Self.running)
      let output = Self.addListener(context, to: process, for: Self.runningOutput)
      if running || output {
        watched[process] = (running, output)
      }
    }
  }

  private static func removeProcessListeners(
    _ context: UnsafeMutableRawPointer, from process: AudioObjectID, registrations: ProcessListeners
  ) {
    if registrations.running { removeListener(context, from: process, for: running) }
    if registrations.output { removeListener(context, from: process, for: runningOutput) }
  }

  private static func isDuckingSource(_ process: AudioObjectID) -> Bool {
    var pid: pid_t = 0
    guard read(process, kAudioProcessPropertyPID, into: &pid), pid > 0, pid != getpid() else {
      return false
    }

    var bundleID: Unmanaged<CFString>?
    if read(process, kAudioProcessPropertyBundleID, into: &bundleID), let bundleID = bundleID {
      switch bundleID.takeRetainedValue() as String {
      case "ru.keepcoder.Telegram", "com.tdesktop.Telegram", "org.telegram.desktop",
           "com.apple.notificationcenterui", "com.apple.audio.systemsoundserverd",
           "systemsoundserv", "systemsoundserverd":
        return true
      case "":
        break
      default:
        return false
      }
    }

    // HAL can omit a bundle ID for this daemon. Do not match by executable name alone.
    return withUnsafeTemporaryAllocation(of: CChar.self, capacity: 4 * Int(MAXPATHLEN)) { path in
      guard let address = path.baseAddress,
            proc_pidpath(pid, address, UInt32(path.count)) > 0 else { return false }
      return strcmp(address, "/usr/sbin/systemsoundserverd") == 0
    }
  }

  private static func isActive(_ process: AudioObjectID, _ selector: AudioObjectPropertySelector)
    -> Bool {
    var active: UInt32 = 0
    return read(process, selector, into: &active) && active != 0
  }

  private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
  }

  private static func addListener(
    _ context: UnsafeMutableRawPointer, to object: AudioObjectID, for selector: AudioObjectPropertySelector
  ) -> Bool {
    var property = address(selector)
    return AudioObjectAddPropertyListener(object, &property, propertyChanged, context) == noErr
  }

  private static func removeListener(
    _ context: UnsafeMutableRawPointer, from object: AudioObjectID, for selector: AudioObjectPropertySelector
  ) {
    var property = address(selector)
    AudioObjectRemovePropertyListener(object, &property, propertyChanged, context)
  }

  private static func read<Value>(
    _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, into value: inout Value
  ) -> Bool {
    var property = address(selector)
    var size = UInt32(MemoryLayout<Value>.size)
    return withUnsafeMutablePointer(to: &value) { pointer in
      AudioObjectGetPropertyData(object, &property, 0, nil, &size, pointer) == noErr
    } && size == MemoryLayout<Value>.size
  }

  private static func readProcessList() -> [AudioObjectID]? {
    var property = address(processList)
    var size: UInt32 = 0
    let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
    guard AudioObjectGetPropertyDataSize(systemObject, &property, 0, nil, &size) == noErr,
          size.isMultiple(of: stride) else { return nil }
    if size == 0 { return [] }

    let capacity = Int(size / stride)
    var success = false
    let objects = [AudioObjectID](unsafeUninitializedCapacity: capacity) { buffer, count in
      success = AudioObjectGetPropertyData(systemObject, &property, 0, nil, &size,
                                           buffer.baseAddress!) == noErr
        && size.isMultiple(of: stride) && size / stride <= capacity
      count = success ? Int(size / stride) : 0
    }
    return success ? objects : nil
  }
}
