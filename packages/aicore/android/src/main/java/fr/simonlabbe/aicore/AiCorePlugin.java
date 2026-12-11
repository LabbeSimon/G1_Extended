package fr.simonlabbe.aicore;

import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;

import com.google.common.util.concurrent.ListenableFuture;
import com.google.mlkit.genai.common.DownloadCallback;
import com.google.mlkit.genai.common.FeatureStatus;
import com.google.mlkit.genai.common.GenAiException;
import com.google.mlkit.genai.common.StreamingCallback;
import com.google.mlkit.genai.prompt.Candidate;
import com.google.mlkit.genai.prompt.Content;
import com.google.mlkit.genai.prompt.Feature;
import com.google.mlkit.genai.prompt.GenerateContentRequest;
import com.google.mlkit.genai.prompt.GenerateContentResponse;
import com.google.mlkit.genai.prompt.Generation;
import com.google.mlkit.genai.prompt.GenerativeModel;
import com.google.mlkit.genai.prompt.SystemInstruction;
import com.google.mlkit.genai.prompt.java.GenerativeModelFutures;

import io.flutter.embedding.engine.plugins.FlutterPlugin;
import io.flutter.plugin.common.MethodCall;
import io.flutter.plugin.common.MethodChannel;

import java.time.Duration;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.CancellationException;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.RejectedExecutionException;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicLong;
import java.util.concurrent.atomic.AtomicReference;

/**
 * Gemini Nano on the phone, through Android's AICore and the ML Kit GenAI
 * Prompt API (com.google.mlkit:genai-prompt).
 *
 * Four calls, all answered on the platform thread:
 * <ul>
 *   <li>{@code status}: "available", "downloadable", "downloading" or
 *       "unavailable", as AICore reports it;</li>
 *   <li>{@code download}: fetches the model, reporting
 *       {@code downloadProgress} {downloaded, total} to Dart on the way;</li>
 *   <li>{@code generate}: one reply to a conversation, streamed to Dart as
 *       {@code chunk} {id, text} when asked, and answered with the whole
 *       text;</li>
 *   <li>{@code cancel}: stops the generation with that id.</li>
 * </ul>
 *
 * ML Kit's suspend functions are reached through its Java futures and waited
 * on from a worker thread, so this stays plain Java like the app's other
 * plugin. A failure from ML Kit comes back as the error code "genai" with
 * its {@link GenAiException} code in the details, for Dart to turn into
 * words; the meaning of each code lives there, where it can be tested.
 */
public class AiCorePlugin implements FlutterPlugin, MethodChannel.MethodCallHandler {

    private static final String TAG = "AiCore";

    /** Shared with lib/services/aicore.dart. */
    private static final String CHANNEL = "fr.simonlabbe.g1extended/aicore";

    /** At most this often is download progress sent to Dart. */
    private static final long PROGRESS_INTERVAL_MS = 250;

    private final Handler main = new Handler(Looper.getMainLooper());

    /** Generations under way, by the id Dart gave them. */
    private final Map<String, ListenableFuture<GenerateContentResponse>> running = new HashMap<>();
    /** Ids cancelled before their generation had started. */
    private final Set<String> cancelledEarly = new HashSet<>();
    /** Guards {@link #running} and {@link #cancelledEarly} together. */
    private final Object generations = new Object();

    private final AtomicBoolean downloading = new AtomicBoolean(false);

    private MethodChannel channel;
    private ExecutorService worker;

    private GenerativeModel model;
    private GenerativeModelFutures futures;
    /** Whether the model on this phone takes a system instruction; null until asked. */
    private Boolean systemInstructions;

    @Override
    public void onAttachedToEngine(FlutterPluginBinding binding) {
        channel = new MethodChannel(binding.getBinaryMessenger(), CHANNEL);
        channel.setMethodCallHandler(this);
        worker = Executors.newCachedThreadPool();
    }

