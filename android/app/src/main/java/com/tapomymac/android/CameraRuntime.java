package com.tapomymac.android;

import android.content.Context;
import android.os.Handler;
import android.os.Looper;

import com.chaquo.python.PyObject;
import com.chaquo.python.Python;
import com.chaquo.python.android.AndroidPlatform;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.Consumer;

public final class CameraRuntime {
    public interface Reporter {
        void report(String json);
    }

    interface Completion {
        void complete(PyObject result);
    }

    private static final Handler MAIN = new Handler(Looper.getMainLooper());
    private static final ExecutorService WORKERS = Executors.newCachedThreadPool();
    private static PyObject module;

    private static synchronized PyObject module(Context context) {
        if (module == null) {
            if (!Python.isStarted()) Python.start(new AndroidPlatform(context));
            PyObject loaded = Python.getInstance().getModule("android_camera");
            loaded.callAttr("initialize");
            module = loaded;
        }
        return module;
    }

    static AtomicBoolean run(Context context, String action, JSONObject request,
                             Consumer<JSONObject> onMessage, Completion onComplete) {
        Context app = context.getApplicationContext();
        AtomicBoolean cancelled = new AtomicBoolean();
        String config = request.toString();
        Reporter reporter = json -> MAIN.post(() -> {
            if (cancelled.get()) return;
            try {
                onMessage.accept(new JSONObject(json));
            } catch (JSONException ignored) {
                onMessage.accept(error("The camera returned an invalid response."));
            }
        });
        WORKERS.execute(() -> {
            PyObject result = null;
            try {
                if (!cancelled.get()) result = module(app).callAttr("run", action, config, cancelled, reporter);
            } catch (RuntimeException error) {
                MAIN.post(() -> {
                    if (!cancelled.get()) onMessage.accept(error("The camera runtime could not start."));
                });
            } finally {
                PyObject response = result;
                MAIN.post(() -> onComplete.complete(response));
            }
        });
        return cancelled;
    }

    static JSONArray directions(PyObject capabilities) {
        try {
            return new JSONArray(module.callAttr("directions", capabilities).toString());
        } catch (JSONException | RuntimeException error) {
            return new JSONArray();
        }
    }

    static void move(PyObject capabilities, String direction, Consumer<Boolean> onComplete) {
        WORKERS.execute(() -> {
            boolean success;
            try {
                module.callAttr("move", capabilities, direction);
                success = true;
            } catch (RuntimeException error) {
                success = false;
            }
            boolean result = success;
            MAIN.post(() -> onComplete.accept(result));
        });
    }

    private static JSONObject error(String message) {
        try {
            return new JSONObject().put("kind", "error").put("message", message);
        } catch (JSONException impossible) {
            throw new IllegalStateException(impossible);
        }
    }
}
