import Flutter
import Foundation
import UIKit

/// Follows the app-level `UIApplication` lifecycle for the OpenTelemetry
/// `device.app.lifecycle` event with `ios.app.state`.
///
/// It records the state the app is in when the tracker starts, then each
/// notification whose state differs from the last one recorded in this
/// process, with the time it was observed. Scene notifications describe one
/// window and are not used. Nothing is recorded in an app extension.
///
/// Each record is delivered once per process. Dart starts listening after
/// launch, so a record made while nobody listens waits for the next listener.
/// A later listener, such as a new engine, does not get the records already
/// delivered.
final class AppLifecycleTracker {
  /// An `ios.app.state` value.
  enum State: String, CaseIterable {
    case active
    case inactive
    case foreground
    case background
    case terminate
  }

  static let stateKey = "state"
  static let timestampKey = "timestampMillis"
  /// True on the first record of the process, the starting state.
  static let startingStateKey = "isStartingState"

  /// Bounds the records kept for a listener that has not attached yet.
  static let maxRecords = 64

  /// The process tracker, started by `FaroPlugin.register(with:)`.
  static let shared = AppLifecycleTracker()

  typealias Record = [String: Any]
  typealias Listener = (Record) -> Void

  private let notificationCenter: NotificationCenter
  private let isAppExtension: () -> Bool
  private let readState: () -> State?
  private let now: () -> Date
  private let lock = NSLock()
  private var observers: [NSObjectProtocol] = []
  private var pending: [Record] = []
  private var listeners: [UUID: Listener] = [:]
  private var lastState: State?
  private var lastTimestampMillis: Int64?
  private var isStarted = false

  init(
    notificationCenter: NotificationCenter = .default,
    isAppExtension: @escaping () -> Bool = { Bundle.main.bundleURL.pathExtension == "appex" },
    readState: @escaping () -> State? = { AppLifecycleTracker.readApplicationState() },
    now: @escaping () -> Date = Date.init
  ) {
    self.notificationCenter = notificationCenter
    self.isAppExtension = isAppExtension
    self.readState = readState
    self.now = now
  }

  /// The five notifications OpenTelemetry associates with `ios.app.state`.
  static let notifications: [(Notification.Name, State)] = [
    (UIApplication.didBecomeActiveNotification, .active),
    (UIApplication.willResignActiveNotification, .inactive),
    (UIApplication.willEnterForegroundNotification, .foreground),
    (UIApplication.didEnterBackgroundNotification, .background),
    (UIApplication.willTerminateNotification, .terminate),
  ]

  /// Observes the notifications and records the starting state, once per
  /// process. Call it on the main thread, where UIKit posts the notifications,
  /// so no change falls between adding the observers and reading the state.
  func start() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.start() }
      return
    }
    let shouldStart: Bool = locked {
      guard !isStarted else { return false }
      isStarted = true
      return true
    }
    guard shouldStart, !isAppExtension() else { return }

    var added = Self.notifications.map { name, state in
      notificationCenter.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
        self?.record(state)
      }
    }
    // An engine can start before `UIApplication.shared` exists. The starting
    // state is then read once the app has finished launching.
    added.append(
      notificationCenter.addObserver(
        forName: UIApplication.didFinishLaunchingNotification,
        object: nil,
        queue: nil
      ) { [weak self] _ in
        guard let self, let state = self.readState() else { return }
        self.recordStartingState(state)
      }
    )
    locked { observers = added }
    if let initial = readState() {
      recordStartingState(initial)
    }
  }

  /// Adds `listener` and returns the records nobody has received yet, oldest
  /// first. The caller sends them before any change delivered to the listener.
  func addListener(_ listener: @escaping Listener) -> (UUID, [Record]) {
    locked {
      let id = UUID()
      listeners[id] = listener
      defer { pending = [] }
      return (id, pending)
    }
  }

  func removeListener(_ id: UUID) {
    locked { _ = listeners.removeValue(forKey: id) }
  }

  /// Records the starting state, unless a state was already recorded.
  func recordStartingState(_ state: State) {
    let entry: Record? = locked {
      guard lastState == nil else { return nil }
      return append(state)
    }
    if let entry { notify(entry) }
  }

  /// Records `state` unless it repeats the last state recorded in this process.
  func record(_ state: State) {
    let entry: Record? = locked {
      guard state != lastState else { return nil }
      return append(state)
    }
    if let entry { notify(entry) }
  }

  /// Runs `body` with `lock` held. `NSLock.withLock` needs iOS 16.
  private func locked<T>(_ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
  }

  /// Call with `lock` held. Returns the record to send now, or nil when it
  /// waits for a listener.
  private func append(_ state: State) -> Record? {
    let entry: Record = [
      Self.stateKey: state.rawValue,
      Self.timestampKey: nextTimestampMillis(),
      Self.startingStateKey: lastState == nil,
    ]
    lastState = state
    guard !listeners.isEmpty else {
      pending.append(entry)
      if pending.count > Self.maxRecords {
        pending.removeFirst(pending.count - Self.maxRecords)
      }
      return nil
    }
    return entry
  }

  /// Now in milliseconds, or 1 ms after the previous record if that is later,
  /// so changes in the same millisecond, as when the device locks, keep their
  /// order. Call with `lock` held.
  private func nextTimestampMillis() -> Int64 {
    var timestamp = Int64((now().timeIntervalSince1970 * 1000).rounded())
    if let last = lastTimestampMillis, timestamp <= last {
      timestamp = last + 1
    }
    lastTimestampMillis = timestamp
    return timestamp
  }

  private func notify(_ entry: Record) {
    let current = locked { Array(listeners.values) }
    current.forEach { $0(entry) }
  }

  /// The current state from `applicationState`, or nil before the app exists.
  /// `UIApplication.shared` is unavailable in extensions, so it is looked up
  /// dynamically.
  static func readApplicationState() -> State? {
    guard
      let application = UIApplication.value(
        forKeyPath: #keyPath(UIApplication.shared)
      ) as? UIApplication
    else {
      return nil
    }
    switch application.applicationState {
    case .active: return .active
    case .inactive: return .inactive
    case .background: return .background
    @unknown default: return nil
    }
  }
}

/// Streams the lifecycle records to Dart: those recorded so far, then each
/// change. Events are sent on the main thread.
final class AppLifecycleStreamHandler: NSObject, FlutterStreamHandler {
  private let tracker: AppLifecycleTracker
  private var listenerId: UUID?

  init(tracker: AppLifecycleTracker = .shared) {
    self.tracker = tracker
  }

  func onListen(
    withArguments arguments: Any?,
    eventSink events: @escaping FlutterEventSink
  ) -> FlutterError? {
    stop()
    // Set before any change reaches `send`: a change from another thread is
    // queued behind this call on the main thread.
    var subscriptionId: UUID?
    let (id, records) = tracker.addListener { [weak self] record in
      let send = {
        // Drop a change queued for a cancelled listener, even after a new
        // listener has taken its place.
        guard let self, let subscriptionId, self.listenerId == subscriptionId else { return }
        events(record)
      }
      if Thread.isMainThread { send() } else { DispatchQueue.main.async(execute: send) }
    }
    subscriptionId = id
    listenerId = id
    records.forEach { events($0) }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stop()
    return nil
  }

  private func stop() {
    if let listenerId { tracker.removeListener(listenerId) }
    listenerId = nil
  }

  deinit {
    stop()
  }
}
