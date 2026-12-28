package com.quest.quest_files

import android.content.pm.ApplicationInfo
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
}