    @Override
    public void onDetachedFromEngine(FlutterPluginBinding binding) {
        if (channel != null) channel.setMethodCallHandler(null);
        channel = null;
        synchronized (generations) {
            for (ListenableFuture<GenerateContentResponse> future : running.values()) {
                future.cancel(true);
            }
            running.clear();
            cancelledEarly.clear();
        }
        if (worker != null) worker.shutdownNow();
        worker = null;
        synchronized (this) {
            if (model != null) {
                try {
                    model.close();
                } catch (Throwable e) {
                    Log.w(TAG, "Could not close the model client", e);
                }
            }
            model = null;
            futures = null;
            systemInstructions = null;
        }
    }

    @Override
    public void onMethodCall(MethodCall call, final MethodChannel.Result result) {
        final ExecutorService pool = worker;
        if (pool == null) {
            result.error("detached", "Not attached to an engine", null);
            return;
        }
        // Throwable, not Exception: AICore is another process, and whatever
        // goes wrong there must come back to Dart as an answer rather than
        // take this one down with it.
        try {
            switch (call.method) {
                case "status":
                    pool.execute(new Runnable() {
                        @Override
                        public void run() {
                            status(result);
                        }
                    });
                    break;
                case "download":
                    if (!downloading.compareAndSet(false, true)) {
                        result.error("already_downloading", "A download is already running", null);
                        return;
                    }
                    try {
                        pool.execute(new Runnable() {
                            @Override
                            public void run() {
                                download(result);
                            }
                        });
                    } catch (RejectedExecutionException e) {
                        downloading.set(false);
                        throw e;
                    }
                    break;
                case "generate":
                    final String id = call.argument("id");
                    final String system = call.argument("system");
                    final Object messages = call.argument("messages");
                    final Object temperature = call.argument("temperature");
                    final Object maxOutputTokens = call.argument("maxOutputTokens");
                    final Object stream = call.argument("stream");
                    if (id == null || !(messages instanceof List)) {
                        result.error("bad_request", "An id and messages are required", null);
                        return;
                    }
                    pool.execute(new Runnable() {
                        @Override
                        public void run() {
                            generate(
                                    id,
                                    system,
                                    (List<?>) messages,
                                    temperature instanceof Number
                                            ? ((Number) temperature).floatValue() : null,
                                    maxOutputTokens instanceof Number
                                            ? ((Number) maxOutputTokens).intValue() : null,
                                    Boolean.TRUE.equals(stream),
                                    result);
                        }
                    });
                    break;
                case "cancel":
                    cancel(call.<String>argument("id"));
                    result.success(null);
                    break;
                default:
                    result.notImplemented();
            }
        } catch (Throwable e) {
            Log.w(TAG, "AICore call failed: " + call.method, e);
            result.error("failed", e.toString(), null);
        }
    }

    /** The ML Kit client, created on first use and kept for the engine's life. */
    private synchronized GenerativeModelFutures client() {
        if (futures == null) {
            model = Generation.INSTANCE.getClient();
            futures = GenerativeModelFutures.from(model);
        }
        return futures;
    }

    private void status(MethodChannel.Result result) {
        try {
            Integer status = client().checkStatus().get();
            reply(result, statusName(status == null ? FeatureStatus.UNAVAILABLE : status));
        } catch (Throwable e) {
            Log.i(TAG, "AICore status unavailable: " + e);
            fail(result, e);
        }
    }

    private static String statusName(int status) {
        switch (status) {
            case FeatureStatus.AVAILABLE:
                return "available";
            case FeatureStatus.DOWNLOADABLE:
                return "downloadable";
            case FeatureStatus.DOWNLOADING:
                return "downloading";
            default:
                return "unavailable";
        }
    }

