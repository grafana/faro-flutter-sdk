package com.grafana.faro;

import android.app.Activity;
import android.app.ActivityManager;
import android.app.Application;
import android.app.ApplicationExitInfo;
import android.content.Context;
import android.os.Build;
import android.os.Debug;
import android.os.Handler;
import android.os.Looper;
import android.os.Process;
import android.view.Choreographer;
import android.view.Window;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.lang.ref.WeakReference;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.Executor;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;

import io.flutter.Log;
import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.embedding.engine.plugins.activity.ActivityAware;
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding;
import io.flutter.plugin.common.EventChannel;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugin.common.MethodChannel.MethodCallHandler;
import io.flutter.plugin.common.MethodChannel.Result;

/**
 * FaroPlugin
 * 
 * This plugin provides native functionality for the RUM SDK, including:
 * - App process CPU and memory counters
 * - ANR detection
 * - Crash reporting
 * - Slow and frozen frame monitoring
 */
public class FaroPlugin implements FlutterPlugin, MethodCallHandler, ActivityAware {
    private static final AtomicBoolean SESSION_PERSISTENCE_OWNER_CLAIMED = new AtomicBoolean(false);
    private static final OutboxLease OUTBOX_LEASE = new OutboxLease();

    /// The MethodChannel that will the communication between Flutter and native Android
    /// This local reference serves to register the plugin with the Flutter Engine and unregister it
    /// when the Flutter Engine is detached from the Activity
    private MethodChannel channel;
    private EventChannel deviceStateChannel;
    private @Nullable EventChannel.EventSink deviceStateSink;
    private List<String> deviceStateGroups = Collections.emptyList();
    private DynamicDeviceState.Listener deviceStateListener;
    private EventChannel appLifecycleChannel;
    private @Nullable AppLifecycleTracker.Listener appLifecycleListener;
    private Context applicationContext;
    private @Nullable WeakReference<Activity> activity = null;
    private @Nullable ANRTracker anrTracker;
    private @Nullable ExitInfoHelper exitInfoHelper;
    private @Nullable Window window;
    private @Nullable Application application;
    private boolean ownsSessionPersistence = false;
    // Identifies this engine to the process-wide outbox lease without retaining the plugin.
    private final Object outboxLeaseKey = new Object();
    // Once attached, this engine remains the main engine across Activity detaches.
    private final EngineRoleTracker engineRoleTracker = new EngineRoleTracker();

    private FlutterPluginBinding pluginBinding;
    private long lastFrameTimeNanos = 0;
    final int[] frozenFrameCount = {0};

    private static final long NANOSECONDS_IN_SECOND = 1_000_000_000L;
    private static final String TAG = "FaroPlugin";

    private int count = 0;
    private int frameCount = 0;
    private AtomicInteger slowFrames = new AtomicInteger(0);

    // Process vitals read /proc, which must not happen on the main thread. One
    // daemon thread shared by all engines; reads are short and rare.
    private static final Executor vitalsExecutor = Executors.newSingleThreadExecutor(runnable -> {
        Thread thread = new Thread(runnable, "faro-process-vitals");
        thread.setDaemon(true);
        return thread;
    });
    private final Handler mainHandler = new Handler(Looper.getMainLooper());

    private boolean isAnrTrackerRunning = false;
    private boolean isActivityResumed = false;
    private boolean isFrameMonitoringRunning = false;
    private boolean frameMonitoringEnabled = false;
    private Choreographer.FrameCallback frameCallback;
    
