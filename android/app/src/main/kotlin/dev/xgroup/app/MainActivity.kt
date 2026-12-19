package dev.xgroup.app

import android.content.Intent
import android.provider.CalendarContract
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// FlutterFragmentActivity: required by local_auth (biometric
// prompt is a Fragment). Hosts two channels: add-to-calendar
// (ACTION_INSERT, no calendar permission — the calendar app
// shows its own editor) and FLAG_SECURE (app lock / view-once
// hide content from recents + screenshots).
class MainActivity : FlutterFragmentActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.xgroup.app/calendar")
            .setMethodCallHandler { call, result ->
                if (call.method != "insertEvent") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    val intent = Intent(Intent.ACTION_INSERT)
                        .setData(CalendarContract.Events.CONTENT_URI)
                        .putExtra(CalendarContract.Events.TITLE, call.argument<String>("title") ?: "")
                        .putExtra(
                            CalendarContract.Events.DESCRIPTION,
                            call.argument<String>("description") ?: ""
                        )
                        .putExtra(
                            CalendarContract.Events.EVENT_LOCATION,
                            call.argument<String>("location") ?: ""
                        )
                        .putExtra(
                            CalendarContract.EXTRA_EVENT_BEGIN_TIME,
                            call.argument<Long>("begin") ?: 0L
                        )
                        .putExtra(
                            CalendarContract.EXTRA_EVENT_END_TIME,
                            call.argument<Long>("end") ?: 0L
                        )
                    startActivity(intent)
                    result.success(true)
                } catch (e: Exception) {
                    result.success(false)
                }
            }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "xgroup/secure_window"
        ).setMethodCallHandler { call, result ->
            if (call.method == "setSecure") {
                val secure = call.argument<Boolean>("secure") ?: false
                runOnUiThread {
                    if (secure) {
                        window.setFlags(
                            WindowManager.LayoutParams.FLAG_SECURE,
                            WindowManager.LayoutParams.FLAG_SECURE
                        )
                    } else {
                        window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    }
                }
                result.success(null)
            } else {
                result.notImplemented()
            }
        }
    }
}
