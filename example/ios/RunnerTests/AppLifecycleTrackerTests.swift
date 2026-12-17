import Flutter
import Foundation
import Testing
import UIKit

@testable import faro

/// Records the background tasks the tracker begins and ends.
final class FakeBackgroundTasks {
  private(set) var ids: [UIBackgroundTaskIdentifier] = []
  private(set) var ended: [UIBackgroundTaskIdentifier] = []
  private var expirationHandlers: [() -> Void] = []
  /// What `begin` returns: a new id, or `.invalid` as when the app can't
  /// give one.
  var grantsTasks = true

  var tasks: AppLifecycleTracker.BackgroundTasks {
    AppLifecycleTracker.BackgroundTasks(
      begin: { expirationHandler in
        guard self.grantsTasks else { return .invalid }
        let id = UIBackgroundTaskIdentifier(rawValue: self.ids.count + 1)
        self.ids.append(id)
        self.expirationHandlers.append(expirationHandler)
        return id
      },
      end: { self.ended.append($0) }
    )
  }

  /// Runs the expiration handler of the task begun `index`th, as iOS does
  /// when the time runs out.
  func expire(_ index: Int) {
    expirationHandlers[index]()
  }
}

// UIKit posts the lifecycle notifications on the main thread, so the tests do
// too.
@MainActor
@Suite("AppLifecycleTracker", .serialized)
struct AppLifecycleTrackerTests {

  private func states(_ records: [AppLifecycleTracker.Record]) -> [String] {
    records.compactMap { $0[AppLifecycleTracker.stateKey] as? String }
  }

  private func makeTracker(
    center: NotificationCenter,
    state: AppLifecycleTracker.State? = .background,
    isAppExtension: Bool = false,
    backgroundTasks: FakeBackgroundTasks = FakeBackgroundTasks()
  ) -> AppLifecycleTracker {
    AppLifecycleTracker(
      notificationCenter: center,
      isAppExtension: { isAppExtension },
      readState: { state },
      // Not isolated to the main actor: a change posted from another thread
      // reads the time there.
      now: { @Sendable in Date(timeIntervalSince1970: 1_000) },
      backgroundTasks: backgroundTasks.tasks
    )
  }

  private func timestamp(_ record: AppLifecycleTracker.Record?) -> Int64? {
    record?[AppLifecycleTracker.timestampKey] as? Int64
  }

