# App lifecycle

On Android and iOS, Faro sends the OpenTelemetry `device.app.lifecycle` event
when the app's state changes. The state is read from the platform in the
plugin's native code, not from Flutter's `AppLifecycleState`, which follows the
Flutter view: a full-screen native screen over it would read as leaving the app.
Web and desktop send no lifecycle event.

## States

Each event has one attribute.

| Platform | Attribute | State | When |
| -------- | --------- | ----- | ---- |
| iOS | `ios.app.state` | `active` | `didBecomeActive` |
| iOS | `ios.app.state` | `inactive` | `willResignActive` |
| iOS | `ios.app.state` | `foreground` | `willEnterForeground` |
| iOS | `ios.app.state` | `background` | `didEnterBackground` |
| iOS | `ios.app.state` | `terminate` | `willTerminate` |
| Android | `android.app.state` | `created` | Before any activity of the process has been visible |
| Android | `android.app.state` | `foreground` | The first activity starts |
| Android | `android.app.state` | `background` | The last activity stops |

On Android a configuration change, such as a rotation, is not a change.

An event is sent only when the state changes, with the time the platform
reported it. Only `foreground` after another state counts as a return to the
app, which refreshes the session. See
[what counts as activity](./Reference.md#session-lifecycle--rotation).

## The first event

The first event is the state when the process started observing.

- **iOS:** the starting state is `active` or `background`. An app that is
  `inactive` sends no starting state, so the first change is the first event. At
  a foreground launch an app without scenes sends `active` first, and a
  scene-based app sends `background`, then `foreground` and `active`.
- **Android:** the plugin starts observing from its content provider, before any
  activity exists, so a cold start sends `created`. If observation starts later
  and can't tell `created` from `background`, no starting state is sent.

The plugin records changes before Faro starts, normally from process start. An
app that calls `Faro().init` later, for example after the user gives consent,
also sends the changes from before that, with their original times (the last 64
at most).

## Sending the batch on `background`

A `background` sends the open batch at once, to every transport at the same
time, so telemetry recorded just before the app is suspended or killed doesn't
wait for the next batch interval. A batch counts as sent once the collector has
answered. With offline storage on, it counts as sent once it is saved, and it is
delivered from storage.

Android sends the batches without asking for extra time.

On iOS the plugin holds a `UIApplication` background task until every transport
has finished with every batch sent so far, including one that was already on its
way. If iOS runs out of background time first, it ends the task and a send may
not complete. App extensions hold no task.

The plugin also holds a task for a `background` recorded while Faro isn't
listening, as when the app launches into the background or the user leaves
during startup:

- The task ends once Faro has received the state and sent the batch, or after 10
  seconds if no engine has received the state by then.
- If it ends without Faro receiving the state, while the app is in the
  background and after it has been in the foreground, later `background` states
  hold no task until Faro listens again.
- If iOS gives a later `background` no task, the one already held covers it.

## More than one Flutter engine

An app can run more than one engine, for example when a push handler starts one
without a UI. Each engine that starts Faro has its own session and its own
batch:

- Each one sends its batch on `background`. On iOS the background task lasts
  until all of them have finished. An engine that stops listening before then
  leaves the task to end when iOS runs out of time.
- Each one that has a UI refreshes its session when the user returns. An engine
  without a UI doesn't, because the user returned to the app and not to it.
- Only one sends the event for each change: the one whose UI opened last. A UI
  that is still open goes before one that has closed. When no engine has had a
  UI, the first that started Faro sends it. If two UIs stay open, as in two
  tabs, the one opened last sends it even after the user goes back to the other.

So when a push handler starts Faro and the user then opens the app, the changes
go to the session the user is in once that engine has started Faro. The changes
before that, including the `foreground` that opened the app, stay in the push
handler's session, because each change is sent once per process.
