package com.quest.quest_files

import android.app.PendingIntent
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageInstaller
import android.net.Uri
import android.provider.Settings
import android.widget.Toast
import java.io.File
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlin.concurrent.thread

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "apps")
            .setMethodCallHandler { call, result ->
                if (call.method == "install") return@setMethodCallHandler install(call.arguments as List<*>, result)
                if (call.method != "list") return@setMethodCallHandler result.notImplemented()
                thread {
                    val pm = packageManager
                    val apps = pm.getInstalledApplications(0).filter {
                        val from = if (Build.VERSION.SDK_INT >= 30)
                            pm.getInstallSourceInfo(it.packageName).installingPackageName
                        else @Suppress("DEPRECATION") pm.getInstallerPackageName(it.packageName)
                        (it.flags and ApplicationInfo.FLAG_SYSTEM) == 0 &&
                            from?.startsWith("com.oculus") != true &&
                            from?.startsWith("com.meta") != true
                    }.map {
                        mapOf(
                            "pkg" to it.packageName,
                            "label" to pm.getApplicationLabel(it).toString(),
                            "files" to listOf(it.sourceDir) + (it.splitSourceDirs?.toList() ?: emptyList())
                        )
                    }
                    runOnUiThread { result.success(apps) }
                }
            }
    }

    private fun install(files: List<*>, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= 26 && !packageManager.canRequestPackageInstalls()) {
            startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")))
            return result.error("permission", "Allow installs, then tap Install again", null)
        }
        thread {
            try {
                val installer = packageManager.packageInstaller
                val id = installer.createSession(
                    PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL))
                installer.openSession(id).use { session ->
                    files.forEachIndexed { i, path ->
                        val file = File(path as String)
                        session.openWrite("$i.apk", 0, file.length()).use { out ->
                            file.inputStream().use { it.copyTo(out) }
                            session.fsync(out)
                        }
                    }
                    val flags = PendingIntent.FLAG_UPDATE_CURRENT or
                        (if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0)
                    val status = PendingIntent.getActivity(this, id, Intent(this, MainActivity::class.java), flags)
                    session.commit(status.intentSender)
                }
                runOnUiThread { result.success(null) }
            } catch (e: Exception) {
                runOnUiThread { result.error("install", e.message, null) }
            }
        }
    }

    @Suppress("DEPRECATION")
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        val code = intent.getIntExtra(PackageInstaller.EXTRA_STATUS, -999)
        if (code == PackageInstaller.STATUS_PENDING_USER_ACTION) {
            intent.getParcelableExtra<Intent>(Intent.EXTRA_INTENT)?.let { startActivity(it) }
        } else if (code != -999 && code != PackageInstaller.STATUS_SUCCESS) {
            Toast.makeText(this, intent.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE), Toast.LENGTH_LONG).show()
        }
    }
}
