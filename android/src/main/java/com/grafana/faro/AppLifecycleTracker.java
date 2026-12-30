package com.grafana.faro;

import android.app.Activity;
import android.app.Application;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.annotation.VisibleForTesting;
import androidx.lifecycle.Lifecycle;
import androidx.lifecycle.LifecycleOwner;

import java.util.ArrayList;
import java.util.Collections;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.WeakHashMap;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.Executor;

import io.flutter.Log;

/**
 * Tracks whether any activity of this process is visible, for the OpenTelemetry
 * {@code device.app.lifecycle} event with {@code android.app.state}.
 *
 * <p>The states follow process visibility, not focus: {@code foreground} when
 * the first activity starts, {@code background} when the last one stops, and
 * {@code created} before any activity of this process has been visible. A stop
 * whose activity {@link Activity#isChangingConfigurations() is changing
 * configurations} is not a change, because its replacement starts right after.
 *
 * <p>One tracker serves the whole process. {@link FaroStartupProvider} installs
 * it before {@code Application.onCreate()}, so it sees the first activity
 * start. When that provider was removed from the manifest, the plugin installs
 * it later and derives the starting state from the activity it is attached to:
 * {@code foreground} if it is started. Otherwise it can't tell {@code created}
 * from {@code background}, so it records nothing until the first change, which
 * becomes the starting state.
 *
 * <p>A configuration change still removes the stopped activity, so the next
 * real stop sends {@code background}. Its replacement's start repeats
 * {@code foreground}, which records nothing.
 *
 * <p>Each state that differs from the last one is recorded with the wall-clock
 * time it was observed, at least 1 ms after the previous record so changes in
 * the same millisecond keep their order, and delivered once per process. Dart starts listening
 * long after launch, so a record made while nobody listens waits for the next
 * listener. A later listener, such as the engine Flutter recreates on an
 * unhandled configuration change, does not get the records already delivered.
 *
 * <p>Every listener gets each change, because each engine has its own session and
 * batch. One of them is told to send the event: the one whose UI opened last, preferring
 * a UI that is still open, or the first one when none has had a UI.
 */
final class AppLifecycleTracker implements Application.ActivityLifecycleCallbacks {
    private static final String TAG = "FaroAppLifecycle";

    static final String CREATED = "created";
    static final String FOREGROUND = "foreground";
    static final String BACKGROUND = "background";

    static final String KEY_STATE = "state";
    static final String KEY_TIMESTAMP = "timestampMillis";
    /** True on the first record of the process, the starting state. */
    static final String KEY_STARTING_STATE = "isStartingState";
    /** False when another listener sends the event for the record. */
    static final String KEY_SENDS_EVENT = "sendsEvent";
    /** False when the listener's engine is headless. Not set on a replayed record. */
    static final String KEY_HAS_UI = "hasUi";

    /** Bounds the records kept for a listener that has not attached yet. */
    @VisibleForTesting
    static final int MAX_RECORDS = 64;

    /** Receives each recorded state on the main thread. */
    interface Listener {
        void onState(@NonNull Map<String, Object> record);

        /**
         * When the listener's engine last got a UI, as a number that grows with each one
         * in the process, or 0 for a headless engine.
         */
        default int uiOrder() {
            return 0;
        }

        /** Whether that UI is still open, visible or not. */
        default boolean isUiOpen() {
            return false;
        }
    }

    /** Supplies the wall-clock time, so tests can control it. */
    interface Clock {
        long currentTimeMillis();
    }

    private static @Nullable AppLifecycleTracker instance;

    private final Clock clock;
    private final Executor poster;
    private final Set<Activity> startedActivities =
            Collections.newSetFromMap(new WeakHashMap<>());
    private final List<Map<String, Object>> pending = new ArrayList<>();
    private final List<Listener> listeners = new CopyOnWriteArrayList<>();
    private @Nullable String lastState;
    private @Nullable Long lastTimestampMillis;

    @VisibleForTesting
    AppLifecycleTracker(@NonNull Clock clock, @NonNull Executor poster) {
        this.clock = clock;
        this.poster = poster;
    }

    /**
     * Installs the process tracker once and records its starting state.
     *
     * @param attachedActivity an activity the caller knows about. When it has
     *     already started, the starting state is {@code foreground}, because
     *     its start happened before the tracker could observe it.
     * @param atProcessStart whether no activity can exist yet, as in
     *     {@link FaroStartupProvider}. Only then is the starting state
     *     {@code created}.
     */
    static synchronized @NonNull AppLifecycleTracker install(
            @NonNull Application application,
            @Nullable Activity attachedActivity,
            boolean atProcessStart) {
        AppLifecycleTracker tracker = instance;
        if (tracker == null) {
            Handler mainHandler = new Handler(Looper.getMainLooper());
            tracker = new AppLifecycleTracker(System::currentTimeMillis, mainHandler::post);
            application.registerActivityLifecycleCallbacks(tracker);
            tracker.start(
                    attachedActivity != null && isStarted(attachedActivity)
                            ? attachedActivity : null,
                    atProcessStart);
            instance = tracker;
            Log.d(TAG, "installed, starting state " + tracker.lastState);
        } else if (attachedActivity != null && isStarted(attachedActivity)) {
            // Installed without seeing this activity start, for example from
            // the plugin of an engine created before the activity.
            tracker.onActivityStarted(attachedActivity);
        }
        return tracker;
    }

