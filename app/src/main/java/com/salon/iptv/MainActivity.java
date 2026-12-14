package com.salon.iptv;

import android.annotation.SuppressLint;
import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.webkit.ValueCallback;
import android.widget.Toast;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.widget.FrameLayout;
import androidx.core.content.FileProvider;
import java.io.File;
import java.io.FileOutputStream;
import android.view.ViewGroup;

import androidx.media3.common.C;
import androidx.media3.common.MediaItem;
import androidx.media3.common.MimeTypes;
import androidx.media3.common.PlaybackException;
import androidx.media3.common.Player;
import androidx.media3.datasource.DefaultHttpDataSource;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory;
import androidx.media3.ui.AspectRatioFrameLayout;
import androidx.media3.ui.PlayerView;
import android.provider.Settings;
import android.view.KeyEvent;
import android.view.View;
import android.view.WindowManager;
import android.webkit.JavascriptInterface;
import android.webkit.WebChromeClient;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.webkit.RenderProcessGoneDetail;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;

public class MainActivity extends Activity {
    private WebView web;
    private ValueCallback<Uri[]> fileCb;
    private static final int PICK = 41;
    private ExoPlayer player;
    private PlayerView pv;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private boolean sentReady = false;
    private int retries = 0;
    private String curUrl = null;
    private File pendingApk = null;

