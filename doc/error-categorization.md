# Errors, Crashes, and ANRs

This document explains how the Faro Flutter SDK captures error-like signals,
which category each one is reported as, and how to choose the right API when
you report something yourself.

It is a reference for the categories the SDK produces today. File paths are
relative to the repository root.

---

## Two signal kinds: exceptions and logs

The SDK reports error-like information as one of two distinct signal kinds,
carried in separate arrays of the Faro payload (`lib/src/models/payload.dart`):

- **Exceptions** — `Faro().pushError(...)` creates a `FaroException`
  (`lib/src/models/exception.dart`) with a `type`, `value`, a `stacktrace`
  (`frames` for Dart, `raw` text for native Android), an optional string
  `context` map, and a `category`. It is serialized into the **`exceptions`**
  array. The SDK no longer sends `fatal`.
- **Logs** — `Faro().pushLog(..., level: LogLevel.error)` creates a `FaroLog`
  (`lib/src/models/log.dart`) and is serialized into the **`logs`** array
  with `level=error`.

These stay separate end to end. A Faro backend materializes exceptions and
logs as different record kinds (for example, `kind=exception` vs `kind=log`),
and error/crash dashboards are typically built on the exception kind. So an
**error-level log is not the same as an exception** and is generally not
counted toward error or crash rates. If something represents a crash or an
unhandled error, report it through `pushError` so it lands in the
`exceptions` array; use `pushLog(level: LogLevel.error)` for diagnostic
messages that should not inflate error counts.

> The exact record kinds and field names you query depend on your Faro
> backend (for example, Grafana Cloud Frontend Observability, or a
> self-hosted collector). The two-array distinction above is part of the
> Faro payload the SDK sends and is independent of where you send it.

---

## Categories

Every exception carries a `category` that says what happened to the app.
Read `category`, not `type`, to tell a crash from a hang or an error.

| `category` | Meaning |
|------------|---------|
| `crash` | The process ended. Captured from the platform on the next launch. |
| `hang` | The main thread did not respond (Android ANR). |
| `os_kill` | The OS ended the app for low memory or resource use while the app was in use. |
| `handled_error` | App code caught the error and reported it with `pushError`. |
| `unhandled_error` | The error reached a global handler and the process kept running. |

A log recorded with `pushLog`, including at `error` level, is not an
exception and has no category.

---

## How sources map to categories

| Signal source | Where | `category` | `type` |
|---------------|-------|------------|--------|
| Flutter framework errors (`FlutterError.onError`) | `lib/src/integrations/flutter_error_integration.dart` | `unhandled_error` | Dart class of the error, for example `StateError` |
| Uncaught async Dart errors (`PlatformDispatcher.instance.onError`) | `lib/src/integrations/on_error_integration.dart` | `unhandled_error` | Dart class of the error |
| `runZonedGuarded` errors | `lib/src/integrations/run_zoned_integration.dart` | `unhandled_error` | Dart class of the error |
| Manual `Faro().pushError(...)` | `lib/src/faro.dart` | `handled_error` | caller-defined |
| Android exit `REASON_CRASH`, `REASON_CRASH_NATIVE`, `REASON_INITIALIZATION_FAILURE` | `lib/src/faro.dart` (`enableCrashReporter`), `android/.../ExitInfoHelper.java` | `crash` | Signal from the tombstone (`SIGSEGV`), else the class on the first trace line, else `java.lang.Throwable` (or `NativeCrash` for a native crash with no signal) |
| Android exit `REASON_ANR` | same | `hang` | `ANRKill` |
| Android exit `REASON_LOW_MEMORY` | same | `os_kill` | `LowMemoryKill` |
| Android exit `REASON_EXCESSIVE_RESOURCE_USAGE` | same | `os_kill` | `ExcessiveResourceUsageKill` |
| Android runtime ANR watchdog (main thread blocked) | `android/.../ANRTracker.java`, `lib/src/integrations/native_integration.dart` | `hang` | `ANR` |
| iOS previous-session crashes (PLCrashReporter) | `ios/faro/Sources/faro/CrashReportingIntegration.swift`, `lib/src/faro.dart` | `crash` | Uncaught exception name (`NSInvalidArgumentException`), else the signal name (`SIGSEGV`) |
| Manual `Faro().pushLog(..., level: LogLevel.error)` | `lib/src/faro.dart` | — (log) | — |

Notes:

- Automatic Dart error capture (the first three rows) is controlled by
  `enableErrorReporting`. Native crash and ANR capture is controlled by
  `enableCrashReporting` / `anrTracking`.
- An Android stack goes in `stacktrace.raw`, as text. It is never in
  `context`. A Dart or iOS stack goes in `stacktrace.frames`.
- An Android exit can have no trace. The exception is sent without a
  `stacktrace`.
- An `os_kill` exception has an empty `value` and no `stacktrace`. It is sent
  only when the app was in use: process importance below `IMPORTANCE_SERVICE`.
  A kill of a cached or service process is dropped.
- A stall that the OS ended can arrive twice: as `ANR` from the watchdog
  before the kill and as `ANRKill` on the next launch. The SDK sends both.
  The receiver removes the duplicate.
- The `fatal` flag, the `anr` measurement and the `flutter_error` and `crash`
  types are no longer sent. `fatal` on `pushError` is deprecated and has no
  effect.
- `FlutterError.onError` reports framework errors even when Flutter does not
  provide a stack trace. The error type and message are still emitted.
- Reporting timing differs by source. Previous-run native **crashes** (iOS
  PLCrashReporter, Android `ApplicationExitInfo` exits — including `ANRKill`
  and `os_kill` exits) are detected and reported on the **next launch**. The
  Android runtime **ANR watchdog** is different: it detects a blocked main
  thread **while the app is running** and reports within the same session.
- iOS pending crashes return to Dart on the next launch and use the configured
  collector and custom transports. The original signal name and code remain
  available as `context.nativeType`.
- With session persistence enabled, next-launch native crash reports retain
  the prior session ID and include `crashedSessionId` in the session
  attributes. Reporting them does not change the new live session. When
  Android returns several historical exits, each report is matched by process
  and timestamp to its retained session. Reports without a match are ignored.

---

## Choosing the right API

- Report a handled error or a custom failure you want to track as an error:
  `Faro().pushError(type: ..., value: ..., stacktrace: ...)`. Use the error
  class as `type`.
- Record a diagnostic message (even at `error` level) that should not count
  as an error: `Faro().pushLog(message, level: LogLevel.error)`.
- Let the SDK capture framework, async, and zone errors for you by leaving
  `enableErrorReporting` on (the default).
