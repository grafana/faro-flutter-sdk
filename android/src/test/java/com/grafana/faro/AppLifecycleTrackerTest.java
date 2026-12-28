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
        return new AppLifecycleTracker(() -> now, Runnable::run);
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

    /** A listener that keeps what it receives, for an engine that may have a UI. */
    private static final class Engine implements AppLifecycleTracker.Listener {
        final List<Map<String, Object>> records = new ArrayList<>();
        int uiOrder = 0;
        boolean isUiOpen = false;

        @Override
        public void onState(Map<String, Object> record) {
            records.add(record);
        }

        @Override
        public int uiOrder() {
            return uiOrder;
        }

        @Override
        public boolean isUiOpen() {
            return isUiOpen;
        }

        List<Object> sends() {
            return values(AppLifecycleTracker.KEY_SENDS_EVENT);
        }

        List<Object> values(String key) {
            List<Object> values = new ArrayList<>();
            for (Map<String, Object> record : records) {
                values.add(record.get(key));
            }
            return values;
        }
    }

    @Test
    public void theEngineWithTheUiSendsTheEvent() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        // A push handler's engine starts Faro first. It gets the replay.
        Engine headless = new Engine();
        assertEquals(List.of("created"), states(tracker.addListener(headless)));
        TestActivity activity = new TestActivity();
        tracker.onActivityStarted(activity);

        // The user's engine listens next.
        Engine ui = new Engine();
        ui.uiOrder = 1;
        assertEquals(List.of(), tracker.addListener(ui));
        tracker.onActivityStopped(activity);
        tracker.onActivityStarted(activity);

        assertEquals(List.of("foreground", "background", "foreground"), states(headless.records));
        assertEquals(List.of(true, false, false), headless.sends());
        assertEquals(
                List.of(false, false, false), headless.values(AppLifecycleTracker.KEY_HAS_UI));
        assertEquals(List.of("background", "foreground"), states(ui.records));
        assertEquals(List.of(true, true), ui.sends());
        assertEquals(List.of(true, true), ui.values(AppLifecycleTracker.KEY_HAS_UI));
    }

    @Test
    public void anEngineDestroyedWithItsActivityLeavesTheEventToAnother() {
        List<Runnable> posted = new ArrayList<>();
        AppLifecycleTracker tracker = new AppLifecycleTracker(() -> now, posted::add);
        TestActivity activity = new TestActivity();
        tracker.start(activity, false);
        Engine headless = new Engine();
        Engine ui = new Engine();
        ui.uiOrder = 1;
        tracker.addListener(headless);
        tracker.addListener(ui);

        // Finishing stops the activity and destroys its engine in one go.
        tracker.onActivityStopped(activity);
        tracker.removeListener(ui);
        posted.forEach(Runnable::run);

        assertEquals(List.of("background"), states(headless.records));
        assertEquals(List.of(true), headless.sends());
    }

    @Test
    public void aChangeWhoseOnlyListenerLeftWaitsForTheNextOne() {
        List<Runnable> posted = new ArrayList<>();
        AppLifecycleTracker tracker = new AppLifecycleTracker(() -> now, posted::add);
        TestActivity activity = new TestActivity();
        tracker.start(activity, false);
        Engine first = new Engine();
        tracker.addListener(first);

        tracker.onActivityStopped(activity);
        tracker.removeListener(first);
        posted.forEach(Runnable::run);
        tracker.onActivityStarted(activity);

        assertEquals(List.of(), first.records);
        assertEquals(
                List.of("background", "foreground"),
                states(tracker.addListener(record -> {})));
    }

    @Test
    public void aChangeOnItsWayIsNotTakenByANewListener() {
        List<Runnable> posted = new ArrayList<>();
        AppLifecycleTracker tracker = new AppLifecycleTracker(() -> now, posted::add);
        TestActivity activity = new TestActivity();
        tracker.start(activity, false);
        Engine first = new Engine();
        tracker.addListener(first);

        tracker.onActivityStopped(activity);
        assertEquals(List.of(), tracker.addListener(record -> {}));
        posted.forEach(Runnable::run);

        assertEquals(List.of("background"), states(first.records));
    }

    @Test
    public void oneEngineSendsTheEventWhenSeveralCould() {
        // Headless ones: the first. With a UI: the one opened last.
        for (int[] orders : new int[][] {{0, 0, 0}, {1, 2, 1}, {3, 2, 0}}) {
            AppLifecycleTracker tracker = tracker();
            tracker.start(null, true);
            List<Engine> engines = List.of(new Engine(), new Engine());
            for (int index = 0; index < 2; index++) {
                engines.get(index).uiOrder = orders[index];
                tracker.addListener(engines.get(index));
            }
            tracker.onActivityStarted(new TestActivity());

            assertEquals(List.of(orders[2] == 0), engines.get(0).sends());
            assertEquals(List.of(orders[2] == 1), engines.get(1).sends());
        }
    }

    @Test
    public void anEngineWhoseUiIsGoneLeavesTheEventToOneWhoseUiIsOpen() {
        AppLifecycleTracker tracker = tracker();
        tracker.start(null, true);
        Engine headless = new Engine();
        Engine first = new Engine();
        Engine second = new Engine();
        first.uiOrder = 1;
        second.uiOrder = 2;
        first.isUiOpen = true;
        second.isUiOpen = true;
        TestActivity activity = new TestActivity();
        for (Engine engine : List.of(headless, first, second)) {
            tracker.addListener(engine);
        }

        tracker.onActivityStarted(activity);
        second.isUiOpen = false;
        tracker.onActivityStopped(activity);
        // With none open, the one opened last sends it.
        first.isUiOpen = false;
        tracker.onActivityStarted(activity);
        // Opened again.
        first.uiOrder = 3;
        first.isUiOpen = true;
        tracker.onActivityStopped(activity);

        assertEquals(List.of(false, false, false, false), headless.sends());
        assertEquals(List.of(false, true, false, true), first.sends());
        assertEquals(List.of(true, false, true, false), second.sends());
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
