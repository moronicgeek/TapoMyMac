package com.tapomymac.android;

import android.Manifest;
import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.graphics.Color;
import android.graphics.Insets;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.view.Gravity;
import android.view.View;
import android.view.WindowInsets;
import android.widget.Button;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Switch;
import android.widget.TextView;
import android.widget.Toast;
import android.window.OnBackInvokedDispatcher;

import com.chaquo.python.PyObject;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;
import org.videolan.libvlc.util.VLCVideoLayout;

import java.io.File;
import java.io.IOException;
import java.nio.file.Files;
import java.text.DateFormat;
import java.util.ArrayList;
import java.util.Date;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.atomic.AtomicBoolean;

import static com.tapomymac.android.CameraUi.*;

public final class MainActivity extends Activity {
    private enum Screen { CAMERAS, ACTIVITY, SETTINGS, LIVE, ALL, CLIP, TEST }

    private final Handler main = new Handler(Looper.getMainLooper());
    private final Runnable monitorUpdate = this::updateMonitor;
    private final List<AtomicBoolean> requests = new ArrayList<>();
    private final List<CameraPlayer> players = new ArrayList<>();
    private final Map<Camera, TextView> statuses = new LinkedHashMap<>();
    private CameraStore store;
    private CameraDialogs dialogs;
    private Screen screen = Screen.CAMERAS;
    private Screen returnTo = Screen.CAMERAS;
    private Camera selected;
    private double clipTime;
    private boolean highQuality = true;
    private boolean telephoto;
    private boolean testIsEdit;
    private boolean inForeground;
    private LinearLayout root;
    private LinearLayout content;
    private LinearLayout events;
    private TextView monitorStatus;
    private File clipFolder;
    private boolean clipReady;
    private int generation;
    private static boolean initialCleanup = true;

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        if (Build.VERSION.SDK_INT >= 33) {
            getOnBackInvokedDispatcher().registerOnBackInvokedCallback(
                    OnBackInvokedDispatcher.PRIORITY_DEFAULT, this::back);
        }
        store = CameraStore.get(this);
        dialogs = new CameraDialogs(this, store);
        // Remove abandoned recordings left behind if Android stopped the process.
        if (initialCleanup) {
            initialCleanup = false;
            File[] stale = getCacheDir().listFiles(file -> file.isDirectory() && file.getName().startsWith("tapo-clip-"));
            if (stale != null) for (File folder : stale) deleteClip(folder);
        }
        try {
            if (state != null) {
                selected = store.find(state.getString("cameraId"));
                screen = Screen.valueOf(state.getString("screen", Screen.CAMERAS.name()));
                returnTo = Screen.valueOf(state.getString("returnTo", Screen.CAMERAS.name()));
                highQuality = state.getBoolean("highQuality", true);
                telephoto = state.getBoolean("telephoto");
                clipTime = state.getDouble("clipTime");
                if (screen == Screen.TEST || (selected == null && (screen == Screen.LIVE || screen == Screen.CLIP))) {
                    screen = Screen.CAMERAS;
                }
            }
            if (state == null) applyIntent(getIntent());
            render();
        } catch (IllegalStateException error) {
            storageError(error);
        }
    }

    @Override protected void onSaveInstanceState(Bundle state) {
        super.onSaveInstanceState(state);
        state.putString("cameraId", selected == null || screen == Screen.TEST ? null : selected.id());
        state.putString("screen", screen.name());
        state.putString("returnTo", returnTo.name());
        state.putBoolean("highQuality", highQuality);
        state.putBoolean("telephoto", telephoto);
        state.putDouble("clipTime", clipTime);
    }

    @Override protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        try {
            dialogs.close();
            applyIntent(intent);
            render();
        } catch (IllegalStateException error) {
            storageError(error);
        }
    }

    private void applyIntent(Intent intent) {
        String id = intent.getStringExtra("cameraId");
        if (id == null) return;
        Camera camera = store.find(id);
        if (camera == null) {
            screen = Screen.ACTIVITY;
            toast("This camera has been removed.");
        } else if (camera.kind() == Camera.Kind.TAPO && intent.hasExtra("eventTime")) {
            selected = camera;
            clipTime = intent.getDoubleExtra("eventTime", 0);
            returnTo = Screen.ACTIVITY;
            screen = Screen.CLIP;
        } else {
            selected = camera;
            returnTo = Screen.ACTIVITY;
            screen = Screen.LIVE;
            telephoto = false;
        }
    }

    @Override protected void onStart() {
        super.onStart();
        inForeground = true;
        MonitorService.observe(monitorUpdate);
        try {
            MonitorService.refresh(this);
            render();
        } catch (IllegalStateException error) {
            storageError(error);
        }
    }

    @Override protected void onStop() {
        inForeground = false;
        dialogs.close();
        MonitorService.unobserve(monitorUpdate);
        stopPlayback();
        super.onStop();
    }

    @Override protected void onDestroy() {
        dialogs.dispose();
        main.removeCallbacksAndMessages(null);
        super.onDestroy();
    }

    // API 33 and later use the registered platform back callback.
    @android.annotation.SuppressLint("GestureBackNavigation")
    @SuppressWarnings("deprecation")
    @Override public void onBackPressed() {
        back();
    }

    private void back() {
        switch (screen) {
            case LIVE, CLIP -> show(returnTo);
            case TEST -> {
                Camera draft = selected;
                show(Screen.CAMERAS);
                dialogs.editDraft(draft, testIsEdit);
            }
            case ALL, ACTIVITY, SETTINGS -> show(Screen.CAMERAS);
            case CAMERAS -> finish();
        }
    }

    private void show(Screen next) {
        screen = next;
        render();
    }

    void camerasChanged() {
        MonitorService.refresh(this);
        show(Screen.CAMERAS);
        if (!store.cameras().isEmpty()) {
            askForNotifications();
        }
    }

    void testVideo(Camera camera, boolean existing) {
        selected = camera;
        testIsEdit = existing;
        highQuality = true;
        show(Screen.TEST);
    }

    void toast(String message) {
        Toast.makeText(this, message, Toast.LENGTH_SHORT).show();
    }

    private void askForNotifications() {
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED && store.preference("alerts")) {
            if (!store.preference("notificationPromptPending")) return;
            store.preference("notificationPromptPending", false);
            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 17);
        }
    }

    private void render() {
        stopPlayback();
        scaffold();
        switch (screen) {
            case CAMERAS -> cameras();
            case ACTIVITY -> activity();
            case SETTINGS -> settings();
            case LIVE -> live();
            case ALL -> all();
            case CLIP -> clip();
            case TEST -> test();
        }
        if (screen == Screen.CAMERAS || screen == Screen.ACTIVITY || screen == Screen.SETTINGS) navigation();
    }

    private void scaffold() {
        statuses.clear();
        events = null;
        monitorStatus = null;
        root = column(this);
        root.setBackgroundColor(BACKGROUND);
        root.setOnApplyWindowInsetsListener((view, insets) -> {
            if (Build.VERSION.SDK_INT >= 30) {
                Insets bars = insets.getInsets(WindowInsets.Type.systemBars() | WindowInsets.Type.displayCutout());
                view.setPadding(bars.left, bars.top, bars.right, bars.bottom);
            } else {
                view.setPadding(insets.getSystemWindowInsetLeft(), insets.getSystemWindowInsetTop(),
                        insets.getSystemWindowInsetRight(), insets.getSystemWindowInsetBottom());
            }
            return insets;
        });
        ScrollView scroll = new ScrollView(this);
        scroll.setFillViewport(true);
        scroll.setClipToPadding(false);
        content = column(this);
        pad(content, 20, 16, 20, 24);
        scroll.addView(content);
        root.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));
        setContentView(root);
        root.requestApplyInsets();
    }

    private void navigation() {
        LinearLayout nav = row(this);
        nav.setBackgroundColor(0xff162535);
        pad(nav, 16, 8, 16, 10);
        distribute(nav, button(this, "Cameras", screen == Screen.CAMERAS, () -> show(Screen.CAMERAS)));
        distribute(nav, button(this, "Activity", screen == Screen.ACTIVITY, () -> show(Screen.ACTIVITY)));
        distribute(nav, button(this, "Settings", screen == Screen.SETTINGS, () -> show(Screen.SETTINGS)));
        root.addView(nav);
    }

    private void title(String name, String description) {
        add(content, heading(this, name, 34), 0);
        if (description != null) add(content, text(this, description, 15, SECONDARY), 4);
    }

    private void backBar(String label, Runnable action) {
        LinearLayout row = row(this);
        row.addView(button(this, label, false, action));
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1, -2);
        params.bottomMargin = dp(this, 12);
        content.addView(row, params);
    }

    private void cameras() {
        List<Camera> cameras = store.cameras();
        title("Cameras", null);
        monitorStatus = text(this, "", 14, SECONDARY);
        add(content, monitorStatus, 4);
        LinearLayout actions = row(this);
        distribute(actions, button(this, "Sync from Mac", true, dialogs::sync));
        distribute(actions, button(this, "Add camera", false, () -> dialogs.edit(null)));
        add(content, actions, 22);
        LinearLayout scans = row(this);
        distribute(scans, button(this, "Scan for cameras", false, dialogs::scanCameras));
        if (cameras.size() > 1) distribute(scans, button(this, "View all", false, () -> show(Screen.ALL)));
        add(content, scans, 8);
        if (cameras.isEmpty()) {
            LinearLayout empty = column(this);
            empty.setBackground(shape(this, PANEL, 14));
            pad(empty, 18, 18, 18, 18);
            add(empty, heading(this, "No cameras yet", 19), 0);
            add(empty, text(this, "Import your cameras from your Mac or add one on this phone.", 15, SECONDARY), 5);
            add(content, empty, 24);
        }
        for (Camera camera : cameras) {
            LinearLayout item = column(this);
            interactive(item, PANEL);
            pad(item, 16, 13, 16, 13);
            LinearLayout top = row(this);
            TextView name = heading(this, camera.name(), 20);
            top.addView(name, new LinearLayout.LayoutParams(0, -2, 1));
            TextView action = text(this, "Live view ›", 14, TEAL);
            top.addView(action);
            add(item, top, 0);
            add(item, text(this, camera.kind().title + "  ·  " + camera.endpoint(), 14, SECONDARY), 4);
            TextView status = text(this, "", 14, SECONDARY);
            statuses.put(camera, status);
            add(item, status, 6);
            item.setOnClickListener(view -> openLive(camera, Screen.CAMERAS));
            add(content, item, 12);
        }
        updateMonitor();
    }

    private void activity() {
        title("Activity", "Today’s motion and person events");
        events = column(this);
        add(content, events, 16);
        renderAlerts();
    }

    private void renderAlerts() {
        if (events == null) return;
        events.removeAllViews();
        List<CameraStore.Alert> history = store.history();
        if (history.isEmpty()) add(events, text(this, "No detections yet today.", 15, SECONDARY), 4);
        DateFormat format = DateFormat.getTimeInstance(DateFormat.SHORT);
        for (CameraStore.Alert alert : history) {
            LinearLayout item = column(this);
            interactive(item, PANEL);
            pad(item, 16, 12, 16, 12);
            LinearLayout row = row(this);
            row.addView(heading(this, alert.cameraName(), 19), new LinearLayout.LayoutParams(0, -2, 1));
            row.addView(text(this, format.format(new Date(alert.time())), 14, SECONDARY));
            add(item, row, 0);
            Camera camera = store.find(alert.cameraId());
            String action = camera == null ? "" : camera.kind() == Camera.Kind.TAPO ? "   ·   Play recording ›" : "   ·   Live view ›";
            add(item, text(this, alert.title() + action, 14, AMBER), 5);
            if (camera != null) item.setOnClickListener(view -> openAlert(camera, alert));
            add(events, item, 8);
        }
    }

    private void settings() {
        title("Settings", "Camera monitoring and notifications");
        preference("Monitor ONVIF events", "monitor", () -> MonitorService.refresh(this), 22);
        preference("Camera notifications", "alerts", () -> {
            if (store.preference("alerts")) {
                store.preference("notificationPromptPending", true);
                askForNotifications();
            }
        }, 12);
        preference("Motion notifications", "motion", () -> {}, 8);
        preference("Person notifications", "person", () -> {}, 8);
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS)
                != PackageManager.PERMISSION_GRANTED) {
            add(content, button(this, "Open Android notification settings", false, () -> startActivity(
                    new Intent(android.provider.Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                            .putExtra(android.provider.Settings.EXTRA_APP_PACKAGE, getPackageName()))), 12);
        }
    }

    private void preference(String label, String key, Runnable after, int margin) {
        Switch toggle = new Switch(this);
        toggle.setText(label);
        toggle.setTextColor(INK);
        toggle.setTextSize(16);
        toggle.setChecked(store.preference(key));
        toggle.setBackground(shape(this, PANEL, 10));
        pad(toggle, 14, 12, 14, 12);
        toggle.setMinHeight(dp(this, 56));
        toggle.setOnCheckedChangeListener((button, enabled) -> {
            store.preference(key, enabled);
            after.run();
        });
        add(content, toggle, margin);
    }

    private void updateMonitor() {
        if (monitorStatus != null) {
            boolean eligible = !store.cameras().isEmpty();
            monitorStatus.setText(MonitorService.isRunning() ? "●  Monitoring ONVIF events"
                    : eligible ? "Monitoring off" : "Local camera feeds");
            monitorStatus.setTextColor(MonitorService.isRunning() ? TEAL : SECONDARY);
        }
        statuses.forEach((camera, text) -> {
            String value = MonitorService.status(camera);
            text.setText(value + (camera.muted() ? "  ·  Muted" : ""));
            text.setTextColor(value.endsWith("detected") ? AMBER : SECONDARY);
        });
        if (screen == Screen.ACTIVITY) renderAlerts();
    }

    private void openLive(Camera camera, Screen previous) {
        selected = camera;
        returnTo = previous;
        highQuality = true;
        telephoto = false;
        show(Screen.LIVE);
    }

    private void openAlert(Camera camera, CameraStore.Alert alert) {
        if (camera.kind() != Camera.Kind.TAPO) {
            openLive(camera, Screen.ACTIVITY);
            return;
        }
        selected = camera;
        clipTime = alert.time() / 1000.0;
        returnTo = Screen.ACTIVITY;
        show(Screen.CLIP);
    }

    private void live() {
        Camera camera = selected;
        backBar("Back", this::back);
        title(camera.name(), camera.kind().title + "  ·  " + camera.endpoint());
        VLCVideoLayout video = video();
        TextView status = playbackStatus("Opening live view…");
        if (inForeground) startStream(camera, highQuality, telephoto, video, status);
        if (camera.dualLens()) {
            add(content, button(this, telephoto ? "Telephoto · Switch to wide-angle" : "Wide-angle · Switch to telephoto",
                    false, () -> {
                        telephoto = !telephoto;
                        render();
                    }), 8);
        }
        LinearLayout tools = row(this);
        distribute(tools, button(this, highQuality ? "Use standard" : "Use high quality", false, () -> {
            highQuality = !highQuality;
            render();
        }));
        distribute(tools, button(this, "Reconnect", false, this::render));
        add(content, tools, 12);
        LinearLayout ptz = column(this);
        add(content, ptz, 8);
        if (inForeground && (!camera.dualLens() || telephoto)) startPtz(camera, ptz);
        LinearLayout settings = row(this);
        distribute(settings, button(this, "Edit camera", false, () -> dialogs.edit(camera)));
        distribute(settings, button(this, camera.muted() ? "Unmute alerts" : "Mute alerts", false, () -> {
            try {
                selected = camera.withMuted(!camera.muted());
                store.save(selected);
                render();
            } catch (IllegalStateException error) {
                selected = camera;
                toast(error.getMessage());
            }
        }));
        add(content, settings, 12);
        add(content, button(this, "Remove camera", false, () -> new AlertDialog.Builder(this)
                .setTitle("Remove " + camera.name() + "?").setNegativeButton("Cancel", null)
                .setPositiveButton("Remove", (dialog, which) -> {
                    try {
                        store.remove(camera.id());
                        camerasChanged();
                    } catch (IllegalStateException error) {
                        toast(error.getMessage());
                    }
                }).show()), 8);
    }

    private void all() {
        backBar("Back to cameras", this::back);
        title("All cameras", "Standard quality live feeds");
        for (Camera camera : store.cameras()) {
            add(content, button(this, camera.name() + "  ›", false, () -> openLive(camera, Screen.ALL)), 14);
            VLCVideoLayout video = video();
            TextView status = playbackStatus("Opening live view…");
            if (inForeground) startStream(camera, false, false, video, status);
        }
    }

    private void test() {
        backBar("Back to camera settings", this::back);
        title("Test connection", selected.name());
        VLCVideoLayout video = video();
        TextView status = playbackStatus("Checking the live stream…");
        TextView alerts = playbackStatus("Checking the ONVIF event subscription…");
        LinearLayout controls = column(this);
        add(content, controls, 8);
        if (inForeground) {
            startStream(selected, true, false, video, status);
            requests.add(CameraRuntime.run(this, "test", selected.request(),
                    message -> alerts.setText(message.optString("message")), ignored -> {}));
            startPtz(selected, controls);
        }
    }

    private void clip() {
        Camera camera = selected;
        backBar("Back to activity", this::back);
        title(camera.name(), "SD-card recording");
        VLCVideoLayout video = video();
        TextView status = playbackStatus("Signing in for SD-card playback…");
        LinearLayout actions = row(this);
        distribute(actions, button(this, "Live view", false, () -> openLive(camera, Screen.ACTIVITY)));
        distribute(actions, button(this, "Try again", false, this::render));
        add(content, actions, 10);
        if (!inForeground) return;
        try {
            File directory = Files.createTempDirectory(getCacheDir().toPath(), "tapo-clip-").toFile();
            clipFolder = directory;
            JSONObject config = camera.request().put("output", directory.getAbsolutePath()).put("eventTime", clipTime);
            int token = generation;
            requests.add(CameraRuntime.run(this, "clip", config, message -> {
                if (token != generation) return;
                if (message.optString("kind").equals("clip")) {
                    File clip = new File(directory, "recording.ts");
                    if (!clip.isFile()) {
                        status.setText("The camera did not return a playable recording.");
                        return;
                    }
                    clipReady = true;
                    CameraPlayer player = play(Uri.fromFile(clip), video, status, false);
                    if (player != null) {
                        Button pause = button(this, "Pause", false, () -> {});
                        distribute(actions, pause);
                        pause.setOnClickListener(view -> {
                            if (player.isPlaying()) {
                                player.pause();
                                pause.setText("Resume");
                            } else {
                                player.resume();
                                pause.setText("Pause");
                            }
                        });
                    }
                } else {
                    status.setText(message.optString("message"));
                }
            }, ignored -> {
                if (token != generation || !clipReady) deleteClip(directory);
            }));
        } catch (IOException | JSONException error) {
            status.setText("Could not create a temporary recording file.");
        }
    }

    private VLCVideoLayout video() {
        FrameLayout frame = new FrameLayout(this);
        frame.setBackgroundColor(Color.BLACK);
        VLCVideoLayout video = new VLCVideoLayout(this);
        frame.addView(video, new FrameLayout.LayoutParams(-1, -1, Gravity.CENTER));
        int screenWidth = getResources().getDisplayMetrics().widthPixels;
        int screenHeight = getResources().getDisplayMetrics().heightPixels;
        LinearLayout.LayoutParams params = new LinearLayout.LayoutParams(-1,
                Math.min((screenWidth - dp(this, 40)) * 9 / 16, screenHeight * 3 / 5));
        params.topMargin = dp(this, 16);
        content.addView(frame, params);
        return video;
    }

    private TextView playbackStatus(String value) {
        TextView status = text(this, value, 14, SECONDARY);
        status.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        add(content, status, 8);
        return status;
    }

    private void startStream(Camera camera, boolean high, boolean useTelephoto, VLCVideoLayout video, TextView status) {
        JSONObject config = camera.request();
        try {
            config.put("quality", high ? "high" : "low");
            config.put("lens", useTelephoto ? "telephoto" : "wide");
        } catch (JSONException impossible) {
            throw new IllegalStateException(impossible);
        }
        requests.add(CameraRuntime.run(this, "stream", config, message -> {
            if (message.optString("kind").equals("stream")) {
                play(Uri.parse(message.optString("url")), video, status, true);
            } else {
                status.setText(message.optString("message"));
            }
        }, ignored -> {}));
    }

    private CameraPlayer play(Uri uri, VLCVideoLayout video, TextView status, boolean mute) {
        try {
            status.setText("Waiting for video…");
            CameraPlayer player = new CameraPlayer(this, video, status::setText);
            players.add(player);
            player.play(uri, mute);
            return player;
        } catch (RuntimeException | LinkageError error) {
            status.setText("The video player could not start on this phone.");
            return null;
        }
    }

    private void startPtz(Camera camera, LinearLayout panel) {
        int token = generation;
        requests.add(CameraRuntime.run(this, "ptzCapabilities", camera.request(), message -> {
            if (screen == Screen.TEST || camera.dualLens()) {
                add(panel, text(this, message.optString("message"), 14, SECONDARY), 8);
            }
        }, capabilities -> {
            if (token != generation || capabilities == null) return;
            showPtz(panel, capabilities, token);
        }));
    }

    private void showPtz(LinearLayout panel, PyObject capabilities, int token) {
        JSONArray directions = CameraRuntime.directions(capabilities);
        Map<String, String> labels = new LinkedHashMap<>();
        labels.put("left", "Left");
        labels.put("up", "Up");
        labels.put("down", "Down");
        labels.put("right", "Right");
        labels.put("zoomOut", "Zoom out");
        labels.put("zoomIn", "Zoom in");
        if (directions.length() == 0) return;
        add(panel, heading(this, "Camera movement", 17), 8);
        List<Button> buttons = new ArrayList<>();
        LinearLayout pan = row(this);
        LinearLayout zoom = row(this);
        labels.forEach((direction, title) -> {
            boolean supported = false;
            for (int i = 0; i < directions.length(); i++) {
                if (direction.equals(directions.optString(i))) supported = true;
            }
            if (!supported) return;
            Button control = button(this, title, false, () -> {
                buttons.forEach(button -> button.setEnabled(false));
                CameraRuntime.move(capabilities, direction, success -> {
                    if (token != generation) return;
                    buttons.forEach(button -> button.setEnabled(true));
                    if (!success) toast("The camera did not complete the movement.");
                });
            });
            buttons.add(control);
            distribute(direction.startsWith("zoom") ? zoom : pan, control);
        });
        if (pan.getChildCount() > 0) add(panel, pan, 8);
        if (zoom.getChildCount() > 0) add(panel, zoom, 8);
    }

    private void stopPlayback() {
        generation++;
        for (AtomicBoolean request : requests) request.set(true);
        requests.clear();
        for (CameraPlayer player : players) player.close();
        players.clear();
        if (clipReady && clipFolder != null) deleteClip(clipFolder);
        clipFolder = null;
        clipReady = false;
    }

    private static void deleteClip(File folder) {
        File[] files = folder.listFiles();
        if (files != null) for (File file : files) file.delete();
        folder.delete();
    }

    private void storageError(IllegalStateException error) {
        scaffold();
        title("Camera settings unavailable", error.getMessage());
    }
}
