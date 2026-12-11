package com.tapomymac.android;

import android.app.AlertDialog;
import android.net.wifi.WifiManager;
import android.text.InputType;
import android.view.View;
import android.widget.AdapterView;
import android.widget.ArrayAdapter;
import android.widget.Button;
import android.widget.CheckBox;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.Spinner;
import android.widget.TextView;

import org.json.JSONObject;

import java.net.InetSocketAddress;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.Consumer;

import static com.tapomymac.android.CameraUi.*;

final class CameraDialogs {
    private record Discovered(String name, String host, int port, Camera.Kind kind, boolean dualLens) {}

    private final MainActivity activity;
    private final CameraStore store;
    private final ExecutorService transfers = Executors.newSingleThreadExecutor();
    private AlertDialog activeDialog;

    CameraDialogs(MainActivity activity, CameraStore store) {
        this.activity = activity;
        this.store = store;
    }

    void close() {
        if (activeDialog != null) activeDialog.dismiss();
    }

    void dispose() {
        close();
        transfers.shutdownNow();
    }

    void edit(Camera camera) {
        edit(camera, null, camera != null);
    }

    void editDraft(Camera draft, boolean existing) {
        edit(draft, null, existing);
    }

    private void edit(Camera camera, Discovered discovered, boolean existing) {
        close();
        Camera.Kind initial = camera != null ? camera.kind() : discovered != null ? discovered.kind() : Camera.Kind.TAPO;
        LinearLayout body = dialogBody();
        Spinner kinds = new Spinner(activity);
        Camera.Kind[] choices = Camera.Kind.values();
        List<String> labels = new ArrayList<>();
        for (Camera.Kind kind : choices) labels.add(kind.title);
        ArrayAdapter<String> adapter = new ArrayAdapter<>(activity, android.R.layout.simple_spinner_dropdown_item, labels);
        kinds.setAdapter(adapter);
        kinds.setContentDescription("Camera type");
        kinds.setSelection(initial.ordinal());
        add(body, kinds, 0);
        CheckBox dualLens = new CheckBox(activity);
        dualLens.setText("C575D dual lens");
        dualLens.setChecked(discovered != null && discovered.dualLens() || camera != null && camera.dualLens());
        add(body, dualLens, 0);
        EditText name = field(body, "Camera name", camera != null ? camera.name() : discovered == null ? "" : discovered.name(),
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_CAP_SENTENCES);
        EditText host = field(body, "Local IPv4 address", camera != null ? camera.host() : discovered == null ? "" : discovered.host(),
                InputType.TYPE_CLASS_PHONE);
        int initialPort = camera != null ? camera.port() : discovered == null ? initial.port : discovered.port();
        EditText port = field(body, "ONVIF port", Integer.toString(initialPort), InputType.TYPE_CLASS_NUMBER);
        EditText username = field(body, "Camera account username", camera == null ? "" : camera.username(),
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        int secret = InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_VARIATION_PASSWORD;
        EditText password = field(body, "Camera account password", camera == null ? "" : camera.password(), secret);
        EditText playback = field(body, "TP-Link sign-in password (optional)", camera == null ? "" : camera.playbackPassword(), secret);
        TextView feedback = text(activity, "", 14, AMBER);
        feedback.setAccessibilityLiveRegion(View.ACCESSIBILITY_LIVE_REGION_POLITE);
        add(body, feedback, 10);
        Camera.Kind[] selected = {initial};
        kinds.setOnItemSelectedListener(new AdapterView.OnItemSelectedListener() {
            @Override public void onItemSelected(AdapterView<?> parent, View view, int position, long id) {
                Camera.Kind next = choices[position];
                if (next != selected[0] && value(port).equals(Integer.toString(selected[0].port))) {
                    port.setText(Integer.toString(next.port));
                }
                selected[0] = next;
                dualLens.setVisibility(next == Camera.Kind.TAPO ? View.VISIBLE : View.GONE);
                port.setHint(next == Camera.Kind.EZVIZ ? "RTSP port" : "ONVIF port");
                playback.setVisibility(next == Camera.Kind.TAPO ? View.VISIBLE : View.GONE);
            }
            @Override public void onNothingSelected(AdapterView<?> parent) {}
        });
        AlertDialog dialog = show(new AlertDialog.Builder(activity).setTitle(existing ? "Edit camera" : "Add camera")
                .setView(scroll(body)).setNegativeButton("Cancel", null)
                .setNeutralButton("Test connection", null).setPositiveButton("Save camera", null));
        Consumer<Boolean> submit = test -> {
            try {
                Camera.Kind kind = choices[kinds.getSelectedItemPosition()];
                Camera draft = new Camera(camera == null ? UUID.randomUUID().toString() : camera.id(),
                        value(name), value(host), Integer.parseInt(value(port)), kind, camera != null && camera.muted(),
                        value(username), value(password), kind == Camera.Kind.TAPO ? value(playback) : "",
                        camera == null ? null : camera.macId(), dualLens.isChecked());
                if (test && kind == Camera.Kind.EZVIZ) {
                    dialog.dismiss();
                    activity.testVideo(draft, existing);
                } else if (test) {
                    feedback.setText("Checking the ONVIF event subscription…");
                    dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setEnabled(false);
                    AtomicBoolean task = CameraRuntime.run(activity, "test", draft.request(),
                            message -> feedback.setText(message.optString("message")),
                            ignored -> dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setEnabled(true));
                    dialog.setOnDismissListener(closed -> task.set(true));
                } else {
                    store.save(draft);
                    dialog.dismiss();
                    activity.camerasChanged();
                }
            } catch (NumberFormatException error) {
                feedback.setText("Enter a port between 1 and 65535.");
            } catch (IllegalArgumentException | IllegalStateException error) {
                feedback.setText(error.getMessage());
            }
        };
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(view -> submit.accept(false));
        dialog.getButton(AlertDialog.BUTTON_NEUTRAL).setOnClickListener(view -> submit.accept(true));
    }

    void scanCameras() {
        close();
        LinearLayout body = dialogBody();
        TextView status = text(activity, "Looking for cameras…", 15, SECONDARY);
        add(body, status, 0);
        LinearLayout results = column(activity);
        add(body, results, 8);
        AlertDialog dialog = show(new AlertDialog.Builder(activity).setTitle("Scan for cameras")
                .setView(scroll(body)).setNegativeButton("Done", null).setPositiveButton("Scan again", null));

        Map<String, Discovered> found = new LinkedHashMap<>();
        Runnable scan = () -> {
            found.clear();
            results.removeAllViews();
            status.setText("Looking for cameras…");
            Button retry = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
            retry.setEnabled(false);
            WifiManager wifi = activity.getApplicationContext().getSystemService(WifiManager.class);
            WifiManager.MulticastLock lock = wifi.createMulticastLock("find-cameras");
            lock.acquire();
            AtomicBoolean task = CameraRuntime.run(activity, "discover", new JSONObject(), message -> {
                switch (message.optString("kind")) {
                    case "camera" -> {
                        Camera.Kind kind = message.optString("cameraKind").equals("tapo") ? Camera.Kind.TAPO : Camera.Kind.ONVIF;
                        Discovered camera = new Discovered(message.optString("name"), message.optString("host"),
                                message.optInt("port"), kind, message.optBoolean("dualLens"));
                        String endpoint = camera.host() + ":" + camera.port();
                        if (found.putIfAbsent(endpoint, camera) == null) {
                            add(results, button(activity, camera.name() + "  ·  " + endpoint, false, () -> {
                                Camera saved = store.cameras().stream().filter(item -> item.endpoint().equals(endpoint))
                                        .findFirst().orElse(null);
                                edit(saved, camera, saved != null);
                            }), 6);
                        }
                    }
                    case "discoveryComplete" -> status.setText(found.isEmpty()
                            ? "No cameras found. You can also add a camera by its IP address." : "Choose a camera.");
                    case "error" -> status.setText(message.optString("message"));
                    default -> { }
                }
            }, ignored -> {
                if (lock.isHeld()) lock.release();
                retry.setEnabled(true);
            });
            dialog.setOnDismissListener(closed -> {
                task.set(true);
                if (lock.isHeld()) lock.release();
            });
        };
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(view -> scan.run());
        scan.run();
    }

    void sync() {
        close();
        LinearLayout body = dialogBody();
        add(body, text(activity, "On your Mac, open Manage Cameras → Share to Android and start sharing.", 15, INK), 0);
        TextView status = text(activity, "", 14, SECONDARY);
        add(body, status, 12);
        LinearLayout results = column(activity);
        add(body, results, 6);
        AlertDialog dialog = show(new AlertDialog.Builder(activity).setTitle("Sync from Mac")
                .setView(scroll(body)).setNegativeButton("Done", null).setPositiveButton("Scan again", null));
        MacDiscovery[] scan = {null};
        Runnable start = () -> {
            if (scan[0] != null) scan[0].close();
            status.setText("Looking for Macs…");
            results.removeAllViews();
            scan[0] = new MacDiscovery(activity, (macs, message) -> {
                if (!dialog.isShowing()) return;
                results.removeAllViews();
                status.setText(message);
                for (MacDiscovery.Mac mac : macs) {
                    add(results, button(activity, mac.name(), false, () -> pair(mac)), 6);
                }
            });
            scan[0].start();
        };
        dialog.setOnDismissListener(closed -> {
            if (scan[0] != null) scan[0].close();
        });
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(view -> start.run());
        start.run();
    }

    private void pair(MacDiscovery.Mac mac) {
        close();
        LinearLayout body = dialogBody();
        add(body, text(activity, "Enter the code from your Mac. The import updates matching cameras and keeps cameras added on this phone.", 15, INK), 0);
        EditText code = field(body, "Pairing code", "", InputType.TYPE_CLASS_TEXT
                | InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS | InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD);
        code.setSaveEnabled(false);
        TextView status = text(activity, "", 14, SECONDARY);
        add(body, status, 10);
        AlertDialog dialog = show(new AlertDialog.Builder(activity).setTitle(mac.name())
                .setView(scroll(body)).setNegativeButton("Cancel", null).setPositiveButton("Import cameras", null));
        Button confirm = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
        confirm.setOnClickListener(view -> {
            String normalized;
            try {
                normalized = MacPairing.normalizeCode(value(code));
            } catch (IllegalArgumentException error) {
                status.setText(error.getMessage());
                return;
            }
            confirm.setEnabled(false);
            status.setText("Importing cameras…");
            transfers.execute(() -> {
                List<Camera> imported = null;
                String failure = "Could not reach the Mac. Check your network and start sharing again.";
                for (InetSocketAddress endpoint : mac.endpoints()) {
                    try {
                        imported = MacPairing.fetch(endpoint, normalized);
                        break;
                    } catch (java.net.ConnectException | java.net.SocketTimeoutException unreachable) {
                        // The Mac may have more than one address on this network.
                    } catch (Exception rejected) {
                        failure = "Could not verify the Mac or pairing code. Start sharing again and check the code.";
                        break;
                    }
                }
                List<Camera> cameras = imported;
                String error = failure;
                activity.runOnUiThread(() -> {
                    if (!dialog.isShowing()) return;
                    if (cameras == null) {
                        status.setText(error);
                        confirm.setEnabled(true);
                        return;
                    }
                    try {
                        store.merge(cameras);
                        dialog.dismiss();
                        activity.camerasChanged();
                        activity.toast(cameras.size() + (cameras.size() == 1 ? " camera synced" : " cameras synced"));
                    } catch (IllegalStateException failureToSave) {
                        status.setText(failureToSave.getMessage());
                        confirm.setEnabled(true);
                    }
                });
            });
        });
    }

    private AlertDialog show(AlertDialog.Builder builder) {
        activeDialog = builder.create();
        activeDialog.show();
        return activeDialog;
    }

    private LinearLayout dialogBody() {
        LinearLayout body = column(activity);
        pad(body, 24, 8, 24, 12);
        return body;
    }

    private ScrollView scroll(LinearLayout body) {
        ScrollView scroll = new ScrollView(activity);
        scroll.addView(body);
        return scroll;
    }

    private EditText field(LinearLayout body, String hint, String value, int inputType) {
        EditText field = new EditText(activity);
        field.setSingleLine(true);
        field.setHint(hint);
        field.setInputType(inputType);
        field.setText(value);
        field.setSaveEnabled(false);
        add(body, field, 6);
        return field;
    }

    private static String value(EditText field) {
        return field.getText().toString();
    }
}
