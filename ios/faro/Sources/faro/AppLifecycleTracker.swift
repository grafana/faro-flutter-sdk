import Flutter
import Foundation
import UIKit

/// Follows the app-level `UIApplication` lifecycle for the OpenTelemetry
/// `device.app.lifecycle` event with `ios.app.state`.
///
/// It records the state the app is in when the tracker starts, `active` or
/// `background`, then each notification whose state differs from the last one
/// recorded in this process, with the time it was observed. `inactive` gives
/// no starting state, and the first change is the first record. So at a
/// foreground launch an app without scenes, which is `inactive`, records
/// `active` first, and a scene-based app records `background`, then
/// `foreground` and `active`.
/// Scene notifications describe one window and are not used. Nothing is
/// recorded in an app extension.
///
/// Each record is delivered once per process. Dart starts listening after
/// launch, so a record made while nobody listens waits for the next listener.
/// A later listener, such as a new engine, does not get the records already
/// delivered.
///
/// Every listener gets each change, because each engine has its own session
/// and batch. One of them is told to send the event: the one whose view
/// appeared last, preferring a view that is still there, or the first one when
/// none has had a view.
///
/// A `background` holds a background task, so iOS doesn't suspend the app
/// before Dart has sent its batches. The task is begun as soon as the state is
/// recorded, in the notification or, for the starting state, when the tracker
/// starts, because a task begun later may be too late. It ends when every
/// listener the record went to has reported the batches sent, when a later
/// `background` is given a task in its place, or when iOS runs out of time. If
/// iOS gives a later `background` no task, the one held covers it instead.
///
/// A `background` recorded while no listener is attached, such as the starting
/// state of a launch into the background or a change after every engine has
/// stopped listening, holds a task too, for the next listener, which gets it.
/// That task ends after `listenerGrace` if no listener has received the record
/// by then. If it ends that way, or runs out, in the background before a
/// listener received it, and `foreground` or `active` has been recorded, later
/// records that nobody receives hold none until a listener attaches, so an app
/// where Dart doesn't listen doesn't keep running each time it goes to the
/// background. A grace period that ends in the foreground, as after a
/// scene-based launch, or before either was recorded, as in a launch into the
/// background whose engine doesn't start Faro, only ends the task.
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
  /// True on the first record of the process: the starting state, or the
  /// first change when there was none.
  static let startingStateKey = "isStartingState"
  /// False when another listener sends the event for the record.
  static let sendsEventKey = "sendsEvent"

  /// Bounds the records kept for a listener that has not attached yet.
  static let maxRecords = 64

  /// How long a task held for a record nobody has received waits for a
  /// listener. A background cold start usually has Dart listening within a few
  /// seconds; if nothing listens by then, Dart likely won't, as in a push
  /// handler's engine that doesn't start Faro, and the app shouldn't keep
  /// running for the rest of the ~30 s iOS allows.
  static let listenerGrace: TimeInterval = 10

  /// The process tracker, started by `FaroPlugin.register(with:)`.
  static let shared = AppLifecycleTracker()

  typealias Record = [String: Any]
  typealias Listener = (Record) -> Void

  /// Begins and ends `UIApplication` background tasks.
  struct BackgroundTasks {
    /// Begins a task, or returns `.invalid` when the app can't give one.
    let begin: (_ expirationHandler: @escaping () -> Void) -> UIBackgroundTaskIdentifier
    let end: (UIBackgroundTaskIdentifier) -> Void

    /// The shared application's tasks. There are none in an app extension or
    /// before the app exists.
    static let application = BackgroundTasks(
      begin: { expirationHandler in
        AppLifecycleTracker.sharedApplication()?.beginBackgroundTask(
          withName: "faro.background-flush",
          expirationHandler: expirationHandler
        ) ?? .invalid
      },
      end: { AppLifecycleTracker.sharedApplication()?.endBackgroundTask($0) }
    )
  }

  private let notificationCenter: NotificationCenter
  private let isAppExtension: () -> Bool
  private let readState: () -> State?
  private let now: () -> Date
  private let backgroundTasks: BackgroundTasks
  private let scheduleAfter: (TimeInterval, @escaping () -> Void) -> Void
  private let lock = NSLock()
  private var observers: [NSObjectProtocol] = []
  private var pending: [Record] = []
  /// Oldest first.
  private var listeners: [Attached] = []
  private var lastViewOrder = 0
  private var lastState: State?
  private var lastTimestampMillis: Int64?
  private var isStarted = false
  /// Whether a task held for a record nobody had received ended in the
  /// background, by running out or after `listenerGrace`, before a listener
  /// received the record and after `foreground` or `active` was recorded. A
  /// listener attaching clears it.
  private var waitedForListenerInVain = false
  /// Whether the app has been `foreground` or `active` in this process.
  /// Until then, as in a launch into the background, Dart may not start
  /// before the user opens the app, so a wait for it isn't in vain yet.
  private var hasBeenInForeground = false
  /// The task held for a `background` record.
  private struct HeldTask {
    let id: UIBackgroundTaskIdentifier
    let timestampMillis: Int64
    /// The listeners the record went to, or will go to, that haven't
    /// reported yet.
    var reportsLeft: Int
    /// True when the record was waiting for a listener.
    let waitsForListener: Bool
  }

  /// A listener and what is known about its engine.
  private struct Attached {
    let id: UUID
    let listener: Listener
    var view: EngineView
  }

  /// What is known about an engine's view.
  struct EngineView {
    /// When it last appeared, as a number that grows with each one in the
    /// process, or 0 for a headless engine.
    var order = 0
    /// Whether it is still there, on screen or not.
    var isOpen = false

    /// Whether this view's engine sends the event rather than the one of
    /// `other`.
    func isPreferred(to other: EngineView) -> Bool {
      isOpen == other.isOpen ? order > other.order : isOpen
    }
  }

  /// A record just made, with whom it goes to.
  private struct Recorded {
    let state: State
    let entry: Record
    let timestampMillis: Int64
    /// The listeners it goes to now. Zero when it waits for the next one.
    let listenerCount: Int
    /// The reports a background task waits for, or zero to hold none.
    let reports: Int
  }

  private var heldTask: HeldTask?

  init(
    notificationCenter: NotificationCenter = .default,
    isAppExtension: @escaping () -> Bool = { Bundle.main.bundleURL.pathExtension == "appex" },
    readState: @escaping () -> State? = { AppLifecycleTracker.readApplicationState() },
    now: @escaping () -> Date = Date.init,
    backgroundTasks: BackgroundTasks = .application,
    scheduleAfter: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
      DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
  ) {
    self.notificationCenter = notificationCenter
    self.isAppExtension = isAppExtension
    self.readState = readState
    self.now = now
    self.backgroundTasks = backgroundTasks
    self.scheduleAfter = scheduleAfter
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
  /// `view` is what `viewAppeared(for:)` or `viewClosed(_:for:)` last gave the
  /// listener's engine, if it has had one.
  func addListener(
    view: EngineView = EngineView(),
    _ listener: @escaping Listener
  ) -> (UUID, [Record]) {
    locked {
      let id = UUID()
      listeners.append(Attached(id: id, listener: listener, view: view))
      waitedForListenerInVain = false
      defer { pending = [] }
      return (id, pending)
    }
  }

  func removeListener(_ id: UUID) {
    locked { listeners.removeAll { $0.id == id } }
  }

  /// Records that a view appeared in the engine of the listener `id`, or in
  /// one that doesn't listen yet, and returns it.
  func viewAppeared(for id: UUID?) -> EngineView {
    locked {
      lastViewOrder += 1
      let view = EngineView(order: lastViewOrder, isOpen: true)
      setView(view, for: id)
      return view
    }
  }

  /// Records that `view`, in the engine of the listener `id`, is gone, and
  /// returns it closed.
  func viewClosed(_ view: EngineView, for id: UUID?) -> EngineView {
    locked {
      let closed = EngineView(order: view.order, isOpen: false)
      setView(closed, for: id)
      return closed
    }
  }

  /// Call with `lock` held.
  private func setView(_ view: EngineView, for id: UUID?) {
    if let index = listeners.firstIndex(where: { $0.id == id }) {
      listeners[index].view = view
    }
  }

  /// Records the starting state, unless a state was already recorded.
  func recordStartingState(_ state: State) {
    let recorded: Recorded? = locked {
      guard lastState == nil else { return nil }
      return append(state)
    }
    if let recorded { deliver(recorded) }
  }

  /// Records `state` unless it repeats the last state recorded in this process.
  func record(_ state: State) {
    let recorded: Recorded? = locked {
      guard state != lastState else { return nil }
      return append(state)
    }
    if let recorded { deliver(recorded) }
  }

  /// Holds a task for a `background`, then sends the record to the listeners
  /// it goes to now. The task is begun first, so a report can't arrive before
  /// it.
  private func deliver(_ recorded: Recorded) {
    if recorded.state == .background, recorded.reports > 0 {
      holdBackgroundTask(
        for: recorded.timestampMillis,
        reports: recorded.reports,
        waitsForListener: recorded.listenerCount == 0
      )
    }
    if recorded.listenerCount > 0 { notify(recorded.entry) }
  }

  /// Counts one listener's report that its batches up to the `background`
  /// record at `timestampMillis` are handed off, and ends the task once every
  /// listener the record went to has reported. A report for an earlier record
  /// does nothing.
  func backgroundFlushFinished(timestampMillis: Int64) {
    let ended: UIBackgroundTaskIdentifier? = locked {
      guard var task = heldTask, task.timestampMillis == timestampMillis else { return nil }
      task.reportsLeft -= 1
      guard task.reportsLeft <= 0 else {
        heldTask = task
        return nil
      }
      heldTask = nil
      return task.id
    }
    if let ended { backgroundTasks.end(ended) }
  }

  /// Holds a task for the `background` record at `timestampMillis` until
  /// `reports` listeners have reported. A task still held for an earlier
  /// record ends only once this one is granted. If iOS gives no new task, the
  /// held one waits for this record's reports instead: this record's flush
  /// waits for every batch sent before it, so it covers both.
  private func holdBackgroundTask(
    for timestampMillis: Int64,
    reports: Int,
    waitsForListener: Bool
  ) {
    var id = UIBackgroundTaskIdentifier.invalid
    id = backgroundTasks.begin { [weak self] in
      self?.endHeldTask { task, _ in task.id == id }
    }
    let (isHeld, replaced): (Bool, UIBackgroundTaskIdentifier?) = locked {
      let previous = heldTask?.id
      guard let taskId = id != .invalid ? id : previous else { return (false, nil) }
      heldTask = HeldTask(
        id: taskId,
        timestampMillis: timestampMillis,
        reportsLeft: reports,
        waitsForListener: waitsForListener
      )
      return (true, previous == taskId ? nil : previous)
    }
    if let replaced { backgroundTasks.end(replaced) }
    if isHeld, waitsForListener {
      scheduleAfter(Self.listenerGrace) { [weak self] in
        self?.endHeldTask { task, isReceived in
          task.timestampMillis == timestampMillis && !isReceived
        }
      }
    }
  }

  /// Ends the held task if `matches` it, given whether a listener has
  /// received its record: when iOS runs out of time for it, or when the grace
  /// period of the record it is held for is over and nobody has received it.
  /// A received record's task waits for that listener's report, as for a
  /// record delivered live. A task that waited in vain for a listener while
  /// the app was in the background, after `foreground` or `active` was
  /// recorded, means later records nobody receives hold none until a listener
  /// attaches. In the foreground, as after a scene-based launch, it isn't
  /// needed, and before either was recorded Dart may still start listening
  /// once the user opens the app.
  private func endHeldTask(where matches: (HeldTask, Bool) -> Bool) {
    let ended: UIBackgroundTaskIdentifier? = locked {
      guard let task = heldTask else { return nil }
      let isReceived = !pending.contains { entry in
        entry[Self.timestampKey] as? Int64 == task.timestampMillis
      }
      guard matches(task, isReceived) else { return nil }
      heldTask = nil
      if task.waitsForListener && !isReceived && hasBeenInForeground
        && lastState == .background
      {
        waitedForListenerInVain = true
      }
      return task.id
    }
    if let ended { backgroundTasks.end(ended) }
  }

  /// Runs `body` with `lock` held. `NSLock.withLock` needs iOS 16.
  private func locked<T>(_ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
  }

  /// Call with `lock` held. Records `state` and keeps it for the next
  /// listener when nobody listens. A record that waits goes to exactly one
  /// listener, so its task waits for one report, and only while a listener
  /// can still be expected.
  private func append(_ state: State) -> Recorded {
    let timestampMillis = nextTimestampMillis()
    let entry: Record = [
      Self.stateKey: state.rawValue,
      Self.timestampKey: timestampMillis,
      Self.startingStateKey: lastState == nil,
    ]
    lastState = state
    if state == .foreground || state == .active {
      hasBeenInForeground = true
    }
    let listenerCount = listeners.count
    if listenerCount == 0 {
      pending.append(entry)
      if pending.count > Self.maxRecords {
        pending.removeFirst(pending.count - Self.maxRecords)
      }
    }
    let expectsListener = !waitedForListenerInVain
    return Recorded(
      state: state,
      entry: entry,
      timestampMillis: timestampMillis,
      listenerCount: listenerCount,
      reports: listenerCount > 0 ? listenerCount : (expectsListener ? 1 : 0)
    )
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
    let current = locked { listeners }
    guard var sender = current.first else { return }
    for attached in current where attached.view.isPreferred(to: sender.view) {
      sender = attached
    }
    for attached in current {
      var received = entry
      received[Self.sendsEventKey] = attached.id == sender.id
      attached.listener(received)
    }
  }

  /// The current state from `applicationState`, or nil before the app exists.
  /// `UIApplication.shared` is unavailable in extensions, so it is looked up
  /// dynamically.
  static func readApplicationState() -> State? {
    guard let application = sharedApplication() else {
      return nil
    }
    return startingState(for: application.applicationState)
  }

  /// The starting state for `applicationState`: `active` or `background`.
  /// `inactive` is the `willResignActive` value, but an app without scenes is
  /// also `inactive` during a foreground launch, before anything has resigned
  /// active.
  /// So `inactive` gives no starting state, and the next change is the first
  /// record.
  static func startingState(for applicationState: UIApplication.State) -> State? {
    switch applicationState {
    case .active: return .active
    case .background: return .background
    case .inactive: return nil
    @unknown default: return nil
    }
  }

  /// `UIApplication.shared`, or nil in an app extension, where it is
  /// unavailable, and before the app exists.
  static func sharedApplication() -> UIApplication? {
    UIApplication.value(forKeyPath: #keyPath(UIApplication.shared)) as? UIApplication
  }
}

/// Streams the lifecycle records to Dart: those recorded so far, then each
/// change. Events are sent on the main thread.
final class AppLifecycleStreamHandler: NSObject, FlutterStreamHandler {
  private let tracker: AppLifecycleTracker
  private var listenerId: UUID?
  private var view = AppLifecycleTracker.EngineView()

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
    let (id, records) = tracker.addListener(view: view) { [weak self] record in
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

  /// Records whether this handler's engine shows a view, now and for each time
  /// Dart listens again. Call it on the main thread.
  func engineShowsView(_ showsView: Bool) {
    view = showsView
      ? tracker.viewAppeared(for: listenerId)
      : tracker.viewClosed(view, for: listenerId)
  }

  private func stop() {
    if let listenerId { tracker.removeListener(listenerId) }
    listenerId = nil
  }

  deinit {
    stop()
  }
}
