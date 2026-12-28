package app.dencam.camera

import android.app.Application
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.IBinder
import android.os.PowerManager

class DenCamApp : Application() {
    lateinit var controller: CameraController
        private set

    override fun onCreate() {
        super.onCreate()
        controller = CameraController(this)
    }
}

/** Keeps capture legal and alive while the camera is armed. Started only from the visible activity, never at boot. */
class CameraService : Service() {
    private var wake: PowerManager.WakeLock? = null
    private var wifi: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        getSystemService(NotificationManager::class.java)
            .createNotificationChannel(NotificationChannel(CHANNEL, "Camera status", NotificationManager.IMPORTANCE_LOW))
        // Bounded: renewed on every state command, released with the service.
        wake = getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "dencam:armed").apply { setReferenceCounted(false) }
        wifi = applicationContext.getSystemService(WifiManager::class.java)
            .createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "dencam:armed").apply { setReferenceCounted(false); acquire() }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val recording = intent?.getBooleanExtra("recording", false) == true
        val microphone = checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        val type = ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA or if (microphone) ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE else 0
        try {
            startForeground(1, notification(recording), type)
        } catch (e: Exception) {
            stopSelf()
            return START_NOT_STICKY
        }
        wake?.acquire(12 * 60 * 60 * 1000L)
        return START_NOT_STICKY // after a kill the operator must re-arm on the phone
    }

    private fun notification(recording: Boolean): Notification = Notification.Builder(this, CHANNEL)
        .setSmallIcon(R.drawable.ic_status)
        .setContentTitle(if (recording) "Recording" else "Camera armed")
        .setContentText(if (recording) "DenCam is recording to this phone" else "Studio can start a recording")
        .setOngoing(true)
        .setContentIntent(PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE))
        .build()

    override fun onDestroy() {
        wake?.release()
        wifi?.release()
    }

    companion object {
        private const val CHANNEL = "status"
        fun start(c: Context) = recording(c, false)
        fun recording(c: Context, on: Boolean) {
            runCatching { c.startForegroundService(Intent(c, CameraService::class.java).putExtra("recording", on)) }
        }
        fun stop(c: Context) { c.stopService(Intent(c, CameraService::class.java)) }
    }
}
