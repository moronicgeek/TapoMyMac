package com.tapomymac.android;

import android.content.Context;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;

import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.function.BiConsumer;

final class MacDiscovery implements NsdManager.DiscoveryListener, AutoCloseable {
    record Mac(String name, List<InetSocketAddress> endpoints) {}

    private final NsdManager manager;
    private final WifiManager.MulticastLock lock;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final BiConsumer<List<Mac>, String> updated;
    private final Map<String, Mac> found = new LinkedHashMap<>();
    private final Map<String, NsdManager.ServiceInfoCallback> callbacks = new LinkedHashMap<>();
    private final ArrayDeque<NsdServiceInfo> pending = new ArrayDeque<>();
    private boolean closed;
    private boolean resolving;
    private boolean started;

    MacDiscovery(Context context, BiConsumer<List<Mac>, String> updated) {
        manager = context.getSystemService(NsdManager.class);
        lock = context.getApplicationContext().getSystemService(WifiManager.class).createMulticastLock("find-macs");
        this.updated = updated;
    }

    void start() {
        try {
            lock.acquire();
            manager.discoverServices(MacPairing.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, this);
            started = true;
            main.postDelayed(this::finish, 7000);
        } catch (RuntimeException error) {
            close();
            updated.accept(Collections.emptyList(), "Could not scan. Check your Wi-Fi connection.");
        }
    }

    private void finish() {
        close();
        updated.accept(new ArrayList<>(found.values()), found.isEmpty()
                ? "No Mac found. Start sharing on your Mac, then scan again." : "Choose your Mac.");
    }

    @Override public void onDiscoveryStarted(String type) {}
    @Override public void onDiscoveryStopped(String type) {}
    @Override public void onStopDiscoveryFailed(String type, int reason) {}

    @Override public void onStartDiscoveryFailed(String type, int reason) {
        main.post(() -> {
            if (closed) return;
            close();
            updated.accept(Collections.emptyList(), "Could not scan. Check your Wi-Fi connection.");
        });
    }

    @Override public void onServiceFound(NsdServiceInfo service) {
        main.post(() -> {
            if (closed || found.containsKey(service.getServiceName())) return;
            if (Build.VERSION.SDK_INT >= 34) {
                track(service);
            } else {
                pending.add(service);
                resolveNext();
            }
        });
    }

    @Override public void onServiceLost(NsdServiceInfo service) {
        main.post(() -> {
            if (closed) return;
            String name = service.getServiceName();
            if (Build.VERSION.SDK_INT >= 34) untrack(name);
            pending.removeIf(info -> name.equals(info.getServiceName()));
            if (found.remove(name) != null) publish();
        });
    }

    @androidx.annotation.RequiresApi(34)
    private void track(NsdServiceInfo service) {
        String name = service.getServiceName();
        if (callbacks.containsKey(name)) return;
        NsdManager.ServiceInfoCallback callback = new NsdManager.ServiceInfoCallback() {
            @Override public void onServiceInfoCallbackRegistrationFailed(int error) {
                callbacks.remove(name, this);
                if (!closed) {
                    pending.add(service);
                    resolveNext();
                }
            }
            @Override public void onServiceUpdated(NsdServiceInfo info) {
                accept(info, info.getHostAddresses());
            }
            @Override public void onServiceLost() {
                if (!closed && found.remove(name) != null) publish();
            }
            @Override public void onServiceInfoCallbackUnregistered() {}
        };
        try {
            manager.registerServiceInfoCallback(service, main::post, callback);
            callbacks.put(name, callback);
        } catch (RuntimeException error) {
            pending.add(service);
            resolveNext();
        }
    }

    @androidx.annotation.RequiresApi(34)
    private void untrack(String name) {
        NsdManager.ServiceInfoCallback callback = callbacks.remove(name);
        if (callback != null) {
            try {
                manager.unregisterServiceInfoCallback(callback);
            } catch (IllegalArgumentException ignored) {}
        }
    }

    @SuppressWarnings("deprecation")
    private void resolveNext() {
        if (closed || resolving || pending.isEmpty()) return;
        resolving = true;
        NsdServiceInfo service = pending.removeFirst();
        try {
            manager.resolveService(service, new NsdManager.ResolveListener() {
                @Override public void onResolveFailed(NsdServiceInfo info, int error) {
                    main.post(() -> {
                        resolving = false;
                        resolveNext();
                    });
                }
                @Override public void onServiceResolved(NsdServiceInfo info) {
                    main.post(() -> {
                        resolving = false;
                        accept(info, Collections.singletonList(info.getHost()));
                        resolveNext();
                    });
                }
            });
        } catch (RuntimeException error) {
            resolving = false;
            resolveNext();
        }
    }

    private void accept(NsdServiceInfo service, List<InetAddress> addresses) {
        if (closed || service.getPort() <= 0) return;
        List<InetSocketAddress> endpoints = new ArrayList<>();
        // IPv4 first on dual-stack networks, keeping IPv6 as a fallback.
        for (InetAddress address : addresses) {
            if (address instanceof Inet4Address) endpoints.add(new InetSocketAddress(address, service.getPort()));
        }
        for (InetAddress address : addresses) {
            if (address != null && !(address instanceof Inet4Address)) {
                endpoints.add(new InetSocketAddress(address, service.getPort()));
            }
        }
        if (endpoints.isEmpty()) return;
        Mac mac = new Mac(service.getServiceName(), endpoints);
        if (!mac.equals(found.put(mac.name(), mac))) publish();
    }

    private void publish() {
        updated.accept(new ArrayList<>(found.values()), found.isEmpty() ? "Looking for Macs…" : "Choose your Mac.");
    }

    @Override public void close() {
        if (closed) return;
        closed = true;
        main.removeCallbacksAndMessages(null);
        if (Build.VERSION.SDK_INT >= 34) {
            for (String name : new ArrayList<>(callbacks.keySet())) untrack(name);
        }
        if (started) {
            try {
                manager.stopServiceDiscovery(this);
            } catch (IllegalArgumentException ignored) {}
        }
        if (lock.isHeld()) lock.release();
    }
}
