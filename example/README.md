# Faro SDK Example

This example demonstrates how to integrate and use the Grafana Faro SDK in a Flutter application.

## Android build tools

Use the repository's [pinned Flutter SDK](../.fvmrc) to build the example.
Android Gradle Plugin and Kotlin versions are defined in
[`android/settings.gradle`](android/settings.gradle); the Gradle version is in
[`gradle-wrapper.properties`](android/gradle/wrapper/gradle-wrapper.properties).
The example keeps Flutter's legacy Kotlin and Android DSL compatibility flags
in [`android/gradle.properties`](android/gradle.properties) while its dependencies
migrate.

These settings configure this example app. Apps depending on `faro` retain
their own build configuration; the SDK's configuration is in
[`../android/build.gradle`](../android/build.gradle).

## Architecture

This example app follows a **feature-based architecture** with clear separation of concerns. When adding new features, follow the patterns established in the `tracing` feature.

### Feature Structure

Each feature should be organized as follows:

```
lib/features/<feature_name>/
├── domain/           # Business logic and services
│   └── <feature>_service.dart
├── models/           # Data models (DTOs, entities)
│   └── <model>.dart
└── presentation/     # UI layer
    ├── <feature>_page.dart
    └── <feature>_page_view_model.dart
```

### State Management (Riverpod)

We use **Riverpod** with a ViewModel pattern that separates UI state from actions:

- **UiState class**: Immutable data class (with Equatable) containing all UI state
- **Actions interface**: Defines all user actions the page can perform
- **ViewModel**: Implements actions and manages state, delegates to services
- **Two providers**: `uiStateProvider` for reactive state, `actionsProvider` for user interactions

See `lib/features/tracing/` for the reference implementation.

## Setup

1. Get your Grafana Cloud Faro collector URL

2. There are two ways to configure the Faro collector URL:

   ### Option 1: Using api-config.json (Recommended)

   a. Copy the example config file and add your collector URL:

   ```bash
   cp api-config.example.json api-config.json
   ```

   Then edit `api-config.json` with your actual collector URL:

   ```json
   {
     "FARO_COLLECTOR_URL": "https://your-collector-url"
   }
   ```

   OR run the provided script to create it:

   ```bash
   // From the root of the repo
   FARO_COLLECTOR_URL=https://your-collector-url ./tool/create-api-config-file.sh
   ```

   b. Run the example app with:

   ```bash
   flutter run --dart-define-from-file api-config.json
   ```

   ### Option 2: Using direct dart-define

   Run the example app with the environment configuration directly:

   ```bash
   flutter run --dart-define=FARO_COLLECTOR_URL=https://your-collector-url
   ```

   ### Option 3: Helper scripts (Quick run)

   For a faster CLI workflow, three helper scripts live in `tool/`:

   ```bash
   ./tool/list-devices.sh                      # connected devices + available emulators
   ./tool/launch-emulator.sh <emulator-id>     # boot an emulator and wait for it
   ./tool/run-example.sh -d <device-id>        # run the example app
   ```

   `run-example.sh` uses `example/api-config.json` and forwards any extra args
   to `flutter run`, e.g. `./tool/run-example.sh -d emulator-5554 --release`.

### Troubleshooting: iOS SwiftPM build fails with a package identity error

If `flutter build ios` / `flutter run` on iOS fails with:

```
unable to override package 'faro' because its identity 'faro-flutter-sdk'
doesn't match override's identity (directory name) 'faro'
```

your repository is checked out in a folder whose name isn't `faro`. Swift
Package Manager derives a package's identity from its directory name, and this
package is named `faro`. Rename the repository folder to `faro` (or clone into
one), then regenerate:

```bash
flutter clean && flutter pub get
```

This only affects local development (path/git checkouts) because the example
depends on the SDK via a path override; apps that depend on `faro` from pub.dev
are unaffected. This is a known Swift Package Manager behavior: a package's
identity is derived from its directory name.

## Features Demonstrated

The example app showcases various Faro SDK features:

### Network Monitoring

- HTTP GET/POST requests with success and failure scenarios
- Automatic tracking of network requests

### Error Tracking

- Error and exception handling
- Custom error reporting
- ANR (Application Not Responding) detection

### Performance Monitoring

- Custom measurements
- Event duration tracking
- CPU and memory usage monitoring
- App startup time tracking

### Custom Events

- Custom event logging
- Custom measurements
- Warning level logs

### Navigation Tracking

- Automatic page view tracking
- Navigation observer integration

### WebView Tracing

- Open a React app in a WebView using `FaroWebViewBridge` which appends
  `traceparent`, `session.parent_id`, and `session.parent_app` query params
- Two span ownership models: the bridge's own `WebView` span, or a span
  the app owns and passes in to keep the `traceparent` stable across reloads
- The web app continues the native trace when making HTTP requests
- The web app reports its own Faro session ID back to Flutter, which
  calls `bridge.linkChildSession()` to push a `session.linked` event
  with `session.child_id` and `session.child_app` attributes
