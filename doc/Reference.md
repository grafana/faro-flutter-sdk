# Faro Flutter SDK Reference

## Getting Started

The Faro Flutter SDK enables real-time observability for your Flutter applications by collecting logs, errors, performance metrics, and user interactions. This data is sent to Grafana Cloud or your self-hosted Grafana Alloy instance for monitoring and analysis.

> **Note:** Grafana Frontend Observability is built for web applications — there is currently no official mobile observability product from Grafana. This SDK enables mobile telemetry collection using the Faro protocol. Session tracking and error monitoring work similarly to web applications, and all telemetry data is stored in Loki/Tempo for custom dashboards and queries in Grafana.

### Installation

Add the following dependency to your `pubspec.yaml`:

```yml
dependencies:
  faro: ^<latest_version>
```

### Choose Your Setup Method

You have two options for collecting Faro telemetry data:

#### Option 1: Grafana Cloud Frontend Observability

If you're using Grafana Cloud, you can use the Frontend Observability configuration to get your collector endpoint. Note that Frontend Observability is designed for web RUM, but the collector endpoint works the same for mobile telemetry:

1. Navigate to your **Grafana Cloud instance**
2. Go to **Frontend Observability** in the left sidebar
3. Click **Create New** or select an existing application
4. In the **Add Faro to your application/Web SDK Config** section, you'll find:
   - **Faro Endpoint URL**: This is your `collectorUrl`

> **Tip**: The API key is also the last segment of your Faro endpoint URL

#### Option 2: Self-Hosted with Grafana Alloy

For self-hosted setups:

1. Set up a [Grafana Alloy](https://grafana.com/docs/alloy/latest/configure/) instance
2. Configure the [faro.receiver component](https://grafana.com/docs/alloy/latest/reference/components/faro/faro.receiver/#server-block)
3. Use the receiver's HTTP endpoint as your `collectorUrl`
4. Generate an API key for authentication

### Initialize Faro in Your App

Add this code to your Flutter app's main function:

```dart
import 'dart:io';
import 'package:faro/faro.dart';

void main() {
  // Enable HTTP request tracking — must be set before any HTTP calls are made
  HttpOverrides.global = FaroHttpOverrides(HttpOverrides.current);

  Faro().runApp(
    optionsConfiguration: FaroConfig(
      appName: "my-flutter-app",
      appVersion: "1.0.0",                // optional — resolved from pubspec.yaml if omitted
      appEnv: "production",
      apiKey: "your-api-key-here",
      collectorUrl: "https://faro-collector-url-here/collect/12345",
      collectorHeaders: {
        // Optional: Additional headers for the collector.
        // Not needed for Grafana Cloud.
        "Custom-Header": "value"
      },
      // Many more options available — see Configuration Reference below
    ),
    appRunner: () => runApp(
      FaroAssetTracking(                  // tracks asset loading times and sizes
        child: FaroUserInteractionWidget( // tracks pointer session activity
          child: MyApp()
        )
      )
    ),
  );
}

// Add the navigation observer to track screen changes:

// MaterialApp
MaterialApp(
  navigatorObservers: [FaroNavigationObserver()],
  // ...
);

// GoRouter
GoRouter(
  observers: [FaroNavigationObserver()],
  // ...
);
```

### Next Steps

- **Send custom telemetry**: Use `Faro().pushEvent()`, `Faro().pushLog()`, and other methods — see [Custom Telemetry](#custom-telemetry)
- **Create distributed traces**: Use `Faro().startSpan()` to trace operations across your app — see [Distributed Tracing](#distributed-tracing). Note that HTTP requests are automatically traced if you set up `FaroHttpOverrides` as shown above.
- **Explore the telemetry data**: Use **Tempo** for traces and **Loki** for everything else in any Grafana dashboard

---

## Web (Beta)

**Community-supported.** Web is not currently prioritized by the
maintainers. Our focus is iOS and Android. Web fixes and features mostly
depend on community contributions.
See [Web](./web.md) for setup, what works and what is not available yet.

---

## Automatic Event Metadata

Every event captured by Faro includes rich metadata to give you complete context about your app's performance and user behavior.

### Application Context

- **App Information**: Name, version, and environment (dev/staging/production)
- **View Information**: Current screen and navigation state
- **Session Information**: Unique session tracking and user journey mapping
- **Dart Version**: Flutter and Dart runtime information

### Device & System Information

- **Operating System**: iOS/Android version and device model
- **Device Specifications**: Memory, CPU architecture, and hardware details
- **User Information**: Optional user ID, username, email, and custom attributes
- **User Persistence**: Automatically restore user identity across app restarts for consistent session tracking

### Default Session Attributes

Every telemetry event automatically includes these session attributes:

| Attribute             | Description                 | iOS Example          | Android Example       |
| --------------------- | --------------------------- | -------------------- | --------------------- |
| `dart_version`        | Dart runtime version        | `3.10.1 (stable)...` | `3.10.1 (stable)...`  |
| `device_os`           | Operating system            | `iOS`                | `Android`             |
| `device_os_version`   | OS version                  | `17.0`               | `15`                  |
| `device_os_detail`    | Detailed OS info            | `iOS 17.0`           | `Android 15 (SDK 35)` |
| `device_manufacturer` | Manufacturer                | `apple`              | `samsung`             |
| `device_model`        | Raw model identifier        | `iPhone16,1`         | `SM-A155F`            |
| `device_model_name`   | Human-readable model        | `iPhone 15 Pro`      | `SM-A155F`\*          |
| `device_brand`        | Device brand                | `Apple`              | `samsung`             |
| `device_is_physical`  | Physical or emulator (bool) | `true`               | `true`                |
| `device_id`           | Installation ID\*\*         | `uuid`               | `uuid`                |

> \*Android does not provide a mapping from model codes to marketing names, so `device_model_name` equals `device_model`.
>
> \*\*`device_id` is not a hardware ID. It is a random UUID that the SDK creates on first launch and stores in the app's preferences. It has the same value as `meta.app.installationId`.

### Device Specifications

These fields are sent only in `meta.device` and `meta.os`, not as session
attributes. The SDK reads them once per app process. A field the platform
cannot supply is omitted.

| Field                        | Description                                         | iOS Example  | Android Example |
| ---------------------------- | --------------------------------------------------- | ------------ | --------------- |
| `meta.os.api_level`          | Android API level                                   | _(omitted)_  | `35`            |
| `meta.device.arch`           | CPU architecture, as the platform reports it        | `arm64`      | `arm64-v8a`     |
| `meta.device.screen_width`   | Screen width, in physical pixels                    | `1179`       | `1080`          |
| `meta.device.screen_height`  | Screen height, in physical pixels                   | `2556`       | `2400`          |
| `meta.device.screen_density` | Physical pixels per point (iOS) or per dp (Android) | `3.0`        | `2.625`         |
| `meta.device.memory_total`   | Total device memory, in whole MB of 1,048,576 bytes | `6144`       | `7612`          |

iOS always reports the screen size in portrait. Android reports it in the
orientation when the SDK starts, so an app started in landscape sends a width
larger than the height. Total memory is the value the OS reports, which is less
than the advertised RAM.

Android sends its preferred ABI, such as `arm64-v8a`. iOS sends the architecture 
the app is built for, such as `arm64` or `x86_64`.

### Dynamic Device and Network State

These fields change while the app runs. Each signal carries the value that was
current when the SDK captured it, in `meta.device` and `meta.network`. A field
the platform cannot supply is omitted. None of them needs a runtime permission.

| Field                             | Description                                                | iOS Example | Android Example  |
| --------------------------------- | ---------------------------------------------------------- | ----------- | ---------------- |
| `meta.device.battery_level`       | Battery level, a whole percent from 0 to 100               | `87`        | `87`             |
| `meta.device.is_charging`         | Connected to power (AC, USB or wireless), charging or full | `true`      | `false`          |
| `meta.device.low_power_mode`      | iOS Low Power Mode or Android battery saver                | `false`     | `true`           |
| `meta.device.thermal_state`       | `nominal`, `fair`, `serious` or `critical`                 | `fair`      | `nominal`        |
| `meta.network.connection_type`    | `wifi`, `cell`, `wired`, `unavailable` or `unknown`        | `wifi`      | `cell`           |
| `meta.network.connection_subtype` | Cellular technology, only on `cell`                        | `lte`       | `nr`             |
| `meta.network.carrier_name`       | Mobile carrier name                                        | _(omitted)_ | `Example Mobile` |

How the SDK keeps them current:

- **Listener-fed values never expire.** Battery level, charging, low power
  mode, thermal state and connection type come from system listeners. On iOS
  so does the cellular subtype. The native side pushes each change to Dart, so
  a payload always carries the latest value.
- **Values with no listener are read again after a signal.** These are the
  Android carrier name and cellular subtype. iOS has none. The SDK reads them
  when a signal is captured and the last read is more than 5 seconds old, or
  when the connection type changes. The signal carries the previous value
  while the read runs, up to 60 seconds old, and none after that. A read never
  blocks capture or send. After a failed read, the SDK waits 30 seconds before
  it tries again.
- A payload has one `meta`, so a change of value closes the open payload and
  the next signal starts a new one. Every signal in a payload shares the values
  it was captured with.
- A signal captured without a usable value goes out without the field. This
  happens at start, before the first read ends, and after a connection type
  change or a failed read.
- The native listeners start on the first read, which is `Faro.init`, not when
  the app starts. They stop when the last Flutter engine that uses them
  detaches. A group that is off never starts its listeners.
- A crash sent on the next launch carries the last known values of the
  crashed session, never the values of the relaunch. See
  [Recovered crashes](#recovered-crashes).

Android thermal state maps `NONE`, `LIGHT` and `MODERATE` to `nominal`, `fair`
and `serious`, and `SEVERE` and above to `critical`. Android reads the carrier
with `TelephonyManager.getNetworkOperatorName`. iOS never sends a carrier name.

Android reads the cellular subtype from `TelephonyManager.getDataNetworkType`
on API 33 and later. The SDK declares the `READ_BASIC_PHONE_STATE` permission
for it. It is a normal permission, granted at install, with no prompt. If an
app removes the permission, or on older versions, the SDK uses
`ConnectivityManager`. Nothing else breaks, and the subtype then comes from
the deprecated `NetworkInfo` API. To remove the permission, add this to the
app manifest:

```xml
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    xmlns:tools="http://schemas.android.com/tools">
    <uses-permission
        android:name="android.permission.READ_BASIC_PHONE_STATE"
        tools:node="remove" />
</manifest>
```

On iOS the subtype is the technology of the SIM that carries mobile data. A
dual-SIM phone with no known data SIM sends none. A VPN does not hide the
connection type under it.

On iOS, `connection_type` is `unavailable` when there is no route. A wifi
network without internet still has a route, so it reads as `wifi`.

#### Turn a group off

The fields form three groups. All three are on by default. A group that is off
adds none of its fields to any signal. The SDK also registers none of its
system listeners and makes none of its native reads. With all three off, the
SDK does not call the native side for this state at all. Each Flutter engine
counts as one user of a group. A group stops, and its cached values clear, when
the last engine that asked for it detaches.

| Group     | Fields                                                                                 |
| --------- | -------------------------------------------------------------------------------------- |
| `battery` | `meta.device.battery_level`, `meta.device.is_charging`, `meta.device.low_power_mode`   |
| `thermal` | `meta.device.thermal_state`                                                            |
| `network` | `meta.network.connection_type`, `connection_subtype` and `carrier_name`                |

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    dynamicDeviceState: DynamicDeviceStateConfig(
      battery: true,   // default: true
      thermal: false,  // default: true
      network: true,   // default: true
    ),
  ),
  appRunner: () => runApp(const MyApp()),
);
```

The SDK keeps declaring `READ_BASIC_PHONE_STATE` on Android, because the
manifest cannot depend on this option. An app that turns the `network` group
off can remove the permission in its own manifest. The snippet is in the
section above.

### SDK Metadata

In addition to session attributes, every telemetry payload includes SDK identification via the `meta.sdk` object. These values are set automatically and cannot be changed by the user.

| Field              | Description       | Example              |
| ------------------ | ----------------- | -------------------- |
| `meta.sdk.name`    | SDK identifier    | `faro-mobile-flutter`|
| `meta.sdk.version` | SDK version       | `0.12.0`             |

In Grafana Cloud Frontend Observability, these appear as `sdk_name` and `sdk_version` in the structured metadata of each telemetry event.

---

## Performance Monitoring

### Mobile Vitals

App CPU and memory are **enabled by default**. ANR detection and Android
frame sampling (`refreshRateVitals`) are disabled by default. CPU and memory
are sampled in windows of `fetchVitalsInterval`, 30 seconds by default.

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    cpuUsageVitals: true,          // default: true
    memoryUsageVitals: true,       // default: true
    anrTracking: false,            // default: false
    refreshRateVitals: false,      // default: false (Android frames only)
    fetchVitalsInterval: const Duration(seconds: 30),  // default: 30 seconds
    // ...
  ),
  appRunner: () => runApp(const MyApp()),
);
```

#### App CPU and memory

While your app is on screen, the SDK sends two events every
`fetchVitalsInterval` (30 seconds by default):

- **`app.cpu_usage`**: how busy your app kept the device's CPU during the
  last interval, from `0` to `100` percent. `100` means your app used every
  core the whole time. One fully busy thread on an eight-core phone shows as
  `12.5`, and an idle app shows as `0`.
- **`app.memory`**: how much physical memory your app uses right now, in MB.

Both cover your app only, never the whole device. Android and iOS measure
memory differently, so compare memory within one platform.

> [!IMPORTANT]
> Older SDK versions sent `app_cpu_usage` and `app_memory` measurements, which
> are no longer sent.

**When samples are sent**

- Only while the app is visible. Nothing is collected in the background.
- When the app is hidden before an interval ends, that interval is dropped,
  so short visits send no CPU sample.
- Memory is also read 2 seconds after the app starts or comes back to the
  foreground, so short visits still get a memory sample.
- If an interval ran far longer than expected, for example because the
  device was suspended or the app was blocked, its CPU sample is dropped
  instead of reporting a misleading value. The memory read at its end is
  still sent. A failed read sends nothing rather than `0`.

Reads run on a background thread, so they never block your UI.

**Example payload**

```json
[
  {
    "name": "app.cpu_usage",
    "timestamp": "2026-11-17T12:00:30.000Z",
    "attributes": {
      "value": "7.81",
      "unit": "percent",
      "cpu.logical_count": "8",
      "window_ms": "30004",
      "cpu.basis": "process_utilization"
    }
  },
  {
    "name": "app.memory",
    "timestamp": "2026-11-17T12:00:30.000Z",
    "attributes": { "value": "212.4", "unit": "MB", "memory.basis": "rss" }
  }
]
```

- `cpu.logical_count` is the number of CPU cores the value is divided by,
  and `window_ms` is the length of the interval.
- `memory.basis` says which platform measure was used: `rss` on Android,
  `phys_footprint` on iOS.
- The timestamp is when the reading was taken. The events count as passive
  session activity, so they never keep a session alive on their own.

<details>
<summary>How the values are measured</summary>

CPU is `100 × CPU time used ÷ (interval length × CPU cores)`, measured over
one interval. It matches OpenTelemetry's `process.cpu.utilization`, as a
percentage. Values below 0 or above 100 are dropped, never clamped.

| | Android | iOS |
| --- | --- | --- |
| CPU time | `utime` + `stime` from `/proc/self/stat` (`Process.getElapsedCpuTime()` on API 19–20) | `getrusage(RUSAGE_SELF)` |
| Clock | `SystemClock.elapsedRealtimeNanos()` | `CLOCK_UPTIME_RAW` |
| CPU cores | `Runtime.availableProcessors()` | `ProcessInfo.activeProcessorCount` |
| Memory | `VmRSS` from `/proc/self/status` | `phys_footprint` from `task_info` |

Memory uses 1 MB = 1,048,576 bytes. An interval counts as too long, and sends
no CPU sample, when it exceeds twice `fetchVitalsInterval`. A read that does not answer within
`fetchVitalsInterval`, at most 10 seconds, counts as failed.

</details>

#### Refresh rate and frames

The SDK does not collect a refresh rate. Frame sampling is off by default.
With `refreshRateVitals: true`, Android samples a few frames when the app
starts, each time it returns to the foreground, and every
`fetchVitalsInterval` while it stays in the foreground. It reports slow and
frozen frames as `app_frames_rate` (`slow_frames`) and `app_frozen_frame`
(`frozen_frames`) measurements. iOS does not sample frames, and the option has
no effect there.

#### Experimental Flutter frame counts

Use this option on Android and iOS to count slow and frozen Flutter frames
separately for each visit to a screen. It is off by default. It measures
Flutter rendering time, not native views or when pixels appear on screen.

1. Create `AppBinding()` first, before `WidgetsFlutterBinding.ensureInitialized()`,
   `Faro().runApp`, `runApp` or any plugin that initializes Flutter. If you use a
   custom binding, add `FaroFrameBinding` to it instead of creating a second one.

   ```dart
   class AppBinding extends WidgetsFlutterBinding with FaroFrameBinding {}

   void main() {
     AppBinding();
     // Initialize Faro and run the app in this zone.
   }
   ```

2. Set `enableFlutterFrameReporting: true` in `FaroConfig`. On Android this
   replaces `refreshRateVitals` only when the binding is installed. Without
   the binding, Flutter events stay off and Android keeps your existing
   `refreshRateVitals` setting. If you use a router or another unsupported
   setup, leave `enableFlutterFrameReporting` off to keep Android sampling.
3. Attach one `FaroNavigationObserver()` to your root Navigator before the
   first route opens. Use named, opaque pages with stable names that do not
   contain personal data. Keep the observer attached. Removing the top
   route with `removeRoute` restores the revealed page's view metadata for
   subsequent telemetry without emitting a new `view_changed` event.

The SDK uses `FrameTiming.totalSpan`. A slow frame takes more than 16 ms
and at most 700 ms. A frozen frame takes more than 700 ms and does not
also count as slow. For each range, a positive count produces `app.jank`
and a measured zero produces `faro.jank.coverage`. Missing data is not zero.
These events are experimental and do not carry a version 1 contract stamp.

Reporting starts after the page settles and the SDK confirms a fresh frame.
A visit is split into foreground intervals of about 30 seconds. Changing
screens can end an interval sooner. A later frame must confirm the end.
Both counts travel together with the original screen, session and window ID.
If the captured metadata conflicts with the screen, session, SDK or
platform for that interval, the SDK skips both counts for that interval.
The SDK omits idle or unconfirmed intervals. It skips frames during page
transitions and dialogs. If a dialog result opens another page while the
dialog is closing, counting resumes on the new page after the last dialog
exits and a fresh frame confirms coverage.

**Limits:** Use one observed root Navigator. Navigators tracked by
`FaroRouterTracker` do not report Flutter frame counts. The observer cannot verify
visibility behind unobserved screens or reliably attribute frames across
nested Navigators, tabs or routers. Unsupported navigation can stop capture
until the Navigator is recreated. On iOS the SDK skips intervals where a
predicted frame start makes the duration or its range uncertain.

The SDK needs the binding and the `PlatformDispatcher.onFrameDataChanged`
callback. If another library owns the callback, capture stays off. Every
draw must go through the mixin. If custom code bypasses it and the frame
listeners also miss that draw, the SDK can report a false zero.

### Cold/Warm Start

App startup times are automatically captured and sent as `app_startup` measurements:

| Value              | Meaning                                                         |
| ------------------ | --------------------------------------------------------------- |
| `appStartDuration` | Milliseconds the start took                                       |
| `coldStart`        | `1` for a cold start, `0` for a warm start                        |
| `prewarmed`        | `1` when iOS prewarming was detected, `0` otherwise (always `0` on Android) |

For a **cold start**, the SDK requests the native duration after Flutter reports
that the first frame has been rasterized. The interval normally starts at
process creation; detected iOS prewarming uses the anchor described below.
It ends when native code reads the clock, not at an exact frame timestamp.
If `Faro.init` runs after the first frame, the measurement includes that delay.
A **warm start** begins in Flutter's `resumed` handler and ends in a post-frame
callback. The app must have been in the background. If it leaves the
foreground again before that callback, or the return takes more than 60
seconds, the SDK drops that measurement.
A launch reports a cold start alone, and a momentary loss of focus such as a
notification banner reports nothing.

These callbacks do not confirm that the frame reached the display or that the
app is ready for interaction. Cold starts wait for
[`waitUntilFirstFrameRasterized`](https://api.flutter.dev/flutter/widgets/WidgetsBinding/waitUntilFirstFrameRasterized.html);
warm starts end in an
[`addPostFrameCallback`](https://api.flutter.dev/flutter/scheduler/SchedulerBinding/addPostFrameCallback.html).
The latter marks the end of a framework frame, not rasterization or presentation.
The delay from rendering to display varies; these callbacks do not establish a
fixed one-frame error bound.

#### Which cold starts are reported

Both platforms start app processes without any user involvement. Android forks
a process to deliver a push message, run a scheduled job or handle a broadcast,
and that process then stays in the LRU cache indefinitely. iOS *prewarms* apps,
creating the process and loading its libraries ahead of the user tapping the
icon. In both cases the time since process start can be hours, and reporting it
as a cold start makes any percentile over the metric meaningless.

How much of that the SDK can rule out differs by platform:

- **Android 7+**: `FaroStartupProvider`, a content provider merged into your
  manifest automatically, samples the process importance before
  `Application.onCreate` runs. That is the only point at which the answer is
  still meaningful, because once an activity exists every process reports
  foreground importance. A process Android forked for background work is not
  foreground at that moment; one brought up to show UI is.
- **Android 6 and below**: no cold start is reported, because the platform
  exposes no process start time.
- **iOS**: a background launch cannot be told apart from a user-initiated one,
  so every launch with a usable anchor is reported. Prewarmed launches are
  flagged with `prewarmed` when detected and measured from a monotonic anchor
  taken during the first plugin registration. This can exclude time before
  registration, but not elapsed uptime during a prewarm pause after it; see the
  limitation below. Beyond that, the 60-second cap below is the only guard on iOS.

As a final guard, any cold start longer than 60 seconds is discarded on both
platforms. This is the same bound commonly used across mobile RUM tooling, so
the metric stays comparable with what you may collect elsewhere.

> **Known limitation — iOS prewarming can still skew startup timings.** The
> anchor above is taken during the first plugin registration, whose timing
> depends on the host app.
> Detection also depends on `ActivePrewarm` still being set at that point. If
> registration happens before a prewarm pause, elapsed uptime during that pause
> is included in the measurement. Values over 60 seconds are dropped; shorter
> pauses can inflate reported durations. Do not assume prewarmed samples exclude
> all idle time or that the flag identifies every prewarmed launch.
> An undetected prewarm is measured from process creation instead. This can
> report idle time with `prewarmed=0` or exceed the cap and be dropped.

> **Known limitation — split screen.** The importance sample reads
> `IMPORTANCE_FOREGROUND`. A launch into a split-screen or multi-window slot can
> report the process as merely visible instead, in which case the cold start is
> discarded. This affects all Android versions.

If you do not want the content provider in your app, remove it in your
`AndroidManifest.xml`. Its sample is the only way the SDK can prove a launch was
user-visible, so without it no cold start is reported on any Android version:

```xml
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    xmlns:tools="http://schemas.android.com/tools">
    <application>
        <provider
            android:name="com.grafana.faro.FaroStartupProvider"
            tools:node="remove" />
    </application>
</manifest>
```

---

## Exception & Error Tracking

### Automatic Error Capture

- **Flutter Errors**: Automatic capture of all Flutter framework errors (enabled by default)
- **Dart Exceptions**: Unhandled exceptions captured automatically
- **Error Context**: Complete stack traces with device and session context

#### Enable/Disable Flutter Error Reporting

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    enableFlutterErrorReporting: true,   // default: true
    // ...
  ),
  appRunner: () => runApp(const MyApp()),
);
```

#### Enable Crash Reporting

Enable native crash report capture:

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    enableCrashReporting: false,  // default: false
    // ...
  ),
  appRunner: () => runApp(const MyApp()),
);
```

### Custom Error Reporting

```dart
Faro().pushError(
  type: 'checkout_error',
  value: 'Payment declined',
  stacktrace: stackTrace,
  context: {'order_id': '12345', 'payment_method': 'credit_card'},
);
```

---

## User Identity & Session Tracking

Associate telemetry with specific users for better debugging and analytics.

### Setting User Identity

```dart
// Set user after authentication
Faro().setUser(FaroUser(
  id: 'user-123',
  username: 'john.doe',
  email: 'john@example.com',
  attributes: {
    'role': 'admin',
    'organization': 'acme-corp',
  },
));

// Clear on logout
Faro().setUser(FaroUser.cleared());
```

### User Persistence

By default, user data is persisted between app sessions. This ensures early telemetry events (like `appStart`) include user identification, even before your authentication flow completes.

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    persistUser: true, // default: true
    // ...
  ),
  appRunner: () => runApp(const MyApp()),
);
```

| Scenario                                             | Result                                                  |
| ---------------------------------------------------- | ------------------------------------------------------- |
| First app run, no login                              | No user (nothing persisted)                             |
| User logs in → `setUser(user)` called                | User persisted                                          |
| Next app start                                       | Persisted user auto-restored; early events include user |
| User logs out → `setUser(FaroUser.cleared())` called | Persisted user cleared                                  |

### Initial User in Config

For apps that know the user at startup (e.g., from cached credentials), you can set the user directly in the config:

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    initialUser: FaroUser(
      id: 'known-user-id',
      username: 'cachedUser',
    ),
    // ...
  ),
  appRunner: () => runApp(const MyApp()),
);
```

**Precedence rules:**

1. If `initialUser` is provided → use it (and persist if persistence enabled)
2. Else if persisted user exists → restore it
3. Else → no user

To explicitly clear any persisted user on app start, use the sentinel value:

```dart
initialUser: FaroUser.cleared(), // Start with no user, ignore persisted data
```

### Session Lifecycle & Rotation

Faro tracks a session id that groups all telemetry from a single period of use. Matching the [Faro session definition](https://grafana.com/docs/grafana-cloud/monitor-applications/frontend-observability/instrument/session-tracking/), a session is automatically **rotated** (a new session id is generated) when either threshold is reached:

- **Inactivity**: no app/user activity for 15 minutes, or
- **Max lifetime**: the session has been alive for 4 hours.

These thresholds are fixed and not configurable: the Grafana Cloud Faro
receiver enforces the same windows server-side and drops telemetry from
sessions that exceed them, so a longer client-side value would cause silent
data loss.

**Lifecycle events.** Faro emits `session_start` whenever it creates a session
on cold start, expiry, explicit reset, or receiver invalidation.
`session_extend` is a web-only event that means user activity kept an existing
session alive, so it does not apply when Flutter rotation creates a new session
ID. Use `previousSession` rather than the event name to identify linked
sessions.

**Linking rotated sessions.** On rotation, the previous session id is recorded in the `previousSession` session attribute, so backends can link a rotated session back to its predecessor. Existing custom session attributes are preserved across rotation. All telemetry created after a rotation — events, logs, exceptions, and spans — automatically carries the new session id.

**Explicit reset.** Use `resetSession` after updating user identity when a
logout, account change, or application-defined boundary must start a new
session. The call creates and links the new session immediately, restarts its
timing and sampling windows, emits `session_start`, and persists the new record
when session persistence is enabled. Any active user action ends before the
rotation so its buffered telemetry remains in the previous session.

```dart
// Logout
await Faro().setUser(const FaroUser.cleared());
await Faro().resetSession();

// Switch accounts
await Faro().setUser(const FaroUser(id: 'account-456'));
await Faro().resetSession();
```

**Cold starts and persistence.** Faro stores a minimal versioned session record
by default. A process start always creates a new session ID. When the prior ID
is available, the new session links it through `previousSession`; Faro never
resumes the same live session across a process start. The record contains the
current and previous IDs, start and last-activity timestamps, the sampling
decision, and its schema version. It also holds the metadata and last known
device values that a [recovered crash](#recovered-crashes) carries: the
`app`, `os`, `device` and `sdk` meta, and the battery, power, thermal, network
and carrier values. Faro does not store these while data collection is
disabled. Disable this behavior with `persistSession: false`; disabling it
also clears the record owned by that process.

Each Android process and iOS app or extension keeps its own session chain.
Only the owning root Flutter isolate persists state, so secondary engines and
background isolates cannot concurrently update that record. Ownership is not
transferred to an already-running secondary engine if the owner detaches; that
engine keeps its in-memory session until it initializes again. When native
process identity is available, telemetry includes `process_name` and
`dart_isolate_name` session attributes for correlation. An Android engine that
has attached to an Activity is identified as `main`; a root engine that has
never attached to an Activity is identified as `headless`. Secondary Dart
isolates use their debug name when available and otherwise use `background`.
With automatic detection, iOS root isolates continue to use `main`.

If an Android app pre-warms its foreground `FlutterEngine` and initializes
Faro before attaching that engine to an Activity, set
`engineRole: FaroEngineRole.foreground` in `FaroConfig`. This records
`dart_isolate_name=main`. Android or iOS background entrypoints can set
`FaroEngineRole.headless` to record `dart_isolate_name=headless` when automatic
detection is unavailable or insufficient. Overrides apply only to the root
isolate and are not checked against the native signal, so configure each
entrypoint separately. Reusing either override for an engine with the opposite
role would mislabel that engine.

<a id="recovered-crashes"></a>

**Recovered crashes.** When crash reporting and session persistence are
enabled, Android and iOS native crashes recovered on the next launch retain
the persisted session ID that was active when the process stopped. The crash
payload also includes `crashedSessionId` in the session attributes and uses
that session's persisted sampling decision. Sending the recovered crash does
not rotate or otherwise change the new live session.

On Android, only the root Flutter engine that owns the process-scoped session
record attempts to read historical `ApplicationExitInfo` records. Other
engines skip recovery so an old crash cannot be emitted with an unrelated live
session. Enable crash reporting on every root-engine entrypoint that may
initialize Faro first. Recovery delivery is asynchronous, so the owning engine
must remain alive until its configured transport accepts the payload. An
already initialized non-owner does not take over recovery when the owner
detaches; a new engine can claim ownership after the previous owner is
destroyed. If native runtime identity is unavailable, Faro does not read or
mark historical exits as handled. A later process launch may recover them if
Android still retains the records and ownership can then be resolved. Android
continues to deduplicate historical exit records.

On iOS, Faro purges the pending PLCrashReporter record after Dart accepts it
for transport. The report uses the configured collector and custom transports,
sampling decision, data collection policy, collector headers, and
`type: crash`; its native signal and code are preserved in
`context.nativeType`. `FaroTransport` uses the collector response to confirm
the handoff. For a custom `BaseTransport`, a completed `send` call counts as
acceptance. Custom transports must complete with an error when they cannot
accept or durably queue the payload; hiding that failure can cause the SDK to
purge the retained native report. A pending iOS report is discarded without
being sent when data collection was disabled at launch.

A recovered crash also carries the battery, power, thermal and network fields
of [Dynamic Device and Network State](#dynamic-device-and-network-state). They
are the **last known values** of the crashed session, not the values at the
moment of the crash. The SDK stores them in the session record when a value
changes, at most once every 30 seconds, so they can be up to 30 seconds
behind. Values do not expire, because a listener-fed value stays true until its
next change. The SDK sends them with the crash of that session only, and
deletes them once the crash is sent or the session record is dropped. A group
that is off in `dynamicDeviceState` is never stored or sent. Nothing is stored
while data collection is disabled. A crash with no stored values, or values
the SDK cannot read, still goes out without the fields. Because the values
live in the session record, they need `persistSession`.

A recovered crash also carries the `meta.app`, `meta.os`, `meta.device` and
`meta.sdk` fields of the crashed session, so an app or OS update since then
does not relabel it. The SDK stores them in the session record when the session
starts. A session saved by an earlier SDK version has none, so its crash uses
the values of the relaunch. `meta.user`, `meta.view` and `meta.page` are never
stored or sent with a recovered crash.

If persistence is active but a recovered crash cannot be matched to a
persisted session, the SDK discards that crash rather than attributing it to
the new live session. If persistence storage is disabled or unavailable after
runtime ownership is established, the SDK cannot recover the prior session
identity and retains the legacy live-session fallback.

**What counts as activity.** Faro classifies telemetry as meaningful work or
passive telemetry. Every item checks session expiry before it is attributed,
but only meaningful work refreshes the 15-minute inactivity window.

| Source | Category | Session effect |
| ------ | -------- | -------------- |
| Pointer interactions observed by `FaroUserInteractionWidget` | Meaningful | Refreshes inactivity |
| Navigation and screen updates from `FaroNavigationObserver` or `setViewMeta` | Meaningful | Refreshes inactivity |
| `startUserAction` | Meaningful | Refreshes inactivity in the foreground or background |
| Spans linked to an active user action | Meaningful | Refreshes inactivity |
| Return to the foreground (`device.app.lifecycle` with `foreground`, from the native lifecycle) | Meaningful | Checks expiry first, then refreshes the valid session |
| `pushEvent`, `pushLog`, `pushError`, and `pushMeasurement` | Passive | Checks expiry but does not refresh inactivity |
| Unmarked HTTP and custom spans | Passive | Checks expiry but does not refresh inactivity |
| Session events, other lifecycle events, asset loads, and automatic vitals | Passive | Checks expiry but does not refresh inactivity |

**App lifecycle.** On Android and iOS, Faro sends the OpenTelemetry
`device.app.lifecycle` event with one attribute, read from the platform in the
plugin's native code rather than from Flutter's `AppLifecycleState`:

- **iOS:** `ios.app.state` is `active`, `inactive`, `foreground`, `background`
  or `terminate`, from the five `UIApplication` notifications.
- **Android:** `android.app.state` is `created` before any activity of the
  process has been visible, `foreground` when the first activity starts and
  `background` when the last one stops. A configuration change is not a
  change.

The first event is the state when the process started observing. After that, an
event is sent only when the state changes, with the time the platform reported
it. On iOS the starting state is `active` or `background`, and `inactive` sends
no starting state: the first change is the first event. So at a foreground
launch an app without scenes, which is `inactive`, sends `active` first, and a
scene-based app sends `background`, then `foreground` and `active`. Otherwise
`inactive` is only sent when the app resigns active. Only `foreground` after
another state counts as a return to the app. Web sends no lifecycle event.

On Android the plugin starts observing from its content provider, before any
activity exists, so a cold start sends `created`. If observation starts later
and can't tell `created` from `background`, no starting state is sent and the
first change is the first event.

A `background` event sends the open batch at once, to every transport at the
same time, so telemetry recorded just before the app is suspended or killed
doesn't wait for the next batch interval. On iOS the plugin holds a
`UIApplication` background task from each `background` until every transport has
finished with every batch sent so far, including one that was already on its
way, so the app isn't suspended first. That includes a `background` recorded
while Faro isn't listening, as when the app launches into the background, the
user leaves during startup, or a push handler's engine that started Faro has
finished: the task is begun when the state is recorded and ends once Faro has
received the state and sent the batch. The task ends after 10 seconds if no
engine has received the state by then. If it ends that way, or runs out, while
the app is in the background and before an engine received the state, after the
app has been in the foreground, later `background` notifications hold none until
Faro listens again. A launch into the background that ends this way, as when a
push handler's engine doesn't start Faro, still holds a task after the user
opens the app. If iOS gives a later `background` no task, the one held covers
it. With offline storage on, the collector has finished once a batch is saved,
and it is delivered from storage; without it, once the collector has answered.
If iOS runs out of background time first, it ends the task and a send may not
complete. When more than one engine sends lifecycle events, the task lasts until
each of them has finished; an engine that stops listening before then leaves the
task to end when iOS runs out of time. Android sends the batches without a
background task, and app extensions hold none.

Use `startUserAction` when application work should explicitly keep a session
active. Network work refreshes inactivity only when its span is linked to that
tracked action. This prevents passive polling, measurements, and SDK
housekeeping from keeping an idle session alive.

`FaroUserInteractionWidget` treats completed taps and drags as meaningful
session activity. It still emits `user_interaction` events only for supported
tap targets. Keeping an app visible without pointer, navigation, or explicit
application activity does not refresh inactivity.

Session expiry is evaluated lazily on the next ingested telemetry item (there is no periodic rotation timer). The triggering telemetry is attributed to the new session.

The Grafana Cloud receiver can also report that a submitted session has
expired by returning `X-Faro-Session-Status: invalid` with its accepted
response. Faro rotates that session immediately. Delayed or duplicate
responses for an older session are ignored, so they cannot rotate the current
session again.

> **Sampling note:** every new session makes an independent sampling decision,
> including sessions created by automatic expiry, receiver invalidation, or
> `resetSession` (see [Session Sampling](#session-sampling)).

---

## User Interaction & Navigation

### Navigation Tracking

For `go_router` apps, prefer `FaroRouterTracker`, including apps without shells.
It also tracks switching back to an already visited `StatefulShellRoute` branch,
where no Navigator route is pushed or popped. For plain `MaterialApp` routes
and `Navigator.push`, use `FaroNavigationObserver()`. Other routers can use the
tracker too, provided their delegate notifies on every visible route change.

Add the Faro Navigator Observer to track plain Navigator screen changes:

```dart
// MaterialApp
MaterialApp(
  navigatorObservers: [FaroNavigationObserver()],
);
```

#### Nested navigators and go_router

This setup tracks navigation, not [experimental Flutter frame counts](#experimental-flutter-frame-counts).
Adding `FaroNavigationObserver` alongside `FaroRouterTracker` does not enable
frame counts on the tracked Navigator.

For `ShellRoute`, `StatefulShellRoute`, or custom pages, use `FaroRouterTracker` to
track the resolved visible route across the whole router. This also covers
switching back to an already visited stateful branch, where no Navigator route
is pushed, popped, or replaced.

Create one tracker after initializing Faro and creating the router:

```dart
// In the State that owns your GoRouter:
late final GoRouter _router;
late final FaroRouterTracker _navigationTracker;

@override
void initState() {
  super.initState();
  _router = GoRouter(
    routes: [
      ShellRoute(
        builder: (context, state, child) => AppShell(child: child),
        routes: [
          GoRoute(path: '/', builder: (_, _) => const HomePage()),
          GoRoute(path: '/about', builder: (_, _) => const AboutPage()),
        ],
      ),
    ],
  );
  _navigationTracker = FaroRouterTracker(
    routeChanges: _router.routerDelegate,
    viewNameExtractor: () {
      // The initial route may not have been resolved yet.
      if (_router.routerDelegate.currentConfiguration.isEmpty) return null;
      return _router.state.fullPath;
    },
  );
}

@override
Widget build(BuildContext context) {
  return MaterialApp.router(routerConfig: _router);
}

@override
void dispose() {
  _navigationTracker.dispose();
  _router.dispose();
  super.dispose();
}
```

Use the same tracker setup with `StatefulShellRoute.indexedStack`; no Faro
observers are needed on its branches for router pages. The SDK accepts
Flutter's `Listenable` interface and a name extractor, so it does not add a
runtime dependency on `go_router`.

Listen to `routerDelegate` and read the resolved `router.state`. Listening only
to `routeInformationProvider` can report requested locations before redirects
finish and does not reliably observe imperative push/pop changes. The tracker
records the initial resolved view and then emits one `view_changed` event per
distinct extracted name, with the previous name in `fromView`.

**Keep `FaroNavigationObserver` next to the tracker.** The tracker sees router
pages, but dialogs, bottom sheets and `Navigator.push` routes never reach the
router. With both in place, each change is recorded once:

```dart
_router = GoRouter(
  observers: [FaroNavigationObserver()],
  routes: [/* ... */],
);
_navigationTracker = FaroRouterTracker(
  routeChanges: _router.routerDelegate,
  viewNameExtractor: () => /* ... */,
);
```

| Route | Recorded by |
|---|---|
| Router page (`GoRoute`, shell and branch pages) | `FaroRouterTracker` |
| Dialog, bottom sheet, `Navigator.push` route | `FaroNavigationObserver` |
| Route on a Navigator outside the tracked router | `FaroNavigationObserver` |

An observer leaves a page to the tracker when the nearest `Router` above its
Navigator has a tracked delegate. This applies to the root, `ShellRoute` and
`StatefulShellBranch` Navigators. Pageless routes use the tracker's view name
for the page side, so `fromView` and `toView` keep one naming style. While a
pageless route is open, the tracker records router changes at the end of the
frame, so popping a router page back to that route gives one event. In debug
builds each observer logs once when it first defers. After the tracker is
disposed, the observers record every route again.

This works for page-based routers like `go_router`, where every router screen
is a `Page`. Pass the delegate the `Router` widget uses, such as
`routerDelegate`. A wrapping `Listenable` or the `routeInformationProvider`
does not match, and observers then keep recording pages too. Routers that push
their screens imperatively also still record twice; use only one of the two
there.

##### A Navigator inside a router page

A router page can host its own `Navigator(pages: ...)`, for example a signup
wizard that changes steps while the URL stays `/signup`. The tracker never sees
those steps, and an observer on that Navigator defers by default. Set
`deferToRouterTracker: false` on that observer:

```dart
Navigator(
  observers: [FaroNavigationObserver(deferToRouterTracker: false)],
  pages: wizardPages,
  onDidRemovePage: _onStepRemoved,
)
```

| `/home` → `/signup` → step 1 → step 2 | Events |
|---|---|
| Default | `/home → /signup` only |
| `deferToRouterTracker: false` | `/home → /signup`, `null → step-1`, `step-1 → step-2` |

The steps use their `RouteSettings.name`. Keep the default everywhere else, so
a leftover observer does not duplicate router pages.

**View naming changes when switching modes.** Plain Navigator mode uses
`RouteSettings.name`. The example above uses stable route patterns from
`_router.state.fullPath`: `/b/item/42` and `/b/item/7` both become `/b/item/:id`.
Navigating between those items emits no additional view event, because the
extracted view name is unchanged. Query parameters and fragments do not affect
these names either. To record concrete locations instead, return
`_router.state.uri.path`; each path parameter value can then create a distinct
view. Applications can also map routes to friendly screen names, or return null
or an empty string to skip a view. Skipping preserves the last tracked view.
All router notifications still refresh session activity and signal activity to
user actions, including skipped or repeated names.

If the extractor throws, tracking skips that view and preserves the previous
name while continuing session and user-action activity tracking. A diagnostic
is logged once per consecutive failure period. Any successful extraction resets
that suppression, so a new failure after recovery is logged again. The initial
read follows the same rules; keeping the readiness guard in the example avoids
an unnecessary startup diagnostic.

Dispose the tracker before its router. Disposal removes Faro's listener without
disposing the router and can safely be called more than once. Create a new
tracker to resume tracking after disposal. Keep the tracker alive for the
router's lifetime; a new tracker does not know about dialogs or
`Navigator.push` routes that are already open.

#### Using Navigator observers on individual shells

Plain `FaroNavigationObserver()` remains supported for applications that use
Navigator routes. If you register separate observers on nested navigators, use
a different observer instance for each Navigator.

In `go_router` 17 and later, shells forward Navigator notifications to the
router's root observers by default. Adding separate shell observers with that
forwarding still enabled duplicates events. To observe a shell separately,
disable forwarding:

```dart
ShellRoute(
  notifyRootObserver: false,
  observers: [FaroNavigationObserver()],
  builder: (context, state, child) => AppShell(child: child),
  routes: [
    // For custom pages, supply stable keys and explicit names:
    GoRoute(
      path: '/about',
      pageBuilder: (context, state) => NoTransitionPage<void>(
        key: state.pageKey,
        name: state.fullPath,
        child: const AboutPage(),
      ),
    ),
  ],
);
```

This setup only tracks Navigator push/pop/replace notifications. It cannot
detect selecting an already built stateful branch. Use `FaroRouterTracker` for
complete stateful tab tracking and consistent transitions between root and shell
screens. Unnamed routes in Navigator mode preserve the previous known view.

### User Interactions Widget

Add the Faro User Interactions Widget at the root level to track user interactions (tap, click, etc.):

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(/* ... */),
  appRunner: () => runApp(
    const FaroUserInteractionWidget(child: MyApp())
  ),
);
```

Interaction tracking skips detached render objects and those that have not
completed layout, including hidden routes created by cold-start deep links.
If hit testing the tap position fails, that tap is not tracked. If coordinate
conversion or paint-bounds lookup fails for a render object, its subtree is
skipped and tracking continues in the remaining subtrees. These best-effort
geometry checks do not interrupt normal tap handling.

### Asset Bundle Tracking

Track asset loading times and sizes. Each asset load sends an `Asset-load` event with the following attributes:

| Attribute  | Description                       | Example                    |
| ---------- | --------------------------------- | -------------------------- |
| `name`     | Asset key (full path)             | `assets/images/logo.png`   |
| `size`     | Size in bytes                     | `24576`                    |
| `duration` | Load time in milliseconds         | `12`                       |

```dart
appRunner: () => runApp(
  FaroAssetTracking(
    child: const FaroUserInteractionWidget(child: MyApp())
  )
),
```

---

## User Actions

Track end-to-end user interactions by grouping all related telemetry (logs, events, exceptions, traces) under a single action context. User actions let you follow complete user journeys and understand exactly what happened during a specific interaction.

### Overview

A user action represents a meaningful user interaction, such as tapping a button, submitting a form, or starting a checkout flow. When a user action is active, all telemetry generated during its lifetime is automatically enriched with action context (`action.name` and `action.id`), making it easy to correlate signals in Grafana.

Only one user action can be active at a time. If you call `startUserAction()` while another action is running, it returns `null`.

### Starting a User Action

```dart
final action = Faro().startUserAction(
  'checkout-flow',
  attributes: {'product': 'premium', 'price': '99.99'},  // optional
  options: StartUserActionOptions(                       // optional
    importance: UserActionConstants.importanceCritical,
  ),
);

// From here, all telemetry (logs, events, HTTP requests, exceptions)
// is automatically tagged with this action
await processCheckout();
// The action ends automatically — no manual cleanup needed
```

### Checking the Active Action

```dart
final action = Faro().getActiveUserAction();
if (action != null) {
  print('Active: ${action.name}, state: ${action.getState()}');
}
```

### Action Lifecycle

User actions follow an automatic lifecycle managed by the SDK:

1. **Started** — The action is created and begins buffering telemetry. A 100ms follow-up timer starts.
2. **Activity resets the timer** — Each qualifying signal (for example: UI
   build/render activity, navigation, or pending operation start)
   resets the 100ms timer, keeping the action alive longer.
3. **Halted** — If there are still pending operations when the 100ms timer
   expires, the action enters a halted state and waits up to 10 seconds for
   them to complete.
4. **Ended** — The action completed successfully. All buffered telemetry is flushed with action context enrichment.
5. **Cancelled** — No qualifying activity occurred within 100ms, or a halted action timed out. Buffered telemetry is flushed _without_ action context.

### What Keeps an Action Alive

The following lifecycle signals are consumed by the controller:

| Signal                            | Source                                     | Effect / Requirement                         |
| --------------------------------- | ------------------------------------------ | -------------------------------------------- |
| UI build/render activity          | Internal monitor                           | Activity signal. Automatic when Faro is initialized |
| Navigation push/pop/replace       | `FaroNavigationObserver`                   | Activity signal. Must be added to `navigatorObservers` |
| HTTP pending operation start      | `HttpTrackingClient` / `FaroHttpOverrides` | `pendingStart`; activity signal. Must be enabled |
| HTTP pending operation end        | `HttpTrackingClient` / `FaroHttpOverrides` | `pendingEnd`; closes a pending operation     |
| Asset/resource load               | `FaroAssetTracking`                        | Activity signal; must wrap widget subtree    |
| Marker-based pending start (span) | Any span with `UserActionConstants.pendingOperationKey: true` | `pendingStart` for custom async work         |
| Marker-based pending end (span)   | Same marker-based span                     | `pendingEnd`; can finish halted action       |

> **Important:** Navigation, HTTP, asset-resource, and marker-based span
> signals are opt-in integrations. UI build/render signals are automatic but
> intentionally bounded to one signal per UI activity burst (burst closes after
> 100ms of UI quiet time), so continuously animating widgets do not keep an
> action alive indefinitely. To disable UI build/render monitoring entirely,
> set `enableUiActivityMonitoring: false` in `FaroConfig`; note that actions
> relying solely on UI rebuilds will then be cancelled.

### Extending a User Action with Custom Pending Spans

If you have custom async work that should keep a user action alive, mark the
span with `UserActionConstants.pendingOperationKey: true`.

```dart
final span = Faro().startSpanManual(
  'db.sync',
  attributes: {
    UserActionConstants.pendingOperationKey: true,
    'sync.type': 'background',
  },
);

try {
  await syncDatabase();
  span.setStatus(SpanStatusCode.ok);
} catch (error, stackTrace) {
  span.setStatus(SpanStatusCode.error, message: error.toString());
  span.recordException(error, stackTrace: stackTrace);
} finally {
  span.end();
}
```

This does not reopen buffering in halted state. Instead, if a marked span
starts while the action is still in `started`, the action can enter `halted`
and wait (up to 10s) for that operation to finish before finalizing.

### Parameters

| Parameter    | Type                      | Description                                                    |
| ------------ | ------------------------- | -------------------------------------------------------------- |
| `name`       | `String`                  | Human-readable name for the action (e.g., `"checkout-button"`) |
| `attributes` | `Map<String, String>?`    | Optional custom attributes attached to the action              |
| `options`    | `StartUserActionOptions?` | Optional configuration (see below)                             |

### StartUserActionOptions

| Property      | Type     | Default         | Description                                                                           |
| ------------- | -------- | --------------- | ------------------------------------------------------------------------------------- |
| `triggerName` | `String` | `"faroApiCall"` | How the action was initiated (e.g., `"pointerdown"`, `"keydown"`, or a custom source) |
| `importance`  | `String` | `"normal"`      | Importance level: `"normal"` or `"critical"`                                          |

### Action States

| State       | Description                                                        |
| ----------- | ------------------------------------------------------------------ |
| `started`   | Action is active, buffering telemetry                              |
| `halted`    | Waiting for pending operations to complete (up to 10s)              |
| `ended`     | Completed successfully — telemetry enriched with action context    |
| `cancelled` | No valid activity detected — telemetry sent without action context |

### Telemetry Enrichment

When a user action ends successfully, all captured telemetry items (events, logs, exceptions) include an `action` field:

```json
{
  "action": {
    "name": "checkout-flow",
    "parentId": "abc123"
  }
}
```

Trace spans created during the action are enriched with span attributes:

- `faro.action.user.name` — the action name
- `faro.action.user.parentId` — the action ID

---

## HTTP Network Tracking

Automatically capture detailed network information:

- **Request Duration**: Complete timing from start to finish
- **Success/Failure Rates**: Track network reliability

```dart
// Must be set before any HTTP calls are made (top of main)
HttpOverrides.global = FaroHttpOverrides(HttpOverrides.current);
```

> **Important**: HTTP tracking only captures requests made from the Flutter/Dart layer (using packages like `http`, `dio`, etc.). Native HTTP calls made directly from Android/iOS code are not tracked.

### HTTP span names and method attributes

Automatically instrumented HTTP spans use the instrumentation scope
`faro-mobile-flutter.http`, with the SDK version as the scope version.
Application spans and WebView lifetime spans use `faro-mobile-flutter`.

The HTTP scope identifies spans whose accompanying event is
`faro.tracing.fetch`. Spans with a nonempty `http.method`
or `http.scheme` also produce fetch events. The `http.request.method`
attribute alone does not classify a span as an HTTP request. Other spans,
including WebView lifetime spans, produce `span.<name>` events.

Automatically instrumented HTTP client spans use the request method as their
name for `GET`, `HEAD`, `POST`, `PUT`, `DELETE`, `CONNECT`, `OPTIONS`, `TRACE`,
`PATCH`, and `QUERY`. For example, a request to `/users/123` using `GET`
produces a span named `GET`. The URL is recorded separately in `url.full`;
URL templates are not supported.

Known method values passed to `open()` or `openUrl()` are normalized to
uppercase, matching Dart's HTTP client. For example, `get` and `GeT` produce
`GET`. When the supplied spelling differs, spans and HTTP events also include
`http.request.method_original` with that spelling. HTTP convenience methods
such as `getUrl()` and `postUrl()` use uppercase verbs.

For other method values passed to `open()` or `openUrl()`, the span name is
`HTTP <method>` and `http.request.method` contains the supplied value, including
its case.

### HTTP span and event attributes

Automatic HTTP instrumentation records spans and `faro.tracing.fetch` events.
Event attribute values are strings. The HTTP span attributes below are strings
except for the integer port and response status.

| Data | Span | HTTP event |
| --- | --- | --- |
| Method | `http.request.method` | `http.method`; also `http.request.method` for known methods |
| Original spelling of a normalized method | `http.request.method_original` | `http.request.method_original` |
| URL | `url.full` (sanitized) | `http.url` (sanitized) |
| Host without port | `server.address` | `http.host` |
| Effective port, including defaults 80/443 | `server.port` (integer) | — |
| Response status | `http.response.status_code` (integer, only with a response) | `http.status_code`; `"0"` for failures without a response |
| Duration | Start and end timestamps | `duration_ns` (nanoseconds) |

Request attributes are available at span start. HTTP events also include
`http.scheme` and `http.user_agent`. After a response arrives, events include
`http.request_size`, `http.response_size` and `http.content_type`. The size
fields represent Content-Length in bytes, with `-1` for unknown lengths.
Events carry trace/span IDs in `trace`, session metadata and optional user-action
context in `action`.

Responses below 400 leave span status UNSET. Responses of 400 or higher set
ERROR and a string response code such as `"404"` in `error.type` on the span and
event, without a code-only status description. An existing error takes precedence.

Transport and response-body failures set span status ERROR and use the exception
type in `error.type`, unless the span already has an error. These failures do
not add exception types to HTTP events. When a response exists, both status-code
attributes contain its actual code, including after a body failure.

### Migrating from the legacy `http_request` event

Before 0.12.0, `HttpTrackingClient` also sent a custom `http_request` event for
every request. That event is no longer emitted. The `faro.tracing.fetch` event
described above carries the same data, so dashboards, alerts and queries that
filter on `http_request` need to switch to `faro.tracing.fetch` and the new
attribute names:

| Legacy `http_request` attribute | `faro.tracing.fetch` replacement |
| --- | --- |
| `method` | `http.method` |
| `url` | `http.url` (now sanitized, see below) |
| `status_code` | `http.status_code` (`"0"` for failures without a response) |
| `request_size` | `http.request_size` |
| `response_size` | `http.response_size` |
| `content_type` | `http.content_type` |
| `duration` (milliseconds) | `duration_ns` (**nanoseconds**: divide by 1,000,000) |
| `eventStart`, `eventEnd` (epoch milliseconds) | Start and end timestamps of the HTTP span in Tempo |
| `trace_id`, `span_id` | `trace.trace_id`, `trace.span_id` (the event's trace context) |

In Loki, `event_name` is structured metadata. Select the stream with
`app_id` (and `kind="event"` when that label is present), then filter
`event_name="faro.tracing.fetch"`.

Event attributes are stored with an `event_data_` prefix, and `.` is
normalized to `_`. `status_code` (`event_data_status_code`) is now
`event_data_http_status_code`. The same prefix applies to
`event_data_http_method`, `event_data_http_url`,
`event_data_http_request_size`, `event_data_http_response_size`, and
`event_data_http_content_type`. `duration` (`event_data_duration`,
milliseconds) is now `event_data_duration_ns`.

`trace_id` and `span_id` are no longer event attributes. Query `traceID`
and `spanID` (also stored as `trace_id` and `span_id`). `eventStart` and
`eventEnd` are not on the log line; use the HTTP span timestamps in Tempo.

The `faro.tracing.fetch` event also adds attributes the legacy event never had,
such as `http.host`, `http.scheme`, `http.user_agent` and `error.type`. Failed
requests that never received a response also produce an event now, with
`http.status_code` set to `"0"`.

### HTTP URL sanitization

HTTP spans (`url.full`), HTTP events (`http.url`) and fallback `network_error`
logs replace URL user information with `REDACTED:REDACTED` and the following
query values with `REDACTED`:

- `X-Amz-Signature`
- `X-Amz-Credential`
- `X-Amz-Security-Token`
- `AWSAccessKeyId`
- `Signature`
- `sig`
- `X-Goog-Signature`
- `token`, `access_token`, `refresh_token`
- `api_key`, `apikey`
- `password`, `client_secret`

Add application-specific names with `FaroConfig.sensitiveHttpQueryParameters`:

```dart
FaroConfig(
  appName: 'shop',
  appEnv: 'production',
  apiKey: 'your-api-key',
  collectorUrl: 'https://collector.example/collect',
  sensitiveHttpQueryParameters: {'customer_code', 'checkout_session'},
)
```

These names **extend** the defaults above. Omitted, `null` or empty input adds
nothing; built-in protections cannot be removed. The config copies the input
into an immutable set, so later changes to the caller's collection have no
effect. Unlike this Faro API, OpenTelemetry's declarative
`sensitive_query_parameters` setting replaces its defaults.

Matching uses exact decoded, case-sensitive query names and covers repeated
parameters. Supply plain names, without URL encoding. For example, `Token`
only matches if explicitly added; `token` is already a default. Matching does
not use substrings or regular expressions. Empty names match explicit empty
query names (`=value`); empty separators are preserved. Invalid UTF-8 names
are left unchanged when they cannot be decoded. Values of matching names are
redacted even if those values are malformed.

Other query parameters retain their encoding, order and repeated values in
Dart's `Uri` representation. The path and fragment keep their original values.
The request sent to the server uses the original URI.

Clients created before initialization use the configured policy for requests
started during or after `Faro.init`. Requests started before init use the
built-in defaults. Each request captures one redacted URL for its span, event
and fallback log. Subsequent `init` calls are ignored; resetting a session does
not change the policy. The testing-only `Faro.resetForTesting` restores the
defaults until the next initialization.

This setting applies to automatic HTTP URL fields. It does not sanitize
arbitrary exception messages, log text, custom attributes or WebView URLs.

---

## Custom Telemetry

### Custom Events

```dart
Faro().pushEvent('purchase_completed', attributes: {
  'product_id': '123',
  'price': '29.99',
  'category': 'premium',
});
```

> **Note**: For typed attributes (int, double, bool), use distributed tracing spans instead — see [Distributed Tracing](#distributed-tracing).

### Custom Logs

```dart
Faro().pushLog(
  "User completed onboarding",
  level: LogLevel.info,
  context: {"user_type": "premium", "onboarding_version": "v2"},
);
```

**Available Log Levels:**

- `LogLevel.trace` - Very detailed diagnostic information
- `LogLevel.debug` - Debugging information
- `LogLevel.info` - Informational messages
- `LogLevel.log` - Generic log messages
- `LogLevel.warn` - Warning messages
- `LogLevel.error` - Error messages

### Custom Measurements

```dart
Faro().pushMeasurement(
  {'checkout_duration_ms': 4500, 'items_count': 3},
  'checkout_metrics',
);
```

### Automatic Trace Correlation

When you push a log, event, exception, or measurement while a span is active,
the SDK automatically stamps the signal with the active span's `trace_id` and
`span_id`. This lets you jump from a log line straight to its trace in Grafana,
following the OpenTelemetry logs data model.

```dart
await Faro().startSpan('checkout', (span) async {
  // No trace argument needed — the active span is picked up automatically.
  Faro().pushLog('Payment authorized', level: LogLevel.info);
  Faro().pushEvent('payment_authorized');
  Faro().pushMeasurement({'amount': 29.99}, 'payment');
});
```

Correlation applies to signals emitted inside a `startSpan()` callback (the
active span is tracked per zone). Signals pushed with no active span carry no
trace context.

To attach or override the span context explicitly, pass a `FaroSpanContext`.
An explicit `spanContext` always takes precedence over the active span:

```dart
Faro().pushLog(
  'Correlated with a specific span',
  level: LogLevel.info,
  spanContext: FaroSpanContext(traceId: myTraceId, spanId: mySpanId),
);
```

If you already hold a `Span`, use its `spanContext` getter:

```dart
Faro().pushLog(
  'Correlated with a span I have a reference to',
  level: LogLevel.info,
  spanContext: span.spanContext,
);
```

### Capturing Event Duration

Use distributed tracing spans to capture operation duration:

```dart
await Faro().startSpan('checkout_duration', (span) async {
  span.setAttribute('result', 'success');
  await completeCheckout();
});
```

> **Deprecated**: `markEventStart()` / `markEventEnd()` are legacy APIs and
> will be removed in a future major version. Use `startSpan()` (or
> `startSpanManual()` when you need manual lifecycle control) instead.
>
> If your goal is to correlate all telemetry for a user interaction, use
> `startUserAction()` as an alternative.

---

## Distributed Tracing

Create detailed traces of operations across your app with automatic parent-child span relationships.

### Automatic Span Management (Recommended)

Use `startSpan()` for most tracing needs — it automatically handles span lifecycle and error reporting:

```dart
// Basic span creation with typed attributes
// Errors are handled automatically — the span status is set to error
// and the exception is recorded, so no manual try/catch needed
final result = await Faro().startSpan('process_order', (span) async {
  span.addEvent('Validation started');
  final order = await validateAndSubmitOrder(cart);
  return order.id;
}, attributes: {
  'cart_size': 3,                 // int — enables numeric queries
  'express_delivery': true,       // bool
});

// Nested spans are automatically linked
await Faro().startSpan('parent_operation', (parentSpan) async {
  parentSpan.setAttributes({
    'operation_id': 123,          // int
    'priority': 'high',           // String
  });

  final data = await fetchData();

  return await Faro().startSpan('child_operation', (childSpan) async {
    childSpan.setAttributes({
      'data_size': data.length,   // int — preserves type for querying
      'processing_rate': 0.95,    // double
    });
    return await processData(data);
  });
});

// Manual parent span — useful for custom span hierarchies
final rootSpan = Faro().startSpanManual('batch_operation');

final futures = items.map((item) =>
  Faro().startSpan('process_item', (span) async {
    span.setAttribute('item_id', item.id);
    return await processItem(item);
  }, parentSpan: rootSpan) // <-- explicitly sets parent span
);

final results = await Future.wait(futures);
rootSpan.end(); // Don't forget to end the manual span
```

### Custom Span Error Handling

By default, when the body passed to `startSpan` throws, the SDK automatically:
- Sets the span status to error with `span.setStatus(SpanStatusCode.error)`
- Records the exception with `span.recordException(error, stackTrace: stackTrace)`
- Rethrows the exception

You can customize this behaviour using `SpanExceptionOptions`, either globally
via `FaroConfig` or per-span. Per-span options are **merged** with global
configuration — only the fields you explicitly set in a per-span call override
the global values; omitted fields inherit from the global config:

**Global configuration:**

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    appName: 'MyApp',
    appEnv: 'production',
    apiKey: 'key',
    collectorUrl: 'https://...',
    spanExceptionOptions: SpanExceptionOptions(
      recordException: true,
      setStatusOnException: true,
      exceptionSanitizer: (error, stackTrace) {
        return SanitizedSpanException(
          type: error.runtimeType.toString(),
          message: 'Sanitized error',
          statusDescription: 'Operation failed',
        );
      },
    ),
  ),
  appRunner: () => runApp(MyApp()),
);
```

**Per-span override (merged with global):**

```dart
// Global config has exceptionSanitizer configured.
// This per-span override only changes recordException — the sanitizer
// is inherited from global config automatically.
await Faro().startSpan(
  'checkout',
  (span) async => processCheckout(),
  exceptionOptions: const SpanExceptionOptions(recordException: false),
);
```

Note: per-span cannot explicitly clear a globally-configured
`exceptionSanitizer` — passing `exceptionSanitizer: null` is indistinguishable
from not setting it. To disable sanitization for a span, configure separate
per-span options or update the global config.

**Disable all automatic error handling:**

```dart
await Faro().startSpan(
  'my-operation',
  (span) async {
    try {
      await riskyOperation();
    } catch (error, stackTrace) {
      // Handle errors manually
      span.setStatus(SpanStatusCode.error, message: 'Custom message');
      span.recordException(error, stackTrace: stackTrace);
      rethrow;
    }
  },
  exceptionOptions: const SpanExceptionOptions(
    recordException: false,
    setStatusOnException: false,
  ),
);
```

> **Note**: The exception is always rethrown regardless of options. The options
> control span-level error recording, not application-level error handling.

**Sanitizer failure handling:**

> If the `exceptionSanitizer` callback throws, the SDK swallows the sanitizer
> error silently (to prevent it from masking the original exception), but still
> marks the span status as error with a generic description (`'exception
> sanitizer failed'`). No exception details are recorded to prevent PII
> leakage.

### Manual Span Control

Use `startSpanManual()` when you need precise control over span lifecycle:

```dart
final span = Faro().startSpanManual('background_task',
  attributes: {'task_id': 123});

try {
  await performLongRunningTask();
  span.setStatus(SpanStatusCode.ok);
} catch (e) {
  span.setStatus(SpanStatusCode.error, message: e.toString());
  span.addEvent('Task failed', attributes: {'error': e.toString()});
} finally {
  span.end(); // Always remember to end manual spans
}
```

### Active Span Access

Access the currently active span from anywhere in your code:

```dart
void logImportantEvent(String message) {
  final activeSpan = Faro().getActiveSpan();
  if (activeSpan != null) {
    activeSpan.addEvent('important_event',
      attributes: {'message': message});
  }
}

// Usage within a traced operation
await Faro().startSpan('main_operation', (span) async {
  await doSomeWork();
  logImportantEvent('Work completed'); // Adds event to active span
});
```

### Timer & Async Callback Behavior

When using `startSpan()`, the `contextScope` parameter controls how timer and stream callbacks relate to the parent span.

#### Default: Timer Callbacks Start New Traces

By default (`ContextScope.callback`), spans are deactivated from context when the callback completes. Timer or stream callbacks that fire _after_ the callback has completed will start their own independent traces:

```dart
await Faro().startSpan('parent-operation', (parentSpan) async {
  Timer.periodic(Duration(seconds: 30), (_) {
    // Starts a NEW trace because parent was deactivated when callback ended
    Faro().startSpan('periodic-check', (span) async {
      await performHealthCheck();
    });
  });

  await doMainWork();
}); // Parent span deactivated here
```

#### Keeping Span Active for Timer Callbacks

If you want timer callbacks to inherit the parent span (same trace), use `ContextScope.zone`:

```dart
await Faro().startSpan('long-running-operation', (parentSpan) async {
  Timer.periodic(Duration(seconds: 5), (_) {
    Faro().startSpan('progress-update', (span) async {
      await reportProgress(); // Same traceId as parent
    });
  });

  await doWork();
}, contextScope: ContextScope.zone);
```

#### Explicit New Trace with Span.noParent

For explicit control, use `Span.noParent` to start a fresh trace regardless of context:

```dart
Faro().startSpan('independent-operation', (span) async {
  await doSomething();
}, parentSpan: Span.noParent); // Always starts new trace
```

#### Summary

| Scenario                          | Result                            |
| --------------------------------- | --------------------------------- |
| Default (`ContextScope.callback`) | Timer callbacks → new trace       |
| `ContextScope.zone`               | Timer callbacks → child of parent |
| `parentSpan: Span.noParent`       | Always new trace (explicit)       |

The `parentSpan` parameter supports three values:

- **Not provided / null**: Uses active span from zone context
- **`Span.noParent`**: Explicitly starts a new root trace
- **Specific `Span` instance**: Uses that span as parent

### Span Operations

```dart
// Add typed attributes — supports String, int, double, and bool
span.setAttribute('key', 'string value');
span.setAttribute('count', 42);                    // int
span.setAttribute('price', 19.99);                // double
span.setAttribute('is_active', true);             // bool

// Set multiple typed attributes at once
span.setAttributes({
  'user_id': 'user-123',           // String
  'account_count': 5,              // int
  'balance': 1234.56,              // double
  'is_premium': true,              // bool
});

// Add events with typed attributes
span.addEvent('Processing started');
span.addEvent('Checkpoint reached', attributes: {
  'progress': 50,                  // int
  'completion_rate': 0.5,          // double
  'on_track': true,                // bool
});

// Set span status (startSpan() handles this automatically)
span.setStatus(SpanStatusCode.ok);
span.setStatus(SpanStatusCode.error, message: 'Something went wrong');

// Record exceptions
span.recordException(exception, stackTrace: stackTrace);

// Access the W3C traceparent header value (for custom trace propagation)
final traceparent = span.traceparent;
// e.g. '00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01'
```

> **Typed Attributes**: Span attributes preserve their original types (int, double, bool, String) when sent via OTLP. This enables proper numeric querying and bucketing in Grafana/Tempo — for example, you can filter traces where `account_count > 10` or create histograms of `balance` values.

### Span Features

- **Automatic Session Tracking**: All spans include session IDs for correlation
- **Zone-based Context**: Proper parent-child relationships across async boundaries
- **Error Handling**: Automatic span status updates when exceptions occur
- **Custom Error Handling**: Control how exceptions are recorded on spans via
  `SpanExceptionOptions` — configure globally or per-span with sanitization,
  selective recording, and status control
- **Typed Attributes**: Add business context with preserved types (int, double, bool, String) — enables numeric querying and bucketing in Grafana
- **Event Logging**: Record important events within span timelines with typed attributes

---

## WebView Tracing

When your Flutter app opens a web page in a WebView, `FaroWebViewBridge` propagates the distributed trace and session context across the boundary so the web app's telemetry appears as part of the same user journey.

### How It Works

1. **Flutter → Web**: `instrumentedUrl()` appends `traceparent`, `session.parent_id`, and `session.parent_app` as query parameters. The web app reads these to continue the trace and identify the originating mobile session. By default the bridge starts a span of its own to propagate; pass `span:` to propagate a span your app already holds instead.
2. **Web → Flutter**: The web app sends its Faro session ID back (e.g. via a JavaScript channel). You call `linkChildSession()` to push a `session.linked` event that correlates the two sessions.
3. **Span lifecycle**: Call `end()` when the WebView is dismissed so the span duration reflects how long the user spent in the WebView. If you passed your own span, end it yourself — the bridge never ends a span it did not create.

### Basic Usage

```dart
import 'package:faro/faro.dart';

final bridge = FaroWebViewBridge();

// 1. Decorate the URL and start the WebView span
final url = bridge.instrumentedUrl(Uri.parse('https://my-web-app.com/login'));
webViewController.loadRequest(url);

// 2. When the web app sends back its session info (e.g. via JS channel):
bridge.linkChildSession(sessionId: webSessionId, appName: webAppName);

// 3. When the WebView is dismissed (typically in dispose()):
bridge.end();
```

### Full Widget Example

```dart
class MyWebViewPage extends StatefulWidget {
  const MyWebViewPage({required this.url, super.key});
  final Uri url;

  @override
  State<MyWebViewPage> createState() => _MyWebViewPageState();
}

class _MyWebViewPageState extends State<MyWebViewPage> {
  late final WebViewController _controller;
  late final FaroWebViewBridge _bridge;

  @override
  void initState() {
    super.initState();
    _bridge = FaroWebViewBridge();
    final instrumentedUrl = _bridge.instrumentedUrl(widget.url);

    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel('MyBridge', onMessageReceived: (msg) {
        final data = jsonDecode(msg.message) as Map<String, dynamic>;
        if (data['type'] == 'faro_session') {
          _bridge.linkChildSession(
            sessionId: data['session_id'] as String,
            appName: data['app_name'] as String?,
          );
        }
      })
      ..loadRequest(instrumentedUrl);
  }

  @override
  void dispose() {
    _bridge.end();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(body: WebViewWidget(controller: _controller));
  }
}
```

### Propagating a Span Your App Owns

The default flow works well when the WebView is opened once and the bridge span matches the WebView lifetime. If your app already tracks the WebView with its own span — for example one that also covers setup work before the load, or a WebView that reloads several URLs — pass that span to `instrumentedUrl()` and it becomes the propagated trace context:

```dart
final webViewSpan = Faro().startSpanManual('webview.lifecycle');
final bridge = FaroWebViewBridge();

// Every call injects the same traceparent, so the whole WebView session
// stays in one trace.
controller.loadRequest(bridge.instrumentedUrl(loginUrl, span: webViewSpan));
controller.loadRequest(bridge.instrumentedUrl(profileUrl, span: webViewSpan));

// You own the span, so you end it — bridge.end() will not.
webViewSpan.setStatus(SpanStatusCode.ok);
webViewSpan.end();
```

The bridge reads only the `traceparent` from your span. It sets no attributes, no status, and never ends it, so nothing the bridge does can truncate a span that has to outlive a single load. Add the request context you want yourself, for example `span.addEvent('webview.url_loaded', attributes: {'url.full': url.toString()})`.

Ownership is what decides lifecycle: `end()` and the superseding behaviour of repeated `instrumentedUrl()` calls apply only to spans the bridge created.

### API Reference

#### `instrumentedUrl(Uri url, {String spanName = 'WebView', Span? span})`

Returns a new `Uri` with three query parameters appended:

| Parameter           | Description                                    |
| ------------------- | ---------------------------------------------- |
| `traceparent`       | W3C Trace Context header for trace propagation |
| `session.parent_id` | The current Flutter Faro session ID            |
| `session.parent_app`| The Flutter app name from Faro config          |

Without `span`, starts a manual span named `spanName` (default `'WebView'`) and propagates it. If called while a previous bridge-created span is still active, that span is ended with an error status.

With `span`, propagates that span's `traceparent` and leaves the span untouched — `spanName` is ignored, and ending the span is up to you.

#### `linkChildSession({required String sessionId, String? appName})`

Pushes a `session.linked` event with attributes:

| Attribute           | Description                          |
| ------------------- | ------------------------------------ |
| `session.child_id`  | The web app's Faro session ID        |
| `session.child_app` | The web app's name (optional)        |

The parent session info is automatically included via Faro's session context on the event.

#### `end({SpanStatusCode status = SpanStatusCode.ok, String? message})`

Ends the WebView span the bridge created. Safe to call multiple times or without a prior `instrumentedUrl()` call. Does nothing when `instrumentedUrl()` was given a `span` — that span belongs to your app.

### Web-Side Setup

The web app needs to read the query parameters from the URL. For a Faro Web SDK app, read `traceparent` and set it as the root OpenTelemetry context, and read `session.parent_id` / `session.parent_app` to store as session attributes.

See `example/webview_demo/` in this repository for a complete React reference implementation.

### Session Correlation in Grafana

The bidirectional session linking enables lookups in both directions:

| Starting from       | How to find the linked session                                                  |
| ------------------- | ------------------------------------------------------------------------------- |
| Web session         | Filter on `session.parent_id` attribute to find the originating mobile session  |
| Mobile session      | Look for `session.linked` events; read `session.child_id` for spawned web sessions |

---

## Configuration Reference

### Batching Configuration

Telemetry is batched and sent to the server in a single request. Configure the batch size and send interval:

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    batchConfig: BatchConfig(
      payloadItemLimit: 30,                           // default: 30
      sendTimeout: const Duration(milliseconds: 300), // default: 300ms
      enabled: true,                                  // default: true
    ),
    // ...
  ),
  appRunner: () => runApp(const MyApp()),
);
```

### Max In-Flight Requests

Controls the maximum number of simultaneous HTTP requests to the collector. If the limit is reached, new telemetry payloads are dropped until an in-flight request completes. This prevents flooding the network when large bursts of telemetry are generated.

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    maxBufferLimit: 30, // default: 30
    // ...
  ),
  appRunner: () => runApp(const MyApp()),
);
```

### Custom Session Attributes

Add custom attributes to all session data. These attributes are merged with the automatically collected default attributes (SDK version, Dart version, device info, etc.):

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    sessionAttributes: {
      'team': 'mobile',
      'department': 'engineering',
      'environment': 'production',
      'cost_center': 1234,           // int — preserved for numeric queries
      'is_beta_user': true,          // bool — preserved as boolean
    },
    // ...
  ),
  appRunner: () => runApp(const MyApp()),
);
```

**Notes:**

- Custom attributes are merged with default attributes (like `device_os`, `device_model`, etc.)
- Default attributes take precedence if there are naming conflicts
- Session attributes are included in all telemetry data (logs, events, exceptions, traces)
- **Type handling**: Session attributes support typed values (String, int, double, bool):
  - **Faro session** (`meta.session.attributes`): Values are stringified per Faro protocol requirements
  - **Span resources** (`resource.attributes`): Types are preserved (int, double, bool, String), enabling numeric queries and filtering in trace backends

### Session Sampling

Control what percentage of sessions send telemetry data. Useful for managing costs and reducing traffic for high-volume applications.

#### Fixed Sampling Rate

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    sampling: SamplingRate(0.5), // Sample 50% of sessions (default: 100% if omitted)
    // ...
  ),
  appRunner: () => runApp(const MyApp()),
);
```

| Sampling            | Behavior                                       |
| ------------------- | ---------------------------------------------- |
| Not provided        | All sessions sampled (default — send all data) |
| `SamplingRate(1.0)` | All sessions sampled (100%)                    |
| `SamplingRate(0.5)` | 50% of sessions sampled                        |
| `SamplingRate(0.1)` | 10% of sessions sampled                        |
| `SamplingRate(0.0)` | No sessions sampled (no data sent)             |

#### Dynamic Sampling

Use `SamplingFunction` for dynamic sampling decisions based on session context:

```dart
Faro().runApp(
  optionsConfiguration: FaroConfig(
    appName: 'MyApp',
    appEnv: 'production',
    apiKey: 'xxx',
    collectorUrl: 'https://...',
    sampling: SamplingFunction((context) {
      // Sample all beta users
      if (context.meta.user?.attributes?['role'] == 'beta') {
        return 1.0;
      }
      // Sample 10% of production sessions
      if (context.meta.app?.environment == 'production') {
        return 0.1;
      }
      // Sample all in development
      return 1.0;
    }),
  ),
  appRunner: () => runApp(const MyApp()),
);
```

The function runs synchronously whenever a new session starts. Keep it fast and
side-effect free; use values already available in the sampling context or
locally cached configuration.

**How it works:**

- A fresh sampling decision is made when each session starts
- Automatic expiry, receiver invalidation, and [`resetSession`](#session-lifecycle--rotation) each start a new sampling window
- When a session is not sampled, all telemetry (events, logs, exceptions, measurements, traces) is silently dropped
- A debug log is emitted when a session is not sampled, for transparency during development
- Invalid return values (< 0.0 or > 1.0) are clamped to the valid range

**Available context:**

| Property           | Access Pattern                     | Description                              |
| ------------------ | ---------------------------------- | ---------------------------------------- |
| Session ID         | `context.meta.session?.id`         | Unique session identifier                |
| Session attributes | `context.meta.session?.attributes` | Custom sessionAttributes from config     |
| User ID            | `context.meta.user?.id`            | User ID (from initialUser or persisted)  |
| User attributes    | `context.meta.user?.attributes`    | Custom user attributes                   |
| App name           | `context.meta.app?.name`           | App name from config                     |
| App environment    | `context.meta.app?.environment`    | App environment from config              |
| App version        | `context.meta.app?.version`        | App version (from config or PackageInfo) |
| SDK version        | `context.meta.sdk?.version`        | Faro SDK version                         |

**Notes:**

- Sampling is head-based: each new session makes one decision that remains fixed
  until the next rotation
- `SamplingFunction` receives the new session ID and its `previousSession`
  attribute when a rotation links it to an earlier session

**Use cases:**

- Sample all beta testers while sampling only 10% of regular users
- Different sampling rates per environment (100% in dev, 10% in production)
- A/B testing with different sampling for different user segments
- Sampling based on custom session attributes (team, feature flags, etc.)
- Remote-controlled sampling via feature flags — fetch your sampling rate from a remote config service at startup and pass it to `SamplingRate()` or use it inside a `SamplingFunction`

### Data Collection Control

Enable or disable data collection at runtime. This setting is automatically persisted across app restarts.

```dart
// Check current state
bool isEnabled = Faro().enableDataCollection;

// Disable data collection (automatically persisted)
Faro().enableDataCollection = false;
```

**Persistence behavior:**

- **Default State**: Data collection is enabled by default on first app launch
- **Automatic Persistence**: Any changes are automatically saved to device storage
- **Cross-Session**: The setting persists across app restarts, device reboots, and app updates
- **Storage**: Uses SharedPreferences on both iOS and Android

**Use cases:**

- **Privacy Controls**: Allow users to opt-out of data collection
- **Compliance**: Meet regulatory requirements for data collection consent

---

## Offline Support

Persistent delivery is opt-in. Turn it on with `FaroConfig.offlineStorage`.
The primary collector then saves each batch before sending it, including while
the device appears online:

```dart
await Faro().runApp(
  optionsConfiguration: FaroConfig(
    // ...
    offlineStorage: const OfflineStorageConfig(
      enabled: true,
      maxAge: Duration(days: 3), // the defaults
      maxCount: 5000,
      maxBytes: 10 * 1024 * 1024,
    ),
  ),
  appRunner: () => runApp(const MyApp()),
);
```

The primary collector is the `FaroTransport` created from `collectorUrl`, or
the first one in `FaroConfig.transports`. Custom transports and additional
collectors keep receiving live batches, but never receive saved batches. The
option is ignored on web, where the collector sends each batch directly.

Each completed batch is JSON-encoded, written to a temporary file, flushed and
renamed into the outbox before its HTTP request starts. A successful save
means the batch is on disk; it does not mean the collector has already
accepted it. The outbox lives in a `faro-outbox` folder in the app's
Application Support directory, which users cannot browse even when the host
app enables iOS file sharing. Each process has its own subfolder. When
offline storage is on, the previous `rum_log.json` cache in the Documents
directory is imported before delivery. Interrupted imports use deterministic
file names so importing again does not create extra copies.

Only the Flutter engine that owns the process-scoped
[session record](#session-lifecycle--rotation) saves and delivers batches. Other
engines in the same process, such as a headless engine, send their batches
directly. On Android, an engine whose runtime identity is unavailable also
sends directly.

Each saved batch remembers the collector URL and API key it was saved for,
including an API key set through a custom `x-api-key` header.
**Batches saved for a different collector are discarded** rather than sent,
for example after an app update changes `collectorUrl`. A retry wait requested
by a different collector does not apply either.

If a batch cannot be saved, for example because the disk is full or the batch
is larger than `maxBytes`, the collector makes one direct attempt instead,
unless it is currently honoring a retry wait. Nothing is on disk in that case,
so the direct attempt cannot create a duplicate.

**`OfflineTransport` is deprecated.** Adding it to `Faro().transports` still
works: it turns offline storage on, using its `maxCacheDuration` as `maxAge`.
Faro reads it once in `init`, so add it before calling `init`; added later it
has no effect. It no longer receives batches itself, and there is nothing to
dispose. Move to `FaroConfig.offlineStorage` before it is removed in a future
release.

If offline storage is off but batches were saved by an earlier launch with it
on, they are delivered once on the next start and the folder is then removed.
Turning offline storage off does not delete them. A `rum_log.json` file is only
read while offline storage is on, so it is left alone otherwise.

| Delivery outcome | Saved batch |
| --- | --- |
| HTTP 2xx | Removed after collector acceptance |
| HTTP 4xx other than 408 and 429 | Permanently dropped |
| HTTP 408, 429 or 5xx | Retained for retry |
| Network error, timeout, or full transport buffer | Retained for retry |
| Other unsuccessful HTTP responses | Retained for retry |

**Permanent rejections are dropped**, including authentication failures such
as 401 and 403. Fixing credentials later does not recover already dropped
batches.

Retries use exponential backoff with equal jitter: the first wait is between
0.5 and 1 second; the upper bound doubles after each failure, up to one
minute. `Retry-After` supports seconds and HTTP dates and can extend that wait
beyond the backoff cap, up to one hour. Later server deadlines are limited to
one hour, including a deadline already saved by an earlier launch. The
collector-wide deadline is persisted, so a new batch, reconnect, foreground
transition or restart does not bypass it. A successful send resets the failure
count and continues draining the backlog.

Delivery is attempted after initialization, on connectivity restoration, on
foregrounding, and when the retry timer fires. Connectivity is a scheduling
hint, not a prerequisite for saving or attempting a batch. There is one active
drain; slow HTTP requests do not hold the storage lock. Initialization does
not wait for HTTP delivery. Mobile timers cannot run while the process is
killed and may be suspended in the background; startup and foregrounding
resume work.

Each outbox attempt times out after 30 seconds, and its connection is closed
then, so a collector that never answers does not leave connections open.

All storage limits must be positive. Debug builds assert this for `maxCount`
and `maxBytes`. Otherwise, if any limit is zero or negative, `init` logs a
warning and uses the default limits, so a bad value never stops the app from
starting.

**Retention is bounded by default:** 5,000 batches, 10 MiB of encoded batch
files including their envelopes, and three days of age. Limits are enforced when
adding batches, during recovery and during drain attempts, including retry
waits. Expired batches are removed first; capacity pressure evicts the oldest
batches after the replacement file commits. A failed replacement write leaves
the previously committed batches intact. Limits can temporarily be exceeded
by one batch between commit and pruning; startup also enforces the limits.
If evicting older batches fails after a batch commits, that batch still counts
as saved, so it is not sent twice, and eviction is retried by the next save,
drain or startup. A batch larger than the byte limit cannot be saved and gets
one direct attempt instead. Temporary write files and the small retry-state
file are outside the committed-batch byte limit.

Corrupt records are discarded without preventing valid records from being
delivered. A file that cannot be read is retained for a later drain attempt
while readable batches continue. Failed startup reads are retried once per
drain without rescanning readable files. Retention of inaccessible files is
enforced once they can be read again.

Payloads retain their original timestamps, user, session and device metadata.
Only the first attempt of a newly queued batch belonging to the current
session can apply receiver invalidation to that session. Historical replay
does not invalidate the live session. Recovered iOS crashes with a retained
native report keep their existing native retry ownership rather than also
entering the outbox. Android recovered crashes have no retained native copy,
so they are saved in the outbox, with the same single direct attempt if saving
fails. That attempt cannot guarantee delivery if the collector is also
unavailable.

Disabling data collection cancels retries and requests removal of saved
telemetry, including the legacy cache. Initialization also discards saved
telemetry when collection is disabled, including when it is disabled while
`init` is still running, and even when offline. Re-enabling
collection right after `init`, for example from a consent flow, waits for that
removal, so telemetry saved before the opt-out is never sent.

This provides durable retries within the retention limits, not exactly-once
delivery. If the collector accepts a batch and the process terminates before
its file is deleted, that batch can be delivered again. Events still in the
open in-memory batch, interrupted disk writes, storage failures, and retention
eviction remain possible loss cases. Removing app data or uninstalling also
removes the outbox.

---

## Data Destinations

Your Faro telemetry data can be sent to:

- **Grafana Cloud Frontend Observability**: Purpose-built RUM visualization
- **Grafana Alloy**: Self-hosted collection and forwarding

---

## Need Help?

- Review how the example app uses Faro in the [`/example`](../example/) directory
- Visit [Grafana's Frontend Observability docs](https://grafana.com/docs/grafana-cloud/monitor-applications/frontend-observability/) for more information
