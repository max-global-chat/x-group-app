/// Single source for the user-visible app version. Keep in
/// step with pubspec.yaml `version:` (a test asserts the two
/// agree) — Settings/About/bug reports must never drift apart
/// again (they showed 1.0.3 / 1.0.4 / 1.0.7 at once).
abstract final class AppVersion {
  static const version = '1.3.10';
  static const build = 33;
  static const full = '$version+$build';
  static const label = 'Version $version';
}
