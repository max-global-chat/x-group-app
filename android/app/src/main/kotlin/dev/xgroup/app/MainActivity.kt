package dev.xgroup.app

import android.content.Intent
import android.provider.CalendarContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Add-to-calendar: ACTION_INSERT into the user's calendar
        // app. No calendar permission needed — the calendar app
        // shows its own editor and the user confirms.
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
    }
}
