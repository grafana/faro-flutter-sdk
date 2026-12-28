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

/// Keeps the work the tracker schedules, to run when a test says the time
/// has passed.
final class FakeScheduler {
  private(set) var delays: [TimeInterval] = []
  private var work: [() -> Void] = []

  var scheduleAfter: (TimeInterval, @escaping () -> Void) -> Void {
    { delay, work in
      self.delays.append(delay)
      self.work.append(work)
    }
  }

  /// Runs the work scheduled `index`th, as if its delay had passed.
  func run(_ index: Int) {
    work[index]()
  }

  /// Runs everything scheduled so far, as if its delay had passed.
  func runAll() {
    let due = work
    work = []
    due.forEach { $0() }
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
    backgroundTasks: FakeBackgroundTasks = FakeBackgroundTasks(),
    scheduler: FakeScheduler = FakeScheduler()
  ) -> AppLifecycleTracker {
    AppLifecycleTracker(
      notificationCenter: center,
      isAppExtension: { isAppExtension },
      readState: { state },
      // Not isolated to the main actor: a change posted from another thread
      // reads the time there.
      now: { @Sendable in Date(timeIntervalSince1970: 1_000) },
      backgroundTasks: backgroundTasks.tasks,
      scheduleAfter: scheduler.scheduleAfter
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
    let tracker = makeTracker(center: center, state: .background)
    tracker.start()
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    let (first, records) = tracker.addListener { _ in }
    #expect(states(records) == ["background", "active"])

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

    state = .active
    center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
    center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
    #expect(states(tracker.addListener { _ in }.1) == ["active"])
  }

  @Test("the starting state is active or background, never inactive")
  func startingStateFromApplicationState() {
    #expect(AppLifecycleTracker.startingState(for: .active) == .active)
    #expect(AppLifecycleTracker.startingState(for: .background) == .background)
    // `inactive` is the willResignActive value. At launch nothing resigned, so
    // there is no starting state and the first change comes first.
    #expect(AppLifecycleTracker.startingState(for: .inactive) == nil)
  }

  @Test("with no starting state, the first change is the first record")
  func noStartingState() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: nil)
    tracker.start()
    center.post(name: UIApplication.didFinishLaunchingNotification, object: nil)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    let replay = tracker.addListener { _ in }.1
    #expect(states(replay) == ["active"])
    #expect(replay.first?[AppLifecycleTracker.startingStateKey] as? Bool == true)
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
    let tracker = makeTracker(center: center, state: .background)
    tracker.start()
    var live: [AppLifecycleTracker.Record] = []
    let (id, replay) = tracker.addListener { live.append($0) }
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    tracker.removeListener(id)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)

    #expect(states(replay) == ["background"])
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
    let tracker = makeTracker(center: center, state: .background)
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

    #expect(states(first) == ["background"])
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
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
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
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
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

  @Test("when iOS gives no new task, the held one covers the newer background")
  func refusedTaskCoversTheNewerBackground() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
    tracker.start()
    var live: [AppLifecycleTracker.Record] = []
    _ = tracker.addListener { live.append($0) }

    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    let first = try #require(timestamp(live.last))
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    tasks.grantsTasks = false
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    let second = try #require(timestamp(live.last))
    #expect(tasks.ids.count == 1)
    #expect(tasks.ended.isEmpty)

    // The newer flush waits for every earlier batch, so its report is the one
    // that ends the task.
    tracker.backgroundFlushFinished(timestampMillis: first)
    #expect(tasks.ended.isEmpty)
    tracker.backgroundFlushFinished(timestampMillis: second)
    #expect(tasks.ended == tasks.ids)
  }

  @Test("leaving during startup, with no starting state, holds a task until its replay is sent")
  func leavingDuringStartupHoldsATask() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: nil, backgroundTasks: tasks)
    tracker.start()
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 1)

    let replay = tracker.addListener { _ in }.1
    #expect(states(replay) == ["background"])
    #expect(replay.first?[AppLifecycleTracker.startingStateKey] as? Bool == true)
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(replay.first)))
    #expect(tasks.ended == tasks.ids)
  }

  @Test("with two backgrounds before the first listener, the newer task waits for its own report")
  func twoBackgroundsBeforeAListener() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
    tracker.start()
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)
    #expect(tasks.ended == [tasks.ids[0]])

    let replay = tracker.addListener { _ in }.1
    #expect(states(replay) == ["active", "background", "foreground", "background"])
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(replay[1])))
    #expect(tasks.ended == [tasks.ids[0]])
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(replay[3])))
    #expect(tasks.ended == tasks.ids)
  }

  @Test("a task waiting for a listener ends after the grace period")
  func listenerGraceEndsTheTask() {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    let tracker = makeTracker(
      center: center, state: .background, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()
    #expect(tasks.ids.count == 1)
    #expect(scheduler.delays == [AppLifecycleTracker.listenerGrace])

    scheduler.runAll()
    #expect(tasks.ended == tasks.ids)
  }

  @Test("after a grace period ends in the background of a shown app, the next background holds none")
  func gracePeriodEndingAfterTheAppWasShown() {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    let tracker = makeTracker(
      center: center, state: .active, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    scheduler.runAll()
    #expect(tasks.ended == tasks.ids)

    // Dart isn't coming, so the next background nobody receives holds none.
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 1)
  }

  @Test("a background launch's grace period doesn't stop the tasks after the user opens the app")
  func gracePeriodEndingBeforeTheAppWasShown() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    // Launched into the background, as for a push, with no engine starting
    // Faro.
    let tracker = makeTracker(
      center: center, state: .background, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()
    scheduler.runAll()
    #expect(tasks.ended == tasks.ids)

    // The user opens the app, then leaves before Faro starts listening.
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)

    let replay = tracker.addListener { _ in }.1
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(replay.last)))
    #expect(tasks.ended == tasks.ids)
  }

  @Test("a listener that attaches within the grace period keeps the task until it reports")
  func listenerWithinTheGracePeriod() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    let tracker = makeTracker(
      center: center, state: .background, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()
    let replay = tracker.addListener { _ in }.1

    scheduler.runAll()
    #expect(tasks.ended.isEmpty)
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(replay.first)))
    #expect(tasks.ended == tasks.ids)
  }

  @Test("after a background launch is opened, a grace period ending in the background stops later tasks")
  func gracePeriodEndingAfterABackgroundLaunchWasOpened() {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    let tracker = makeTracker(
      center: center, state: .background, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()
    scheduler.runAll()

    // The user opens the app and leaves, and Faro never starts.
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    scheduler.runAll()
    #expect(tasks.ended == tasks.ids)

    // So the app doesn't keep running each time it goes to the background.
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)
  }

  @Test("a grace period that ends in the foreground doesn't stop later tasks")
  func gracePeriodEndingInTheForeground() {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    // A scene-based app starts in the background, even when launched to the
    // foreground.
    let tracker = makeTracker(
      center: center, state: .background, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

    // Faro starts late: the task isn't needed in the foreground, but Dart is
    // still expected.
    scheduler.runAll()
    #expect(tasks.ended == tasks.ids)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)
  }

  @Test("after a refused task, the newer background gets its own grace period")
  func refusedTaskKeepsTheNewerGracePeriod() {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    let tracker = makeTracker(
      center: center, state: .active, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    tasks.grantsTasks = false
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 1)
    #expect(scheduler.delays.count == 2)

    scheduler.run(0)
    #expect(tasks.ended.isEmpty)
    scheduler.run(1)
    #expect(tasks.ended == tasks.ids)
  }

  @Test("a task that runs out after a listener attached doesn't stop later tasks")
  func expiryAfterAListenerAttached() {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
    tracker.start()
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    let (id, _) = tracker.addListener { _ in }
    tasks.expire(0)
    #expect(tasks.ended == tasks.ids)

    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)

    // Dart was listening, so once it leaves, a background still waits for
    // the next listener.
    tracker.removeListener(id)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 3)
  }

  @Test("a background recorded before Dart listens holds a task until its replay is sent")
  func backgroundBeforeAListenerHoldsATask() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
    tracker.start()
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 1)

    let replay = tracker.addListener { _ in }.1
    #expect(states(replay) == ["active", "inactive", "background"])
    #expect(tasks.ended.isEmpty)
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(replay.last)))
    #expect(tasks.ended == tasks.ids)
  }

  @Test("a launch into the background holds a task for the starting state")
  func startingBackgroundHoldsATask() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .background, backgroundTasks: tasks)
    tracker.start()
    #expect(tasks.ids.count == 1)

    let replay = tracker.addListener { _ in }.1
    #expect(states(replay) == ["background"])
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(replay.first)))
    #expect(tasks.ended == tasks.ids)
  }

  @Test("after a task for an undelivered background runs out, the next one holds none")
  func noListenerAfterATaskRanOut() {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
    tracker.start()
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    tasks.expire(0)
    #expect(tasks.ended == tasks.ids)

    // Nothing is listening, so the app doesn't keep running each time.
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 1)

    // A listener that attaches later gets tasks for live changes again.
    _ = tracker.addListener { _ in }
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)
  }

  @Test("after the last listener left, a background holds a task for the next one")
  func taskAfterTheListenersLeft() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
    tracker.start()
    let (id, _) = tracker.addListener { _ in }
    tracker.removeListener(id)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 1)

    let replay = tracker.addListener { _ in }.1
    #expect(states(replay) == ["background"])
    #expect(tasks.ended.isEmpty)
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(replay.last)))
    #expect(tasks.ended == tasks.ids)
  }

  @Test("after a background launch's engine stops listening, leaving before Faro listens again holds a task")
  func taskAfterABackgroundEngineLeft() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    let tracker = makeTracker(
      center: center, state: .background, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()

    // A push handler's engine starts Faro, sends the starting state, and
    // finishes.
    let (pushEngine, pushReplay) = tracker.addListener { _ in }
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(pushReplay.first)))
    tracker.removeListener(pushEngine)
    scheduler.runAll()
    #expect(tasks.ended == tasks.ids)

    // The user opens the app, then leaves before the app's engine starts
    // Faro.
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)

    let replay = tracker.addListener { _ in }.1
    #expect(states(replay) == ["foreground", "active", "inactive", "background"])
    #expect(tasks.ended.count == 1)
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(replay.last)))
    #expect(tasks.ended == tasks.ids)
  }

  @Test("after the last listener left, a wait in vain stops later tasks until a listener attaches")
  func waitInVainAfterTheListenersLeft() {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    let tracker = makeTracker(
      center: center, state: .active, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()
    let (first, _) = tracker.addListener { _ in }
    tracker.removeListener(first)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    scheduler.runAll()
    #expect(tasks.ended == tasks.ids)

    // Nobody listens any more, so the app doesn't keep running each time.
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 1)

    // An engine that attaches and leaves again means Dart may come back, so
    // the next background waits for it.
    let (second, _) = tracker.addListener { _ in }
    tracker.removeListener(second)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)
  }

  @Test("after the last listener left, a task that runs out unreceived stops later tasks until a listener attaches")
  func expiryAfterTheListenersLeft() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
    tracker.start()
    let (first, _) = tracker.addListener { _ in }
    tracker.removeListener(first)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    try #require(tasks.ids.count == 1)
    tasks.expire(0)
    #expect(tasks.ended == tasks.ids)

    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 1)

    _ = tracker.addListener { _ in }
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)
  }

  @Test("a replayed background's task waits for its report after the listener leaves")
  func replayedTaskWaitsAfterTheListenerLeft() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    let tracker = makeTracker(
      center: center, state: .active, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    let (id, replay) = tracker.addListener { _ in }
    tracker.removeListener(id)

    // Dart cancelled while its flush was on its way, as when Faro resets.
    scheduler.runAll()
    #expect(tasks.ended.isEmpty)
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(replay.last)))
    #expect(tasks.ended == tasks.ids)

    // The record was received, so the wait wasn't in vain.
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)
  }

  @Test("after a background launch's engine stops listening, a wait in vain once the app was shown stops later tasks")
  func waitInVainAfterABackgroundEngineLeft() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let scheduler = FakeScheduler()
    let tracker = makeTracker(
      center: center, state: .background, backgroundTasks: tasks, scheduler: scheduler
    )
    tracker.start()
    let (pushEngine, pushReplay) = tracker.addListener { _ in }
    tracker.backgroundFlushFinished(timestampMillis: try #require(timestamp(pushReplay.first)))
    tracker.removeListener(pushEngine)

    // The user opens the app and leaves, and the app's engine never starts
    // Faro.
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)
    scheduler.runAll()
    #expect(tasks.ended == tasks.ids)

    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    #expect(tasks.ids.count == 2)
  }


  @Test("with two listeners, the task ends once both have reported")
  func taskWaitsForEveryListener() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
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

  private func sends(_ records: [AppLifecycleTracker.Record]) -> [Bool] {
    records.compactMap { $0[AppLifecycleTracker.sendsEventKey] as? Bool }
  }

  @Test("the engine that shows a view sends the event")
  func theEngineWithTheViewSendsTheEvent() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .background)
    tracker.start()
    // A headless engine starts Faro first. It gets the replay.
    var headless: [AppLifecycleTracker.Record] = []
    #expect(states(tracker.addListener { headless.append($0) }.1) == ["background"])
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)

    // The user's engine listens next, and its view appears after that.
    var shown: [AppLifecycleTracker.Record] = []
    let (id, replay) = tracker.addListener { shown.append($0) }
    #expect(replay.isEmpty)
    _ = tracker.viewAppeared(for: id)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)

    #expect(states(headless) == ["foreground", "active"])
    #expect(sends(headless) == [true, false])
    #expect(states(shown) == ["active"])
    #expect(sends(shown) == [true])

    // Without it, the headless engine sends the events again.
    tracker.removeListener(id)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    #expect(sends(headless) == [true, false, true])
  }

  // Headless ones: the first. With a view: the one that appeared last.
  @Test("one engine sends the event when several could", arguments: [[0, 0, 0], [1, 2, 1], [3, 2, 0]])
  func oneEngineSendsTheEvent(orders: [Int]) {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .background)
    tracker.start()
    var first: [AppLifecycleTracker.Record] = []
    var second: [AppLifecycleTracker.Record] = []
    _ = tracker.addListener(view: .init(order: orders[0], isOpen: orders[0] > 0)) { first.append($0) }
    _ = tracker.addListener(view: .init(order: orders[1], isOpen: orders[1] > 0)) { second.append($0) }
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    #expect(sends(first) == [orders[2] == 0])
    #expect(sends(second) == [orders[2] == 1])
  }

  @Test("an engine whose view is gone leaves the event to one whose view is there")
  func aClosedViewGivesWay() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .background)
    tracker.start()
    var headless: [AppLifecycleTracker.Record] = []
    var first: [AppLifecycleTracker.Record] = []
    var second: [AppLifecycleTracker.Record] = []
    _ = tracker.addListener { headless.append($0) }
    let (firstId, _) = tracker.addListener { first.append($0) }
    let (secondId, _) = tracker.addListener { second.append($0) }
    let firstView = tracker.viewAppeared(for: firstId)
    let secondView = tracker.viewAppeared(for: secondId)

    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    _ = tracker.viewClosed(secondView, for: secondId)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    // With none there, the one that appeared last sends it.
    _ = tracker.viewClosed(firstView, for: firstId)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    // It appears again.
    _ = tracker.viewAppeared(for: firstId)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)

    #expect(sends(headless) == [false, false, false, false])
    #expect(sends(first) == [false, true, false, true])
    #expect(sends(second) == [true, false, true, false])
  }

  @Test("the plugin records whether its engine shows a view, also when Dart listens again")
  func pluginReportsTheView() {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .background)
    tracker.start()
    let (otherId, _) = tracker.addListener { _ in }
    let plugin = FaroPlugin(appLifecycleTracker: tracker)
    let handler = plugin.appLifecycleStreamHandler
    var received: [AppLifecycleTracker.Record] = []
    let sink: FlutterEventSink = { event in
      if let record = event as? AppLifecycleTracker.Record { received.append(record) }
    }
    _ = handler.onListen(withArguments: nil, eventSink: sink)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
    var results: [Any?] = []
    func report(_ arguments: Any?) {
      plugin.handle(FlutterMethodCall(methodName: "engineShowsView", arguments: arguments)) {
        results.append($0)
      }
    }
    _ = tracker.viewAppeared(for: otherId)
    report(nil)
    report(true)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    // A hot restart.
    _ = handler.onListen(withArguments: nil, eventSink: sink)
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    // The view is gone, and the other engine still shows one.
    report(false)
    center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    _ = handler.onListen(withArguments: nil, eventSink: sink)
    center.post(name: UIApplication.willEnterForegroundNotification, object: nil)

    #expect(results.count == 3)
    #expect(results.allSatisfy { $0 == nil })
    #expect(sends(received) == [false, true, true, false, false])
  }

  @Test("the plugin passes Dart's report to the tracker")
  func pluginReportsTheFlush() throws {
    let center = NotificationCenter()
    let tasks = FakeBackgroundTasks()
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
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
    let tracker = makeTracker(center: center, state: .active, backgroundTasks: tasks)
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
    let tracker = makeTracker(center: center, state: .background)
    tracker.start()
    tracker.start()
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    #expect(states(tracker.addListener { _ in }.1) == ["background", "active"])
  }
}
