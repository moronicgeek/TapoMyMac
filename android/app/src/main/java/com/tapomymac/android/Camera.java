package com.tapomymac.android;

import org.json.JSONException;
import org.json.JSONObject;

import java.util.Locale;
import java.util.UUID;

record Camera(String id, String name, String host, int port, Kind kind, boolean muted,
              String username, String password, String playbackPassword, String macId, boolean dualLens) {
    enum Kind {
        TAPO("TP-Link Tapo", 2020), ONVIF("Other ONVIF camera", 80), EZVIZ("EZVIZ", 554);

        final String title;
        final int port;

        Kind(String title, int port) {
            this.title = title;
            this.port = port;
        }

        String wireName() {
            return name().toLowerCase(Locale.ROOT);
        }
    }

    Camera(String id, String name, String host, int port, Kind kind, boolean muted,
           String username, String password, String playbackPassword) {
        this(id, name, host, port, kind, muted, username, password, playbackPassword, null, false);
    }

    Camera {
        dualLens = kind == Kind.TAPO && dualLens;
        id = UUID.fromString(id).toString();
        if (macId != null) macId = UUID.fromString(macId).toString();
        name = name.trim();
        host = host.trim();
        if (name.isEmpty() || !isIpv4(host) || port < 1 || port > 65535
                || username.trim().isEmpty() || password.isEmpty()) {
            throw new IllegalArgumentException("Enter a name, local IPv4 address, valid port and camera account.");
        }
    }

    static boolean isIpv4(String host) {
        String[] parts = host.split("\\.", -1);
        if (parts.length != 4) return false;
        for (String part : parts) {
            if (!part.matches("0|[1-9][0-9]{0,2}") || Integer.parseInt(part) > 255) return false;
        }
        return true;
    }

    static Camera fromEntry(JSONObject entry) throws JSONException {
        JSONObject camera = entry.getJSONObject("camera");
        JSONObject account = entry.getJSONObject("credentials");
        return new Camera(camera.getString("id"), camera.getString("name"), camera.getString("host"),
                camera.getInt("port"), Kind.valueOf(camera.optString("cameraKind", "tapo").toUpperCase(Locale.ROOT)),
                camera.getBoolean("muted"), account.getString("username"), account.getString("password"),
                account.optString("playbackPassword", ""), entry.optString("macId", null), camera.optBoolean("dualLens"));
    }

    JSONObject entry() throws JSONException {
        return new JSONObject().putOpt("macId", macId)
                .put("camera", new JSONObject().put("id", id).put("name", name).put("host", host)
                        .put("port", port).put("cameraKind", kind.wireName()).put("muted", muted).put("dualLens", dualLens))
                .put("credentials", new JSONObject().put("username", username).put("password", password)
                        .put("playbackPassword", playbackPassword));
    }

    JSONObject request() {
        try {
            return new JSONObject().put("host", host).put("port", port).put("cameraKind", kind.wireName())
                    .put("dualLens", dualLens)
                    .put("username", username).put("password", password).put("playbackPassword", playbackPassword);
        } catch (JSONException error) {
            throw new IllegalStateException(error);
        }
    }

    String endpoint() {
        return host + ":" + port;
    }

    boolean sameEndpoint(Camera other) {
        return host.equals(other.host) && port == other.port && kind == other.kind;
    }

    boolean sameConnection(Camera other) {
        return sameEndpoint(other) && username.equals(other.username) && password.equals(other.password);
    }

    Camera importedAs(String localId) {
        return new Camera(localId, name, host, port, kind, muted, username, password, playbackPassword,
                localId.equals(id) ? null : id, dualLens);
    }

    Camera withMuted(boolean value) {
        return new Camera(id, name, host, port, kind, value, username, password, playbackPassword, macId, dualLens);
    }
}