    private void download(MethodChannel.Result result) {
        final AtomicLong total = new AtomicLong(0);
        final AtomicLong lastSent = new AtomicLong(0);
        final AtomicReference<GenAiException> failure = new AtomicReference<>();
        try {
            ListenableFuture<Void> done = client().download(new DownloadCallback() {
                @Override
                public void onDownloadStarted(long bytesToDownload) {
                    total.set(bytesToDownload);
                    progress(0, bytesToDownload);
                }

                @Override
                public void onDownloadProgress(long totalBytesDownloaded) {
                    long now = SystemClock.elapsedRealtime();
                    if (now - lastSent.get() < PROGRESS_INTERVAL_MS) return;
                    lastSent.set(now);
                    progress(totalBytesDownloaded, total.get());
                }

                @Override
                public void onDownloadCompleted() {
                    progress(total.get(), total.get());
                }

                @Override
                public void onDownloadFailed(GenAiException e) {
                    failure.set(e);
                }
            });
            done.get();
            GenAiException failed = failure.get();
            if (failed != null) {
                fail(result, failed);
            } else {
                reply(result, Boolean.TRUE);
            }
        } catch (Throwable e) {
            GenAiException failed = failure.get();
            fail(result, failed != null ? failed : e);
        } finally {
            downloading.set(false);
        }
    }

    private void progress(long downloaded, long total) {
        Map<String, Object> args = new HashMap<>();
        args.put("downloaded", downloaded);
        args.put("total", total);
        invoke("downloadProgress", args);
    }

    private void generate(
            final String id,
            String system,
            List<?> messages,
            Float temperature,
            Integer maxOutputTokens,
            boolean stream,
            MethodChannel.Result result) {
        try {
            GenerativeModelFutures client = client();
            boolean hasSystem = system != null && !system.trim().isEmpty();
            boolean asInstruction = hasSystem && takesSystemInstructions(client);
            // A model without system instructions (Gemini Nano 2) reads the
            // same text at the head of the first user turn instead.
            List<Content> contents = contents(messages, hasSystem && !asInstruction ? system : null);
            if (contents.isEmpty()) {
                reply(result, "bad_request", "Nothing to answer", null);
                return;
            }

            GenerateContentRequest.Builder builder = new GenerateContentRequest.Builder(contents);
            if (asInstruction) builder.setSystemInstruction(new SystemInstruction(system));
            if (temperature != null) builder.setTemperature(temperature);
            if (maxOutputTokens != null) builder.setMaxOutputTokens(maxOutputTokens);
            GenerateContentRequest request = builder.build();

            final StringBuilder streamed = new StringBuilder();
            ListenableFuture<GenerateContentResponse> future;
            if (stream) {
                future = client.generateContent(request, new StreamingCallback() {
                    @Override
                    public void onNewText(String text) {
                        if (text == null || text.isEmpty()) return;
                        synchronized (streamed) {
                            streamed.append(text);
                        }
                        Map<String, Object> args = new HashMap<>();
                        args.put("id", id);
                        args.put("text", text);
                        invoke("chunk", args);
                    }
                });
            } else {
                future = client.generateContent(request);
            }

            synchronized (generations) {
                if (cancelledEarly.remove(id)) {
                    future.cancel(true);
                } else {
                    running.put(id, future);
                }
            }

            GenerateContentResponse response = future.get();
            String text;
            synchronized (streamed) {
                text = streamed.toString();
            }
            Integer finishReason = null;
            List<Candidate> candidates = response.getCandidates();
            if (candidates != null && !candidates.isEmpty()) {
                Candidate first = candidates.get(0);
                finishReason = first.getFinishReason();
                // Streamed or not, the longer of the two: chunks are deltas,
                // and whether the final response repeats them all is not
                // something the documentation promises.
                String whole = first.getText();
                if (whole != null && whole.length() > text.length()) text = whole;
            }

            Map<String, Object> reply = new HashMap<>();
            reply.put("text", text);
            reply.put("finishReason", finishReason);
            reply(result, reply);
        } catch (Throwable e) {
            fail(result, e);
        } finally {
            synchronized (generations) {
                running.remove(id);
                cancelledEarly.remove(id);
            }
        }
    }

