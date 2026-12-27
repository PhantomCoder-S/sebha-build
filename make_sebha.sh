#!/usr/bin/env bash
# Creates the Sebha app in ./sebha (Android). Run: bash make_sebha.sh
set -euo pipefail
[ -e sebha ] && { echo "A 'sebha' folder already exists here."; exit 1; }
flutter create --org com.ANUBIS --project-name sebha --platforms android sebha
cd sebha
rm -rf test
K=android/app/src/main/kotlin/com/ANUBIS/sebha

cat > lib/main.dart <<'EOF'
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

void main() => runApp(const MaterialApp(
    debugShowCheckedModeBanner: false, title: 'Sebha', home: Sebha()));

const channel = MethodChannel('sebha');
const bg = Color(0xFF0E3B36), bead = Color(0xFFE0A84E), ink = Color(0xFFF2F7F5);

class Sebha extends StatefulWidget {
  const Sebha({super.key});
  @override
  State<Sebha> createState() => _SebhaState();
}

class _SebhaState extends State<Sebha> {
  int count = 0;
  bool vibrate = true;

  @override
  void initState() {
    super.initState();
    channel.setMethodCallHandler((call) async {
      if (call.method == 'count') setState(() => count = call.arguments as int);
    });
    send('start');
    channel.invokeMethod<bool>('getVibrate').then((v) {
      if (mounted) setState(() => vibrate = v ?? true);
    });
  }

  void openSettings() {
    showModalBottomSheet(
      context: context,
      builder: (_) => StatefulBuilder(
        builder: (_, setSheet) => SafeArea(
          child: SwitchListTile(
            title: const Text('Vibrate on every count'),
            value: vibrate,
            onChanged: (v) {
              setSheet(() => vibrate = v);
              channel.invokeMethod('setVibrate', v);
            },
          ),
        ),
      ),
    );
  }

