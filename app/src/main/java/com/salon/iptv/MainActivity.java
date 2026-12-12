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
import android.provider.Settings;
import android.view.KeyEvent;
import android.view.View;
import android.view.WindowManager;
import android.webkit.JavascriptInterface;
import android.webkit.WebChromeClient;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;

import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;

public class MainActivity extends Activity {
    private WebView web;
    private ValueCallback<Uri[]> fileCb;
    private static final int PICK = 41;

    @SuppressLint({"SetJavaScriptEnabled", "AddJavascriptInterface"})
    @Override
    protected void onCreate(Bundle state) {
        super.onCreate(state);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        web = new WebView(this);
        web.setBackgroundColor(Color.BLACK);
        setContentView(web);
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
        web.setWebViewClient(new WebViewClient());
        web.addJavascriptInterface(new NativeNet(), "NativeNet");
        web.setFocusable(true);
        web.setFocusableInTouchMode(true);
        web.requestFocus();
        web.loadUrl("file:///android_asset/index.html");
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
        super.onPause();
    }

    /** HTTP requests for the Xtream API without browser CORS limits. */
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
                    if (in != null) while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
                    body = out.toString("UTF-8");
                    ok = code < 400;
                    if (!ok) body = "HTTP " + code;
                } catch (Exception ex) {
                    ok = false;
                    body = String.valueOf(ex.getMessage());
                }
                final String qid = JSONObject.quote(id);
                final int CH = 262144;
                String last = body;
                if (ok && body.length() > CH) {
                    int i = 0;
                    while (i + CH < body.length()) {
                        int end = i + CH;
                        if (Character.isHighSurrogate(body.charAt(end - 1))) end--;
                        final String js = "window.__nc&&__nc(" + qid + "," + JSONObject.quote(body.substring(i, end)) + ")";
                        runOnUiThread(() -> web.evaluateJavascript(js, null));
                        i = end;
                    }
                    last = body.substring(i);
                }
                final String js = "window.__nr&&__nr(" + qid + "," + ok + "," + JSONObject.quote(last) + ")";
                runOnUiThread(() -> web.evaluateJavascript(js, null));
            }).start();
        }
    }
}