    @SuppressLint({"SetJavaScriptEnabled", "AddJavascriptInterface"})
    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        web = new WebView(this);
        web.setBackgroundColor(Color.TRANSPARENT);
        setupPlayer();
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);
        ViewGroup.LayoutParams mp = new ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT);
        root.addView(pv, mp);
        root.addView(web, new ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        setContentView(root);
        hideBars();

        WebSettings s = web.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);
        s.setDatabaseEnabled(true);
        s.setMediaPlaybackRequiresUserGesture(false);
        s.setAllowFileAccess(true);
        s.setAllowFileAccessFromFileURLs(true);
        s.setAllowUniversalAccessFromFileURLs(true);
        if (Build.VERSION.SDK_INT >= 21) s.setMixedContentMode(WebSettings.MIXED_CONTENT_ALWAYS_ALLOW);
        s.setUserAgentString(s.getUserAgentString() + " SalonTV/1.0");

        web.setWebChromeClient(new WebChromeClient() {
            @Override
            public Bitmap getDefaultVideoPoster() {
                return Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888);
            }

            @Override
            public boolean onShowFileChooser(WebView v, ValueCallback<Uri[]> cb, FileChooserParams p) {
                if (fileCb != null) fileCb.onReceiveValue(null);
                fileCb = cb;
                Intent i = new Intent(Intent.ACTION_GET_CONTENT);
                i.addCategory(Intent.CATEGORY_OPENABLE);
                i.setType("*/*");
                try {
                    startActivityForResult(Intent.createChooser(i, "בחירת קובץ"), PICK);
                } catch (Exception e) {
                    fileCb = null;
                    Toast.makeText(MainActivity.this, "לא נמצאה במכשיר אפליקציה לבחירת קבצים", Toast.LENGTH_LONG).show();
                    return false;
                }
                return true;
            }
        });
        web.setWebViewClient(new WebViewClient() {
            @Override
            public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
                // The page ran out of memory: restart the screen instead of closing the app.
                runOnUiThread(() -> recreate());
                return true;
            }
        });
        web.addJavascriptInterface(new NativeNet(), "NativeNet");
        web.addJavascriptInterface(new NativePlayer(), "NativePlayer");
        web.setFocusable(true);
        web.setFocusableInTouchMode(true);
        web.requestFocus();
        web.loadUrl("file:///android_asset/index.html");
    }

    /** Hardware-decoded playback (ExoPlayer) drawn under the transparent WebView. */
    private void setupPlayer() {
        DefaultHttpDataSource.Factory http = new DefaultHttpDataSource.Factory()
                .setUserAgent("VLC/3.0.20 LibVLC/3.0.20")
                .setAllowCrossProtocolRedirects(true)
                .setConnectTimeoutMs(15000)
                .setReadTimeoutMs(20000);
        player = new ExoPlayer.Builder(this)
                .setMediaSourceFactory(new DefaultMediaSourceFactory(http))
                .build();
        pv = new PlayerView(this);
        pv.setUseController(false);
        pv.setFocusable(false);
        pv.setResizeMode(AspectRatioFrameLayout.RESIZE_MODE_FIT);
        pv.setShutterBackgroundColor(Color.BLACK);
        pv.setPlayer(player);
        player.addListener(new Player.Listener() {
            @Override
            public void onPlaybackStateChanged(int state) {
                if (state == Player.STATE_READY && !sentReady) {
                    sentReady = true;
                    retries = 0;
                    emit("ready", 0, 0);
                } else if (state == Player.STATE_ENDED) {
                    emit("ended", 0, 0);
                }
            }

            @Override
            public void onIsPlayingChanged(boolean playing) {
                emit(playing ? "playing" : "paused", 0, 0);
            }

            @Override
            public void onPlayerError(PlaybackException err) {
                if (err.errorCode == PlaybackException.ERROR_CODE_BEHIND_LIVE_WINDOW) {
                    player.seekToDefaultPosition();
                    player.prepare();
                    return;
                }
                if (curUrl != null && retries < 2) {
                    retries++;
                    handler.postDelayed(() -> { if (curUrl != null) { player.prepare(); player.play(); } }, 1500);
                    return;
                }
                emitError(err.getErrorCodeName());
            }
        });
        handler.post(tick);
    }

    private final Runnable tick = new Runnable() {
        @Override
        public void run() {
            if (player != null && player.isPlaying()) {
                long d = player.getDuration();
                emit("time", player.getCurrentPosition(), d == C.TIME_UNSET ? -1 : d);
            }
            handler.postDelayed(this, 500);
        }
    };

    private void emit(String ev, long a, long b) {
        if (web != null) web.evaluateJavascript("window.__np&&__np('" + ev + "'," + a + "," + b + ")", null);
    }

    private void emitError(String msg) {
        if (web != null) web.evaluateJavascript("window.__np&&__np('error',0,0," + JSONObject.quote(String.valueOf(msg)) + ")", null);
    }

    /** Called from JavaScript; every call is moved to the main thread. */
    class NativePlayer {
        @JavascriptInterface
        public void play(final String url, final double startSec) {
            runOnUiThread(() -> {
                curUrl = url;
                sentReady = false;
                retries = 0;
                MediaItem.Builder b = new MediaItem.Builder().setUri(url);
                String u = url.toLowerCase();
                if (u.contains(".m3u8") || u.contains("output=m3u8") || u.contains("output=hls")) b.setMimeType(MimeTypes.APPLICATION_M3U8);
                player.setMediaItem(b.build());
                player.prepare();
                if (startSec > 1) player.seekTo((long) (startSec * 1000));
                player.play();
            });
        }

        @JavascriptInterface
        public void stop() {
            runOnUiThread(() -> { curUrl = null; player.stop(); player.clearMediaItems(); });
        }

        @JavascriptInterface
        public void pause() {
            runOnUiThread(() -> player.pause());
        }

        @JavascriptInterface
        public void resume() {
            runOnUiThread(() -> player.play());
        }

        @JavascriptInterface
        public void seek(final double sec) {
            runOnUiThread(() -> player.seekTo((long) Math.max(0, sec * 1000)));
        }

        @JavascriptInterface
        public void volume(final double v) {
            runOnUiThread(() -> player.setVolume((float) Math.max(0, Math.min(1, v))));
        }
    }

    /** In-app update: download the new APK and hand it to the Android installer. */
    private void installApk(File f) {
        if (Build.VERSION.SDK_INT >= 26 && !getPackageManager().canRequestPackageInstalls()) {
            pendingApk = f;
            emitUpd("perm", 0);
            try {
                startActivity(new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:" + getPackageName())));
            } catch (Exception e) {
                emitUpd("error", 0);
            }
            return;
        }
        pendingApk = null;
        try {
            Uri u = Build.VERSION.SDK_INT >= 24 ? FileProvider.getUriForFile(this, getPackageName() + ".files", f) : Uri.fromFile(f);
            Intent i = new Intent(Intent.ACTION_VIEW);
            i.setDataAndType(u, "application/vnd.android.package-archive");
            i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
            startActivity(i);
            emitUpd("install", 100);
        } catch (Exception e) {
            emitUpd("error", 0);
        }
    }

    private void emitUpd(String ev, int pct) {
        if (web != null) runOnUiThread(() -> web.evaluateJavascript("window.__up&&__up('" + ev + "'," + pct + ")", null));
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (pendingApk != null && (Build.VERSION.SDK_INT < 26 || getPackageManager().canRequestPackageInstalls())) installApk(pendingApk);
    }

    @Override
    protected void onDestroy() {
        handler.removeCallbacksAndMessages(null);
        if (player != null) { player.release(); player = null; }
        super.onDestroy();
    }

    private void hideBars() {
        web.setSystemUiVisibility(View.SYSTEM_UI_FLAG_FULLSCREEN | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                | View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY | View.SYSTEM_UI_FLAG_LAYOUT_STABLE
                | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN);
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) hideBars();
    }

    /** Remote keys the WebView does not receive as normal keyboard events. */
    @Override
    public boolean dispatchKeyEvent(KeyEvent e) {
        String k = null;
        switch (e.getKeyCode()) {
            case KeyEvent.KEYCODE_BACK: k = "Back"; break;
            case KeyEvent.KEYCODE_MENU: k = "Menu"; break;
            case KeyEvent.KEYCODE_GUIDE: k = "Guide"; break;
            case KeyEvent.KEYCODE_INFO: k = "Info"; break;
            case KeyEvent.KEYCODE_CHANNEL_UP: k = "ChUp"; break;
            case KeyEvent.KEYCODE_CHANNEL_DOWN: k = "ChDown"; break;
            case KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE:
            case KeyEvent.KEYCODE_MEDIA_PLAY:
            case KeyEvent.KEYCODE_MEDIA_PAUSE: k = "PlayPause"; break;
            case KeyEvent.KEYCODE_MEDIA_FAST_FORWARD: k = "FF"; break;
            case KeyEvent.KEYCODE_MEDIA_REWIND: k = "RW"; break;
            case KeyEvent.KEYCODE_MEDIA_STOP: k = "Stop"; break;
            case KeyEvent.KEYCODE_PROG_RED: k = "Fav"; break;
            case KeyEvent.KEYCODE_LAST_CHANNEL: k = "Recall"; break;
        }
        if (k == null) return super.dispatchKeyEvent(e);
        if (e.getAction() == KeyEvent.ACTION_UP) {
            final String key = k;
            web.evaluateJavascript("window.tvKey?tvKey(" + JSONObject.quote(key) + "):'exit'", v -> {
                if ("Back".equals(key) && v != null && v.contains("exit")) finish();
            });
        }
        return true;
    }

    @Override
    protected void onActivityResult(int req, int res, Intent data) {
        if (req == PICK && fileCb != null) {
            Uri[] r = null;
            if (res == RESULT_OK && data != null) {
                if (data.getData() != null) r = new Uri[]{data.getData()};
                else if (data.getClipData() != null && data.getClipData().getItemCount() > 0)
                    r = new Uri[]{data.getClipData().getItemAt(0).getUri()};
            }
            fileCb.onReceiveValue(r);
            fileCb = null;
            return;
        }
        super.onActivityResult(req, res, data);
    }

    @Override
    protected void onPause() {
        web.evaluateJavascript("window.tvPause&&tvPause()", null);
        if (player != null) player.pause();
        super.onPause();
    }

    /** HTTP requests for the Xtream API without browser CORS limits. */
    private static final long MAX_BYTES = 60L * 1024 * 1024;

    class NativeNet {
        @JavascriptInterface
        public String androidId() {
            try {
                String a = Settings.Secure.getString(getContentResolver(), Settings.Secure.ANDROID_ID);
                return a == null ? "" : a;
            } catch (Exception e) {
                return "";
            }
        }

        @JavascriptInterface
        public int appVersion() {
            try {
                return getPackageManager().getPackageInfo(getPackageName(), 0).versionCode;
            } catch (Exception e) {
                return 0;
            }
        }

        @JavascriptInterface
        public void update(final String url) {
            new Thread(() -> {
                try {
                    File dir = getExternalFilesDir(null);
                    if (dir == null) dir = getFilesDir();
                    File f = new File(dir, "update.apk");
                    HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
                    c.setConnectTimeout(15000);
                    c.setReadTimeout(60000);
                    c.setInstanceFollowRedirects(true);
                    int code = c.getResponseCode();
                    if (code >= 400) { emitUpd("error", 0); return; }
                    long len = c.getContentLength();
                    InputStream in = c.getInputStream();
                    FileOutputStream out = new FileOutputStream(f);
                    byte[] buf = new byte[65536];
                    long got = 0;
                    int n, last = -1;
                    while ((n = in.read(buf)) > 0) {
                        out.write(buf, 0, n);
                        got += n;
                        if (len > 0) {
                            int p = (int) (got * 100 / len);
                            if (p != last) { last = p; emitUpd("progress", p); }
                        }
                    }
                    out.close();
                    in.close();
                    c.disconnect();
                    runOnUiThread(() -> installApk(f));
                } catch (Throwable t) {
                    emitUpd("error", 0);
                }
            }).start();
        }

        @JavascriptInterface
        public void exit() {
            runOnUiThread(() -> finishAndRemoveTask());
        }

        @JavascriptInterface
        public void get(final String id, final String url) {
            new Thread(() -> {
                boolean ok;
                String body;
                try {
                    HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
                    c.setConnectTimeout(15000);
                    c.setReadTimeout(90000);
                    c.setInstanceFollowRedirects(true);
                    c.setRequestProperty("User-Agent", "VLC/3.0.20 LibVLC/3.0.20");
                    int code = c.getResponseCode();
                    InputStream in = code < 400 ? c.getInputStream() : c.getErrorStream();
                    ByteArrayOutputStream out = new ByteArrayOutputStream();
                    byte[] buf = new byte[16384];
                    int n;
                    long total = 0;
                    boolean tooBig = false;
                    if (in != null) while ((n = in.read(buf)) > 0) {
                        total += n;
                        if (total > MAX_BYTES) { tooBig = true; break; }
                        out.write(buf, 0, n);
                    }
                    if (in != null) in.close();
                    c.disconnect();
                    if (tooBig) {
                        ok = false;
                        body = "too_large";
                    } else {
                        body = out.toString("UTF-8");
                        ok = code < 400;
                        if (!ok) body = "HTTP " + code;
                    }
                    out = null;
                } catch (Throwable ex) {
                    ok = false;
                    body = ex instanceof OutOfMemoryError ? "too_large" : String.valueOf(ex.getMessage());
                }
                final String qid = JSONObject.quote(id);
                final int CH = 262144;
                String last = body;
                if (ok && body.length() > CH) {
                    int i = 0;
                    try {
                        while (i + CH < body.length()) {
                            int end = i + CH;
                            if (Character.isHighSurrogate(body.charAt(end - 1))) end--;
                            final String js = "window.__nc&&__nc(" + qid + "," + JSONObject.quote(body.substring(i, end)) + ")";
                            final java.util.concurrent.CountDownLatch done = new java.util.concurrent.CountDownLatch(1);
                            runOnUiThread(() -> web.evaluateJavascript(js, r -> done.countDown()));
                            done.await(10, java.util.concurrent.TimeUnit.SECONDS);
                            i = end;
                        }
                    } catch (Throwable t) {
                        ok = false;
                    }
                    last = ok ? body.substring(i) : "too_large";
                }
                final String js = "window.__nr&&__nr(" + qid + "," + ok + "," + JSONObject.quote(last) + ")";
                runOnUiThread(() -> web.evaluateJavascript(js, null));
            }).start();
        }
    }
}
