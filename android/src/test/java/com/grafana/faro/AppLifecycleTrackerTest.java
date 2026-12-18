package com.grafana.faro;

import static org.junit.Assert.assertEquals;

import android.app.Activity;

import java.util.ArrayList;
import java.util.List;
import java.util.Map;

import org.junit.Test;

public class AppLifecycleTrackerTest {
    private long now = 1_000L;

    private AppLifecycleTracker tracker() {
        return new AppLifecycleTracker(() -> now);
    }

    private static List<String> states(List<Map<String, Object>> records) {
        List<String> states = new ArrayList<>();
        for (Map<String, Object> record : records) {
            states.add((String) record.get(AppLifecycleTracker.KEY_STATE));
        }
        return states;
    }

    /** An activity that reports whether it stops for a configuration change. */
    private static final class TestActivity extends Activity {
        boolean changingConfigurations = false;

        @Override
        public boolean isChangingConfigurations() {
            return changingConfigurations;
        }
    }

    @Test
    public void startsCreatedThenForegroundOnFirstStart() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        now = 2_000L;
        tracker.onActivityStarted(new TestActivity());

        List<Map<String, Object>> records = tracker.addListener(record -> {});
        assertEquals(List.of("created", "foreground"), states(records));
        assertEquals(1_000L, records.get(0).get(AppLifecycleTracker.KEY_TIMESTAMP));
        assertEquals(2_000L, records.get(1).get(AppLifecycleTracker.KEY_TIMESTAMP));
        assertEquals(true, records.get(0).get(AppLifecycleTracker.KEY_STARTING_STATE));
        assertEquals(false, records.get(1).get(AppLifecycleTracker.KEY_STARTING_STATE));
    }

    @Test
    public void eachRecordIsDeliveredOncePerProcess() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        TestActivity activity = new TestActivity();
        tracker.onActivityStarted(activity);
        AppLifecycleTracker.Listener first = record -> {};
        assertEquals(List.of("created", "foreground"), states(tracker.addListener(first)));

        // A recreated engine listens again: it gets only what it missed.
        tracker.removeListener(first);
        tracker.onActivityStopped(activity);
        assertEquals(List.of("background"), states(tracker.addListener(record -> {})));
        assertEquals(List.of(), states(tracker.addListener(record -> {})));
    }

    @Test
    public void startsForegroundWhenInstalledAfterTheActivityStarted() {
        AppLifecycleTracker tracker = tracker();
        TestActivity activity = new TestActivity();
        tracker.start(activity, false);
        // The same activity's start, if it arrives late, repeats the state.
        tracker.onActivityStarted(activity);
        tracker.onActivityStopped(activity);

        assertEquals(
                List.of("foreground", "background"),
                states(tracker.addListener(record -> {})));
    }

    @Test
    public void backgroundOnlyWhenTheLastActivityStops() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        TestActivity first = new TestActivity();
        TestActivity second = new TestActivity();
        tracker.onActivityStarted(first);
        tracker.onActivityStarted(second);
        tracker.onActivityStopped(first);
        tracker.onActivityStopped(second);
        tracker.onActivityStarted(first);

        assertEquals(
                List.of("created", "foreground", "background", "foreground"),
                states(tracker.addListener(record -> {})));
    }

    @Test
    public void configurationChangeIsNotAChange() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        TestActivity old = new TestActivity();
        tracker.onActivityStarted(old);
        old.changingConfigurations = true;
        tracker.onActivityStopped(old);
        tracker.onActivityStarted(new TestActivity());

        assertEquals(
                List.of("created", "foreground"),
                states(tracker.addListener(record -> {})));
    }

    @Test
    public void configurationChangeThenHomeSendsBackground() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        TestActivity old = new TestActivity();
        tracker.onActivityStarted(old);
        old.changingConfigurations = true;
        tracker.onActivityStopped(old);
        TestActivity replacement = new TestActivity();
        tracker.onActivityStarted(replacement);
        tracker.onActivityStopped(replacement);

        assertEquals(
                List.of("created", "foreground", "background"),
                states(tracker.addListener(record -> {})));
    }

    @Test
    public void lateInstallThatCannotTellRecordsNoStartingState() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, false);

        assertEquals(List.of(), states(tracker.addListener(record -> {})));
    }

    @Test
    public void lateInstallThatCannotTellStartsWithTheFirstChange() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, false);
        TestActivity activity = new TestActivity();
        tracker.onActivityStarted(activity);
        tracker.onActivityStopped(activity);

        List<Map<String, Object>> records = tracker.addListener(record -> {});
        assertEquals(List.of("foreground", "background"), states(records));
        assertEquals(true, records.get(0).get(AppLifecycleTracker.KEY_STARTING_STATE));
        assertEquals(false, records.get(1).get(AppLifecycleTracker.KEY_STARTING_STATE));
    }

    @Test
    public void listenerGetsLiveChangesAfterTheReplay() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        List<Map<String, Object>> live = new ArrayList<>();
        List<Map<String, Object>> replay = tracker.addListener(live::add);
        TestActivity activity = new TestActivity();
        tracker.onActivityStarted(activity);
        tracker.onActivityStopped(activity);

        assertEquals(List.of("created"), states(replay));
        assertEquals(List.of("foreground", "background"), states(live));
    }

    @Test
    public void startingStateIsRecordedOnce() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        tracker.start(new TestActivity(), false);

        assertEquals(List.of("created"), states(tracker.addListener(record -> {})));
    }

    @Test
    public void keepsABoundedNumberOfRecords() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        TestActivity activity = new TestActivity();
        for (int i = 0; i < AppLifecycleTracker.MAX_RECORDS; i++) {
            tracker.onActivityStarted(activity);
            tracker.onActivityStopped(activity);
        }

        List<Map<String, Object>> records = tracker.addListener(record -> {});
        assertEquals(AppLifecycleTracker.MAX_RECORDS, records.size());
        assertEquals("background", records.get(records.size() - 1).get(AppLifecycleTracker.KEY_STATE));
    }

    @Test
    public void changesInTheSameMillisecondAreOneMillisecondApart() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        TestActivity activity = new TestActivity();
        tracker.onActivityStarted(activity);
        tracker.onActivityStopped(activity);
        now = 1_001L;
        tracker.onActivityStarted(activity);

        List<Map<String, Object>> records = tracker.addListener(record -> {});
        List<Object> timestamps = new ArrayList<>();
        for (Map<String, Object> record : records) {
            timestamps.add(record.get(AppLifecycleTracker.KEY_TIMESTAMP));
        }
        assertEquals(List.of(1_000L, 1_001L, 1_002L, 1_003L), timestamps);
    }
}