  @Test("records the starting state, then each notification")
  func startingStateThenChanges() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center)
    tracker.start()
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.post(name: UIApplication.willTerminateNotification, object: nil)

    let (_, records) = tracker.addListener { _ in }
    #expect(states(records) == ["background", "foreground", "active", "inactive", "background", "terminate"])
    #expect(records.first?[AppLifecycleTracker.timestampKey] as? Int64 == 1_000_000)
    #expect(records.first?[AppLifecycleTracker.startingStateKey] as? Bool == true)
    #expect(records.last?[AppLifecycleTracker.startingStateKey] as? Bool == false)
  }

  @Test("changes in the same millisecond are 1 ms apart")
  func sameMillisecondChanges() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .active)
    tracker.start()
    // Locking posts these three in the same millisecond on the simulator.
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)

    let (_, records) = tracker.addListener { _ in }
    let timestamps = records.compactMap { $0[AppLifecycleTracker.timestampKey] as? Int64 }
    #expect(timestamps == [1_000_000, 1_000_001, 1_000_002, 1_000_003])
  }

  @Test("each record is delivered once per process")
  func deliveredOnce() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .inactive)
    tracker.start()
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    let (first, records) = tracker.addListener { _ in }
    #expect(states(records) == ["inactive", "active"])

    // A new engine listens again: it gets only what it missed.
    tracker.removeListener(first)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    #expect(states(tracker.addListener { _ in }.1) == ["inactive"])
    #expect(tracker.addListener { _ in }.1.isEmpty)
  }

  @Test("a repeated state records nothing")
  func repeatsAreDropped() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .active)
    tracker.start()
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)

    let (_, records) = tracker.addListener { _ in }
    #expect(states(records) == ["active", "inactive"])
  }

  @Test("reads the starting state after launch when the app did not exist yet")
  func startingStateAfterLaunch() {
    let center = NotificationCenter()
    var state: AppLifecycleTracker.State?
    let tracker = AppLifecycleTracker(
      notificationCenter: center,
      isAppExtension: { false },
      readState: { state }
    )
    tracker.start()
    let (early, nothingYet) = tracker.addListener { _ in }
    #expect(nothingYet.isEmpty)
    tracker.removeListener(early)

    state = .inactive
    center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
    center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
    #expect(states(tracker.addListener { _ in }.1) == ["inactive"])
  }

  @Test("records nothing in an app extension")
  func nothingInExtensions() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, isAppExtension: true)
    tracker.start()
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    #expect(tracker.addListener { _ in }.1.isEmpty)
  }

  @Test("a listener gets the changes after its replay")
  func listenerGetsLiveChanges() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .inactive)
    tracker.start()
    var live: [AppLifecycleTracker.Record] = []
    let (id, replay) = tracker.addListener { live.append($0) }
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    tracker.removeListener(id)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)

    #expect(states(replay) == ["inactive"])
    #expect(states(live) == ["active"])
  }

  /// Posts `name` from another thread and blocks the main thread until the
  /// post returns, so a change it queues to the main thread runs only after
  /// the caller yields. Returns false if the post didn't return in time.
  ///
  /// The wait is timed so a stuck post fails the test instead of hanging it,
  /// and synchronous because Swift 6 rejects it in an async function.
  private func postOffMainThread(_ name: Notification.Name, on center: NotificationCenter) -> Bool {
    let posted = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      center.post(name: name, object: nil)
      posted.signal()
    }
    return posted.wait(timeout: .now() + 5) == .success
  }

  @Test("a change queued for a cancelled listener isn't sent")
  func queuedChangeForACancelledListener() async throws {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .inactive)
    tracker.start()
    let handler = AppLifecycleStreamHandler(tracker: tracker)
    var first: [AppLifecycleTracker.Record] = []
    var second: [AppLifecycleTracker.Record] = []
    _ = handler.onListen(withArguments: nil) { first.append($0 as! AppLifecycleTracker.Record) }

    // A change off the main thread is queued to the main thread, and the
    // listener is replaced before it runs.
    try #require(postOffMainThread(UIApplication.didBecomeActiveNotification, on: center))
    _ = handler.onCancel(withArguments: nil)
    _ = handler.onListen(withArguments: nil) { second.append($0 as! AppLifecycleTracker.Record) }
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }

    #expect(states(first) == ["inactive"])
    #expect(second.isEmpty)
    _ = handler.onCancel(withArguments: nil)
  }

  @Test("a background holds a task until Dart has sent the batch")
  func backgroundHoldsATask() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
    tracker.start()
    var live: [AppLifecycleTracker.Record] = []
    _ = tracker.addListener { live.append($0) }

    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    #expect(tasks.ids.isEmpty)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 1)
    #expect(tasks.ended.isEmpty)

    let background = try #require(timestamp(live.last))
    tracker.backgroundFlushFinished(timestampMillis: background - 1)
    #expect(tasks.ended.isEmpty)
    tracker.backgroundFlushFinished(timestampMillis: background)
    #expect(tasks.ended == tasks.ids)
    tracker.backgroundFlushFinished(timestampMillis: background)
    #expect(tasks.ended.count == 1)
  }

  @Test("the task ends when its time runs out")
  func expirationEndsTheTask() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .inactive, backgroundTasks: tasks)
    tracker.start()
    var live: [AppLifecycleTracker.Record] = []
    _ = tracker.addListener { live.append($0) }
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

    tasks.expire(0)
    #expect(tasks.ended == tasks.ids)
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(live.last)))
    #expect(tasks.ended.count == 1)
  }

  @Test("a second background ends the task held for the first")
  func secondBackgroundEndsTheFirstTask() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .inactive, backgroundTasks: tasks)
    tracker.start()
    var live: [AppLifecycleTracker.Record] = []
    _ = tracker.addListener { live.append($0) }

    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    let first = try #require(timestamp(live.last))
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    let second = try #require(timestamp(live.last))
    #expect(tasks.ids.count == 2)
    #expect(tasks.ended == [tasks.ids[0]])

    // The first report comes late and leaves the second task held.
    tracker.backgroundFlushFinished(timestampMillis: first)
    #expect(tasks.ended == [tasks.ids[0]])
    tasks.expire(0)
    #expect(tasks.ended == [tasks.ids[0]])
    tracker.backgroundFlushFinished(timestampMillis: second)
    #expect(tasks.ended == tasks.ids)
  }

  @Test("no task while nobody listens")
  func noTaskWithoutAListener() {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .inactive, backgroundTasks: tasks)
    tracker.start()
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.isEmpty)
    #expect(states(tracker.addListener { _ in }.1) == ["inactive", "background"])
  }

  @Test("with two listeners, the task ends once both have reported")
  func taskWaitsForEveryListener() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .inactive, backgroundTasks: tasks)
    tracker.start()
    var live: [AppLifecycleTracker.Record] = []
    _ = tracker.addListener { live.append($0) }
    _ = tracker.addListener { _ in }
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    let background = try #require(timestamp(live.last))

    tracker.backgroundFlushFinished(timestampMillis: background)
    #expect(tasks.ended.isEmpty)
    tracker.backgroundFlushFinished(timestampMillis: background)
    #expect(tasks.ended == tasks.ids)
  }

  @Test("the plugin passes Dart's report to the tracker")
  func pluginReportsTheFlush() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .inactive, backgroundTasks: tasks)
    tracker.start()
    var live: [AppLifecycleTracker.Record] = []
    _ = tracker.addListener { live.append($0) }
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    let background = try #require(timestamp(live.last))
    let plugin = FaroPlugin(appLifecycleTracker: tracker)

    var results: [Any?] = []
    for arguments: Any? in [nil, ["timestampMillis": "1"], ["timestampMillis": NSNumber(value: background)]] {
      plugin.handle(
        FlutterMethodCall(methodName: "backgroundFlushFinished", arguments: arguments)
      ) { results.append($0) }
      if results.count < 3 { #expect(tasks.ended.isEmpty) }
    }
    #expect(results.count == 3)
    #expect(results.allSatisfy { $0 == nil })
    #expect(tasks.ended == tasks.ids)
  }

  @Test("nothing to end when the app gives no task")
  func noTaskGranted() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    tasks.grantsTasks = false
    let tracker = makeTracker(center: center, state: .inactive, backgroundTasks: tasks)
    tracker.start()
    var live: [AppLifecycleTracker.Record] = []
    _ = tracker.addListener { live.append($0) }
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(live.last)))
    #expect(tasks.ended.isEmpty)
  }

  @Test("starting twice observes once")
  func startIsIdempotent() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .inactive)
    tracker.start()
    tracker.start()
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    #expect(states(tracker.addListener { _ in }.1) == ["inactive", "active"])
  }
}
