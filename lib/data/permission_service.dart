import 'package:permission_handler/permission_handler.dart' as ph;

/// Every runtime permission X Group may ever ask for. Camera,
/// microphone and location are requested ONLY at first use of the
/// feature that needs them — never in the first-open flow.
enum AppPermission {
  notifications('Notifications', 'Message alerts with preview and badge'),
  photos('Photos', 'Pick and save photos on this phone'),
  videos('Videos', 'Pick and save videos on this phone'),
  audio('Audio', 'Pick and save audio files on this phone'),
  camera('Camera', 'Take photos and videos in chat'),
  microphone('Microphone', 'Record voice notes'),
  location('Location', 'Share your location in chat'),
  battery('Battery unrestricted', 'Let notifications arrive while closed'),
  contacts('Contacts', 'Add group members to phone contacts');

  const AppPermission(this.label, this.why);
  final String label;
  final String why;
}

enum PermissionState { granted, denied, permanentlyDenied, restricted, limited }

extension PermissionStateX on PermissionState {
  bool get usable =>
      this == PermissionState.granted || this == PermissionState.limited;
  String get label => switch (this) {
    PermissionState.granted => 'Allowed',
    PermissionState.denied => 'Not allowed yet',
    PermissionState.permanentlyDenied => 'Off — enable in phone Settings',
    PermissionState.restricted => 'Restricted by phone',
    PermissionState.limited => 'Limited access',
  };
}

/// Pure first-open state machine (unit-tested): the onboarding
/// permission screen shows exactly once per flow version, whatever
/// the user chooses, and chat is never blocked by the answer.
/// v2 exists because v1 set its "asked" flag BEFORE requesting and
/// fired the request from a splash timer — if that request was
/// swallowed (activity not resumed, restore navigation, process
/// death) the flag stayed set and the prompt never appeared again.
abstract final class PermissionFlow {
  static const version = 2;
  static const doneKey = 'permissions_flow_v2_done';

  static bool shouldShow(String? doneValue) => doneValue != '1';

  /// Permissions asked in the first-open flow, in order. Media
  /// permissions let chats/media live on the user's own storage
  /// (WhatsApp-style); scoped storage means the app can only see
  /// media the user allows, and its own files need no permission.
  static const firstOpen = [
    AppPermission.notifications,
    AppPermission.photos,
    AppPermission.videos,
    AppPermission.audio,
  ];
}

/// Gateway seam so the state machine and UI logic are testable
/// without a device.
abstract interface class PermissionGateway {
  Future<PermissionState> status(AppPermission permission);
  Future<PermissionState> request(AppPermission permission);
  Future<bool> openSettings();
}

class PermissionService implements PermissionGateway {
  PermissionService([PermissionGateway? gateway])
    : _gateway = gateway ?? _PluginGateway();

  final PermissionGateway _gateway;

  @override
  Future<PermissionState> status(AppPermission p) => _gateway.status(p);
  @override
  Future<PermissionState> request(AppPermission p) => _gateway.request(p);
  @override
  Future<bool> openSettings() => _gateway.openSettings();

  Future<Map<AppPermission, PermissionState>> allStatuses() async => {
    for (final p in AppPermission.values) p: await status(p),
  };

  /// First-open sequence: notifications first (the one users
  /// notice), then media. Each request is awaited so Android shows
  /// one system dialog at a time; a denial never blocks the rest.
  Future<Map<AppPermission, PermissionState>> requestFirstOpen() async {
    final results = <AppPermission, PermissionState>{};
    for (final p in PermissionFlow.firstOpen) {
      results[p] = await request(p);
    }
    return results;
  }
}

class _PluginGateway implements PermissionGateway {
  ph.Permission _map(AppPermission p) => switch (p) {
    AppPermission.notifications => ph.Permission.notification,
    AppPermission.photos => ph.Permission.photos,
    AppPermission.videos => ph.Permission.videos,
    AppPermission.audio => ph.Permission.audio,
    AppPermission.camera => ph.Permission.camera,
    AppPermission.microphone => ph.Permission.microphone,
    AppPermission.location => ph.Permission.locationWhenInUse,
    AppPermission.battery => ph.Permission.ignoreBatteryOptimizations,
    AppPermission.contacts => ph.Permission.contacts,
  };

  PermissionState _state(ph.PermissionStatus s) {
    if (s.isGranted) return PermissionState.granted;
    if (s.isLimited) return PermissionState.limited;
    if (s.isPermanentlyDenied) return PermissionState.permanentlyDenied;
    if (s.isRestricted) return PermissionState.restricted;
    return PermissionState.denied;
  }

  @override
  Future<PermissionState> status(AppPermission p) async {
    try {
      return _state(await _map(p).status);
    } catch (_) {
      return PermissionState.denied;
    }
  }

  @override
  Future<PermissionState> request(AppPermission p) async {
    try {
      // Already granted: Android shows no dialog; return at once.
      final current = await status(p);
      if (current.usable) return current;
      return _state(await _map(p).request());
    } catch (_) {
      return PermissionState.denied;
    }
  }

  @override
  Future<bool> openSettings() async {
    try {
      return await ph.openAppSettings();
    } catch (_) {
      return false;
    }
  }
}
