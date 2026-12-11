package com.tapomymac.android;

import org.junit.Test;

import java.util.List;
import java.util.UUID;

import javax.crypto.AEADBadTagException;

import static org.junit.Assert.*;

public class MacPairingTest {
    private static final String CODE = "23456ABCDEFGHJKLMNPQ";
    private static final String FRAME = "000102030405060708090a0b44f79359a16238c71724a9627a67dcfff333d0d752c5752c1150fa683d758ac398c4c5b6"
                + "214c31d409e7e6007b4c3176c055501dc9d1c91aecdbfad8f034fb597ab4a5f13e8ed70af161165b54f5069d5b1f10ce"
                + "af195986ed9c96bbb1ba6320586d141a423785511777230c80d08dd08a4c390018ba6a1e279ea624f328c02849216520"
                + "ce896514f13c806f9056786524f04784e3b36e01fd2e46470575b2af46eb4fad40a67270a1967314cf142365cf15ed5b"
                + "80e7076c6f8d3df08f9ef713ca9c5622b90ac40da595b0513ed49a4c858a7b849a47d928ec2f256e64800a2ffc39cd6a"
                + "4d81c43dd7e91e592171056bfe63a507d0aa19c4f6925d4057d03cccb1ab3ea145e301dbb1e157ac88321598488de491"
                + "d61ef9cc457080529ceeb7168ef05229e18b94eb1cf39a6cfec082c2e619eb44c59ce2e4861607184a618062a38bfd57"
                + "cb0563adae709df109593b4b0ee0551ce25147da1930f83aed443232836b245c7a45309ff2381851c62fa902851b2ecf"
                + "99c732896a177b4221f10eacecdc0f880c1b8996773475ef67d62209d7f03bf6d5e51f43dd29d04c8fee5db55fb79355"
                + "18d80e4cc51c62edd49d1bec9f25153037740c78c6bdadd1c49f5b419a828a268a18f91c09e0d0b9b78edf2139f097f3"
                + "037f34404e71bcbb89d83fd0f19f4ee3d8a9ad50d4844b994bf93897644849eb71b1c70c1f56462064203c58de54c0b0"
                + "5ddd5d723149cbd2f44fcef8f0a987effa69f8d20245ed7d740e8daab5bee2621551f078fde647b6e7958fab9b607222"
                + "c3dbe4fe84317817068d88261e06538fde8e680597b5f797ab59";

    @Test public void importsEveryMacCameraKindIncludingLegacyTapo() throws Exception {
        byte[] challenge = new byte[32];
        for (int index = 0; index < challenge.length; index++) challenge[index] = (byte) index;

        assertArrayEquals(hex("720ce937507de5460bd5e38cf2b513cbde69f3927dc31fefda25060d15dd50b7"), MacPairing.proof(CODE, challenge));
        List<Camera> cameras = MacPairing.decode(CODE, challenge, hex(FRAME));
        assertEquals(List.of(Camera.Kind.TAPO, Camera.Kind.ONVIF, Camera.Kind.EZVIZ),
                cameras.stream().map(Camera::kind).toList());
        assertEquals("192.0.2.3", cameras.get(2).host());
        assertEquals("test", cameras.get(0).password());
        assertEquals("", cameras.get(0).playbackPassword());
        assertFalse(cameras.get(0).dualLens());
        assertEquals(CODE, MacPairing.normalizeCode("23456 abcde fghjk lmnpq"));
    }

    @Test public void preservesDualLensWhenImportingAndMuting() throws Exception {
        Camera camera = new Camera(UUID.randomUUID().toString(), "Garden", "192.0.2.5", 2020,
                Camera.Kind.TAPO, false, "demo", "test", "", null, true);
        Camera imported = Camera.fromEntry(camera.entry()).importedAs(UUID.randomUUID().toString());
        assertTrue(imported.withMuted(true).request().getBoolean("dualLens"));
        assertEquals(camera.id(), imported.macId());
    }

    @Test public void rejectsModifiedOrReplayedConfigurations() throws Exception {
        byte[] challenge = new byte[32];
        for (int index = 0; index < challenge.length; index++) challenge[index] = (byte) index;

        byte[] encrypted = hex(FRAME);
        encrypted[encrypted.length - 1] ^= 1;
        assertThrows(AEADBadTagException.class, () -> MacPairing.decode(CODE, challenge, encrypted));
        challenge[0] = 1;
        assertThrows(AEADBadTagException.class, () -> MacPairing.decode(CODE, challenge, hex(FRAME)));
    }

    @Test public void mergesRepeatImportsAcrossAnAddressChangeAndKeepsPhoneCameras() throws Exception {
        Camera mac = camera("192.0.2.1");
        Camera phone = camera("192.0.2.1");
        Camera unrelated = camera("192.0.2.2");
        List<Camera> first = CameraStore.merged(List.of(phone, unrelated), List.of(mac));
        assertEquals(phone.id(), first.get(0).id());
        assertEquals(mac.id(), first.get(0).macId());
        Camera moved = new Camera(mac.id(), "New name", "192.0.2.3", 80, Camera.Kind.ONVIF,
                true, "demo", "updated", "");
        List<Camera> updated = CameraStore.merged(first, List.of(moved));
        assertEquals(2, updated.size());
        assertEquals("192.0.2.3", updated.get(0).host());
        assertEquals("updated", updated.get(0).password());
        assertEquals(phone.id(), updated.get(0).id());
        assertEquals(unrelated, updated.get(1));
    }

    private Camera camera(String host) {
        return new Camera(UUID.randomUUID().toString(), host, host, 80, Camera.Kind.ONVIF,
                false, "demo", "test", "");
    }

    private static byte[] hex(String value) {
        byte[] result = new byte[value.length() / 2];
        for (int i = 0; i < result.length; i++) {
            result[i] = (byte) Integer.parseInt(value.substring(i * 2, i * 2 + 2), 16);
        }
        return result;
    }
}
