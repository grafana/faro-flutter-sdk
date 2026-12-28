package com.grafana.faro_example;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

import android.app.Activity;
import android.content.Context;

import androidx.annotation.Nullable;
import androidx.test.core.app.ActivityScenario;
import androidx.test.core.app.ApplicationProvider;
import androidx.test.ext.junit.runners.AndroidJUnit4;
import androidx.test.platform.app.InstrumentationRegistry;

import org.junit.After;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;

import java.io.DataInputStream;
import java.io.File;
import java.io.IOException;
import java.io.InputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicReference;
import java.util.function.Supplier;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

import io.flutter.FlutterInjector;
import io.flutter.embedding.android.ExclusiveAppComponent;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.embedding.engine.dart.DartExecutor;
import io.flutter.plugin.common.MethodChannel;

/** Verifies that engines in one process share offline storage without losing or repeating data. */
@RunWith(AndroidJUnit4.class)
public class OfflineStorageEnginesTest {
    private static final Pattern EVENT = Pattern.compile("harness_[a-z]+");

    private final Context context = ApplicationProvider.getApplicationContext();
    private final File outbox = new File(context.getFilesDir(), "faro-outbox");
    private final List<FlutterEngine> engines = new ArrayList<>();
    private final List<String> received = Collections.synchronizedList(new ArrayList<>());
    private int port;
    private @Nullable ServerSocket collector;

    @Before
    public void setUp() throws IOException {
        deleteRecursively(outbox);
        // Nothing listens on the port until startCollector.
        try (ServerSocket free = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"))) {
            port = free.getLocalPort();
        }
    }

    @After
    public void tearDown() throws IOException {
        for (FlutterEngine engine : new ArrayList<>(engines)) {
            destroyEngine(engine);
        }
        if (collector != null) {
            collector.close();
        }
        deleteRecursively(outbox);
    }

    @Test
    public void pushEngineWithoutStorageDoesNotBlockTheUi() throws Exception {
        withActivity(activity -> {
            startEngine("harness_push", false, null);
            startEngine("harness_ui", true, activity);
            waitFor(Arrays.asList("harness_ui"), this::savedEvents);
            startCollector();
            waitFor(Arrays.asList("harness_ui"), this::receivedEvents);
            assertDeliveredOnce();
        });
    }

    @Test
    public void bothEnginesSaveWhenPushStartsFirst() throws Exception {
        withActivity(activity -> {
            startEngine("harness_push", true, null);
            startEngine("harness_ui", true, activity);
            assertBothSavedAndDelivered();
        });
    }

    @Test
    public void bothEnginesSaveWhenTheUiStartsFirst() throws Exception {
        withActivity(activity -> {
            startEngine("harness_ui", true, activity);
            startEngine("harness_push", true, null);
            assertBothSavedAndDelivered();
        });
    }

    @Test
    public void remainingEngineDeliversWhatADestroyedEngineSaved() throws Exception {
        withActivity(activity -> {
            FlutterEngine push = startEngine("harness_push", true, null);
            waitFor(Arrays.asList("harness_push"), this::savedEvents);
            startEngine("harness_ui", true, activity);
            destroyEngine(push);
            assertBothSavedAndDelivered();
        });
    }

    private void assertBothSavedAndDelivered() throws Exception {
        List<String> both = Arrays.asList("harness_push", "harness_ui");
        waitFor(both, this::savedEvents);
        startCollector();
        waitFor(both, this::receivedEvents);
        assertDeliveredOnce();
    }

    private void assertDeliveredOnce() throws Exception {
        List<String> before = receivedEvents();
        waitFor(Collections.emptyList(), this::savedEvents);
        // Leave time for a second engine to repeat a batch.
        Thread.sleep(3000);
        assertEquals(before, receivedEvents());
    }

    private interface ActivityTest {
        void run(Activity activity) throws Exception;
    }

    private static void withActivity(ActivityTest test) throws Exception {
        try (ActivityScenario<SessionEngineHarnessActivity> scenario =
                 ActivityScenario.launch(SessionEngineHarnessActivity.class)) {
            AtomicReference<SessionEngineHarnessActivity> activity = new AtomicReference<>();
            scenario.onActivity(activity::set);
            test.run(activity.get());
        }
    }