    private final Application.ActivityLifecycleCallbacks activityLifecycleCallbacks = new Application.ActivityLifecycleCallbacks() {
        @Override
        public void onActivityCreated(Activity activity, android.os.Bundle savedInstanceState) {
            // Not needed for our purposes
        }

        @Override
        public void onActivityStarted(Activity activity) {
            // Not needed for our purposes
        }

        @Override
        public void onActivityResumed(Activity activity) {
            Log.d(TAG, "Activity resumed (foreground)");
            isActivityResumed = true;
            
            // Ensure we start the ANR tracker when app comes to foreground
            if (!isAnrTrackerRunning && isActivityResumed) {
                Log.d(TAG, "Starting tracker from resume");
                
                // Ensure we don't have a lingering ANR tracker
                if (anrTracker != null) {
                    Log.d(TAG, "Cleaning up old tracker before starting new one");
                    try {
                        anrTracker.stopTracking();
                    } catch (Exception e) {
                        Log.e(TAG, "Error stopping old tracker", e);
                    }
                }
                
                anrTracker = new ANRTracker();
                anrTracker.start();
                isAnrTrackerRunning = true;
            }
            
            // Restart frame monitoring
            startFrameMonitoring();
        }

        @Override
        public void onActivityPaused(Activity activity) {
            Log.d(TAG, "Activity paused (background)");
            isActivityResumed = false;
            
            // Stop ANR tracking when app goes to background
            if (isAnrTrackerRunning && anrTracker != null) {
                Log.d(TAG, "Stopping tracker from pause");
                
                try {
                    anrTracker.stopTracking();
                } catch (Exception e) {
                    Log.e(TAG, "Error stopping tracker", e);
                } finally {
                    Log.d(TAG, "Cleanup or stop monitoring if needed");
                    anrTracker = null;
                    isAnrTrackerRunning = false;
                }
            }
            
            // Stop frame monitoring
            stopFrameMonitoring();
        }

        @Override
        public void onActivityStopped(Activity activity) {
            // Not needed for our purposes
        }

        @Override
        public void onActivitySaveInstanceState(Activity activity, android.os.Bundle outState) {
            // Not needed for our purposes
        }

        @Override
        public void onActivityDestroyed(Activity activity) {
            // Not needed for our purposes
        }
    };

    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding flutterPluginBinding) {
        Log.d(TAG, "onAttachedToEngine");
        this.pluginBinding = flutterPluginBinding;
        channel = new MethodChannel(flutterPluginBinding.getBinaryMessenger(), "faro");
        channel.setMethodCallHandler(this);
        
        // Store application context which is more stable than activity context
        this.applicationContext = flutterPluginBinding.getApplicationContext();

        deviceStateChannel =
                new EventChannel(flutterPluginBinding.getBinaryMessenger(), "faro/device_state");
        deviceStateChannel.setStreamHandler(
                new EventChannel.StreamHandler() {
                    @Override
                    public void onListen(Object arguments, EventChannel.EventSink events) {
                        deviceStateSink = events;
                        deviceStateGroups = groupsFrom(arguments);
                        events.success(
                                DynamicDeviceState.startListening(
                                        applicationContext, FaroPlugin.this, deviceStateGroups));
                    }

                    @Override
                    public void onCancel(Object arguments) {
                        deviceStateSink = null;
                        DynamicDeviceState.stopListening(FaroPlugin.this);
                    }
                });
        // Read the cache when the event is sent, not when the change happened. A later
        // change then never arrives before an earlier one.
        deviceStateListener =
                () ->
                        mainHandler.post(
                                () -> {
                                    EventChannel.EventSink sink = deviceStateSink;
                                    if (sink != null) {
                                        sink.success(
                                                DynamicDeviceState.listenedState(
                                                        deviceStateGroups));
                                    }
                                });
        DynamicDeviceState.addListener(deviceStateListener);

        // FaroStartupProvider normally installed it at process init. This
        // covers an app that removed the provider.
        if (applicationContext instanceof Application) {
            AppLifecycleTracker.install((Application) applicationContext, null, false);
        }
        appLifecycleChannel =
                new EventChannel(flutterPluginBinding.getBinaryMessenger(), "faro/app_lifecycle");
        appLifecycleChannel.setStreamHandler(
                new EventChannel.StreamHandler() {
                    @Override
                    public void onListen(Object arguments, EventChannel.EventSink events) {
                        stopAppLifecycleListener();
                        AppLifecycleTracker tracker = AppLifecycleTracker.getInstance();
                        if (tracker == null) {
                            return;
                        }
                        AppLifecycleTracker.Listener listener =
                                new AppLifecycleTracker.Listener() {
                                    @Override
                                    public void onState(@NonNull Map<String, Object> record) {
                                        events.success(record);
                                    }

                                    @Override
                                    public int uiOrder() {
                                        return engineRoleTracker.getUiOrder();
                                    }

                                    @Override
                                    public boolean isUiOpen() {
                                        return engineRoleTracker.isAttachedToActivity();
                                    }
                                };
                        appLifecycleListener = listener;
                        // The states recorded before Dart listened, starting
                        // state first, then each change as it happens.
                        for (Map<String, Object> record : tracker.addListener(listener)) {
                            events.success(record);
                        }
                    }

                    @Override
                    public void onCancel(Object arguments) {
                        stopAppLifecycleListener();
                    }
                });
        
        // Initialize ExitInfoHelper with application context
        if (this.exitInfoHelper == null && this.applicationContext != null) {
            this.exitInfoHelper = new ExitInfoHelper(applicationContext);
        }
        
        ExceptionHandler exceptionHandler = new ExceptionHandler();
        exceptionHandler.install();

        // StrictMode.setVmPolicy(new StrictMode.VmPolicy.Builder(StrictMode.getVmPolicy()) .detectLeakedClosableObjects() .build());
    }

    @Override
    public void onAttachedToActivity(@NonNull ActivityPluginBinding binding) {
        Log.d(TAG, "attached to Activity");
        
        if (binding.getActivity() != null) {
            engineRoleTracker.onActivityAttached();
            activity = new WeakReference<>(binding.getActivity());
            window = activity.get().getWindow();
            // Update application context from activity if needed
            if (applicationContext == null) {
                applicationContext = activity.get().getApplicationContext();
            }
            
            // Register activity lifecycle callbacks
            if (activity.get() != null && activity.get().getApplication() != null) {
                application = activity.get().getApplication();
                application.registerActivityLifecycleCallbacks(activityLifecycleCallbacks);
                // These callbacks are registered after the activity may have
                // started, so the lifecycle tracker reads its state instead.
                AppLifecycleTracker.install(application, activity.get(), false);
                
                // Check if activity is currently resumed (visible to user)
                isActivityResumed = true;
            }
        }
        
        // Start ANR tracking if enabled and activity is resumed
        if (!isAnrTrackerRunning && isActivityResumed) {
            // Ensure we don't have a lingering ANR tracker
            if (anrTracker != null) {
                Log.d(TAG, "Cleaning up old tracker before starting new one");
                try {
                    anrTracker.stopTracking();
                } catch (Exception e) {
                    Log.e(TAG, "Error stopping old tracker", e);
                }
            }
            
            anrTracker = new ANRTracker();
            anrTracker.start();
            isAnrTrackerRunning = true;
        }
        
        // Ensure exitInfoHelper is initialized with a valid context
        if (exitInfoHelper == null && applicationContext != null) {
            exitInfoHelper = new ExitInfoHelper(applicationContext);
        }
        
        // Start frame monitoring if activity is resumed
        if (isActivityResumed) {
            startFrameMonitoring();
        }
    }
    
    @Override
    public void onDetachedFromActivityForConfigChanges() {
        Log.d(TAG, "detached from Activity (config change)");
        
        // Set isActivityResumed to false during config changes
        isActivityResumed = false;
        
        // Stop ANR tracking if running
        if (isAnrTrackerRunning && anrTracker != null) {
            try {
                anrTracker.stopTracking();
            } catch (Exception e) {
                Log.e(TAG, "Error stopping tracker", e);
            } finally {
                anrTracker = null;
                isAnrTrackerRunning = false;
            }
        }
        
        // Unregister activity lifecycle callbacks during config change
        if (application != null) {
            application.unregisterActivityLifecycleCallbacks(activityLifecycleCallbacks);
        }
        
        // Stop frame monitoring
        stopFrameMonitoring();
    }

    @Override
    public void onReattachedToActivityForConfigChanges(@NonNull ActivityPluginBinding binding) {
        Log.d(TAG, "reattached to Activity");
        
        if (binding.getActivity() != null) {
            engineRoleTracker.onActivityAttached();
            activity = new WeakReference<>(binding.getActivity());
            window = activity.get().getWindow();
            
            // Re-register activity lifecycle callbacks
            if (activity.get() != null && activity.get().getApplication() != null) {
                application = activity.get().getApplication();
                application.registerActivityLifecycleCallbacks(activityLifecycleCallbacks);
                
                // Activity is considered resumed after reattachment for config changes
                isActivityResumed = true;
            }
        }
        
        // Restart ANR tracking if enabled and activity is resumed
        if (!isAnrTrackerRunning && isActivityResumed) {
            // Ensure we don't have a lingering ANR tracker
            if (anrTracker != null) {
                Log.d(TAG, "Cleaning up old tracker before starting new one");
                try {
                    anrTracker.stopTracking();
                } catch (Exception e) {
                    Log.e(TAG, "Error stopping old tracker", e);
                }
            }
            
            anrTracker = new ANRTracker();
            anrTracker.start();
            isAnrTrackerRunning = true;
        }
        
        // Restart frame monitoring if activity is resumed
        if (isActivityResumed) {
            startFrameMonitoring();
        }
    }

    @Override
    public void onDetachedFromActivity() {
        Log.d(TAG, "detached from Activity");
        engineRoleTracker.onActivityDetached();
        
        // Stop ANR tracking if running
        if (isAnrTrackerRunning && anrTracker != null) {
            try {
                anrTracker.stopTracking();
            } catch (Exception e) {
                Log.e(TAG, "Error stopping tracker", e);
            } finally {
                anrTracker = null;
                isAnrTrackerRunning = false;
            }
        }
        
        // Stop frame monitoring
        stopFrameMonitoring();
        
        // Unregister activity lifecycle callbacks
        if (application != null) {
            application.unregisterActivityLifecycleCallbacks(activityLifecycleCallbacks);
        }
        
        window = null;
        isActivityResumed = false;
    }

    private void stopAppLifecycleListener() {
        AppLifecycleTracker.Listener listener = appLifecycleListener;
        appLifecycleListener = null;
        AppLifecycleTracker tracker = AppLifecycleTracker.getInstance();
        if (listener != null && tracker != null) {
            tracker.removeListener(listener);
        }
    }

    private static List<String> groupsFrom(@Nullable Object arguments) {
        if (arguments instanceof Map) {
            Object groups = ((Map<?, ?>) arguments).get("groups");
            if (groups instanceof List) {
                List<String> names = new ArrayList<>();
                for (Object group : (List<?>) groups) {
                    if (group instanceof String) {
                        names.add((String) group);
                    }
                }
                return names;
            }
        }
        return Collections.emptyList();
    }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) {
        Log.d(TAG, "onDetachedFromEngine");
        stopFrameMonitoring();
        frameMonitoringEnabled = false;
        isActivityResumed = false;
        channel.setMethodCallHandler(null);
        channel = null;
        if (deviceStateListener != null) {
            DynamicDeviceState.removeListener(deviceStateListener);
            deviceStateListener = null;
        }
        if (deviceStateChannel != null) {
            deviceStateChannel.setStreamHandler(null);
            deviceStateChannel = null;
        }
        stopAppLifecycleListener();
        if (appLifecycleChannel != null) {
            appLifecycleChannel.setStreamHandler(null);
            appLifecycleChannel = null;
        }
        deviceStateSink = null;
        DynamicDeviceState.stopListening(this);
        OUTBOX_LEASE.remove(outboxLeaseKey);
        releaseSessionPersistenceOwnership();
    }

    // test
    @Override
    public void onMethodCall(@NonNull MethodCall call, @NonNull Result result) {
        try {
            if (call.method != null) {
                switch (call.method) {
                    case "initFrameMonitoring":
                        frameMonitoringEnabled = call.arguments == null || Boolean.TRUE.equals(call.arguments);
                        if (!frameMonitoringEnabled) {
                            stopFrameMonitoring();
                        } else if (isActivityResumed && !isFrameMonitoringRunning) {
                            startFrameMonitoring();
                        }
                        result.success(checkFrozenFrames());
                        break;
                    case "getProcessVitals":
                        boolean readCpu = Boolean.TRUE.equals(call.argument("cpu"));
                        boolean readMemory = Boolean.TRUE.equals(call.argument("memory"));
                        // /proc reads stay off the main thread; the reply goes back on it.
                        vitalsExecutor.execute(() -> {
                            Map<String, Object> vitals;
                            try {
                                vitals = ProcessVitals.read(readCpu, readMemory);
                            } catch (RuntimeException e) {
                                Log.e(TAG, "Error reading process vitals", e);
                                vitals = null;
                            }
                            Map<String, Object> reply = vitals;
                            mainHandler.post(() -> result.success(reply));
                        });
                        break;
                    case "getCrashReport":
                        if (!canRecoverCrashReports()) {
                            result.success(new ArrayList<>());
                            break;
                        }
                        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.R) {
                            // Check if exitInfoHelper is initialized
                            if (exitInfoHelper == null) {
                                if (applicationContext != null) {
                                    exitInfoHelper = new ExitInfoHelper(applicationContext);
                                } else {
                                    Log.e(TAG, "Cannot initialize ExitInfoHelper: applicationContext is null");
                                    result.success(null);
                                    break;
                                }
                            }
                            
                            List<String> exitInfo;
                            try {
                                exitInfo = getExitInfo();
                                result.success(exitInfo);
                            } catch (JSONException e) {
                                Log.e(TAG, "Error getting exit info: " + e.getMessage());
                                result.success(null);
                            } catch (NullPointerException e) {
                                Log.e(TAG, "NullPointerException in getExitInfo: " + e.getMessage());
                                result.success(null);
                            }
                        } else {
                            result.success(null);
                        }
                        break;
                    case "getANRStatus":
                        List<String> anrStatuses = ANRTracker.getANRStatus();
                        ANRTracker.resetANR();
                        result.success(anrStatuses);
                        break;
                    case "getAppStart":
                        result.success(AppStartTracker.getColdStartMetrics());
                        break;
                    case "getSessionRuntimeInfo":
                        String processIdentifier = getProcessIdentifier();
                        if (processIdentifier == null) {
                            result.success(null);
                            break;
                        }
                        Boolean shouldClaimPersistence =
                            call.argument("claimSessionPersistence");
                        if (Boolean.TRUE.equals(shouldClaimPersistence)) {
                            claimSessionPersistenceOwnership();
                        }
                        Map<String, Object> runtimeInfo = new HashMap<>();
                        runtimeInfo.put("processIdentifier", processIdentifier);
                        runtimeInfo.put("ownsSessionPersistence", ownsSessionPersistence);
                        runtimeInfo.put("engineRole", engineRoleTracker.getEngineRole());
                        result.success(runtimeInfo);
                        break;
                    case "claimOutboxLease":
                        OutboxLease.Claim claim = OUTBOX_LEASE.claim(outboxLeaseKey);
                        Map<String, Object> claimResult = new HashMap<>();
                        claimResult.put("granted", claim.granted);
                        claimResult.put("generation", claim.generation);
                        result.success(claimResult);
                        break;
                    case "releaseOutboxLease":
                        OUTBOX_LEASE.release(outboxLeaseKey);
                        result.success(null);
                        break;
                    case "getDeviceMetadata":
                        result.success(DeviceMetadata.current(applicationContext));
                        break;
                    case "getProbedDeviceState":
                        result.success(DynamicDeviceState.probedState(applicationContext));
                        break;
                    default:
                        result.notImplemented();
                        break;
                }
            }
        } catch (Exception error) {
            Log.e(TAG, "Error handling method call: " + call.method, error);
            result.error("NATIVE_ERROR", "Error in native code: " + error.getMessage(), null);
        }
    }

    private void startFrameMonitoring() {
        if (!frameMonitoringEnabled || isFrameMonitoringRunning) {
            return;
        }
        
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.JELLY_BEAN) {
            frameCallback = new Choreographer.FrameCallback() {
                @Override
                public void doFrame(long frameTimeNanos) {
                    checkFrameDuration(frameTimeNanos);
                    if (count < 5 && isFrameMonitoringRunning) {
                        Choreographer.getInstance().postFrameCallback(this);
                    }
                }
            };
            isFrameMonitoringRunning = true;
            Choreographer.getInstance().postFrameCallback(frameCallback);
        } else {
            // Fallback for older API levels
            isFrameMonitoringRunning = true;
            new Handler(Looper.getMainLooper()).postDelayed(() -> {
                checkFrameDuration(System.nanoTime());
                if (isFrameMonitoringRunning) {
                    startFrameMonitoring();
                }
            }, 16);
        }
    }

    private void stopFrameMonitoring() {
        isFrameMonitoringRunning = false;
        if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.JELLY_BEAN && frameCallback != null) {
            Choreographer.getInstance().removeFrameCallback(frameCallback);
            frameCallback = null;
        }
        // Reset monitoring state
        lastFrameTimeNanos = 0;
        count = 0;
        frameCount = 0;
        slowFrames.set(0);
        frozenFrameCount[0] = 0;
    }

    private List<String> getExitInfo() throws JSONException {
        if (exitInfoHelper == null || applicationContext == null) {
            Log.e(TAG, "ExitInfoHelper or applicationContext is null");
            return null;
        }
        
        List<ApplicationExitInfo> exitInfos = exitInfoHelper.getApplicationExitInfo(applicationContext);
        if (exitInfos == null) {
            return null;
        }
        
        List<String> infoList = new ArrayList<>();
        for (ApplicationExitInfo exitInfo : exitInfos) {
            JSONObject info = exitInfoHelper.getExitInfo(exitInfo);
            if(info != null && info.length() > 0){
                String infoString = info.toString();
                infoList.add(infoString);
            }
        }
        
        return infoList.isEmpty() ? null : infoList;
    }

    private int checkFrozenFrames() {
        return this.frozenFrameCount[0];
    }

    private void checkFrameDuration(long frameTimeNanos) {
        // Safety check - don't process if monitoring is stopped or channel is null
        if (!isFrameMonitoringRunning || channel == null) {
            return;
        }

        this.count++;
        try {
            processFrameInterval(frameTimeNanos);
        } finally {
            if (count >= 5) {
                stopFrameMonitoring();
            }
        }
    }

    private void processFrameInterval(long frameTimeNanos) {
        if (lastFrameTimeNanos == 0) {
            lastFrameTimeNanos = frameTimeNanos;
            return;
        }
        if (frameTimeNanos <= lastFrameTimeNanos) {
            return;
        }

        long frameDuration = frameTimeNanos - lastFrameTimeNanos;
        this.frameCount++;
        double fps = this.frameCount / (frameDuration / (double) NANOSECONDS_IN_SECOND);
        // Reset counters for the next second
        this.frameCount = 0;
        // Check for slow or frozen frames based on your thresholds
        if (fps < 60) {
            // Handle slow frames
            this.slowFrames.incrementAndGet();
            handleSlowFrameDrop();
        }

        if (lastFrameTimeNanos != 0 && frameDuration > 100_000_000L) {
            this.frozenFrameCount[0]++;
            handleFrameDrop();
        }
        lastFrameTimeNanos = frameTimeNanos;
    }

    private @Nullable String getProcessIdentifier() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            return Application.getProcessName();
        }
        if (applicationContext == null) {
            return null;
        }

        ActivityManager activityManager =
            (ActivityManager) applicationContext.getSystemService(Context.ACTIVITY_SERVICE);
        if (activityManager != null) {
            List<ActivityManager.RunningAppProcessInfo> processes =
                activityManager.getRunningAppProcesses();
            if (processes != null) {
                int currentPid = Process.myPid();
                for (ActivityManager.RunningAppProcessInfo process : processes) {
                    if (process.pid == currentPid) {
                        return process.processName;
                    }
                }
            }
        }

        // Do not guess here. Using the package name for an unidentified
        // secondary process could make two processes write the same file.
        return null;
    }

    boolean claimSessionPersistenceOwnership() {
        // Registration also runs for pre-warmed engines. Claim only when a
        // root Dart runtime actually initializes Faro.
        if (!ownsSessionPersistence
            && SESSION_PERSISTENCE_OWNER_CLAIMED.compareAndSet(false, true)) {
            ownsSessionPersistence = true;
        }
        return ownsSessionPersistence;
    }

    void releaseSessionPersistenceOwnership() {
        if (ownsSessionPersistence) {
            SESSION_PERSISTENCE_OWNER_CLAIMED.set(false);
            ownsSessionPersistence = false;
        }
    }

    boolean canRecoverCrashReports() {
        // Dart checks the same ownership before invoking this method. Keep the
        // native guard for direct channel callers and future call-site changes.
        return ownsSessionPersistence;
    }

    /** Tracks whether this Flutter engine has ever been attached to an Activity. */
    static final class EngineRoleTracker {
        // Main thread only, like the activity callbacks.
        private static int lastUiOrder = 0;

        private int uiOrder = 0;
        private boolean attachedToActivity = false;

        void onActivityAttached() {
            uiOrder = ++lastUiOrder;
            attachedToActivity = true;
        }

        /** Not called for a configuration change, which attaches a new Activity right after. */
        void onActivityDetached() {
            attachedToActivity = false;
        }

        boolean isAttachedToActivity() {
            return attachedToActivity;
        }

        /** When this engine last attached, counted in the process, or 0 if never. */
        int getUiOrder() {
            return uiOrder;
        }

        String getEngineRole() {
            return uiOrder > 0 ? "main" : "headless";
        }
    }

    private void handleFrameDrop() {
        if (channel == null) {
            Log.w(TAG, "Channel is null, skipping handleFrameDrop");
            return;
        }
        int frozenFrame = this.frozenFrameCount[0];
        // Handle the frozen frame event, e.g., log, send an event to Dart, etc.
        channel.invokeMethod("onFrozenFrame", frozenFrame);
        this.frozenFrameCount[0] = 0;
    }

    private void handleSlowFrameDrop() {
        if (channel == null) {
            Log.w(TAG, "Channel is null, skipping handleSlowFrameDrop");
            return;
        }
        int slowFramesCount = this.slowFrames.get();
        // Handle the frozen frame event, e.g., log, send an event to Dart, etc.
        channel.invokeMethod("onSlowFrames", slowFramesCount);
        this.slowFrames.set(0);
    }
}
