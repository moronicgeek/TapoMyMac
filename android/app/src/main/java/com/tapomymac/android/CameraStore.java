package com.tapomymac.android;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.nio.charset.StandardCharsets;
import java.security.KeyStore;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneId;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.Collections;
import java.util.List;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

final class CameraStore {
    record Alert(String cameraId, String cameraName, String detection, long time) {
        String title() {
            return detection.equals("person") ? "Person detected" : "Motion detected";
        }
    }

    private static final String KEY_ALIAS = "com.tapomymac.android.cameras";
    private static CameraStore instance;
    private final SharedPreferences preferences;
    private List<Camera> cameras;

    // The activity and service read and update the store on the main thread.
    static CameraStore get(Context context) {
        if (instance == null) instance = new CameraStore(context.getApplicationContext());
        return instance;
    }

    private CameraStore(Context context) {
        preferences = context.getSharedPreferences("camera_settings", Context.MODE_PRIVATE);
    }

    List<Camera> cameras() {
        if (cameras == null) {
            String saved = preferences.getString("cameras", null);
            try {
                cameras = saved == null ? Collections.emptyList() : Collections.unmodifiableList(decode(new JSONArray(decrypt(saved))));
            } catch (Exception error) {
                throw new IllegalStateException("Camera settings could not be opened on this phone.", error);
            }
        }
        return cameras;
    }

    Camera find(String id) {
        for (Camera camera : cameras()) {
            if (camera.id().equals(id)) return camera;
        }
        return null;
    }

    void save(Camera camera) {
        List<Camera> updated = new ArrayList<>(cameras());
        int index = matchingId(updated, camera.id());
        if (updated.stream().anyMatch(other -> !other.id().equals(camera.id()) && camera.sameEndpoint(other))) {
            throw new IllegalArgumentException("This camera is already saved.");
        }
        if (index < 0) {
            updated.add(camera);
        } else {
            updated.set(index, camera);
        }
        persist(updated);
    }

    void remove(String id) {
        List<Camera> updated = new ArrayList<>(cameras());
        updated.removeIf(camera -> camera.id().equals(id));
        persist(updated);
    }

    void merge(List<Camera> incoming) {
        persist(merged(cameras(), incoming));
    }

    static List<Camera> merged(List<Camera> existing, List<Camera> incoming) {
        List<Camera> updated = new ArrayList<>(existing);
        for (Camera camera : incoming) {
            int index = matchingId(updated, camera.id());
            if (index < 0) {
                for (int i = 0; i < updated.size(); i++) {
                    if (camera.id().equals(updated.get(i).macId())) {
                        index = i;
                        break;
                    }
                }
            }
            if (index < 0) {
                for (int i = 0; i < updated.size(); i++) {
                    if (camera.sameEndpoint(updated.get(i))) {
                        index = i;
                        break;
                    }
                }
            }
            if (index < 0) updated.add(camera);
            else updated.set(index, camera.importedAs(updated.get(index).id()));
        }
        return updated;
    }

    static List<Camera> decode(JSONArray array) throws JSONException {
        List<Camera> result = new ArrayList<>();
        for (int index = 0; index < array.length(); index++) {
            result.add(Camera.fromEntry(array.getJSONObject(index)));
        }
        return result;
    }

    private static int matchingId(List<Camera> list, String id) {
        for (int i = 0; i < list.size(); i++) {
            if (list.get(i).id().equals(id)) return i;
        }
        return -1;
    }

    private void persist(List<Camera> updated) {
        try {
            JSONArray array = new JSONArray();
            for (Camera camera : updated) array.put(camera.entry());
            if (!preferences.edit().putString("cameras", encrypt(array.toString())).commit()) {
                throw new IllegalStateException("Could not write camera settings.");
            }
            cameras = Collections.unmodifiableList(updated);
        } catch (Exception error) {
            throw new IllegalStateException("Could not save camera settings securely.", error);
        }
    }

    boolean preference(String key) {
        return preferences.getBoolean(key, true);
    }

    void preference(String key, boolean value) {
        preferences.edit().putBoolean(key, value).apply();
    }

    List<Alert> history() {
        List<Alert> result = new ArrayList<>();
        try {
            JSONArray array = new JSONArray(preferences.getString("history", "[]"));
            LocalDate today = LocalDate.now();
            for (int index = 0; index < array.length(); index++) {
                JSONObject entry = array.getJSONObject(index);
                long time = entry.getLong("time");
                if (Instant.ofEpochMilli(time).atZone(ZoneId.systemDefault()).toLocalDate().equals(today)) {
                    result.add(new Alert(entry.getString("cameraId"), entry.getString("cameraName"),
                            entry.getString("detection"), time));
                }
            }
        } catch (JSONException ignored) {
            // A damaged history does not prevent opening the cameras.
        }
        result.sort((first, second) -> Long.compare(second.time(), first.time()));
        return result;
    }

    void add(Alert alert) {
        List<Alert> alerts = history();
        alerts.add(alert);
        alerts.sort((first, second) -> Long.compare(second.time(), first.time()));
        JSONArray array = new JSONArray();
        try {
            for (Alert item : alerts.subList(0, Math.min(alerts.size(), 250))) {
                array.put(new JSONObject().put("cameraId", item.cameraId()).put("cameraName", item.cameraName())
                        .put("detection", item.detection()).put("time", item.time()));
            }
            preferences.edit().putString("history", array.toString()).apply();
        } catch (JSONException ignored) {
            // Event history should never interrupt the monitoring service.
        }
    }

    private SecretKey key() throws Exception {
        KeyStore keys = KeyStore.getInstance("AndroidKeyStore");
        keys.load(null);
        if (keys.containsAlias(KEY_ALIAS)) return (SecretKey) keys.getKey(KEY_ALIAS, null);
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore");
        generator.init(new KeyGenParameterSpec.Builder(KEY_ALIAS,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).setKeySize(256).build());
        return generator.generateKey();
    }

    private String encrypt(String value) throws Exception {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, key());
        byte[] encrypted = cipher.doFinal(value.getBytes(StandardCharsets.UTF_8));
        byte[] data = Arrays.copyOf(cipher.getIV(), 12 + encrypted.length);
        System.arraycopy(encrypted, 0, data, 12, encrypted.length);
        return Base64.getEncoder().encodeToString(data);
    }

    private String decrypt(String value) throws Exception {
        byte[] data = Base64.getDecoder().decode(value);
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, key(), new GCMParameterSpec(128, data, 0, 12));
        return new String(cipher.doFinal(data, 12, data.length - 12), StandardCharsets.UTF_8);
    }
}