    private FlutterEngine startEngine(
        String event,
        boolean offlineStorage,
        @Nullable Activity activity
    ) throws InterruptedException {
        CountDownLatch started = new CountDownLatch(1);
        AtomicReference<Object> failure = new AtomicReference<>();
        AtomicReference<FlutterEngine> reference = new AtomicReference<>();
        InstrumentationRegistry.getInstrumentation().runOnMainSync(() -> {
            FlutterEngine engine = new FlutterEngine(context);
            reference.set(engine);
            engines.add(engine);
            if (activity != null) {
                engine.getActivityControlSurface().attachToActivity(
                    new TestActivityComponent(activity),
                    ((SessionEngineHarnessActivity) activity).getLifecycle()
                );
            }
            new MethodChannel(
                engine.getDartExecutor().getBinaryMessenger(),
                "faro_example/offline_storage_harness"
            ).setMethodCallHandler((call, result) -> {
                if ("failed".equals(call.method)) {
                    failure.set(call.arguments);
                }
                result.success(null);
                started.countDown();
            });
            engine.getDartExecutor().executeDartEntrypoint(
                new DartExecutor.DartEntrypoint(
                    FlutterInjector.instance().flutterLoader().findAppBundlePath(),
                    "faroOfflineStorageHarnessMain"
                ),
                Arrays.asList(
                    event,
                    "http://127.0.0.1:" + port + "/collect",
                    offlineStorage ? "on" : "off"
                )
            );
        });
        assertTrue(event + " engine did not start", started.await(20, TimeUnit.SECONDS));
        assertNull(failure.get());
        return reference.get();
    }

    private void destroyEngine(FlutterEngine engine) {
        engines.remove(engine);
        InstrumentationRegistry.getInstrumentation().runOnMainSync(engine::destroy);
    }

    private void startCollector() throws IOException {
        ServerSocket server = new ServerSocket(port, 50, InetAddress.getByName("127.0.0.1"));
        collector = server;
        new Thread(() -> {
            while (!server.isClosed()) {
                try (Socket socket = server.accept()) {
                    respond(socket);
                } catch (IOException error) {
                    // The test closed the server, or an engine dropped its request.
                }
            }
        }).start();
    }

    private void respond(Socket socket) throws IOException {
        InputStream input = socket.getInputStream();
        StringBuilder head = new StringBuilder();
        while (head.indexOf("\r\n\r\n") < 0) {
            int next = input.read();
            if (next < 0) {
                return;
            }
            head.append((char) next);
        }
        Matcher length = Pattern.compile("(?i)content-length: *(\\d+)").matcher(head);
        byte[] body = new byte[length.find() ? Integer.parseInt(length.group(1)) : 0];
        new DataInputStream(input).readFully(body);
        received.addAll(eventsIn(body));
        socket.getOutputStream().write(
            "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                .getBytes(StandardCharsets.UTF_8)
        );
    }

    private List<String> receivedEvents() {
        synchronized (received) {
            return sorted(received);
        }
    }

    private List<String> savedEvents() {
        List<String> saved = new ArrayList<>();
        File[] processes = outbox.listFiles();
        for (File process : processes == null ? new File[0] : processes) {
            File[] batches = process.listFiles((directory, name) -> name.endsWith(".batch.json"));
            for (File batch : batches == null ? new File[0] : batches) {
                try {
                    saved.addAll(eventsIn(Files.readAllBytes(batch.toPath())));
                } catch (IOException error) {
                    // Delivered and removed since the directory was listed.
                }
            }
        }
        return sorted(saved);
    }

    private static List<String> eventsIn(byte[] json) {
        List<String> events = new ArrayList<>();
        Matcher matcher = EVENT.matcher(new String(json, StandardCharsets.UTF_8));
        while (matcher.find()) {
            events.add(matcher.group());
        }
        return events;
    }

    private static List<String> sorted(List<String> events) {
        List<String> copy = new ArrayList<>(events);
        Collections.sort(copy);
        return copy;
    }

    private static void waitFor(
        List<String> expected,
        Supplier<List<String>> actual
    ) throws InterruptedException {
        long deadline = System.currentTimeMillis() + 20_000;
        while (!expected.equals(actual.get()) && System.currentTimeMillis() < deadline) {
            Thread.sleep(50);
        }
        assertEquals(expected, actual.get());
    }

    private static void deleteRecursively(File file) {
        File[] children = file.listFiles();
        for (File child : children == null ? new File[0] : children) {
            deleteRecursively(child);
        }
        file.delete();
    }

    private static final class TestActivityComponent implements ExclusiveAppComponent<Activity> {
        private final Activity activity;

        private TestActivityComponent(Activity activity) {
            this.activity = activity;
        }

        @Override
        public void detachFromFlutterEngine() {}

        @Override
        public Activity getAppComponent() {
            return activity;
        }
    }
}