  Future<void> send(String method) async {
    final n = await channel.invokeMethod<int>(method);
    if (n != null && mounted) setState(() => count = n);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: bg,
      body: SafeArea(
        child: Column(children: [
          Align(
            alignment: Alignment.centerRight,
            child: IconButton(
              tooltip: 'Settings',
              icon: const Icon(Icons.settings, color: ink),
              onPressed: openSettings,
            ),
          ),
          Expanded(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => send('add'),
              child: Center(
                child: FractionallySizedBox(
                  widthFactor: 0.86,
                  child: AspectRatio(
                    aspectRatio: 1,
                    child: CustomPaint(
                      painter: Beads(count),
                      child: Padding(
                        padding: const EdgeInsets.all(48),
                        child: FittedBox(
                          child: Text('$count',
                              style: const TextStyle(
                                  color: ink, fontWeight: FontWeight.w200)),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          TextButton(
            onPressed: () => send('reset'),
            style: TextButton.styleFrom(
                foregroundColor: bead, minimumSize: const Size(160, 56)),
            child: const Text('Reset', style: TextStyle(fontSize: 20)),
          ),
          const SizedBox(height: 24),
        ]),
      ),
    );
  }
}

// 100 beads around the number; one lights up per count.
class Beads extends CustomPainter {
  Beads(this.count);
  final int count;

  @override
  void paint(Canvas canvas, Size size) {
    final lit = count == 0 ? 0 : (count - 1) % 100 + 1;
    final c = size.center(Offset.zero);
    final r = size.width / 2 - 6;
    for (var i = 0; i < 100; i++) {
      final a = 2 * pi * i / 100 - pi / 2;
      canvas.drawCircle(c + Offset(cos(a), sin(a)) * r, 3.5,
          Paint()..color = i < lit ? bead : ink.withAlpha(40));
    }
  }

  @override
  bool shouldRepaint(Beads old) => old.count != count;
}
EOF

cat > $K/SebhaService.kt <<'EOF'
package com.ANUBIS.sebha

import android.app.*
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.*
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.*

object Counter {
    var listener: ((Int) -> Unit)? = null
    private val tone by lazy { ToneGenerator(AudioManager.STREAM_MUSIC, 100) }
    private fun prefs(c: Context) = c.getSharedPreferences("sebha", Context.MODE_PRIVATE)

    fun get(c: Context) = prefs(c).getInt("count", 0)

    fun vibrateOn(c: Context) = prefs(c).getBoolean("vibrate", true)

    fun setVibrate(c: Context, on: Boolean) =
        prefs(c).edit().putBoolean("vibrate", on).apply()

    // Alarm usage lets the vibration through while the screen is off.
    @Suppress("DEPRECATION")
    private fun buzz(c: Context) {
        val v = c.getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_ALARM).build()
        if (Build.VERSION.SDK_INT >= 26)
            v.vibrate(VibrationEffect.createOneShot(40, VibrationEffect.DEFAULT_AMPLITUDE), attrs)
        else v.vibrate(40, attrs)
    }

    fun add(c: Context): Int {
        if (vibrateOn(c)) buzz(c)
        val n = get(c) + 1
        save(c, n)
        if (n % 100 == 0) tone.startTone(ToneGenerator.TONE_CDMA_ALERT_CALL_GUARD, 900)
        return n
    }

    fun reset(c: Context): Int { save(c, 0); return 0 }

    private fun save(c: Context, n: Int) {
        prefs(c).edit().putInt("count", n).apply()
        listener?.invoke(n)
    }
}

// Keeps a media session alive so volume buttons reach us with the screen off.
class SebhaService : Service() {
    private var session: MediaSession? = null
    private var silence: AudioTrack? = null
    private var held = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == "stop") { stopSelf(); return START_NOT_STICKY }
        showNotification()
        if (session == null) startSession()
        return START_STICKY
    }

    private fun startSession() {
        val volume = object : VolumeProvider(VOLUME_CONTROL_RELATIVE, 100, 50) {
            override fun onAdjustVolume(direction: Int) {
                // 0 means the button was released; count once per press.
                if (direction == 0) held = false
                else if (!held) { held = true; Counter.add(this@SebhaService) }
            }
        }
        session = MediaSession(this, "sebha").apply {
            setPlaybackState(PlaybackState.Builder()
                .setState(PlaybackState.STATE_PLAYING, 0, 1f).build())
            setPlaybackToRemote(volume)
            isActive = true
        }
        // Silent loop: many phones only send buttons to apps that are "playing".
        val rate = 8000
        silence = AudioTrack(AudioManager.STREAM_MUSIC, rate, AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT, rate * 2, AudioTrack.MODE_STATIC).apply {
            write(ShortArray(rate), 0, rate)
            setLoopPoints(0, rate, -1)
            play()
        }
    }

    private fun showNotification() {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel("sebha", "Sebha", NotificationManager.IMPORTANCE_LOW))
            Notification.Builder(this, "sebha")
        } else Notification.Builder(this)
        val stop = PendingIntent.getService(this, 0,
            Intent(this, SebhaService::class.java).setAction("stop"),
            PendingIntent.FLAG_IMMUTABLE)
        val note = builder.setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle("Sebha is counting")
            .setContentText("Volume buttons add 1")
            .addAction(Notification.Action.Builder(null, "Stop", stop).build())
            .setOngoing(true).build()
        if (Build.VERSION.SDK_INT >= 29)
            startForeground(1, note, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
        else startForeground(1, note)
    }

    override fun onDestroy() {
        session?.release()
        silence?.release()
        super.onDestroy()
    }
}
EOF

cat > $K/MainActivity.kt <<'EOF'
package com.ANUBIS.sebha

import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.view.KeyEvent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= 33)
            requestPermissions(arrayOf("android.permission.POST_NOTIFICATIONS"), 1)
    }

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, "sebha")
        Counter.listener = { n -> runOnUiThread { channel.invokeMethod("count", n) } }
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "start" -> {
                    val service = Intent(this, SebhaService::class.java)
                    if (Build.VERSION.SDK_INT >= 26) startForegroundService(service)
                    else startService(service)
                    result.success(Counter.get(this))
                }
                "add" -> result.success(Counter.add(this))
                "reset" -> result.success(Counter.reset(this))
                "getVibrate" -> result.success(Counter.vibrateOn(this))
                "setVibrate" -> {
                    Counter.setVibrate(this, call.arguments as Boolean)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    // While the app is on screen, handle the volume buttons directly.
    override fun onKeyDown(keyCode: Int, event: KeyEvent): Boolean {
        if (keyCode == KeyEvent.KEYCODE_VOLUME_UP || keyCode == KeyEvent.KEYCODE_VOLUME_DOWN) {
            if (event.repeatCount == 0) Counter.add(this)
            return true
        }
        return super.onKeyDown(keyCode, event)
    }
}
EOF

python3 - <<'EOF'
p = 'android/app/src/main/AndroidManifest.xml'
s = open(p).read()
perms = ''.join(f'    <uses-permission android:name="android.permission.{n}"/>\n' for n in
    ('VIBRATE', 'FOREGROUND_SERVICE', 'FOREGROUND_SERVICE_MEDIA_PLAYBACK', 'POST_NOTIFICATIONS'))
s = s.replace('    <application', perms + '    <application', 1)
s = s.replace('    </application>', '        <service android:name=".SebhaService" android:exported="false"\n            android:foregroundServiceType="mediaPlayback"/>\n    </application>', 1)
open(p, 'w').write(s)
EOF

echo "Done. Now: cd sebha && flutter run"