    static synchronized @Nullable AppLifecycleTracker getInstance() {
        return instance;
    }

    /**
     * Records the starting state: {@code foreground} when [startedActivity] is
     * visible now, {@code created} at process start, and nothing otherwise,
     * because a later tracker can't tell {@code created} from
     * {@code background}.
     */
    @VisibleForTesting
    synchronized void start(@Nullable Activity startedActivity, boolean atProcessStart) {
        if (lastState != null) {
            return;
        }
        if (startedActivity != null) {
            startedActivities.add(startedActivity);
            record(FOREGROUND);
        } else if (atProcessStart) {
            record(CREATED);
        }
    }

    /**
     * Adds [listener] and returns the records nobody has received yet, oldest
     * first. The caller sends them before any change delivered to the listener.
     */
    @NonNull List<Map<String, Object>> addListener(@NonNull Listener listener) {
        // A change on its way belongs to the listeners it was recorded for.
        deliverPending();
        return attach(listener);
    }

    private synchronized @NonNull List<Map<String, Object>> attach(@NonNull Listener listener) {
        listeners.add(listener);
        List<Map<String, Object>> undelivered = new ArrayList<>(pending);
        pending.clear();
        return undelivered;
    }

    void removeListener(@NonNull Listener listener) {
        listeners.remove(listener);
    }

    @VisibleForTesting
    synchronized @Nullable String getLastState() {
        return lastState;
    }

    @Override
    public void onActivityStarted(@NonNull Activity activity) {
        synchronized (this) {
            startedActivities.add(activity);
        }
        record(FOREGROUND);
    }

    @Override
    public void onActivityStopped(@NonNull Activity activity) {
        boolean noneVisible;
        synchronized (this) {
            startedActivities.remove(activity);
            noneVisible = startedActivities.isEmpty();
        }
        // On a configuration change the old activity stops before the new one
        // starts. The app never left the screen.
        if (noneVisible && !activity.isChangingConfigurations()) {
            record(BACKGROUND);
        }
    }

    private void record(@NonNull String state) {
        Map<String, Object> entry;
        synchronized (this) {
            if (state.equals(lastState)) {
                return;
            }
            entry = new HashMap<>();
            entry.put(KEY_STATE, state);
            entry.put(KEY_TIMESTAMP, nextTimestampMillis());
            entry.put(KEY_STARTING_STATE, lastState == null);
            lastState = state;
            pending.add(entry);
            if (pending.size() > MAX_RECORDS) {
                pending.remove(0);
            }
            if (listeners.isEmpty()) {
                return;
            }
        }
        poster.execute(this::deliverPending);
    }

    /**
     * Sends the waiting records to every listener, or keeps them for the next one when
     * the last has left. The sender is picked here and not when the change was observed:
     * an activity that finishes can stop and destroy its engine in one go.
     */
    private void deliverPending() {
        List<Map<String, Object>> records;
        List<Listener> receivers;
        synchronized (this) {
            if (listeners.isEmpty()) {
                return;
            }
            receivers = new ArrayList<>(listeners);
            records = new ArrayList<>(pending);
            pending.clear();
        }
        Listener sender = eventSender(receivers);
        for (Map<String, Object> record : records) {
            for (Listener listener : receivers) {
                Map<String, Object> received = new HashMap<>(record);
                received.put(KEY_SENDS_EVENT, listener == sender);
                received.put(KEY_HAS_UI, listener.uiOrder() > 0);
                try {
                    listener.onState(received);
                } catch (RuntimeException error) {
                    Log.e(TAG, "Lifecycle listener failed", error);
                }
            }
        }
    }

    /**
     * The one of [receivers] whose UI opened last, preferring one that is still open, or
     * the first when none has had one.
     */
    private static @NonNull Listener eventSender(@NonNull List<Listener> receivers) {
        Listener sender = receivers.get(0);
        for (Listener listener : receivers) {
            boolean preferred = listener.isUiOpen() == sender.isUiOpen()
                    ? listener.uiOrder() > sender.uiOrder()
                    : listener.isUiOpen();
            if (preferred) {
                sender = listener;
            }
        }
        return sender;
    }

    /** Now, or 1 ms after the previous record if that is later. Called holding the lock. */
    private long nextTimestampMillis() {
        long timestamp = clock.currentTimeMillis();
        if (lastTimestampMillis != null && timestamp <= lastTimestampMillis) {
            timestamp = lastTimestampMillis + 1;
        }
        lastTimestampMillis = timestamp;
        return timestamp;
    }

    /** Whether [activity] is between {@code onStart} and {@code onStop}. */
    private static boolean isStarted(@NonNull Activity activity) {
        if (activity instanceof LifecycleOwner) {
            return ((LifecycleOwner) activity).getLifecycle().getCurrentState()
                    .isAtLeast(Lifecycle.State.STARTED);
        }
        return false;
    }

    @Override
    public void onActivityCreated(@NonNull Activity activity, @Nullable Bundle savedInstanceState) {}

    @Override
    public void onActivityResumed(@NonNull Activity activity) {}

    @Override
    public void onActivityPaused(@NonNull Activity activity) {}

    @Override
    public void onActivitySaveInstanceState(@NonNull Activity activity, @NonNull Bundle outState) {}

    @Override
    public void onActivityDestroyed(@NonNull Activity activity) {}
}
