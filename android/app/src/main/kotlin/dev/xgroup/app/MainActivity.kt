package dev.xgroup.app

import android.app.KeyguardManager
import android.app.NotificationManager
import android.content.ContentValues
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.ContactsContract
import android.content.ContentProviderOperation
import android.provider.CalendarContract
import android.view.WindowManager
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import java.util.Locale
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

// FlutterFragmentActivity: required by local_auth (biometric
// prompt is a Fragment). Hosts three channels: add-to-calendar
// (ACTION_INSERT, no calendar permission), FLAG_SECURE (app
// lock / view-once hide from recents + screenshots) and
// save-to-gallery (MediaStore "X Group" album, scoped storage:
// own media needs no permission on Android 10+; Dart only calls
// it when Save-to-Gallery is ON for that chat).
class MainActivity : FlutterFragmentActivity() {
    // Deep links: cold start intent is handed to Dart once via
    // getInitialLink; warm links (singleTop onNewIntent) are
    // pushed through onLink so a tapped invite while the app is
    // open actually opens instead of being dropped.
    private var deepLinkChannel: MethodChannel? = null
    private var initialLink: String? = null
    private var initialLinkTaken = false
    // Offline system TTS for voice-guided help. Lazily created;
    // uses only voices already on the phone, downloads nothing.
    private var tts: TextToSpeech? = null
    private var ttsReady = false
    private var ttsPending: MutableList<() -> Unit> = mutableListOf()
    private var ttsResult: MethodChannel.Result? = null

    private fun withTts(action: () -> Unit) {
        if (ttsReady) { action(); return }
        ttsPending.add(action)
        if (tts == null) {
            tts = TextToSpeech(this) { status ->
                ttsReady = status == TextToSpeech.SUCCESS
                val pending = ttsPending
                ttsPending = mutableListOf()
                pending.forEach { it() }
            }
            tts?.setOnUtteranceProgressListener(object : UtteranceProgressListener() {
                override fun onStart(id: String?) {}
                override fun onDone(id: String?) {
                    runOnUiThread { ttsResult?.success(true); ttsResult = null }
                }
                @Deprecated("deprecated")
                override fun onError(id: String?) {
                    runOnUiThread { ttsResult?.success(false); ttsResult = null }
                }
                override fun onError(id: String?, code: Int) {
                    runOnUiThread { ttsResult?.success(false); ttsResult = null }
                }
                override fun onStop(id: String?, interrupted: Boolean) {
                    runOnUiThread { ttsResult?.success(true); ttsResult = null }
                }
            })
        }
    }

