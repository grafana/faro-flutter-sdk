import 'package:faro/src/configurations/batch_config.dart';
import 'package:faro/src/configurations/dynamic_device_state_config.dart';
import 'package:faro/src/configurations/offline_storage_config.dart';
import 'package:faro/src/configurations/sampling.dart';
import 'package:faro/src/models/faro_user.dart';
import 'package:faro/src/tracing/span_exception_options.dart';
import 'package:faro/src/transport/faro_transport.dart';

/// Identifies the role of the Flutter engine that initializes Faro.
enum FaroEngineRole {
  /// Infer the role from whether the Android engine has attached to an
  /// Activity. iOS root isolates continue to use `main`.
  automatic,

  /// Treat this engine as the application's foreground engine.
  foreground,

  /// Treat this engine as a background or headless engine.
  headless,
}

class FaroConfig {
  FaroConfig({
    required this.appName,
    required this.appEnv,
    required this.apiKey,
    required this.collectorUrl,
    this.appVersion,
    this.namespace,
    this.transports,
    this.enableFlutterErrorReporting = true,
    this.enableCrashReporting = false,
    this.memoryUsageVitals = true,
    this.cpuUsageVitals = true,
    this.anrTracking = false,
    this.refreshRateVitals = false,
    this.enableFlutterFrameReporting = false,
    this.enableUiActivityMonitoring = true,
    this.fetchVitalsInterval = const Duration(seconds: 30),
    BatchConfig? batchConfig,
    this.ignoreUrls,
    Set<String>? sensitiveHttpQueryParameters,
    this.maxBufferLimit = 30,
    this.collectorHeaders,
    this.sessionAttributes,
    this.initialUser,
    this.persistUser = true,
    this.persistSession = true,
    this.dynamicDeviceState = const DynamicDeviceStateConfig(),
    this.offlineStorage = const OfflineStorageConfig(),
    this.engineRole = FaroEngineRole.automatic,
    this.sampling,
    this.spanExceptionOptions = SpanExceptionOptions.defaults,
  }) : assert(appName.isNotEmpty, 'appName cannot be empty'),
       assert(appEnv.isNotEmpty, 'appEnv cannot be empty'),
       assert(apiKey.isNotEmpty, 'apiKey cannot be empty'),
       assert(maxBufferLimit > 0, 'maxBufferLimit must be greater than 0'),
       sensitiveHttpQueryParameters = Set.unmodifiable(
         sensitiveHttpQueryParameters ?? const <String>{},
       ),
       batchConfig = batchConfig ?? BatchConfig();
  final String appName;
  final String appEnv;
  final String apiKey;
  final String? appVersion;
  final String? namespace;
  final String? collectorUrl;
  final Map<String, String>? collectorHeaders;
  final List<FaroTransport>? transports;

  /// Whether to send `app.memory` events while the app is visible.
  ///
  /// See [fetchVitalsInterval] for the cadence.
  final bool memoryUsageVitals;

  /// Whether to send `app.cpu_usage` events while the app is visible.
  ///
  /// Each event covers one [fetchVitalsInterval] window. See the Reference
  /// docs for the formula.
  final bool cpuUsageVitals;
  final bool anrTracking;
  final bool enableCrashReporting;
  final bool enableFlutterErrorReporting;

  /// Whether to sample slow and frozen frames on Android. Defaults to false.
  ///
  /// When enabled, Android sends `app_frames_rate` and `app_frozen_frame`
  /// from a short sampling window when the app starts, each time it returns
  /// to the foreground, and every [fetchVitalsInterval] while it stays in the
  /// foreground. Despite the name, the SDK no longer collects a refresh rate.
  /// Has no effect on iOS.
  final bool refreshRateVitals;

  /// Experimental slow and frozen frame events on Android and iOS.
  ///
  /// Requires FaroFrameBinding at startup and one FaroNavigationObserver on
  /// a named, opaque Navigator. No binding means no frame events.
  /// Measures Flutter rendering only, not native views or time on screen.
  /// Uncertain periods are omitted. Replaces [refreshRateVitals] only when
  /// the binding is installed.
  final bool enableFlutterFrameReporting;

  /// Whether to monitor widget rebuilds for user action lifecycle tracking.
  ///
  /// When enabled (default), the SDK hooks into Flutter's build scheduling
  /// to detect UI responses to user actions. Disable this if you experience
  /// any framework-level issues caused by the build monitoring.
  final bool enableUiActivityMonitoring;
  final BatchConfig batchConfig;
  final int maxBufferLimit;

  /// Length of an app CPU and memory window, the ANR polling interval, and,
  /// with [refreshRateVitals], how often Android samples frames.
  ///
  /// CPU and memory are only sampled while the app is visible.
  final Duration? fetchVitalsInterval;
  final List<RegExp>? ignoreUrls;

