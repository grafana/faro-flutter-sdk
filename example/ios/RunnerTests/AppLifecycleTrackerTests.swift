import Foundation
import Testing
import UIKit

@testable import faro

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
    isAppExtension: Bool = false
  ) -> AppLifecycleTracker {
    AppLifecycleTracker(
      notificationCenter: center,
      isAppExtension: { isAppExtension },
      readState: { state },
      now: { Date(timeIntervalSince1970: 1_000) }
    )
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

  @Test("a change queued for a cancelled listener isn't sent")
  func queuedChangeForACancelledListener() async {
    let center = NotificationCenter()
    let tracker = makeTracker(center: center, state: .inactive)
    tracker.start()
    let handler = AppLifecycleStreamHandler(tracker: tracker)
    var first: [AppLifecycleTracker.Record] = []
    var second: [AppLifecycleTracker.Record] = []
    _ = handler.onListen(withArguments: nil) { first.append($0 as! AppLifecycleTracker.Record) }

    // A change off the main thread is queued to the main thread, and the
    // listener is replaced before it runs: the main thread waits here.
    let posted = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
      posted.signal()
    }
    posted.wait()
    _ = handler.onCancel(withArguments: nil)
    _ = handler.onListen(withArguments: nil) { second.append($0 as! AppLifecycleTracker.Record) }
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }

    #expect(states(first) == ["inactive"])
    #expect(second.isEmpty)
    _ = handler.onCancel(withArguments: nil)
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
