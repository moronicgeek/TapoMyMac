package com.tapomymac.android;

import android.content.Context;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;

import org.videolan.libvlc.LibVLC;
import org.videolan.libvlc.Media;
import org.videolan.libvlc.MediaPlayer;
import org.videolan.libvlc.util.VLCVideoLayout;

import java.util.function.Consumer;

final class CameraPlayer implements AutoCloseable {
    private final LibVLC vlc;
    private final MediaPlayer player;
    private final Handler main = new Handler(Looper.getMainLooper());
    private final Consumer<String> update;
    private boolean closed;
    private boolean hasVideo;

    CameraPlayer(Context context, VLCVideoLayout video, Consumer<String> update) {
        this.update = update;
        vlc = new LibVLC(context);
        player = new MediaPlayer(vlc);
        player.attachViews(video, null, false, false);
        player.setEventListener(event -> {
            if (closed) return;
            switch (event.type) {
                case MediaPlayer.Event.Vout -> {
                    if (event.getVoutCount() > 0 && !hasVideo) {
                        hasVideo = true;
                        update.accept("Video connected");
                    }
                }
                case MediaPlayer.Event.EncounteredError -> update.accept("Could not play the video. Check the camera account and stream settings.");
                case MediaPlayer.Event.EndReached -> {
                    if (hasVideo) update.accept("Playback ended");
                }
                default -> { }
            }
        });
    }

    void play(Uri uri, boolean muted) {
        Media media = new Media(vlc, uri);
        media.setHWDecoderEnabled(true, false);
        media.addOption(":rtsp-tcp");
        media.addOption(":network-caching=300");
        if (muted) media.addOption(":no-audio");
        try {
            player.setMedia(media);
        } finally {
            media.release();
        }
        player.play();
        main.postDelayed(() -> {
            if (!closed && !hasVideo) update.accept("No video received. Check the camera and try again.");
        }, 12000);
    }

    boolean isPlaying() {
        return player.isPlaying();
    }

    void pause() {
        player.pause();
    }

    void resume() {
        player.play();
    }

    @Override public void close() {
        if (closed) return;
        closed = true;
        main.removeCallbacksAndMessages(null);
        player.setEventListener(null);
        player.detachViews();
        player.stop();
        player.release();
        vlc.release();
    }
}
