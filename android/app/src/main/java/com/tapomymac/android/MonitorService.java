package com.tapomymac.android;

import android.Manifest;
import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Build;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;

import org.json.JSONObject;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.atomic.AtomicBoolean;

public final class MonitorService extends Service {
    private static final String MONITOR_CHANNEL = "monitor";
    private static final String ALERT_CHANNEL = "alerts";
    private static final String STOP = "com.tapomymac.android.STOP_MONITOR";
    private static final int SERVICE_NOTIFICATION = 1;
    private static final Set<Runnable> listeners = new HashSet<>();
    private static MonitorService activeService;
    private static int notificationId = 2;

    private static final class Worker {
        final Camera camera;
        final Set<String> detections = new HashSet<>();
        AtomicBoolean cancelled;
        String status = "Connecting…";

        Worker(Camera camera) {
            this.camera = camera;
        }
    }

    private final Map<String, Worker> workers = new HashMap<>();
    private final Handler main = new Handler(Looper.getMainLooper());
    private CameraStore store;
    private NotificationManager notifications;

    static boolean isRunning() {
        return activeService != null;
    }

    static String status(Camera camera) {
        if (camera.kind() == Camera.Kind.EZVIZ) return "Live view only";
        if (activeService == null) return "Monitoring off";
        Worker worker = activeService.workers.get(camera.id());
        if (worker == null) return "Connecting…";
        if (worker.detections.contains("person")) return "Person detected";
        if (worker.detections.contains("motion")) return "Motion detected";
        return worker.status;
    }

    static void observe(Runnable listener) {
        listeners.add(listener);
    }

    static void unobserve(Runnable listener) {
        listeners.remove(listener);
    }

    private static void changed() {
        for (Runnable listener : new ArrayList<>(listeners)) listener.run();
    }

    static void refresh(Context context) {
        CameraStore store = CameraStore.get(context);
        Intent service = new Intent(context, MonitorService.class);
        if (store.preference("monitor") && store.cameras().stream().anyMatch(c -> c.kind() != Camera.Kind.EZVIZ)) {
            if (activeService != null) activeService.reconcile();
            else context.startForegroundService(service);
        } else if (activeService != null) {
            context.stopService(service);
        }
    }

    @Override public void onCreate() {
        super.onCreate();
        store = CameraStore.get(this);
        notifications = getSystemService(NotificationManager.class);
        notifications.createNotificationChannel(new NotificationChannel(
                MONITOR_CHANNEL, "Camera monitoring", NotificationManager.IMPORTANCE_LOW));
        notifications.createNotificationChannel(new NotificationChannel(
                ALERT_CHANNEL, "Camera alerts", NotificationManager.IMPORTANCE_HIGH));
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) {
        if (intent != null && STOP.equals(intent.getAction())) {
            store.preference("monitor", false);
            stopSelf();
            return START_NOT_STICKY;
        }
        if (!store.preference("monitor")) {
            stopSelf();
            return START_NOT_STICKY;
        }
        PendingIntent stop = PendingIntent.getService(this, 1, new Intent(this, MonitorService.class).setAction(STOP),
                PendingIntent.FLAG_IMMUTABLE);
        startForeground(SERVICE_NOTIFICATION, new Notification.Builder(this, MONITOR_CHANNEL)
                .setSmallIcon(R.drawable.ic_camera).setContentTitle("Monitoring cameras")
                .setContentText("Listening for ONVIF events on your network")
                .setContentIntent(openApp(null, SERVICE_NOTIFICATION)).setOngoing(true)
                .addAction(new Notification.Action.Builder(null, "Stop", stop).build()).build());
        activeService = this;
        try {
            reconcile();
            if (workers.isEmpty()) {
                stopSelf();
                return START_NOT_STICKY;
            }
        } catch (IllegalStateException error) {
            stopSelf();
            return START_NOT_STICKY;
        }
        return START_STICKY;
    }

    private void reconcile() {
        for (Worker worker : workers.values()) {
            Camera saved = store.find(worker.camera.id());
            if (saved == null || !worker.camera.sameConnection(saved)) worker.cancelled.set(true);
        }
        for (Camera camera : store.cameras()) {
            if (camera.kind() != Camera.Kind.EZVIZ && !workers.containsKey(camera.id())) connect(camera);
        }
        changed();
    }

    private void connect(Camera camera) {
        Worker worker = new Worker(camera);
        workers.put(camera.id(), worker);
        worker.cancelled = CameraRuntime.run(this, "watch", camera.request(), message -> {
            if (workers.get(camera.id()) == worker) receive(worker, message);
        }, response -> {
            if (workers.get(camera.id()) != worker) return;
            workers.remove(camera.id());
            if (worker.cancelled.get()) {
                reconcile();
            } else {
                // Most failures reconnect inside the shared watcher. A failure to
                // start its runtime must back off before attempting another start.
                main.postDelayed(() -> {
                    if (activeService == this) reconcile();
                }, 5000);
            }
        });
    }

    private void receive(Worker worker, JSONObject message) {
        switch (message.optString("kind")) {
            case "status", "error" -> {
                worker.status = message.optString("message", "Camera unavailable");
                if (!worker.status.equals("Connected")) worker.detections.clear();
                changed();
            }
            case "event" -> {
                String detection = message.optString("detection");
                if (!detection.equals("motion") && !detection.equals("person")) return;
                boolean active = message.optBoolean("active");
                boolean started = active && worker.detections.add(detection);
                if (!active) worker.detections.remove(detection);
                if (started) {
                    Camera camera = store.find(worker.camera.id());
                    if (camera == null) return;
                    double received = System.currentTimeMillis() / 1000.0;
                    double raw = message.optDouble("timestamp", received);
                    double offset = message.isNull("timestamp") ? 0 : message.optDouble("clockOffset", 0);
                    CameraStore.Alert alert = new CameraStore.Alert(camera.id(), camera.name(), detection,
                            Math.round((raw + offset) * 1000));
                    store.add(alert);
                    if (store.preference(detection) && store.preference("alerts") && !camera.muted()) notify(alert);
                }
                changed();
            }
            default -> { }
        }
    }

    private void notify(CameraStore.Alert alert) {
        if (Build.VERSION.SDK_INT >= 33
                && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return;
        int id = notificationId++;
        notifications.notify(id, new Notification.Builder(this, ALERT_CHANNEL).setSmallIcon(R.drawable.ic_camera)
                .setContentTitle(alert.cameraName()).setContentText(alert.title()).setWhen(alert.time())
                .setShowWhen(true).setAutoCancel(true).setContentIntent(openApp(alert, id)).build());
    }

    private PendingIntent openApp(CameraStore.Alert alert, int id) {
        Intent intent = new Intent(this, MainActivity.class)
                .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        if (alert != null) {
            intent.putExtra("cameraId", alert.cameraId());
            intent.putExtra("eventTime", alert.time() / 1000.0);
        }
        return PendingIntent.getActivity(this, id, intent, PendingIntent.FLAG_IMMUTABLE);
    }

    @Override public IBinder onBind(Intent intent) {
        return null;
    }

    @Override public void onDestroy() {
        main.removeCallbacksAndMessages(null);
        for (Worker worker : workers.values()) worker.cancelled.set(true);
        workers.clear();
        if (activeService == this) activeService = null;
        stopForeground(STOP_FOREGROUND_REMOVE);
        changed();
        super.onDestroy();
    }
}