  /// Additional query parameter names whose values Faro redacts in HTTP URLs.
  ///
  /// Extends the built-in sensitive names; cannot remove built-in protections.
  /// Omitted, null or empty input adds no names. Matching uses exact decoded,
  /// case-sensitive names. Supply names as plain text, without URL encoding.
  ///
  /// Applies to automatic HTTP span URLs, HTTP event URLs and fallback
  /// network-error log URLs. The actual request URI is unchanged. This does
  /// not sanitize arbitrary exception messages, log text or custom attributes.
  ///
  /// Copied into an immutable set when this config is constructed. Changes
  /// to the caller's set do not affect the config or the active policy.
  /// For example: `{'customer_code', 'checkout_session'}`.
  final Set<String> sensitiveHttpQueryParameters;

  /// Custom attributes to include in all session data.
  ///
  /// These attributes are applied to:
  /// - **Faro session** (`meta.session.attributes`): Values are converted to
  ///   strings as required by the Faro protocol
  /// - **Span resources** (`resource.attributes`): Types are preserved
  ///   (String, int, double, bool), enabling numeric queries and filtering
  ///
  /// Attributes are merged with default device attributes and included
  /// in all telemetry data.
  final Map<String, Object>? sessionAttributes;

  /// User to set immediately on initialization.
  ///
  /// - If provided, takes precedence over any persisted user
  /// - Use [FaroUser.cleared] to explicitly start with no user
  /// - If `null` (default), uses persisted user if available
  final FaroUser? initialUser;

  /// Whether to persist user data between app sessions.
  ///
  /// When enabled (default), the user set via [Faro.setUser] will be
  /// automatically restored on the next app start, ensuring early
  /// telemetry events include user identification.
  ///
  /// Set to `false` to disable user persistence.
  final bool persistUser;

  /// Whether to persist minimal session state between process starts.
  ///
  /// When enabled (default), a cold start always creates a new session and
  /// links the previous session ID when it is available. The persisted record
  /// contains only session identity, timing, sampling, and schema information.
  /// It never resumes the same live session across a process start.
  final bool persistSession;

  /// Which dynamic device and network metadata groups the SDK collects.
  ///
  /// Battery, thermal and network are all on by default. A group that is off
  /// adds none of its fields to `meta` and registers no system listeners.
  final DynamicDeviceStateConfig dynamicDeviceState;

  /// Saves batches on disk before the primary collector sends them, so
  /// temporary failures and app restarts do not lose telemetry.
  ///
  /// Off by default. Ignored on web. See [OfflineStorageConfig].
  final OfflineStorageConfig offlineStorage;

  /// The role of the Flutter engine that initializes Faro.
  ///
  /// The default, [FaroEngineRole.automatic], identifies Android engines that
  /// have attached to an Activity as `main` and unattached engines as
  /// `headless`. Set this to [FaroEngineRole.foreground] when a pre-warmed UI
  /// engine initializes Faro before it attaches to an Activity. Use
  /// [FaroEngineRole.headless] only when the engine's role is known explicitly.
  final FaroEngineRole engineRole;

  /// Session sampling configuration.
  ///
  /// Controls the probability that a session will be sampled. When a session
  /// is not sampled, no telemetry (events, logs, exceptions, measurements,
  /// traces) is sent for that session.
  ///
  /// A fresh sampling decision is made whenever a session starts, including
  /// after automatic expiry, receiver invalidation, or an explicit reset. The
  /// decision remains fixed for that session.
  ///
  /// If not provided, defaults to [SamplingRate(1.0)] (all sessions sampled).
  ///
  /// Examples:
  /// ```dart
  /// // Fixed 10% sampling
  /// FaroConfig(
  ///   sampling: SamplingRate(0.1),
  /// )
  ///
  /// // Dynamic sampling based on context
  /// FaroConfig(
  ///   sampling: SamplingFunction((context) {
  ///     if (context.meta.user?.attributes?['role'] == 'beta') {
  ///       return 1.0; // Sample all beta users
  ///     }
  ///     if (context.meta.app?.environment == 'production') {
  ///       return 0.1; // 10% in production
  ///     }
  ///     return 1.0;
  ///   }),
  /// )
  /// ```
  final Sampling? sampling;

  /// Global span exception handling options.
  ///
  /// Controls how exceptions thrown from `startSpan` bodies are recorded.
  /// Defaults to [SpanExceptionOptions.defaults].
  ///
  /// Per-span options passed to `startSpan()` are merged field-by-field over
  /// this global configuration — omitted per-span fields inherit from here.
  /// See [SpanExceptionOptions.mergeWith] for merge semantics.
  ///
  /// Example:
  /// ```dart
  /// FaroConfig(
  ///   spanExceptionOptions: SpanExceptionOptions(
  ///     recordException: true,
  ///     setStatusOnException: true,
  ///     exceptionSanitizer: (error, stackTrace) {
  ///       return SanitizedSpanException(
  ///         type: error.runtimeType.toString(),
  ///         message: 'Sanitized error',
  ///         statusDescription: 'Operation failed',
  ///       );
  ///     },
  ///   ),
  /// )
  /// ```
  final SpanExceptionOptions spanExceptionOptions;
}
