package com.tapomymac.android;

import org.json.JSONObject;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.EOFException;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.List;
import java.util.Locale;

import javax.crypto.Cipher;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

final class MacPairing {
    static final String SERVICE_TYPE = "_tapomymac._tcp.";
    private static final int MAXIMUM_PAYLOAD = 512 * 1024;

    static String normalizeCode(String entered) {
        String code = entered.replaceAll("[\\s-]", "").toUpperCase(Locale.ROOT);
        if (!code.matches("[23456789ABCDEFGHJKLMNPQRSTUVWXYZ]{20}")) {
            throw new IllegalArgumentException("Enter all four groups of the pairing code shown on the Mac.");
        }
        return code;
    }

    static List<Camera> fetch(InetSocketAddress endpoint, String code) throws Exception {
        try (Socket socket = new Socket()) {
            socket.connect(endpoint, 4000);
            socket.setSoTimeout(8000);
            DataInputStream input = new DataInputStream(socket.getInputStream());
            DataOutputStream output = new DataOutputStream(socket.getOutputStream());
            byte[] challenge = new byte[32];
            input.readFully(challenge);
            output.write(proof(code, challenge));
            output.flush();
            int length;
            try {
                length = input.readInt();
            } catch (EOFException error) {
                throw new IOException("The Mac rejected the code or sharing ended. Check the code and try again.");
            }
            if (length < 28 || length > MAXIMUM_PAYLOAD) throw new IOException("Invalid configuration response.");
            byte[] frame = new byte[length];
            input.readFully(frame);
            return decode(code, challenge, frame);
        }
    }

    static byte[] proof(String code, byte[] challenge) throws Exception {
        Mac mac = Mac.getInstance("HmacSHA256");
        mac.init(new SecretKeySpec(key("proof", code), "HmacSHA256"));
        return mac.doFinal(challenge);
    }

    static List<Camera> decode(String code, byte[] challenge, byte[] frame) throws Exception {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, new SecretKeySpec(key("configuration", code), "AES"),
                new GCMParameterSpec(128, frame, 0, 12));
        cipher.updateAAD(challenge);
        byte[] json = cipher.doFinal(frame, 12, frame.length - 12);
        JSONObject data = new JSONObject(new String(json, StandardCharsets.UTF_8));
        if (data.getInt("version") != 1) throw new IOException("This camera configuration version is unsupported.");
        return CameraStore.decode(data.getJSONArray("cameras"));
    }

    private static byte[] key(String purpose, String code) throws Exception {
        String material = "TapoMyMac sync v1 " + purpose + ":" + code;
        return MessageDigest.getInstance("SHA-256").digest(material.getBytes(StandardCharsets.UTF_8));
    }
}
