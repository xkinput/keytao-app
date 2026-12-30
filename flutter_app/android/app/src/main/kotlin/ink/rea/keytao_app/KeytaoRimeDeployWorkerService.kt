package ink.rea.keytao_app

import android.app.NotificationManager
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.Process
import android.os.ResultReceiver
import android.util.Log
import java.io.File
import java.util.concurrent.atomic.AtomicReference

class KeytaoRimeDeployWorkerService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        super.onDestroy()
        // Preserve .rendering when a timed-out native renderer is still running.
        if (deploymentOwner.get() === this) Process.killProcess(Process.myPid())
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val receiver = intent?.resultReceiver()
        if (receiver == null) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        try {
            intent.getStringExtra(KeytaoRimeDeployContract.extraTestRoot)?.let {
                KeytaoAndroidPaths.setUserRootForTests(this, File(it))
            }
        } catch (error: Exception) {
            runCatching { sendResult(receiver, DeploymentResult(error = error.message ?: "Invalid test root")) }
            stopSelf(startId)
            return START_NOT_STICKY
        }
        if (!deploymentOwner.compareAndSet(null, this)) {
            runCatching {
                sendResult(receiver, DeploymentResult(error = "Unexpected concurrent Android RIME deployment step"))
            }
            return START_NOT_STICKY
        }

        val hasPlan = intent.getBooleanExtra(KeytaoRimeDeployContract.extraHasPlan, false)
        try {
            // A dictionary compile must survive the app moving to the background.
            startDeploymentForeground(tag)
            Thread(
                {
                    try {
                        val result = try {
                            runDeployment(hasPlan)
                        } catch (error: Throwable) {
                            failureResult(error)
                        }
                        runCatching { sendResult(receiver, result) }
                    } finally {
                        deploymentOwner.compareAndSet(this, null)
                        stopDeploymentForeground()
                        runCatching { stopSelfResult(startId) }

                        // librime retains its native compiler heap until this process exits.
                        try {
                            Thread.sleep(processExitDelayMs)
                            KeytaoRuntimeLog.flush(200)
                        } finally {
                            Handler(Looper.getMainLooper()).post {
                                // Service starts run on this handler, so a new owner cannot race the kill.
                                if (deploymentOwner.get() == null) Process.killProcess(Process.myPid())
                            }
                        }
                    }
                },
                "KeyTao-Rime-Deployer",
            ).start()
        } catch (error: Throwable) {
            deploymentOwner.compareAndSet(this, null)
            runCatching { sendResult(receiver, failureResult(error)) }
            stopDeploymentForeground()
            runCatching { stopSelfResult(startId) }
        }
        return START_NOT_STICKY
    }

    private fun failureResult(error: Throwable): DeploymentResult {
        runCatching { Log.e(tag, "Android RIME deployment failed", error) }
        return DeploymentResult(error = error.message ?: "Android RIME 部署失败")
    }

    private fun runDeployment(hasPlan: Boolean): DeploymentResult {
        val root = KeytaoAndroidPaths.userRoot(applicationContext).absolutePath
        val handler = Handler(Looper.getMainLooper())
        val notificationManager = getSystemService(NotificationManager::class.java)
        val refresh = object : Runnable {
            private var lastMessage: String? = null

            override fun run() {
                if (deploymentOwner.get() !== this@KeytaoRimeDeployWorkerService) return
                val message = KeytaoNativeBridge.deploymentProgressMessage(root)
                if (message != null && message != lastMessage) {
                    runCatching {
                        notificationManager?.notify(
                            KeytaoRimeDeployContract.notificationId, buildDeploymentNotification(message),
                        )
                    }
                    lastMessage = message
                }
                handler.postDelayed(this, 250L)
            }
        }
        handler.post(refresh)
        try {
            check(KeytaoNativeBridge.loaded) { "KeyTao native bridge is unavailable" }
            KeytaoNativeBridge.configureLibjd(applicationContext.dataDir.absolutePath)
            KeytaoNativeBridge.setInputHabitsDir(applicationContext.noBackupFilesDir.absolutePath)
            val error = checkNotNull(
                KeytaoNativeBridge.nativeDeployPackages(root, hasPlan),
            ) {
                "Android RIME 部署失败"
            }
            return DeploymentResult(success = error.isEmpty(), error = error)
        } finally {
            handler.removeCallbacks(refresh)
        }
    }

    private fun sendResult(receiver: ResultReceiver, result: DeploymentResult) {
        val data = Bundle().apply {
            putString(KeytaoRimeDeployContract.keyError, result.error)
        }
        receiver.send(
            if (result.success) KeytaoRimeDeployContract.resultOk else KeytaoRimeDeployContract.resultError,
            data,
        )
    }

    @Suppress("DEPRECATION")
    private fun Intent.resultReceiver(): ResultReceiver? {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            getParcelableExtra(KeytaoRimeDeployContract.extraReceiver, ResultReceiver::class.java)
        } else {
            getParcelableExtra(KeytaoRimeDeployContract.extraReceiver)
        }
    }

    private data class DeploymentResult(
        val success: Boolean = false,
        val error: String = "",
    )

    companion object {
        private val deploymentOwner = AtomicReference<KeytaoRimeDeployWorkerService?>(null)
        private const val tag = "KeytaoRimeDeployWorker"
        private const val processExitDelayMs = 150L
    }
}