- Verify in Grafana Tempo that Flutter and React spans share one trace
- See [WebView Tracing Feature](#webview-tracing-feature) for setup instructions

## Implementation Details

Key implementation features shown in this example:

1. SDK Initialization
   - Proper configuration setup
   - Environment-based collector URL
   - Offline storage configuration

2. Widget Integration
   - FaroUserInteractionWidget usage
   - FaroNavigationObserver setup
   - FaroAssetTracking integration

3. Error Handling
   - Exception capture
   - Error boundary setup
   - ANR detection configuration

## QA Smoke Test Configuration

The example app supports optional QA dart-define keys that inject session
attributes and an initial user at startup, removing the need to patch
source code for automated smoke tests.

| Key | Type | Purpose |
|-----|------|---------|
| `FARO_QA_RUN_ID` | string | Adds `qa_run_id` to session attributes |
| `FARO_QA_INITIAL_USER_JSON` | stringified JSON | Sets the initial `FaroUser` |

All keys are optional. When absent or empty, the app behaves normally.

All configuration lives in `api-config.json` and is passed via a single flag:

```bash
flutter run --dart-define-from-file api-config.json
```

### Example: api-config.json with QA fields

```json
{
  "FARO_COLLECTOR_URL": "https://your-collector-url",
  "FARO_QA_RUN_ID": "smoke-test-12345",
  "FARO_QA_INITIAL_USER_JSON": "{\"id\":\"user-123\",\"username\":\"qa-bot\",\"email\":\"qa@test.com\",\"attributes\":{\"role\":\"tester\"}}"
}
```

The user JSON value must be a stringified JSON object (escaped quotes).
Automation agents can produce this by JSON-encoding the user map into a string
value.

Non-string attribute values (booleans, numbers) in the user JSON are
automatically converted to strings to match the `FaroUser.attributes` contract.
Invalid JSON is silently ignored, falling back to the normal initial user.

## Secondary engine session harness

The Android instrumentation test starts Activity-backed and headless Flutter
engines in the same process, in both startup orders. It verifies that ownership
is first-come rather than tied to an engine role. The non-owner resets its live
session and is refused by the SDK recovery gate before synthetic crash
delivery, without changing the durable session file. After the owner is
destroyed, a newly created engine claims persistence without linking through
the non-owner session and replays the crash through the historical transport
with the original owner's metadata. Each engine also emits a Faro event so the
test can verify its session and runtime metadata.

The test deletes the example app's `faro/sessions` directory before and after
the run. Use a disposable debug install rather than an app whose local session
history needs to be retained.

Run it on a connected Android device or emulator:

```bash
cd example
flutter pub get
cd android
./gradlew :app:connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.class=com.grafana.faro_example.SecondaryEngineSessionTest
```

## Offline storage with several engines

`OfflineStorageEnginesTest` starts a headless engine and an Activity-backed
engine in one process while the collector is down, like a push message that
starts the app before the user opens it. It verifies that each engine with
offline storage on saves its batches in either startup order, that every batch
is delivered once, and that a remaining engine delivers what a destroyed engine
saved.

The test deletes the example app's `faro-outbox` directory before and after the
run. Run it like the test above, with
`class=com.grafana.faro_example.OfflineStorageEnginesTest`.

## WebView Tracing Feature

The example app includes a `WebView Tracing` feature page. It opens an
external React demo app in a WebView using `FaroWebViewBridge` (from
`package:faro`), which appends `traceparent`, `session.parent_id`, and
`session.parent_app` as query parameters. The `traceparent` creates a
continuous distributed trace across native and web — the React app's
HTTP requests appear as child spans under the Flutter `WebView` span in
Grafana Tempo. The `session.parent_*` parameters enable cross-session
correlation: they let you navigate between the Flutter and web Faro
sessions in Frontend Observability, understanding the full user journey
across both environments. The web app sends its own session ID back to
Flutter via the `HandoffBridge` JS channel, and Flutter calls
`bridge.linkChildSession()` to push a `session.linked` event,
completing the bidirectional link.

### Running the WebView demo

1. Install dependencies and start the React dev server:

   ```bash
   cd example/webview_demo
   yarn install
   cp .env.example .env   # edit with your Faro Web collector URL
   yarn dev
   ```

2. Add `FARO_WEBVIEW_DEMO_URL` to your `api-config.json`:

   ```json
   {
     "FARO_COLLECTOR_URL": "https://your-collector-url",
     "FARO_WEBVIEW_DEMO_URL": "http://10.0.2.2:5173"
   }
   ```

   Use `http://10.0.2.2:5173` for the Android emulator or
   `http://localhost:5173` for the iOS simulator.

3. Run the Flutter example app as usual.

### Comparing span ownership

The feature page offers two entry points:

- **Open React demo in WebView** — the bridge starts and ends its own
  `WebView` span. Reloading from the WebView page supersedes that span and
  produces a new `traceparent`, so each load is its own trace.
- **Open with an app-owned span** — the page starts a
  `webview.lifecycle` span, passes it via `instrumentedUrl(url, span: ...)`,
  and ends it in `dispose()`. Reloading keeps the same `traceparent`, so
  every load stays in one trace.

The WebView page shows the propagated trace ID and has a reload button, so
you can watch the trace ID change in the first mode and stay put in the
second.

### What to inspect

- A `WebView` span appears on the Flutter side, covering the full
  WebView session
- The React app's `POST /api/login` appears as a child HTTP span
  under the same trace ID in Grafana Tempo
- Both Flutter and React spans share one trace, demonstrating
  cross-boundary trace continuity
- The web app's Faro session includes `session.parent_id` and
  `session.parent_app` attributes identifying the Flutter session
  that opened it
- A `session.linked` event in the Flutter session records the web
  app's session ID (`session.child_id`) and app name
  (`session.child_app`), enabling bidirectional lookup


## Testing Features

The app provides interactive buttons to test various SDK features:

- Network requests (success/fail)
- Custom events and measurements
- Error generation
- ANR simulation
- Performance tracking

For more information about the Faro SDK, visit the [Grafana Faro documentation](https://grafana.com/docs/faro/latest/).
