# X Group release (R8) keep rules. Flutter + plugins ship their
# own consumer rules; these guard reflection/JNI entry points.
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.plugins.** { *; }
-dontwarn io.flutter.embedding.**
# libsignal FFI / JNI
-keep class org.signal.** { *; }
-keep class **.libsignal.** { *; }
-dontwarn org.signal.**
# Firebase / Play services (FCM scaffold)
-keep class com.google.firebase.** { *; }
-dontwarn com.google.firebase.**
