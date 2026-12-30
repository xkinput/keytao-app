package ink.rea.keytao_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Process
import android.os.ResultReceiver
import android.os.SystemClock
import android.util.Log
import java.io.File

class KeytaoRimeDeployService : Service() {
    private data class Request(
        val receiver: ResultReceiver,
        val timeoutMs: Long,
        val testRoot: String?,
    )

    private val deployments = KeytaoRimeDeploymentQueue<Request>()
    private val mainHandler = Handler(Looper.getMainLooper())
    private var lastStartId = 0
    private var deadlineMs = 0L
    private var pendingProcessExit: Runnable? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        cancelPendingProcessExit()
        lastStartId = startId
        val receiver = intent?.resultReceiver()
        if (receiver == null) {
            if (!deployments.running) stopSelf(startId)
            return START_NOT_STICKY
        }
        val request = Request(
            receiver,
            intent.getLongExtra(KeytaoRimeDeployContract.keyTimeoutMs, 180_000L).coerceAtLeast(1_000L),
            intent.getStringExtra(KeytaoRimeDeployContract.extraTestRoot),
        )
        val hasPlan = intent.getBooleanExtra(KeytaoRimeDeployContract.extraHasPlan, false)
        if (deployments.enqueue(request, hasPlan)) {
            startDeploymentForeground(tag)
            startBatch()
        } else {
            // Each waiter gets the remaining current run plus its own run budget.
            sendWaiting(request, (deadlineMs - SystemClock.elapsedRealtime()).coerceAtLeast(0) + request.timeoutMs)
        }
        return START_NOT_STICKY
    }

    private fun startBatch() {
        val requests = deployments.requests
        val timeoutMs = requests.maxOf { it.timeoutMs }
        val runBudgetMs = timeoutMs + resultGraceMs
        deadlineMs = SystemClock.elapsedRealtime() + runBudgetMs
        requests.forEach { sendWaiting(it, timeoutMs) }
        deployments.waiting.forEach { sendWaiting(it, runBudgetMs + it.timeoutMs) }
        try {
            requests.first().testRoot?.let {
                KeytaoAndroidPaths.setUserRootForTests(this, File(it))
            }
            KeytaoRimeDeployClient.runDeployment(
                applicationContext, timeoutMs, deployments.hasPlan, ::completeBatch,
            )
        } catch (error: Throwable) {
            completeBatch(KeytaoRimeDeployClient.Result(
                success = false,
                error = error.message ?: "Android RIME 部署失败",
            ))
        }
    }

    private fun completeBatch(result: KeytaoRimeDeployClient.Result) {
        val busy = !result.success && result.error == busyDeployError
        deliverResult(deployments.complete(busy, SystemClock.elapsedRealtime()), result)
        if (deployments.running) {
            startBatch()
        } else {
            stopDeploymentForeground()
            stopSelfResult(lastStartId)
            scheduleProcessExit()
        }
    }

    private fun cancelPendingProcessExit() {
        pendingProcessExit?.let { mainHandler.removeCallbacks(it) }
        pendingProcessExit = null
    }

    private fun scheduleProcessExit() {
        cancelPendingProcessExit()
        val exitTask = Runnable {
            pendingProcessExit = null
            if (!deployments.running) {
                KeytaoRuntimeLog.flush(200)
                Process.killProcess(Process.myPid())
            }
        }
        pendingProcessExit = exitTask
        // Brief grace window so ResultReceiver IPC finishes delivering before the coordinator exits.
        mainHandler.postDelayed(exitTask, processExitDelayMs)
    }

    private fun deliverResult(requests: List<Request>, result: KeytaoRimeDeployClient.Result) {
        requests.forEach { request ->
            val data = Bundle().apply {
                putString(KeytaoRimeDeployContract.keyPath, result.path)
                putString(KeytaoRimeDeployContract.keySchemaName, result.schemaName)
                putBoolean(KeytaoRimeDeployContract.keyDeployed, result.deployed)
                putString(KeytaoRimeDeployContract.keyError, result.error)
                putString(KeytaoRimeDeployContract.keyWarning, result.warning)
            }
            send(
                request.receiver,
                if (result.success) KeytaoRimeDeployContract.resultOk else KeytaoRimeDeployContract.resultError,
                data,
            )
        }
    }

    private fun sendWaiting(request: Request, timeoutMs: Long) {
        send(request.receiver, KeytaoRimeDeployContract.resultWaiting, Bundle().apply {
            putLong(KeytaoRimeDeployContract.keyTimeoutMs, timeoutMs + resultGraceMs)
        })
    }

    private fun send(receiver: ResultReceiver, resultCode: Int, data: Bundle) {
        runCatching { receiver.send(resultCode, data) }
            .onFailure { Log.w(tag, "Failed to deliver deployment result", it) }
    }

    @Suppress("DEPRECATION")
    private fun Intent.resultReceiver(): ResultReceiver? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            getParcelableExtra(KeytaoRimeDeployContract.extraReceiver, ResultReceiver::class.java)
        } else {
            getParcelableExtra(KeytaoRimeDeployContract.extraReceiver)
        }

    companion object {
        // Must stay identical to `ANDROID_DEPLOY_BUSY_ERROR` in
        // `crates/keytao-app-core/src/deploy.rs`.
        internal const val busyDeployError = "应用正在部署，请稍后重试"
        private const val tag = "KeytaoRimeDeploy"
        private const val resultGraceMs = 1_000L
        private const val processExitDelayMs = 250L
    }
}

private const val notificationChannelId = "keytao_rime_deploy"

// Shared by the coordinator and worker services, which run in separate processes.
internal fun Service.startDeploymentForeground(tag: String) {
    runCatching {
        ensureNotificationChannel()
        val notification = buildDeploymentNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(KeytaoRimeDeployContract.notificationId, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(KeytaoRimeDeployContract.notificationId, notification)
        }
    }.onFailure { error ->
        runCatching { Log.w(tag, "Failed to enter foreground for deployment", error) }
    }
}

internal fun Service.stopDeploymentForeground() {
    runCatching { stopForeground(Service.STOP_FOREGROUND_REMOVE) }
}

private fun Service.ensureNotificationChannel() {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
    val manager = getSystemService(NotificationManager::class.java) ?: return
    if (manager.getNotificationChannel(notificationChannelId) != null) return
    manager.createNotificationChannel(NotificationChannel(
        notificationChannelId,
        getString(R.string.keytao_deploy_channel_name),
        NotificationManager.IMPORTANCE_LOW,
    ))
}

internal fun Service.buildDeploymentNotification(progressMessage: String? = null): Notification {
    val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        Notification.Builder(this, notificationChannelId)
    } else {
        @Suppress("DEPRECATION")
        Notification.Builder(this)
    }
    return builder
        .setContentTitle(getString(R.string.keytao_deploy_notification_title))
        .setContentText(progressMessage ?: getString(R.string.keytao_deploy_notification_text))
        .setSmallIcon(R.drawable.ic_keytao_notify_refresh)
        .setOngoing(true)
        .setOnlyAlertOnce(true)
        .build()
}