    override fun onDestroy() {
        tts?.stop()
        tts?.shutdown()
        tts = null
        super.onDestroy()
    }

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        initialLink = intent?.dataString
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        val link = intent.dataString ?: return
        val channel = deepLinkChannel
        if (channel != null) {
            channel.invokeMethod("onLink", link)
        } else {
            // Engine not up yet: treat as the cold link.
            initialLink = link
            initialLinkTaken = false
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        deepLinkChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.xgroup.app/deep_link"
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "getInitialLink") {
                    val link = if (initialLinkTaken) null else initialLink
                    initialLinkTaken = true
                    result.success(link)
                } else {
                    result.notImplemented()
                }
            }
        }
        // Cancel the FCM generic-floor notification by tag:
        // it has a Firebase-assigned id, so the local
        // cancel(idForChat) never cleared it and it kept
        // reappearing after the chat was read.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.xgroup.app/notifications")
            .setMethodCallHandler { call, result ->
                if (call.method != "cancelTag") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    val tag = call.argument<String>("tag")
                    val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                    if (tag != null) {
                        for (active in nm.activeNotifications) {
                            if (active.tag == tag) nm.cancel(tag, active.id)
                        }
                    }
                    result.success(true)
                } catch (e: Exception) {
                    result.success(false)
                }
            }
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

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.xgroup.app/contacts")
            .setMethodCallHandler { call, result ->
                if (call.method != "insertContacts") { result.notImplemented(); return@setMethodCallHandler }
                try {
                    val people = call.argument<List<Map<String, String>>>("people") ?: emptyList()
                    var inserted = 0
                    for (person in people) {
                        val name = person["name"]?.trim().orEmpty()
                        if (name.isEmpty()) continue
                        val ops = arrayListOf<ContentProviderOperation>()
                        ops.add(ContentProviderOperation.newInsert(ContactsContract.RawContacts.CONTENT_URI)
                            .withValue(ContactsContract.RawContacts.ACCOUNT_TYPE, null)
                            .withValue(ContactsContract.RawContacts.ACCOUNT_NAME, null).build())
                        ops.add(ContentProviderOperation.newInsert(ContactsContract.Data.CONTENT_URI)
                            .withValueBackReference(ContactsContract.Data.RAW_CONTACT_ID, 0)
                            .withValue(ContactsContract.Data.MIMETYPE, ContactsContract.CommonDataKinds.StructuredName.CONTENT_ITEM_TYPE)
                            .withValue(ContactsContract.CommonDataKinds.StructuredName.DISPLAY_NAME, name).build())
                        val note = person["note"]?.trim().orEmpty()
                        if (note.isNotEmpty()) ops.add(ContentProviderOperation.newInsert(ContactsContract.Data.CONTENT_URI)
                            .withValueBackReference(ContactsContract.Data.RAW_CONTACT_ID, 0)
                            .withValue(ContactsContract.Data.MIMETYPE, ContactsContract.CommonDataKinds.Note.CONTENT_ITEM_TYPE)
                            .withValue(ContactsContract.CommonDataKinds.Note.NOTE, note).build())
                        val url = person["url"]?.trim().orEmpty()
                        if (url.isNotEmpty()) ops.add(ContentProviderOperation.newInsert(ContactsContract.Data.CONTENT_URI)
                            .withValueBackReference(ContactsContract.Data.RAW_CONTACT_ID, 0)
                            .withValue(ContactsContract.Data.MIMETYPE, ContactsContract.CommonDataKinds.Website.CONTENT_ITEM_TYPE)
                            .withValue(ContactsContract.CommonDataKinds.Website.URL, url).build())
                        contentResolver.applyBatch(ContactsContract.AUTHORITY, ops)
                        inserted++
                    }
                    result.success(inserted)
                } catch (e: Exception) { result.success(0) }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.xgroup.app/gallery")
            .setMethodCallHandler { call, result ->
                if (call.method != "saveToGallery") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    val bytes = call.argument<ByteArray>("bytes")
                    val fileName = call.argument<String>("fileName") ?: "file"
                    val mimeType = call.argument<String>("mimeType")
                        ?: "application/octet-stream"
                    val album = call.argument<String>("album") ?: "X Group"
                    val kind = call.argument<String>("kind") ?: "photo"
                    if (bytes == null) {
                        result.error("bad_args", "bytes missing", null)
                        return@setMethodCallHandler
                    }
                    result.success(saveToGallery(bytes, fileName, mimeType, album, kind))
                } catch (e: Exception) {
                    result.error("gallery_failed", e.message, null)
                }
            }
        // Passkey capability probe (phase 6): reports only what
        // this phone can do. Credential Manager passkeys need
        // Android 14 (API 34)+ and a secure screen lock. No
        // credential is created here — enrolment also needs the
        // WebAuthn server module, which Dart probes separately
        // and reports honestly as pending until it deploys.
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "dev.xgroup.app/passkeys"
        ).setMethodCallHandler { call, result ->
            if (call.method != "capability") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val keyguard = getSystemService(Context.KEYGUARD_SERVICE)
                as? KeyguardManager
            result.success(
                mapOf(
                    "platform" to "android",
                    "osVersion" to Build.VERSION.RELEASE,
                    "sdkInt" to Build.VERSION.SDK_INT,
                    "credentialManager" to
                        (Build.VERSION.SDK_INT >= 34),
                    "secureLock" to (keyguard?.isDeviceSecure == true)
                )
            )
        }
        // App-icon variant switch (Appearance): enable exactly
        // one launcher alias. DONT_KILL_APP so the running app
        // is not restarted; the launcher icon updates in place.
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.xgroup.app/app_icon")
            .setMethodCallHandler { call, result ->
                if (call.method != "setIcon") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    val aliases = mapOf(
                        "default" to ".IconDefault",
                        "marigold" to ".IconMarigold",
                        "plum" to ".IconPlum",
                        "dark" to ".IconDark"
                    )
                    val wanted = aliases[call.argument<String>("icon")]
                    if (wanted == null) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    for ((_, alias) in aliases) {
                        packageManager.setComponentEnabledSetting(
                            ComponentName(packageName, packageName + alias),
                            if (alias == wanted) {
                                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                            } else {
                                PackageManager.COMPONENT_ENABLED_STATE_DISABLED
                            },
                            PackageManager.DONT_KILL_APP
                        )
                    }
                    result.success(true)
                } catch (e: Exception) {
                    result.success(false)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "dev.xgroup.app/tts")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "languageAvailable" -> {
                        val locale = Locale.forLanguageTag(call.argument<String>("locale") ?: "en-IN")
                        withTts {
                            val ok = ttsReady && tts?.isLanguageAvailable(locale).let {
                                it == TextToSpeech.LANG_AVAILABLE ||
                                it == TextToSpeech.LANG_COUNTRY_AVAILABLE ||
                                it == TextToSpeech.LANG_COUNTRY_VAR_AVAILABLE
                            }
                            runOnUiThread { result.success(ok) }
                        }
                    }
                    "speak" -> {
                        val text = call.argument<String>("text") ?: ""
                        val locale = Locale.forLanguageTag(call.argument<String>("locale") ?: "en-IN")
                        withTts {
                            if (!ttsReady || text.isEmpty()) {
                                runOnUiThread { result.success(false) }
                                return@withTts
                            }
                            val avail = tts?.setLanguage(locale)
                            if (avail == TextToSpeech.LANG_MISSING_DATA ||
                                avail == TextToSpeech.LANG_NOT_SUPPORTED) {
                                runOnUiThread { result.success(false) }
                                return@withTts
                            }
                            ttsResult?.success(true)
                            ttsResult = result
                            val spoken = tts?.speak(
                                text, TextToSpeech.QUEUE_FLUSH, null, "voice-help"
                            )
                            if (spoken != TextToSpeech.SUCCESS) {
                                ttsResult = null
                                runOnUiThread { result.success(false) }
                            }
                        }
                    }
                    "stop" -> {
                        tts?.stop()
                        ttsResult?.success(true)
                        ttsResult = null
                        result.success(null)
                    }
                    else -> result.notImplemented()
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

    private fun saveToGallery(
        bytes: ByteArray,
        fileName: String,
        mimeType: String,
        album: String,
        kind: String,
    ): String? {
        val (collection, relativeDir) = when (kind) {
            "audio" -> MediaStore.Audio.Media.EXTERNAL_CONTENT_URI to
                "${Environment.DIRECTORY_MUSIC}/$album"
            "video" -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI to
                "${Environment.DIRECTORY_MOVIES}/$album"
            else -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI to
                "${Environment.DIRECTORY_PICTURES}/$album"
        }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeType)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                put(MediaStore.MediaColumns.RELATIVE_PATH, relativeDir)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
        }
        val uri = contentResolver.insert(collection, values) ?: return null
        try {
            contentResolver.openOutputStream(uri)?.use { it.write(bytes) }
                ?: return null
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                values.clear()
                values.put(MediaStore.MediaColumns.IS_PENDING, 0)
                contentResolver.update(uri, values, null, null)
            }
        } catch (e: Exception) {
            try { contentResolver.delete(uri, null, null) } catch (_: Exception) {}
            throw e
        }
        return uri.toString()
    }
}