    /** Whether the model takes a system instruction (Gemini Nano 3 and later). */
    private boolean takesSystemInstructions(GenerativeModelFutures client) {
        Boolean known;
        synchronized (this) {
            known = systemInstructions;
        }
        if (known != null) return known;
        try {
            List<Integer> features = client.getAvailableFeatures().get();
            boolean takes = features != null && features.contains(Feature.SYSTEM_PROMPT);
            synchronized (this) {
                systemInstructions = takes;
            }
            return takes;
        } catch (Throwable e) {
            // Not remembered: asked again next time. Folding the instruction
            // into the prompt works on every model meanwhile.
            Log.i(TAG, "Could not tell whether system instructions work: " + e);
            return false;
        }
    }

    /**
     * The conversation as ML Kit wants it: {role: "user" | "model", text}
     * maps in order. [prefix], when given, opens the first user turn.
     */
    private static List<Content> contents(List<?> messages, String prefix) {
        List<Content> out = new ArrayList<>();
        boolean prefixed = prefix == null;
        for (Object item : messages) {
            if (!(item instanceof Map)) continue;
            Map<?, ?> message = (Map<?, ?>) item;
            Object text = message.get("text");
            if (!(text instanceof String) || ((String) text).trim().isEmpty()) continue;
            boolean fromModel = "model".equals(message.get("role"));
            String body = (String) text;
            if (!prefixed && !fromModel) {
                body = prefix + "\n\n" + body;
                prefixed = true;
            }
            out.add(new Content.Builder()
                    .role(fromModel ? Content.Role.MODEL : Content.Role.USER)
                    .text(body)
                    .build());
        }
        return out;
    }

    private void cancel(String id) {
        if (id == null) return;
        synchronized (generations) {
            ListenableFuture<GenerateContentResponse> future = running.get(id);
            if (future != null) {
                future.cancel(true);
            } else {
                cancelledEarly.add(id);
            }
        }
    }

    /** The ML Kit exception behind [error], however deeply it is wrapped. */
    private static GenAiException genAiCause(Throwable error) {
        Throwable cause = error;
        for (int depth = 0; cause != null && depth < 8; depth++) {
            if (cause instanceof GenAiException) return (GenAiException) cause;
            cause = cause.getCause();
        }
        return null;
    }

    private static boolean isCancellation(Throwable error) {
        Throwable cause = error;
        for (int depth = 0; cause != null && depth < 8; depth++) {
            if (cause instanceof CancellationException
                    || cause instanceof InterruptedException) {
                return true;
            }
            cause = cause.getCause();
        }
        return false;
    }

    private void fail(MethodChannel.Result result, Throwable error) {
        GenAiException genAi = genAiCause(error);
        if (genAi != null) {
            Map<String, Object> details = new HashMap<>();
            details.put("errorCode", genAi.getErrorCode());
            Duration delay = genAi.getRetryDelay();
            if (delay != null) details.put("retryDelayMs", delay.toMillis());
            reply(result, "genai", String.valueOf(genAi.getMessage()), details);
        } else if (isCancellation(error)) {
            reply(result, "cancelled", "Cancelled", null);
        } else {
            Log.w(TAG, "AICore failed", error);
            reply(result, "failed", error.toString(), null);
        }
    }

    private void reply(final MethodChannel.Result result, final Object value) {
        main.post(new Runnable() {
            @Override
            public void run() {
                try {
                    result.success(value);
                } catch (Throwable e) {
                    Log.w(TAG, "Could not answer Dart", e);
                }
            }
        });
    }

    private void reply(
            final MethodChannel.Result result,
            final String code,
            final String message,
            final Object details) {
        main.post(new Runnable() {
            @Override
            public void run() {
                try {
                    result.error(code, message, details);
                } catch (Throwable e) {
                    Log.w(TAG, "Could not answer Dart", e);
                }
            }
        });
    }

    /** Calls into Dart, on the platform thread as channels require. */
    private void invoke(final String method, final Object args) {
        main.post(new Runnable() {
            @Override
            public void run() {
                MethodChannel current = channel;
                if (current == null) return;
                try {
                    current.invokeMethod(method, args);
                } catch (Throwable e) {
                    Log.w(TAG, "Could not reach Dart: " + method, e);
                }
            }
        });
    }
}
