import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:geolocator/geolocator.dart';
import 'package:latlong2/latlong.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:uuid/uuid.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'models.dart';
import '../services/pi_link.dart';
import '../services/caregiver_link.dart';
import '../services/location_policy.dart';
import '../services/routing.dart';
import '../services/voice_intent.dart';
import '../services/speech_output.dart';

// ────────────────────────────────────────────────────────────────
//  Emergency State Machine
// ────────────────────────────────────────────────────────────────
enum EmergencyPhase { none, reconnecting, countdown, actionTaken, cancelled }

// ────────────────────────────────────────────────────────────────
//  Navigation State Machine
//  IDLE → ROUTING → READY → NAVIGATING ↔ OFF_ROUTE → ARRIVED
// ────────────────────────────────────────────────────────────────
enum JourneyState {
  idle,
  routing,
  ready,
  navigating,
  offRoute,
  paused,
  arrived,
}

/// Maximum GPS accuracy (m) accepted for navigation decisions.
const double _kMaxAccuracyM = 20.0;

class AppState extends ChangeNotifier {
  AppState({
    PiLink? piLink,
    RoutingService? routingService,
    CaregiverLink? caregiverRelay,
  }) : link = piLink ?? PiLink(),
       routing = routingService ?? RoutingService(),
       caregiverLink = caregiverRelay ?? CaregiverLink();
  final RoutingService routing;
  final PiLink link;
  final CaregiverLink caregiverLink;
  final tts = FlutterTts();
  late final _speechOutput = SpeechOutput(
    speak: (text) => speechReady ? tts.speak(text) : Future.value(),
    stop: tts.stop,
    onError: _reportSpeechError,
    onActivity: (playing) {
      speechPlaying = playing;
      notifyListeners();
    },
  );

  bool speechReady = false;
  bool speechPlaying = false, commandMicOpen = false, wakeEnabled = false;
  bool navigationWakeEnabled = true;
  int navigationWakeRevision = 0;
  bool get navigationVoiceActive =>
      navigationWakeEnabled &&
      (active ||
          offRoute ||
          emergencyPhase == EmergencyPhase.countdown ||
          emergencyPhase == EmergencyPhase.reconnecting);
  bool get wakeActive => wakeEnabled || navigationVoiceActive;

  void setCommandMicOpen(bool value) {
    if (commandMicOpen == value) return;
    commandMicOpen = value;
    notifyListeners();
  }

  void reportBackgroundVoiceError(String message) {
    notice = message;
    log('background_voice_error', message);
    _healthPending['background_voice'] = message;
    notifyListeners();
  }

  Future<void> setNavigationWakeEnabled(bool value) async {
    navigationWakeEnabled = value;
    navigationWakeRevision++;
    if (loaded) await prefs.setBool('navigation_wake_enabled', value);
    notifyListeners();
  }

  void Function()? requestVoiceCommand;
  int get hazardEpoch => _hazardEpoch;
  DateTime _piBlockedUntil = DateTime.fromMillisecondsSinceEpoch(0);
  bool get piAudioBlocked => DateTime.now().isBefore(_piBlockedUntil);

  Future<void> cancelSpeech() =>
      speechReady ? _speechOutput.cancel() : Future<void>.value();

  Future<void> setWakeEnabled(bool value) async {
    wakeEnabled = value;
    if (loaded) await prefs.setBool('wake_enabled', value);
    notifyListeners();
  }

  String? speechIssue;

  void _reportSpeechError(Object detail) {
    speechReady = false;
    speechIssue = detail is TimeoutException
        ? 'Bộ đọc không phản hồi. Đã dừng thử đọc tự động. '
              'Kiểm tra dịch vụ đọc giọng nói của điện thoại, rồi chọn Nghe thử giọng đọc.'
        : 'Không khởi động được giọng đọc tiếng Việt. '
              'Bộ đọc hiện tại có thể chưa hỗ trợ hoặc chưa tải giọng tiếng Việt. '
              'Chọn bộ đọc hỗ trợ tiếng Việt trong cài đặt điện thoại, '
              'tải giọng tiếng Việt rồi chọn Nghe thử giọng đọc.';
    error = speechIssue;
    log('tts_error', '$speechIssue ($detail)');
    notifyListeners();
  }

  Future<void> configureSpeech() async {
    speechReady = false;
    try {
      var language = await tts
          .setLanguage('vi-VN')
          .timeout(const Duration(seconds: 8));
      if (language != 1) {
        // Some engines expose Vietnamese as "vi" or a voice-specific locale.
        final voices = await tts.getVoices.timeout(const Duration(seconds: 8));
        if (voices is List) {
          final vietnamese = voices.whereType<Map>().where((voice) {
            final locale = '${voice['locale']}'
                .replaceAll('_', '-')
                .toLowerCase();
            return locale == 'vi' || locale.startsWith('vi-');
          }).toList();
          // Prefer installed offline voices over voices requiring a network.
          vietnamese.sort(
            (a, b) => ('${a['network_required']}' == 'true' ? 1 : 0).compareTo(
              '${b['network_required']}' == 'true' ? 1 : 0,
            ),
          );
          for (final voice in vietnamese) {
            if (voice['name'] is! String || voice['locale'] is! String) {
              continue;
            }
            language = await tts
                .setLanguage(voice['locale'] as String)
                .timeout(const Duration(seconds: 8));
            if (language != 1) continue;
            final selected = await tts
                .setVoice({
                  'name': voice['name'] as String,
                  'locale': voice['locale'] as String,
                })
                .timeout(const Duration(seconds: 8));
            if (selected == 1) break;
            language = 0;
          }
        }
      }
      if (language != 1) {
        throw StateError(
          'Bộ đọc hiện tại từ chối vi-VN và không có giọng tiếng Việt khả dụng.',
        );
      }
      await tts.setVolume(volume).timeout(const Duration(seconds: 8));
      await tts.setSpeechRate(speechRate).timeout(const Duration(seconds: 8));
      await tts.awaitSpeakCompletion(true).timeout(const Duration(seconds: 8));
      speechReady = true;
      if (error == speechIssue) error = null;
      speechIssue = null;
      notifyListeners();
    } catch (e) {
      _reportSpeechError(e);
    }
  }

  final secure = const FlutterSecureStorage();
  late SharedPreferences prefs;

  bool loaded = false, busy = false, demo = false, vibration = true;
  bool syncing = false, syncPending = false;
  String? error, notice, hazard;
  void Function(int tabIndex)? onSwitchTab;

  // Cấp độ 1: Vật cản nhỏ / Điểm mù trên vỉa hè (Né cục bộ sang trái/phải, KHÔNG gọi GraphHopper)
  String? localAvoidanceMessage, localAvoidanceDirection;
  double? localAvoidanceDistanceM;
  DateTime? localAvoidanceAt;

  bool get hasLocalAvoidance =>
      localAvoidanceMessage != null &&
      localAvoidanceAt != null &&
      DateTime.now().difference(localAvoidanceAt!).inSeconds < 8;

  // Cấp độ 2: Bị chặn hoàn toàn lối đi (Đánh dấu điểm né & gọi GraphHopper _reroute)
  String? pathBlockedReason, pathBlockedMessage, pathBlockedDirection;
  bool _disposed = false;
  DateTime? hazardAt, statusAt, fixAt, pathBlockedAt;
  DateTime _lastObstacleReroute = DateTime.fromMillisecondsSinceEpoch(0);
  final List<LatLng> blockedLocations = [];

  bool get isPathBlocked =>
      pathBlockedMessage != null &&
      pathBlockedAt != null &&
      DateTime.now().difference(pathBlockedAt!).inSeconds < 12;
  String warningLevel = 'normal';
  List<EmergencyContact> emergencyContacts = [];
  double volume = 0.8, speechRate = 0.5, accuracy = double.infinity;

  /// Speed from Fused Location Provider (m/s). Updated every GPS fix.
  double speed = 0;

  /// Raw GPS bearing (course over ground), degrees 0-360, from FLP.
  /// Only valid when speed > 0.5 m/s; use [targetBearing] for UI compass.
  double gpsBearing = 0;

  /// Target bearing computed by Haversine to the next maneuver waypoint.
  double targetBearing = 0;

  LatLng? location;
  Place? destination;
  WalkRoute? route;
  NavProgress? progress;
  JourneyState journey = JourneyState.idle;
  Map<String, dynamic> status = {};
  List<Place> favorites = [];
  List<Map<String, dynamic>> events = [];

  StreamSubscription<Position>? _gps;
  Timer? _ticker;
  int _segment = 0, _offRouteCount = 0, _demoIndex = 0, _revision = 0, _seq = 0;
  int _routeGeneration = 0;
  bool _hasProjection = false, _gpsWarned = false;
  DateTime _lastReroute = DateTime.fromMillisecondsSinceEpoch(0);
  String _session = const Uuid().v4(), _lastSpoken = '';
  DateTime _phoneBlockedUntil = DateTime.fromMillisecondsSinceEpoch(0);

  /// Track which milestone was last announced to avoid repeating.
  int _lastMilestone = -1;

  // ─── Pi hazard priority ─────────────────────────────────────────────
  /// Fallback silence window when a Pi hazard frame carries no `hold_ms`.
  static const _defaultHazardHold = Duration(seconds: 6);

  /// Pause between the end of a Pi hazard and the phone speaking again.
  static const _hazardGap = Duration(milliseconds: 600);

  /// Hazard currently owning the audio channel (cleared by `hazard_clear`).
  String? _hazardId;

  /// Bumped on every hazard; a mic reply captured across a bump is discarded.
  int _hazardEpoch = 0;

  /// Turn guidance was cut or suppressed by a hazard and must be re-spoken.
  bool _reannounce = false;

  /// True while the phone must stay silent (Pi hazard or urgent phone alert).
  bool get phoneSpeechBlocked => DateTime.now().isBefore(_phoneBlockedUntil);

  // ─── Emergency & Loss of Connection State ───────────────────────
  EmergencyPhase emergencyPhase = EmergencyPhase.none;
  int emergencyRetryCount = 0;
  int emergencyCountdown = 10;
  Timer? _emergencyCountdownTimer;
  Timer? _reconnectLoopTimer;
  bool _emergencyDispatched = false;
  bool get emergencyDispatched => _emergencyDispatched;

  @visibleForTesting
  Future<bool> Function(Uri uri)? urlLauncherOverride;
  @visibleForTesting
  Future<void> Function(String text)? shareOverride;

  bool get onRoute => _offRouteCount == 0;
  void startupFailed(Object e) {
    error = 'Khởi tạo thất bại: $e';
    loaded = true;
    notifyListeners();
    if (!demo) unawaited(_primeLocation());
  }

  Future<void> _primeLocation() async {
    try {
      await locate();
    } catch (e) {
      if (_disposed || demo) return;
      log('gps_initial', e.toString().replaceFirst('Exception: ', ''));
    }
  }

  bool get active => journey == JourneyState.navigating;
  bool get offRoute => journey == JourneyState.offRoute;

  /// A GPS fix is "fresh" if it arrived within 8 s and has sufficient accuracy.
  bool get freshFix =>
      fixAt != null &&
      !DateTime.now().isBefore(fixAt!) &&
      DateTime.now().difference(fixAt!) <= const Duration(seconds: 8) &&
      accuracy <= _kMaxAccuracyM;

  /// A coarse current position may preview a route without trusting turns.
  bool get routePreviewFix =>
      location != null &&
      fixAt != null &&
      !DateTime.now().isBefore(fixAt!) &&
      DateTime.now().difference(fixAt!) <= const Duration(seconds: 30) &&
      accuracy.isFinite &&
      accuracy >= 0 &&
      accuracy <= 100;

  bool get statusFresh =>
      statusAt != null && DateTime.now().difference(statusAt!).inSeconds < 6;
  bool get connected => demo || link.connected;
  Maneuver? get instruction =>
      route == null || progress == null ? null : route!.steps[progress!.step];

  // ─── Init ───────────────────────────────────────────────────────
  Future<void> init() async {
    prefs = await SharedPreferences.getInstance();
    try {
      routing.key = await secure.read(key: 'routing_key') ?? '';
      link.token = await secure.read(key: 'pi_token') ?? '';
      link.endpoint = prefs.getString('endpoint') ?? link.endpoint;
      link.allowInsecure = prefs.getBool('allow_insecure') ?? false;
      caregiverLink.endpoint = prefs.getString('relay_endpoint') ?? '';
      caregiverLink.token = link.token;
      caregiverLink.allowInsecure = link.allowInsecure;
      emergencyContacts = EmergencyContact.decode(
        prefs.getString('emergency_contacts'),
        legacy: prefs.getString('emergency_phone') ?? '',
      );
      volume = prefs.getDouble('volume') ?? 0.8;
      speechRate = prefs.getDouble('speech_rate') ?? 0.5;
      vibration = prefs.getBool('vibration') ?? true;
      wakeEnabled = prefs.getBool('wake_enabled') ?? false;
      navigationWakeEnabled = prefs.getBool('navigation_wake_enabled') ?? true;
      warningLevel = prefs.getString('warning_level') ?? 'normal';
      favorites = (jsonDecode(prefs.getString('favorites') ?? '[]') as List)
          .map((j) => Place.fromJson(j))
          .toList();
      events = (jsonDecode(prefs.getString('events') ?? '[]') as List)
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
      final cached = prefs.getString('route');
      if (cached != null) {
        route = WalkRoute.fromJson(jsonDecode(cached));
        destination = route!.destination;
        demo = route!.demo;
        journey = JourneyState.ready;
        notice = 'Đã khôi phục tuyến lưu. Kiểm tra tuyến và nhấn Bắt đầu để tiếp tục.';
      }
      demo = prefs.getBool('demo_mode') ?? demo;
      if (demo) {
        if (route == null || !route!.demo) route = demoRoute();
        destination = route!.destination;
        location = route!.points.first;
        accuracy = 3;
        fixAt = DateTime.now();
        journey = JourneyState.ready;
        notice =
            'MÔ PHỎNG: vị trí, tuyến và trạng thái kính là dữ liệu giả lập.';
      }
    } catch (_) {
      error =
          'Không đọc được một phần cấu hình đã lưu. Vui lòng kiểm tra Cài đặt.';
    }
    await configureSpeech();

    link.onConnection = (ok) {
      if (ok) {
        log('connection', 'Đã kết nối kính');
        syncPending = true;
        if (emergencyPhase == EmergencyPhase.reconnecting ||
            emergencyPhase == EmergencyPhase.countdown) {
          unawaited(resolveEmergencyReconnected());
        }
        unawaited(sync());
      } else {
        status = {};
        statusAt = null;
        syncPending = true;
        log('connection_lost', 'Mất kết nối kính; chỉ dẫn trên kính tạm dừng.');
        final isNavigatingAndNotArrived =
            (active ||
                offRoute ||
                journey == JourneyState.navigating ||
                journey == JourneyState.paused) &&
            journey != JourneyState.arrived;
        if (!demo &&
            isNavigatingAndNotArrived &&
            emergencyPhase == EmergencyPhase.none) {
          unawaited(startLostConnectionEmergency());
        } else {
          unawaited(say('Mất kết nối kính. Chỉ dẫn trên kính đang tạm dừng.'));
        }
      }
      notifyListeners();
    };
    link.onMessage = handlePiMessage;
    caregiverLink.onConnection = (ok) {
      log(
        ok ? 'caregiver_connected' : 'caregiver_disconnected',
        ok
            ? 'Đã kết nối cầu nối người thân (Caregiver Relay)'
            : 'Tạm ngắt kết nối Caregiver Relay',
      );
      if (ok) unawaited(_syncCaregiverState());
      notifyListeners();
    };
    caregiverLink.onMessage = handleCaregiverMessage;
    if (!demo && caregiverLink.isConfigured) {
      unawaited(caregiverLink.connect().catchError((Object _) {}));
    }
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    loaded = true;
    notifyListeners();
    if (!demo) unawaited(_primeLocation());
  }

  // ─── Helpers ────────────────────────────────────────────────────
  Future<void> perform(Future<void> Function() task) async {
    try {
      error = null;
      await task();
    } catch (e) {
      error = e.toString().replaceFirst('Exception: ', '');
    }
    notifyListeners();
  }

  Future<void> say(String text, {bool urgent = false}) async {
    if (!speechReady || piAudioBlocked || commandMicOpen) return;
    if (urgent) {
      _phoneBlockedUntil = DateTime.now().add(const Duration(seconds: 6));
    } else if (DateTime.now().isBefore(_phoneBlockedUntil)) {
      return;
    }
    await _speechOutput.say(text, urgent: urgent);
  }

  Future<void> cancelExploration() => _speechOutput.cancelExploration();

  /// Touch feedback is lower priority than navigation, hazards and the mic.
  Future<void> exploreText(String text) async {
    if (!speechReady ||
        piAudioBlocked ||
        phoneSpeechBlocked ||
        commandMicOpen ||
        _voiceBusy ||
        pendingConfirm != null ||
        emergencyPhase == EmergencyPhase.countdown ||
        emergencyPhase == EmergencyPhase.reconnecting) {
      return;
    }
    await _speechOutput.explore(text);
  }

  void log(String type, String text) {
    events.insert(0, {
      'time': DateTime.now().toIso8601String(),
      'type': type,
      'text': text,
    });
    if (events.length > 300) events.removeRange(300, events.length);
    if (loaded) unawaited(prefs.setString('events', jsonEncode(events)));
  }

  // ─── WebSocket messages from Pi ─────────────────────────────────
  @visibleForTesting
  void handlePiMessage(Map<String, dynamic> j) {
    if (j['type'] == 'device_status') {
      j = Map<String, dynamic>.from(j);
      final old = status;
      status = j;
      statusAt = DateTime.now();

      // Check sensor faults: camera and distance sensor on Pi.
      for (final sensor in ['camera_ok', 'lidar_ok']) {
        if (j[sensor] == false && old[sensor] != false) {
          log('sensor_fault', '$sensor: mất tín hiệu');
        }
      }

      if (j['yolo_fps'] is num &&
          (j['yolo_fps'] as num) < 10 &&
          (old['yolo_fps'] is! num || (old['yolo_fps'] as num) >= 10)) {
        log('low_fps', 'FPS nhận diện dưới 10');
      }
    } else if (j['type'] == 'obstacle_avoid' || j['type'] == 'local_obstacle') {
      // Cấp độ 1: Vật cản nhỏ / điểm mù cục bộ trên vỉa hè -> chỉ né vài bước, KHÔNG gọi GraphHopper
      final direction = (j['avoid_direction'] ?? j['direction'] ?? 'left')
          .toString();
      final dist = (j['distance_m'] as num?)?.toDouble();
      final msg = (j['message'] as String?)?.trim();
      _handleLocalObstacleAvoidance(
        direction: direction,
        distanceM: dist,
        message: msg,
      );
    } else if (j['type'] == 'path_blocked' || j['type'] == 'blocked_path') {
      // Cấp độ 2: Bị chặn hoàn toàn lối đi (rào chắn/công trình/đường cụt) -> gọi GraphHopper reroute
      final reason = (j['reason'] ?? 'barrier').toString();
      final msg = (j['message'] as String?)?.trim();
      final avoidDirection =
          (j['avoid_direction'] ?? j['direction']) as String?;
      _rerouteForBlockedPath(
        reason: reason,
        message: msg,
        avoidDirection: avoidDirection,
      );
    } else if (j['type'] == 'hazard') {
      final hClass = '${j['hazard_class'] ?? ''}';
      final isLocalAvoidance =
          hClass == 'obstacle_avoid' || hClass == 'local_obstacle';
      final isRerouteHazard =
          hClass == 'path_blocked' ||
          hClass == 'blocked_path' ||
          hClass == 'dead_end' ||
          hClass == 'construction' ||
          hClass == 'barrier' ||
          j['action'] == 'reroute';

      hazard = '${j['message'] ?? j['hazard_class'] ?? 'Nguy hiểm phía trước'}';
      hazardAt = DateTime.now();
      log('hazard', hazard!);
      if (vibration) unawaited(HapticFeedback.heavyImpact());
      // Pi owns spoken hazards; the phone must go silent immediately so the
      // two devices never talk over each other.
      _yieldToPiHazard(j);

      if (isLocalAvoidance) {
        _handleLocalObstacleAvoidance(
          direction: (j['avoid_direction'] ?? j['direction'] ?? 'left')
              .toString(),
          distanceM: (j['distance_m'] as num?)?.toDouble(),
          message: hazard,
          fromHazard: true,
        );
      } else if (isRerouteHazard) {
        _rerouteForBlockedPath(
          reason: hClass.isNotEmpty ? hClass : 'barrier',
          message: hazard,
          avoidDirection: (j['avoid_direction'] ?? j['direction']) as String?,
          fromHazard: true,
        );
      }
    } else if (j['type'] == 'hazard_hold') {
      if (j['hazard_id'] != null && j['hazard_id'].toString() == _hazardId) {
        final until = DateTime.now().add(const Duration(seconds: 3));
        _piBlockedUntil = until;
        if (until.isAfter(_phoneBlockedUntil)) _phoneBlockedUntil = until;
      }
    } else if (j['type'] == 'hazard_clear') {
      final id = j['hazard_id']?.toString();
      if (id != null && id == _hazardId) {
        _hazardId = null;
        final resume = DateTime.now().add(_hazardGap);
        if (resume.isBefore(_phoneBlockedUntil)) _phoneBlockedUntil = resume;
        _piBlockedUntil = resume;
      }
    } else if (j['type'] == 'voice_button') {
      requestVoiceCommand?.call();
    } else if (j['type'] == 'system_error') {
      final message = '${j['message'] ?? 'Lỗi Pi'}';
      log('system_error', message);
      _healthPending['system'] =
          'Kính báo lỗi: $message. Hỗ trợ trên kính có thể gián đoạn.';
    }
    if (!demo &&
        caregiverLink.connected &&
        const {
          'device_status',
          'obstacle_avoid',
          'local_obstacle',
          'path_blocked',
          'blocked_path',
          'hazard',
        }.contains(j['type'])) {
      caregiverLink.send(j);
    }
    notifyListeners();
  }

  /// Cut phone speech mid-sentence and stay silent for `hold_ms` (TTL) or
  /// until the matching `hazard_clear`, whichever comes first.
  void _yieldToPiHazard(Map<String, dynamic> j) {
    final holdMs = j['hold_ms'];
    final hold = holdMs is num && holdMs.isFinite
        ? Duration(milliseconds: holdMs.toInt().clamp(1000, 10000))
        : _defaultHazardHold;
    _hazardId = j['hazard_id']?.toString();
    _hazardEpoch++;
    final until = DateTime.now().add(hold);
    if (until.isAfter(_phoneBlockedUntil)) _phoneBlockedUntil = until;
    _piBlockedUntil = until;
    // Whatever the user was told may have been cut off: repeat current
    // guidance (recomputed from the latest position) once the Pi is done.
    if (active || offRoute) _reannounce = true;
    unawaited(
      cancelSpeech().then((_) {
        if (j['hazard_id'] != null) {
          link.send({'type': 'audio_yielded', 'hazard_id': j['hazard_id']});
        }
      }),
    );
  }

  // ─── GPS — Fused Location Provider (Android only) ───────────────
  //
  // Request accurate fixes in both modes. Idle updates are less frequent and
  // do not use a foreground location notification or CPU wake lock.
  // ─────────────────────────────────────────────────────────────────
  Future<void> _applyGpsPriority() async {
    if (demo || _gps == null) return;
    await _restartGps();
  }

  Future<void> _restartGps() async {
    await _gps?.cancel();
    if (_disposed) return;
    _gps =
        Geolocator.getPositionStream(
          locationSettings: locationSettingsFor(active || offRoute),
        ).listen(
          _position,
          onError: (Object e) {
            fixAt = null;
            error = 'GPS gián đoạn. Kiểm tra quyền vị trí.';
            log('gps_error', error!);
            notifyListeners();
          },
        );
  }

  Future<void> locate() async {
    if (demo) {
      location = (route ?? demoRoute()).points.first;
      accuracy = 3;
      speed = 0;
      fixAt = DateTime.now();
      return;
    }
    if (!await Geolocator.isLocationServiceEnabled()) {
      throw Exception('Hãy bật dịch vụ vị trí trên điện thoại.');
    }
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.deniedForever) {
      throw Exception('Quyền vị trí bị chặn. Mở Cài đặt ứng dụng để cho phép.');
    }
    if (permission == LocationPermission.denied) {
      throw Exception('Cần quyền vị trí để chỉ đường.');
    }

    await _restartGps();
    final p = await Geolocator.getCurrentPosition(
      locationSettings: AndroidSettings(
        forceLocationManager: false,
        accuracy: LocationAccuracy.bestForNavigation,
        timeLimit: const Duration(seconds: 20),
      ),
    );
    _position(p);
    if (location == null) {
      throw Exception(
        'Chưa nhận được vị trí hiện tại. Kiểm tra quyền vị trí chính xác và ra nơi thoáng.',
      );
    }
  }

  void _position(Position p) {
    if (_disposed || demo) return;
    if (!acceptsPosition(p, DateTime.now(), previous: fixAt)) return;
    location = LatLng(p.latitude, p.longitude);
    accuracy = p.accuracy;
    speed = p.speed.isFinite && p.speed >= 0 ? p.speed : 0;
    gpsBearing = p.heading.isFinite && p.heading >= 0 ? p.heading % 360 : 0;
    fixAt = p.timestamp;

    if ((active || offRoute) && freshFix) _advance();
    notifyListeners();
  }

  // ─── Destination / Route ─────────────────────────────────────────
  void choose(Place p) {
    if (active || journey == JourneyState.paused) {
      error = 'Kết thúc hành trình trước khi đổi điểm đến.';
      notifyListeners();
      return;
    }
    _routeGeneration++;
    destination = p;
    route = null;
    progress = null;
    journey = JourneyState.idle;
    notifyListeners();
  }

  Future<void> plan() async {
    if (destination == null) throw Exception('Chọn điểm đến trước.');
    if (active || journey == JourneyState.paused) {
      throw Exception('Kết thúc hành trình trước khi lập tuyến mới.');
    }
    final generation = ++_routeGeneration;
    error = null;
    journey = JourneyState.routing;
    busy = true;
    notifyListeners();
    try {
      if (!routePreviewFix) await locate();
      if (!routePreviewFix) {
        throw Exception(
          'Chưa có vị trí đủ mới để lấy tuyến. Kiểm tra quyền vị trí chính xác và ra nơi thoáng.',
        );
      }
      if (!freshFix) {
        notice =
            'Tuyến xem trước dùng vị trí gần đúng, sai số khoảng ${accuracy.round()} m. Chờ GPS tốt hơn trước khi chỉ dẫn rẽ.';
      }
      final planned = demo
          ? demoRoute()
          : await routing.route(location!, destination!);
      if (generation != _routeGeneration) return;
      route = planned;
      destination = planned.destination;
      _resetProgress();
      journey = JourneyState.ready;
      await prefs.setString('route', jsonEncode(planned.toJson()));
    } finally {
      busy = false;
      if (journey == JourneyState.routing) journey = JourneyState.idle;
      notifyListeners();
    }
  }

  void _resetProgress() {
    _segment = 0;
    _hasProjection = false;
    _offRouteCount = 0;
    progress = null;
    _lastSpoken = '';
    _lastMilestone = -1;
    _reannounce = false;
  }

  final Map<String, String> _healthPending = {};
  final Set<String> _healthFaults = {};
  bool _healthSpeaking = false;

  void _checkHealth() {
    if (!(active || offRoute || journey == JourneyState.paused)) return;
    final faults = <String, String>{
      if (!freshFix)
        'gps': 'GPS yếu hoặc dữ liệu vị trí quá cũ. Chỉ dẫn rẽ đang tạm dừng.',
      if (!connected) 'link': 'Mất kết nối kính. Không nhận được cảnh báo từ kính trên điện thoại.',
      if (connected && !statusFresh && !demo) 'status': 'Dữ liệu kính quá cũ. Chưa thể xác nhận camera và LiDAR còn hoạt động.',
      if (statusFresh && status['camera_ok'] != true) 'camera': 'Camera chưa hoạt động. Nhận diện vật cản bằng camera đang gián đoạn.',
      if (statusFresh && status['lidar_ok'] != true) 'lidar': 'LiDAR chưa hoạt động. Hỗ trợ đo khoảng cách vật cản đang gián đoạn.',
      if (statusFresh &&
          status['yolo_fps'] is num &&
          (status['yolo_fps'] as num) < 10)
        'fps': 'Nhận diện vật cản đang chậm. Cảnh báo camera có thể đến muộn.',
    };
    for (final entry in faults.entries) {
      if (_healthFaults.add(entry.key)) {
        _healthPending[entry.key] = entry.value;
        log('support_degraded', entry.value);
      }
    }
    for (final key in _healthFaults.toList()) {
      if (!faults.containsKey(key)) {
        _healthFaults.remove(key);
        _healthPending.remove(key);
      }
    }
    if (_healthPending.isEmpty ||
        phoneSpeechBlocked ||
        commandMicOpen ||
        _voiceBusy ||
        _healthSpeaking ||
        speechPlaying) {
      return;
    }
    final reports = Map<String, String>.from(_healthPending);
    _healthPending.clear();
    _healthSpeaking = true;
    final epoch = _hazardEpoch;
    unawaited(
      say(reports.values.join(' ')).whenComplete(() {
        _healthSpeaking = false;
        if (epoch != _hazardEpoch) _healthPending.addAll(reports);
      }),
    );
  }

  /// Checks both readiness and that the user actually heard both outputs.
  Future<void> preflight() async {
    final issues = <String>[
      if (!statusFresh) 'Dữ liệu kính chưa có hoặc quá cũ. Chờ dữ liệu mới.',
      if (statusFresh && status['camera_ok'] != true) 'Camera chưa hoạt động.',
      if (statusFresh && status['lidar_ok'] != true) 'LiDAR chưa hoạt động.',
      if (!speechReady) 'Giọng đọc điện thoại chưa sẵn sàng.',
      if (volume <= 0) 'Âm lượng trong app đang bằng không.',
    ];
    if (issues.isNotEmpty) {
      throw Exception('Chưa thể bắt đầu. ${issues.join(" ")}');
    }
    if (phoneSpeechBlocked) {
      throw Exception('Đang có cảnh báo. Chờ cảnh báo kết thúc rồi thử lại.');
    }
    await say('Kiểm tra âm thanh điện thoại.');
    if (!speechReady) throw Exception('Giọng đọc điện thoại bị lỗi.');
    await link.post('/audio/test', {});
    final answer = await _askYesNo(
      'Bạn có nghe rõ câu thử từ điện thoại và từ kính không? Hãy nói có hoặc không.',
      destination ?? route!.destination,
    );
    if (answer != YesNo.yes) {
      throw Exception('Chưa xác nhận âm thanh. Chưa bắt đầu dẫn đường.');
    }
    if (!link.connected ||
        !statusFresh ||
        status['camera_ok'] != true ||
        status['lidar_ok'] != true ||
        !freshFix ||
        !speechReady) {
      throw Exception(
        'Thiết bị hoặc GPS vừa gián đoạn. Kiểm tra lại trước khi bắt đầu.',
      );
    }
  }

  bool _starting = false;
  Future<void> start() async {
    if (_starting) throw Exception('Đang kiểm tra trước khi bắt đầu.');
    _starting = true;
    try {
      await _startChecked();
    } finally {
      _starting = false;
    }
  }

  Future<void> _startChecked() async {
    final generation = _routeGeneration;
    if (route == null) throw Exception('Lấy tuyến đường trước.');
    if (route!.demo != demo) {
      throw Exception('Tuyến mô phỏng không dùng được với kính thật.');
    }
    if (!demo && !link.connected) {
      throw Exception('Kết nối kính trước khi bắt đầu.');
    }
    if (!freshFix) await locate();
    if (!freshFix) {
      throw Exception(
        'Đã có vị trí nhưng chưa đủ chính xác để đọc lệnh rẽ${accuracy.isFinite ? ' (sai số khoảng ${accuracy.round()} m)' : ''}. Hãy bật vị trí chính xác và ra nơi thoáng.',
      );
    }
    if (!demo) await preflight();
    if (generation != _routeGeneration) {
      throw Exception('Hành trình đã thay đổi. Chưa bắt đầu dẫn đường.');
    }
    if (journey != JourneyState.paused) {
      _session = const Uuid().v4();
      _seq = 0;
      _resetProgress();
      _demoIndex = 0;
    }
    journey = JourneyState.navigating;
    _revision++;
    syncPending = true;
    // Switch FLP to PRIORITY_HIGH_ACCURACY for navigation.
    await _applyGpsPriority();
    await WakelockPlus.enable();
    _advance();
    await sync();
    log('navigation_start', demo ? 'Bắt đầu mô phỏng' : 'Bắt đầu hành trình');
    notifyListeners();
    if (demo && instruction != null && !_voiceBusy) {
      await say('Bắt đầu mô phỏng. ${instruction!.text}');
    }
  }

  // ─── Hands-free voice flow ────────────────────────────────────────
  /// Last thing the voice assistant heard (shown on screen).
  String heard = '';

  /// Turn a spoken sentence into a running journey with no taps:
  /// parse → favorites/geocode → plan from GPS → start.
  Future<void> voiceGo(String spoken) async {
    if (_voiceBusy) return;
    _voiceBusy = true;
    try {
      await _handleVoice(spoken);
    } finally {
      _voiceBusy = false;
    }
  }

  Future<void> backgroundVoiceCommand(String text) async {
    if (!navigationVoiceActive || piAudioBlocked || text.trim().isEmpty) return;
    final command = parseIntent(text).command;
    if (!{
      VoiceCommand.startJourney,
      VoiceCommand.pauseJourney,
      VoiceCommand.resumeJourney,
      VoiceCommand.stop,
      VoiceCommand.repeat,
      VoiceCommand.remaining,
      VoiceCommand.where,
      VoiceCommand.cancelEmergency,
      VoiceCommand.shareLocation,
      VoiceCommand.call,
      VoiceCommand.endCall,
      VoiceCommand.askCaregiver,
      VoiceCommand.sosCaregiver,
      VoiceCommand.glassStatus,
      VoiceCommand.help,
    }.contains(command)) {
      await say(
        'Mình chưa hiểu lệnh. Hãy nói bắt đầu chuyến đi, tạm dừng, tiếp tục, nhắc lại, dừng dẫn đường, kiểm tra kính hoặc gọi người thân.',
      );
      return;
    }
    await voiceGo(text);
  }

  bool _voiceBusy = false;

  Future<void> _handleVoice(String spoken) async {
    heard = spoken;
    error = null;
    final intent = parseIntent(spoken);
    switch (intent.command) {
      case VoiceCommand.cancelEmergency:
        if (emergencyPhase == EmergencyPhase.countdown ||
            emergencyPhase == EmergencyPhase.reconnecting) {
          await cancelEmergency();
        } else {
          await say('Hiện không có chế độ khẩn cấp nào đang hoạt động.');
        }
        return;
      case VoiceCommand.shareLocation:
        await triggerShareLocation(intent.recipient);
        return;
      case VoiceCommand.askCaregiver:
        await askCaregiverWithSnapshot(intent.destination);
        return;
      case VoiceCommand.sosCaregiver:
        await triggerCaregiverSos(
          'Người dùng kích hoạt SOS bằng giọng nói qua Aurelia.',
        );
        return;
      case VoiceCommand.call:
        await triggerCall(intent.recipient);
        return;
      case VoiceCommand.endCall:
        await say('Đã kết thúc cuộc gọi.');
        log('call_ended', 'Kết thúc cuộc gọi qua khẩu lệnh Aurelia.');
        return;
      case VoiceCommand.startJourney:
        if (active) {
          await say('Hành trình đang dẫn đường rồi.');
          return;
        }
        if (journey == JourneyState.paused) {
          try {
            await start();
            await say('Tiếp tục dẫn đường.');
          } catch (e) {
            final msg = e.toString().replaceFirst('Exception: ', '');
            error = msg;
            notifyListeners();
            await say(msg, urgent: true);
          }
          return;
        }
        try {
          if (route == null && destination != null) {
            await say('Đang lấy tuyến đi bộ đến ${destination!.name}.');
            await plan();
          }
          if (route == null && !demo) {
            await say(
              'Chưa có điểm đến. Hãy nói tên địa chỉ bạn muốn đến trước khi bắt đầu chuyến đi.',
            );
            return;
          }
          await start();
          final r = route;
          await say(
            r == null
                ? 'Đã bắt đầu dẫn đường.'
                : 'Bắt đầu dẫn đường đến ${r.destination.name}, dài khoảng ${spokenDistance(r.distance)}.',
          );
          log('voice_start', 'Bắt đầu chuyến đi qua khẩu lệnh Aurelia.');
        } catch (e) {
          final msg = e.toString().replaceFirst('Exception: ', '');
          error = msg;
          notifyListeners();
          await say(msg, urgent: true);
        }
        return;
      case VoiceCommand.pauseJourney:
        if (active || offRoute) {
          await pause();
          await say(
            'Đã tạm dừng hành trình. Nói tiếp tục khi bạn muốn đi tiếp.',
          );
        } else {
          await say('Hiện không có hành trình đang chạy để tạm dừng.');
        }
        return;
      case VoiceCommand.resumeJourney:
        if (journey == JourneyState.paused) {
          try {
            await start();
            await say('Tiếp tục dẫn đường.');
          } catch (e) {
            final msg = e.toString().replaceFirst('Exception: ', '');
            error = msg;
            notifyListeners();
            await say(msg, urgent: true);
          }
        } else if (active) {
          await say('Hành trình vẫn đang chạy.');
        } else {
          await say(
            'Chưa có hành trình đang tạm dừng. Hãy nói bắt đầu chuyến đi.',
          );
        }
        return;
      case VoiceCommand.connectGlass:
        if (demo) {
          await say(
            'Đang ở chế độ mô phỏng. Nói tắt mô phỏng trước khi kết nối kính thật.',
          );
          return;
        }
        if (link.connected) {
          await say('Kính SecondSight đã kết nối sẵn sàng.');
          return;
        }
        try {
          await say('Đang kết nối tới kính SecondSight.');
          await link.connect();
          await say(
            link.connected
                ? 'Đã kết nối kính thành công.'
                : 'Chưa kết nối được kính. Hãy kiểm tra Wi-Fi và nguồn kính.',
          );
        } catch (e) {
          final msg = e.toString().replaceFirst('Exception: ', '');
          error = msg;
          notifyListeners();
          await say(msg, urgent: true);
        }
        return;
      case VoiceCommand.glassStatus:
        if (!connected) {
          await say('Kính chưa kết nối. Nói kết nối kính hoặc bật mô phỏng.');
          return;
        }
        final batt = status['battery_percent'];
        final temp = status['cpu_temp'];
        final camOk = status['camera_ok'] == true;
        final tofOk = status['lidar_ok'] == true;
        final parts = <String>[
          demo ? 'Đang ở chế độ mô phỏng.' : 'Kính đang kết nối.',
          if (batt is num) 'Pin ${batt.round()} phần trăm.',
          if (temp is num) 'Nhiệt độ Pi ${temp.round()} độ.',
          'Camera ${camOk ? 'ổn định' : 'có lỗi'}, cảm biến khoảng cách ${tofOk ? 'ổn định' : 'có lỗi'}.',
        ];
        await say(parts.join(' '));
        return;
      case VoiceCommand.toggleDemo:
        final next = intent.destination == 'on'
            ? true
            : intent.destination == 'off'
            ? false
            : !demo;
        await setDemo(next);
        await say(
          next
              ? 'Đã bật chế độ mô phỏng. Bạn có thể nói bắt đầu chuyến đi để chạy thử.'
              : 'Đã tắt chế độ mô phỏng.',
        );
        return;
      case VoiceCommand.testAudio:
        await say('Âm thanh điện thoại hoạt động rõ ràng.');
        if (!demo && link.connected) {
          try {
            await link.post('/audio/test', {});
          } catch (_) {}
        }
        return;
      case VoiceCommand.openTab:
        final tabMap = {
          'nav': (0, 'Dẫn đường'),
          'glass': (1, 'Kính'),
          'logs': (2, 'Nhật ký'),
          'settings': (3, 'Cài đặt'),
        };
        final target = tabMap[intent.destination];
        if (target != null) {
          onSwitchTab?.call(target.$1);
          await say('Đã mở mục ${target.$2}.');
        }
        return;
      case VoiceCommand.help:
        await say(
          'Bạn có thể nói: tên địa điểm để tìm đường, bắt đầu chuyến đi, tạm dừng, tiếp tục, dừng dẫn đường, nhắc lại, còn bao xa, kiểm tra kính, kết nối kính, hỏi người thân, hoặc cứu tôi.',
        );
        return;
      case VoiceCommand.stop:
        if (emergencyPhase == EmergencyPhase.countdown ||
            emergencyPhase == EmergencyPhase.reconnecting) {
          await cancelEmergency();
          return;
        }
        if (active || offRoute || journey == JourneyState.paused) {
          await stop();
          await say('Đã kết thúc hành trình.');
        } else {
          await say('Hiện không có hành trình nào.');
        }
        return;
      case VoiceCommand.repeat:
        await say(
          !freshFix && (active || offRoute)
              ? 'GPS yếu hoặc cũ. Chỉ dẫn rẽ đang tạm dừng.'
              : offRoute
              ? 'Bạn đang lệch tuyến. Đang chờ tuyến mới.'
              : instruction == null
              ? 'Chưa có chỉ dẫn nào.'
              : '${spokenDistance(progress!.distanceToStep)}. ${instruction!.text}',
        );
        return;
      case VoiceCommand.remaining:
        await say(
          (active || offRoute || journey == JourneyState.paused) &&
                  progress != null
              ? 'Còn khoảng ${spokenDistance(progress!.remaining)} đến ${destination?.name ?? "điểm đến"}.'
              : 'Hiện không có hành trình nào.',
        );
        return;
      case VoiceCommand.where:
        await say(
          destination == null
              ? 'Chưa có điểm đến.'
              : 'Đang đi đến ${destination!.name}'
                    '${progress == null ? '' : ', còn ${progress!.remaining.round()} mét'}.',
        );
        return;
      case VoiceCommand.unknown:
        await say(
          'Mình chưa nghe rõ. Bạn có thể nói tên địa chỉ điểm đến, gọi người thân, hoặc chia sẻ vị trí.',
        );
        return;
      case VoiceCommand.go:
        break;
    }
    final query = intent.destination!;
    try {
      if (active || offRoute || journey == JourneyState.paused) {
        await say(
          'Bạn đang có hành trình. Hãy nói dừng dẫn đường trước khi chọn điểm đến mới.',
        );
        return;
      }
      await say('Đang tìm $query.');
      final candidates = await _candidatesFor(query);
      // Never start on the first search hit: same-name places are common
      // and speech recognition mishears. Require an explicit "có".
      final place = await _confirmDestination(candidates);
      if (place == null) {
        log(
          'voice_unconfirmed',
          'Giọng nói: "$spoken" → chưa xác nhận điểm đến',
        );
        return;
      }
      if (!demo) choose(place);
      if (!demo && destination == null) {
        throw Exception('Chưa chọn được điểm đến.');
      }
      if (!demo) await plan();
      final r = route ?? (throw Exception('Chưa lập được tuyến đường.'));
      if (!demo && !link.connected) {
        await say(
          'Đã lấy tuyến đi bộ đến ${r.destination.name}, ${r.distance.round()} mét, khoảng ${(r.seconds / 60).ceil()} phút. Bạn có thể xem tuyến. Kết nối kính khi muốn bắt đầu hành trình với kính.',
        );
        log('voice_route_preview', 'Đã lấy tuyến đi bộ, chưa bắt đầu với kính');
        return;
      }
      await start();
      await say(
        'Tuyến đến ${r.destination.name}, ${r.distance.round()} mét, '
        'khoảng ${(r.seconds / 60).ceil()} phút. Bắt đầu dẫn đường.',
      );
      log('voice_go', 'Giọng nói: "$spoken" → ${r.destination.name}');
    } catch (e) {
      final msg = e.toString().replaceFirst('Exception: ', '');
      error = msg;
      notifyListeners();
      await say(msg, urgent: true);
    }
  }

  // ─── Spoken destination confirmation ──────────────────────────
  /// Set by the UI: opens the mic once and returns the final transcript, or
  /// `null` on silence/error. Tests replace it with a scripted reply.
  Future<String?> Function()? listenReply;

  /// Set by the UI: closes a mic opened by [listenReply] (on a tapped answer).
  void Function()? cancelReply;

  /// Candidate currently awaiting yes/no, and the question that was read.
  Place? pendingConfirm;
  String? confirmPrompt;
  Completer<YesNo>? _confirmTap;

  /// Answer the pending confirmation from the on-screen buttons.
  void answerConfirm(YesNo answer) {
    final tap = _confirmTap;
    if (tap == null || tap.isCompleted) return;
    tap.complete(answer);
    if (speechReady) unawaited(_speechOutput.cancel());
  }

  /// Max candidates offered one by one before asking for a better name.
  static const _maxCandidates = 3;

  Future<List<Place>> _candidatesFor(String query) async {
    // Favorites first ("về nhà" → saved "Nhà"), then online geocode.
    final key = fold(query);
    Place? favorite;
    for (final f in favorites) {
      if (fold(f.name) == key) favorite = f;
    }
    if (favorite != null) return [favorite];
    if (demo) return [(route ?? demoRoute()).destination];
    final found = await routing.search(query, near: location);
    if (found.isEmpty) {
      throw Exception('Không tìm thấy $query. Hãy nói tên cụ thể hơn.');
    }
    return found;
  }

  /// Offer candidates one at a time; return the one the user said yes to.
  Future<Place?> _confirmDestination(List<Place> found) async {
    final options = found.take(_maxCandidates).toList();
    for (var i = 0; i < options.length; i++) {
      final p = options[i];
      final sameName = found.where((o) => fold(o.name) == fold(p.name)).length;
      final question = confirmQuestion(
        p.name,
        address: p.address,
        distanceM: location == null ? null : meters(location!, p.point),
        sameName: i == 0 ? sameName : 1,
        alternative: i > 0,
      );
      final answer = await _askYesNo(question, p);
      if (answer == YesNo.yes) return p;
      if (answer == YesNo.cancel) {
        await say('Đã hủy. Chạm đúp màn hình để nói lại điểm đến.');
        return null;
      }
      if (answer == YesNo.unclear) {
        await say(
          'Mình chưa nghe được câu trả lời nên chưa bắt đầu dẫn đường. '
          'Chạm đúp màn hình để nói lại.',
        );
        return null;
      }
    }
    await say(
      'Mình chưa tìm đúng nơi bạn muốn. '
      'Hãy nói tên cụ thể hơn, kèm tên đường hoặc quận.',
    );
    return null;
  }

  Future<YesNo> _askYesNo(String question, Place place) async {
    pendingConfirm = place;
    confirmPrompt = question;
    notifyListeners();
    try {
      await _waitForPiSilence();
      if (phoneSpeechBlocked) return YesNo.unclear;
      final epoch = _hazardEpoch;
      final tap = _confirmTap = Completer<YesNo>();
      await say(question);
      final reply = await _awaitAnswer(tap);
      if (reply.text != null) heard = reply.text!;
      // Interrupted speech is never consent. Leave the next attempt to the
      // user; no repeated spoken invitation after silence or unclear speech.
      if (reply.byVoice && epoch != _hazardEpoch) return YesNo.unclear;
      return reply.answer;
    } finally {
      pendingConfirm = null;
      confirmPrompt = null;
      _confirmTap = null;
      notifyListeners();
    }
  }

  Future<({YesNo answer, bool byVoice, String? text})> _awaitAnswer(
    Completer<YesNo> tap,
  ) async {
    if (tap.isCompleted) {
      return (answer: await tap.future, byVoice: false, text: null);
    }
    final listener = listenReply;
    final tapped = tap.future.then(
      (a) => (answer: a, byVoice: false, text: null as String?),
    );
    final voice = listener == null
        // No recognizer: wait for the on-screen buttons only.
        ? tap.future
              .timeout(
                const Duration(seconds: 30),
                onTimeout: () => YesNo.unclear,
              )
              .then((a) => (answer: a, byVoice: false, text: null as String?))
        : listener().then(
            (t) => (
              answer: t == null ? YesNo.unclear : parseYesNo(t),
              byVoice: true,
              text: t,
            ),
            onError: (Object _) =>
                (answer: YesNo.unclear, byVoice: true, text: null as String?),
          );
    final result = await Future.any([tapped, voice]);
    if (!result.byVoice) cancelReply?.call();
    return result;
  }

  Future<void> _waitForPiSilence() async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (phoneSpeechBlocked && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  Future<void> pause() async {
    journey = JourneyState.paused;
    _revision++;
    syncPending = true;
    await _applyGpsPriority();
    await WakelockPlus.disable();
    await _speechOutput.cancel();
    await sync();
    notifyListeners();
  }

  Future<void> stop() async {
    _routeGeneration++;
    if (_confirmTap != null && !_confirmTap!.isCompleted) {
      _confirmTap!.complete(YesNo.cancel);
      cancelReply?.call();
    }
    pathBlockedMessage = null;
    pathBlockedReason = null;
    pathBlockedDirection = null;
    pathBlockedAt = null;
    localAvoidanceMessage = null;
    localAvoidanceDirection = null;
    localAvoidanceAt = null;
    localAvoidanceDistanceM = null;
    blockedLocations.clear();
    journey = route == null ? JourneyState.idle : JourneyState.ready;
    _revision++;
    syncPending = true;
    await _speechOutput.cancel();
    await WakelockPlus.disable();
    await _applyGpsPriority();
    await sync();
    log('navigation_stop', 'Đã kết thúc hành trình');
    notifyListeners();
  }

  Future<void> setDemo(bool value) async {
    await stop();
    await _gps?.cancel();
    if (_disposed) return;
    _gps = null;
    link.disconnect();
    demo = value;
    await prefs.setBool('demo_mode', value);
    status = {};
    statusAt = null;
    location = null;
    fixAt = null;
    route = null;
    progress = null;
    destination = null;
    journey = JourneyState.idle;
    await prefs.remove('route');
    if (value) {
      route = demoRoute();
      destination = route!.destination;
      location = route!.points.first;
      accuracy = 3;
      fixAt = DateTime.now();
      journey = JourneyState.ready;
      notice = 'MÔ PHỎNG: vị trí, tuyến và trạng thái kính là dữ liệu giả lập.';
    } else {
      notice = null;
    }
    notifyListeners();
  }

  // ─── Navigation advance ──────────────────────────────────────────
  void _advance() {
    if (route == null || location == null || !freshFix) return;
    final p = project(
      route!,
      location!,
      previous: _hasProjection ? _segment : null,
    );
    _segment = p.segment;
    _hasProjection = true;
    progress = progressFor(route!, p, location!);

    // Compute target bearing to the step waypoint.
    if (progress!.step < route!.steps.length) {
      final step = route!.steps[progress!.step];
      final stepPt = route!.points[step.index];
      final turning = [
        'turn_left',
        'turn_right',
        'u_turn',
        'roundabout',
      ].contains(step.action);
      var next = step.index + 1;
      while (next < route!.points.length &&
          meters(stepPt, route!.points[next]) < 1) {
        next++;
      }
      targetBearing = turning && next < route!.points.length
          ? bearingTo(stepPt, route!.points[next])
          : bearingTo(location!, stepPt);
    }

    // ── State machine: off-route detection.
    if (p.offRoute > 35) {
      _offRouteCount++;
      if (_offRouteCount >= 2) journey = JourneyState.offRoute;
      if (_offRouteCount >= 4 &&
          !demo &&
          !busy &&
          DateTime.now().difference(_lastReroute).inSeconds >= 25) {
        unawaited(perform(_reroute));
      }
    } else {
      _offRouteCount = 0;
      if (journey == JourneyState.offRoute) journey = JourneyState.navigating;
    }

    // ── State machine: arrived.
    if (progress!.arrived && (active || offRoute)) {
      journey = JourneyState.arrived;
      _revision++;
      syncPending = true;
      unawaited(sync());
      unawaited(WakelockPlus.disable());
      unawaited(_applyGpsPriority());
      if (demo) unawaited(say('Đã đến điểm đến mô phỏng.'));
      log('arrived', 'Đã đến điểm đến');
    }
  }

  Future<void> _reroute() async {
    if (destination == null || location == null) return;
    _lastReroute = DateTime.now();
    busy = true;
    final generation = ++_routeGeneration;
    log('off_route', 'Lệch tuyến; đang tìm lại đường đi bộ');
    notifyListeners();
    try {
      final result = await routing.route(
        location!,
        destination!,
        avoidPoints: blockedLocations,
      );
      if ((!active && !offRoute) || generation != _routeGeneration) return;
      route = result;
      _resetProgress();
      _revision++;
      syncPending = true;
      await prefs.setString('route', jsonEncode(result.toJson()));
      journey = JourneyState.navigating;
      _advance();
      await sync();
      notice = 'Đã cập nhật tuyến đi bộ.';
    } catch (_) {
      notice = 'Chưa tìm lại được tuyến. Tuyến lưu vẫn hiển thị; chỉ dẫn rẽ tạm dừng.';
      log('reroute_failed', notice!);
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  /// Cấp độ 1: Né cục bộ khi gặp điểm mù hoặc vật cản nhỏ trên vỉa hè.
  /// Chỉ thông báo giọng nói nhắc bước chân né trái/phải, TUYỆT ĐỐI KHÔNG gọi GraphHopper dựng lại cả route!
  void _handleLocalObstacleAvoidance({
    required String direction,
    double? distanceM,
    String? message,
    bool fromHazard = false,
  }) {
    final dirText = direction == 'left'
        ? 'bên trái'
        : direction == 'right'
        ? 'bên phải'
        : 'chính giữa';
    final distanceText = (distanceM != null && distanceM > 0)
        ? ' cách khoảng ${distanceM.toStringAsFixed(1).replaceAll('.', ' phẩy ')} mét'
        : '';
    final prompt = (message != null && message.trim().isNotEmpty)
        ? message.trim()
        : 'Có vật cản trên vỉa hè$distanceText. Vui lòng bước chếch sang $dirText vài bước để né.';

    localAvoidanceMessage = prompt;
    localAvoidanceDirection = direction;
    localAvoidanceDistanceM = distanceM;
    localAvoidanceAt = DateTime.now();

    log('obstacle_avoid', prompt);
    notice = prompt;
    if (vibration && !fromHazard) unawaited(HapticFeedback.mediumImpact());

    // Chỉ phát âm thanh / rung hướng dẫn né cục bộ, không can thiệp vào lộ trình GraphHopper
    if (!fromHazard) unawaited(say(prompt, urgent: true));
    notifyListeners();
  }

  /// Cấp độ 2: Xử lý khi lối đi bị chặn hoàn toàn (rào chắn, công trình, đường cụt, mất vỉa hè).
  /// Đánh dấu đoạn bị chặn vào [blockedLocations], phát âm cảnh báo khẩn và gọi GraphHopper _reroute() để lập tuyến vòng mới.
  Future<void> _rerouteForBlockedPath({
    required String reason,
    String? message,
    String? avoidDirection,
    LatLng? blockedAt,
    bool fromHazard = false,
  }) async {
    final prompt = (message != null && message.trim().isNotEmpty)
        ? message.trim()
        : (reason == 'dead_end'
              ? 'Phía trước là đường cụt. Lối đi bị chặn hoàn toàn, đang tìm tuyến đường mới.'
              : reason == 'construction' || reason == 'barrier'
              ? 'Phía trước có rào chắn hoặc công trình thi công chắn lối. Đang tự động tìm tuyến đường vòng.'
              : reason == 'no_sidewalk'
              ? 'Phía trước không có lối đi bộ. Đang tìm tuyến đường mới.'
              : 'Lối đi phía trước bị chặn hoàn toàn. Đang tự động chuyển hướng và tìm lộ trình mới.');

    pathBlockedMessage = prompt;
    pathBlockedReason = reason;
    pathBlockedDirection = avoidDirection;
    pathBlockedAt = DateTime.now();

    // Đánh dấu điểm bị chặn để né (tránh trùng điểm trong bán kính 10m, giới hạn tối đa 10 điểm)
    final blockedPoint = blockedAt ?? location;
    if (blockedPoint != null) {
      final isDuplicate = blockedLocations.any(
        (p) => meters(p, blockedPoint) < 10,
      );
      if (!isDuplicate) {
        blockedLocations.add(blockedPoint);
        if (blockedLocations.length > 10) {
          blockedLocations.removeAt(0);
        }
      }
    }

    log('path_blocked', prompt);
    notice = prompt;
    if (vibration && !fromHazard) unawaited(HapticFeedback.heavyImpact());

    // Ngắt lời thoại cũ và đọc cảnh báo khẩn (nếu không phải hazard đã do Pi phát âm)
    if (!fromHazard) unawaited(say(prompt, urgent: true));

    final isNavigating =
        active || offRoute || journey == JourneyState.navigating;
    if (isNavigating) {
      unawaited(
        _executeBlockedPathReroute(
          reason: reason,
          prompt: prompt,
          avoidDirection: avoidDirection,
        ),
      );
    }
    notifyListeners();
  }

  Future<void> _executeBlockedPathReroute({
    required String reason,
    required String prompt,
    String? avoidDirection,
  }) async {
    if (destination == null) return;
    if (busy || DateTime.now().difference(_lastObstacleReroute).inSeconds < 5) {
      return;
    }
    _lastObstacleReroute = DateTime.now();
    _lastReroute = DateTime.now();
    busy = true;
    final generation = ++_routeGeneration;
    notifyListeners();

    try {
      WalkRoute newRoute;
      if (demo) {
        newRoute = _createDemoDetourRoute(avoidDirection: avoidDirection);
      } else {
        if (location == null) return;
        newRoute = await routing.route(
          location!,
          destination!,
          avoidPoints: blockedLocations,
        );
      }

      if ((!active && !offRoute && journey != JourneyState.navigating) ||
          generation != _routeGeneration) {
        return;
      }

      route = newRoute;
      _resetProgress();
      if (demo) _demoIndex = 0;
      _revision++;
      syncPending = true;
      if (!demo) {
        await prefs.setString('route', jsonEncode(newRoute.toJson()));
      }
      journey = JourneyState.navigating;
      _advance();
      await sync();

      final directionText = avoidDirection == 'left'
          ? 'bên trái'
          : avoidDirection == 'right'
          ? 'bên phải'
          : avoidDirection;
      final successMsg = directionText != null && directionText.isNotEmpty
          ? 'Đã chuyển hướng sang $directionText và tạo lộ trình mới. Hãy tiếp tục đi theo chỉ dẫn.'
          : 'Đã tự động chuyển hướng và tạo lộ trình mới. Hãy tiếp tục đi theo chỉ dẫn.';
      notice = successMsg;
      pathBlockedMessage = successMsg;
      unawaited(say(successMsg, urgent: true));
      log('reroute_success', successMsg);
    } catch (_) {
      final failMsg =
          'Chưa tìm được tuyến đường mới tránh đoạn bị chặn. Vui lòng dừng lại và kiểm tra xung quanh.';
      notice = failMsg;
      log('reroute_failed', failMsg);
      unawaited(say(failMsg, urgent: true));
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  WalkRoute _createDemoDetourRoute({String? avoidDirection}) {
    final cur = location ?? const LatLng(10.762622, 106.660172);
    final isLeft = avoidDirection != 'right';
    final offsetLng = isLeft ? -0.0004 : 0.0004;
    final dest =
        destination ??
        Place(
          'Điểm đến mô phỏng',
          LatLng(cur.latitude + 0.0015, cur.longitude + 0.0012),
        );

    final points = <LatLng>[cur];
    for (var i = 1; i <= 10; i++) {
      points.add(
        LatLng(
          cur.latitude + (i * 0.00002),
          cur.longitude + (i * offsetLng / 10),
        ),
      );
    }
    final mid = points.last;
    for (var i = 1; i <= 15; i++) {
      points.add(LatLng(mid.latitude + i * 0.00006, mid.longitude));
    }
    final beforeDest = points.last;
    for (var i = 1; i <= 15; i++) {
      final t = i / 15.0;
      points.add(
        LatLng(
          beforeDest.latitude + t * (dest.point.latitude - beforeDest.latitude),
          beforeDest.longitude +
              t * (dest.point.longitude - beforeDest.longitude),
        ),
      );
    }

    return WalkRoute(
      id: const Uuid().v4(),
      destination: dest,
      points: points,
      steps: [
        Maneuver(
          isLeft
              ? 'Chuyển hướng rẽ trái tránh vật cản'
              : 'Chuyển hướng rẽ phải tránh vật cản',
          'Tuyến đường mới',
          isLeft ? 'turn_left' : 'turn_right',
          0,
        ),
        const Maneuver(
          'Đi thẳng theo lối đi an toàn',
          'Tuyến đường mới',
          'continue',
          10,
        ),
        const Maneuver('Đã đến điểm đến', '', 'arrive', 40),
      ],
      distance: 320,
      seconds: 250,
      created: DateTime.now(),
      demo: true,
    );
  }

  // ─── Milestone TTS (30 m / 10 m / 0 m) ─────────────────────────
  static int _milestoneFor(double dist) => dist <= 2
      ? 0
      : dist <= 12
      ? 10
      : dist <= 35
      ? 30
      : -1;

  static String _dirWord(String action) => switch (action) {
    'turn_right' => 'rẽ phải',
    'turn_left' => 'rẽ trái',
    'arrive' => 'đến nơi',
    'roundabout' => 'vào vòng xuyến',
    'u_turn' => 'quay đầu',
    _ => 'đi thẳng',
  };

  void _checkMilestone() {
    if (!active || progress == null || instruction == null) return;
    if (!freshFix || _offRouteCount > 0) return;
    final dist = progress!.distanceToStep;
    final milestone = _milestoneFor(dist);
    if (milestone >= 0 && milestone != _lastMilestone) {
      if (phoneSpeechBlocked) {
        // The Pi is reading a hazard. Do NOT mark this milestone as spoken,
        // otherwise the turn is silently lost; re-announce when it is done.
        _reannounce = true;
      } else {
        _lastMilestone = milestone;
        final dirWord = _dirWord(instruction!.action);
        final phrase = switch (milestone) {
          0 => '${_cap(dirWord)} ngay bây giờ.',
          10 => 'Sắp $dirWord.',
          _ => '$milestone mét nữa $dirWord.',
        };
        unawaited(say(phrase));
      }
    }
    // Reset when user is well past the turn.
    if (dist > 45 && _lastMilestone >= 0) _lastMilestone = -1;
  }

  /// After a hazard, say where the next turn is *now* — never replay the
  /// sentence that was cut off, it may already be wrong.
  void _reannounceGuidance() {
    _reannounce = false;
    if (!active || progress == null || instruction == null) return;
    if (!freshFix || _offRouteCount > 0) return;
    final dist = progress!.distanceToStep;
    if (dist > 45) return; // Nothing imminent; the next milestone will speak.
    _lastMilestone = _milestoneFor(dist);
    final dirWord = _dirWord(instruction!.action);
    final d = dist.round();
    unawaited(
      say(d <= 2 ? '${_cap(dirWord)} ngay bây giờ.' : 'Còn $d mét, $dirWord.'),
    );
  }

  String _cap(String s) => s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

  // ─── Settings ────────────────────────────────────────────────────
  Map<String, dynamic> get settings => {
    'warning_level': warningLevel,
    'volume': volume,
    'speech_rate': speechRate,
    'vibration': vibration,
  };

  Map<String, dynamic> get snapshot => {
    'protocol': 1,
    'session_id': _session,
    'revision': _revision,
    'state': journey.name,
    'route': route?.toJson(),
    'position': location == null ? null : xy(location!),
    'gps_valid': freshFix,
    'step_index': progress?.step ?? 0,
  };

  Future<void> sync() async {
    if (demo) {
      syncPending = false;
      return;
    }
    if (caregiverLink.connected) {
      unawaited(_syncCaregiverState());
    }
    if (!link.connected || syncing) return;
    syncing = true;
    final sentRevision = _revision;
    try {
      await link.post('/navigation/state', snapshot);
      await link.post('/settings', settings);
      syncPending = sentRevision != _revision;
    } catch (_) {
      syncPending = true;
      notice = 'Chưa xác nhận được trạng thái trên kính. Đang thử lại.';
    } finally {
      syncing = false;
      notifyListeners();
    }
  }

  // ─── Tick (every 1 s) ────────────────────────────────────────────
  void _tick() {
    if (!loaded) return;
    if (demo) {
      status = {
        'yolo_fps': 18.4,
        'cpu_temp': 62,
        'battery_percent': 76,
        'camera_ok': true,
        'lidar_ok': true,
        'demo': true,
      };
      statusAt = DateTime.now();
      fixAt = DateTime.now();
      if (active && route != null) {
        _demoIndex = (_demoIndex + 1)
            .clamp(0, route!.points.length - 1)
            .toInt();
        location = route!.points[_demoIndex];
        accuracy = 3;
        speed = 1.2;
        _advance();
      }
    }
    if (syncPending && connected) unawaited(sync());
    if (active && !freshFix && !_gpsWarned) {
      _gpsWarned = true;
      log('gps_stale', 'GPS yếu hoặc cũ. Tạm dừng chỉ dẫn rẽ.');
    }
    if (freshFix) _gpsWarned = false;

    // Milestone TTS check. A hazard-interrupted turn is re-spoken first.
    _checkHealth();
    if (!_voiceBusy && !commandMicOpen) {
      if (_reannounce && !phoneSpeechBlocked) {
        _reannounceGuidance();
      } else {
        _checkMilestone();
      }
    }

    // Send navigation instruction to Pi via WebSocket.
    if ((active || offRoute) && instruction != null && location != null) {
      final valid = freshFix && _offRouteCount == 0 && !syncPending;
      final m = <String, dynamic>{
        'type': 'navigation_instruction',
        'protocol': 1,
        'session_id': _session,
        'revision': _revision,
        'sequence': ++_seq,
        'route_id': route!.id,
        'valid_for_ms': 3000,
        'gps_valid': valid,
        'action': valid ? instruction!.action : 'hold',
        'text': valid ? instruction!.text : 'Tạm dừng chỉ dẫn đường',
        'street': instruction!.street,
        'distance_m': progress!.distanceToStep.round(),
        'step_index': progress!.step,
        'position': xy(location!),
        'target_bearing': double.parse(targetBearing.toStringAsFixed(1)),
        'gps_bearing': double.parse(gpsBearing.toStringAsFixed(1)),
        'current_speed_ms': double.parse(speed.toStringAsFixed(2)),
        'accuracy_m': accuracy.round(),
        'gps_timestamp': fixAt?.toUtc().toIso8601String(),
      };
      if (!demo) {
        link.send(m);
        if (caregiverLink.connected) caregiverLink.send(m);
      }
      if (demo &&
          !_voiceBusy &&
          !commandMicOpen &&
          valid &&
          DateTime.now().isAfter(_phoneBlockedUntil)) {
        final key =
            '${progress!.step}:${progress!.distanceToStep < 20 ? 'near' : 'far'}';
        if (key != _lastSpoken) {
          _lastSpoken = key;
          unawaited(
            say(
              '${progress!.distanceToStep.round()} mét. ${instruction!.text}',
            ),
          );
        }
      }
    }
    notifyListeners();
  }

  /// Run one 1-second navigation tick synchronously (tests only).
  @visibleForTesting
  void debugTick() => _tick();

  void demoHazard() {
    if (!demo) return;
    handlePiMessage({
      'type': 'hazard',
      'hazard_class': 'drop_off',
      'message': 'Mô phỏng: Dừng lại — có mép hụt phía trước.',
    });
    unawaited(say(hazard!, urgent: true));
  }

  /// Mô phỏng Cấp độ 1: Vật cản nhỏ / điểm mù trên vỉa hè -> chỉ né cục bộ vài bước, KHÔNG gọi GraphHopper
  void demoObstacleAvoid({String direction = 'left', double distanceM = 2.0}) {
    if (!demo) return;
    handlePiMessage({
      'type': 'obstacle_avoid',
      'avoid_direction': direction,
      'distance_m': distanceM,
      'message':
          'Mô phỏng: Phát hiện vật cản nhỏ trên vỉa hè cách ${distanceM.toStringAsFixed(1).replaceAll(".", " phẩy ")} mét. Vui lòng bước chếch sang ${direction == "left" ? "bên trái" : "bên phải"} 2 bước để né.',
    });
  }

  /// Mô phỏng Cấp độ 2: Bị chặn hoàn toàn lối đi (rào chắn / công trình) -> gọi GraphHopper _reroute()
  void demoBlockedPath({
    String reason = 'construction',
    String avoidDirection = 'left',
  }) {
    if (!demo) return;
    handlePiMessage({
      'type': 'path_blocked',
      'reason': reason,
      'avoid_direction': avoidDirection,
      'distance_m': 3.5,
      'message':
          'Mô phỏng: Lối đi bị chặn hoàn toàn do ${reason == "construction" ? "công trình thi công" : "vật cản lớn"}. Đang tự động tìm tuyến đường vòng mới.',
    });
  }

  /// Alias tương thích ngược cho demo chặn đường
  void demoPathBlocked({
    String reason = 'blind_spot',
    String avoidDirection = 'left',
  }) => demoBlockedPath(reason: reason, avoidDirection: avoidDirection);

  Future<void> saveSettings() async {
    await secure.write(key: 'routing_key', value: routing.key.trim());
    await secure.write(key: 'pi_token', value: link.token.trim());
    await prefs.setString('endpoint', link.endpoint.trim());
    await prefs.setBool('allow_insecure', link.allowInsecure);
    await prefs.setString('relay_endpoint', caregiverLink.endpoint.trim());
    caregiverLink.token = link.token.trim();
    caregiverLink.allowInsecure = link.allowInsecure;
    if (!demo && caregiverLink.isConfigured) {
      unawaited(caregiverLink.connect().catchError((Object _) {}));
    } else {
      caregiverLink.disconnect();
    }
    emergencyContacts = emergencyContacts
        .where((c) => c.phone.trim().isNotEmpty)
        .map((c) => EmergencyContact(c.name.trim(), c.phone.trim()))
        .toList();
    await prefs.setString(
      'emergency_contacts',
      EmergencyContact.encode(emergencyContacts),
    );
    await prefs.remove('emergency_phone');
    await prefs.setDouble('volume', volume);
    await prefs.setDouble('speech_rate', speechRate);
    await prefs.setBool('vibration', vibration);
    await prefs.setString('warning_level', warningLevel);
    await tts.setVolume(volume);
    await tts.setSpeechRate(speechRate);
    syncPending = true;
    await sync();
    notifyListeners();
  }

  Future<void> saveFavorite(String label) async {
    if (destination == null) return;
    favorites.removeWhere((p) => p.name == label);
    favorites.add(Place(label, destination!.point));
    await prefs.setString(
      'favorites',
      jsonEncode(favorites.map((p) => p.toJson()).toList()),
    );
    notifyListeners();
  }

  Future<void> removeFavorite(Place p) async {
    favorites.remove(p);
    await prefs.setString(
      'favorites',
      jsonEncode(favorites.map((p) => p.toJson()).toList()),
    );
    notifyListeners();
  }

  Future<void> clearLogs() async {
    events.clear();
    await prefs.remove('events');
    notifyListeners();
  }

  // ─── Emergency & Guardian Automation ───────────────────────
  EmergencyContact? matchEmergencyContact(String? query) {
    if (query == null || query.trim().isEmpty) {
      return emergencyContacts.isNotEmpty ? emergencyContacts.first : null;
    }
    final q = query.trim();
    // 1. Phone number match
    final digitsOnly = q.replaceAll(RegExp(r'\D'), '');
    if (digitsOnly.isNotEmpty) {
      for (final c in emergencyContacts) {
        final cDigits = c.phone.replaceAll(RegExp(r'\D'), '');
        if (cDigits == digitsOnly ||
            (cDigits.isNotEmpty && digitsOnly.endsWith(cDigits)) ||
            (digitsOnly.length >= 7 && cDigits.endsWith(digitsOnly))) {
          return c;
        }
      }
    }
    // 2. Name matching with fold()
    final foldedQ = fold(q);
    for (final c in emergencyContacts) {
      final foldedName = fold(c.name);
      if (foldedName == foldedQ ||
          foldedName.contains(foldedQ) ||
          foldedQ.contains(foldedName)) {
        return c;
      }
    }
    return null;
  }

  Future<void> triggerCall(String? recipientName) async {
    final query = recipientName?.trim();
    String? phoneToCall;
    String displayName = '';

    final digitsOnly = query?.replaceAll(RegExp(r'\D'), '') ?? '';
    final isEmergencyNumber =
        query != null &&
        (query.startsWith(RegExp(r'11[345]')) ||
            query.startsWith('911') ||
            (digitsOnly.length >= 3 &&
                digitsOnly.length <= 5 &&
                !query.contains(RegExp(r'[a-zA-Zà-ỹÀ-Ỹ]'))) ||
            (digitsOnly.length >= 9 &&
                !query.contains(RegExp(r'[a-zA-Zà-ỹÀ-Ỹ]'))));

    if (isEmergencyNumber) {
      phoneToCall = query;
      displayName = query;
    } else {
      final match = matchEmergencyContact(query);
      if (match != null) {
        phoneToCall = match.phone;
        displayName = match.name.isNotEmpty ? match.name : match.phone;
      } else if (query != null && query.isNotEmpty) {
        await say(
          'Không tìm thấy người thân $query trong danh sách khẩn cấp. Bạn có thể thêm số trong phần Cài đặt.',
        );
        return;
      } else {
        await say(
          'Chưa có số người thân nào được cài đặt trong danh sách khẩn cấp.',
        );
        return;
      }
    }

    if (phoneToCall.isEmpty) {
      await say('Số điện thoại không hợp lệ.');
      return;
    }

    await say('Đang gọi cho $displayName.');
    final uri = Uri.parse('tel:$phoneToCall');
    try {
      if (urlLauncherOverride != null) {
        await urlLauncherOverride!(uri);
      } else {
        await launchUrl(uri);
      }
      log('call_initiated', 'Gọi điện tới $displayName ($phoneToCall)');
    } catch (e) {
      log('call_error', 'Lỗi khi gọi tới $displayName: $e');
      await say(
        'Không thể thực hiện cuộc gọi. Vui lòng kiểm tra lại quyền điện thoại.',
      );
    }
  }

  Future<void> triggerShareLocation(String? recipientName) async {
    if (location == null) {
      await say('Chưa xác định được vị trí GPS hiện tại.');
      return;
    }
    final lat = location!.latitude.toStringAsFixed(6);
    final lng = location!.longitude.toStringAsFixed(6);
    final mapsUrl = 'https://maps.google.com/?q=$lat,$lng';
    final shareText = 'Vị trí hiện tại của tôi: $mapsUrl';

    final query = recipientName?.trim();
    final isShareAll =
        query == null ||
        query.isEmpty ||
        fold(query).contains('tat ca') ||
        fold(query).contains('moi nguoi') ||
        fold(query).contains('toan bo');

    if (!isShareAll) {
      final contact = matchEmergencyContact(query);
      if (contact != null) {
        await say(
          'Đang gửi vị trí cho ${contact.name.isNotEmpty ? contact.name : contact.phone}.',
        );
        final smsUri = Uri(
          scheme: 'sms',
          path: contact.phone,
          queryParameters: {'body': shareText},
        );
        try {
          if (urlLauncherOverride != null) {
            await urlLauncherOverride!(smsUri);
          } else {
            await launchUrl(smsUri);
          }
          log(
            'share_location_sms',
            'Gửi vị trí SMS tới ${contact.name} (${contact.phone})',
          );
          return;
        } catch (e) {
          log('share_location_error', 'Lỗi gửi SMS tới ${contact.name}: $e');
        }
      }
    }

    await say(
      isShareAll
          ? 'Đang chia sẻ vị trí hiện tại tới người thân.'
          : 'Đang mở chia sẻ vị trí cho $query.',
    );

    try {
      if (shareOverride != null) {
        await shareOverride!(shareText);
      } else {
        await SharePlus.instance.share(
          ShareParams(text: shareText, subject: 'Vị trí của tôi - SecondSight'),
        );
      }
      log('share_location', 'Chia sẻ vị trí $lat, $lng');
    } catch (e) {
      log('share_location_error', 'Lỗi chia sẻ vị trí: $e');
      await say('Không thể chia sẻ vị trí. Vui lòng thử lại.');
    }
  }

  Future<void> startLostConnectionEmergency({bool simulated = false}) async {
    if (emergencyPhase == EmergencyPhase.reconnecting ||
        emergencyPhase == EmergencyPhase.countdown) {
      return;
    }
    emergencyPhase = EmergencyPhase.reconnecting;
    emergencyRetryCount = 0;
    _emergencyDispatched = false;
    notifyListeners();

    log(
      'emergency_started',
      'Mất kết nối kính trong khi đang dẫn đường. Bắt đầu thử kết nối lại.',
    );
    await say(
      'Đã mất kết nối với kính. Xin hãy đứng yên tại chỗ để nhanh chóng thiết lập lại kết nối.',
      urgent: true,
    );

    _reconnectLoopTimer?.cancel();
    _reconnectLoopTimer = Timer.periodic(const Duration(milliseconds: 2500), (
      t,
    ) async {
      if (_disposed || emergencyPhase != EmergencyPhase.reconnecting) {
        t.cancel();
        return;
      }
      if (!simulated && link.connected) {
        t.cancel();
        await resolveEmergencyReconnected();
        return;
      }
      emergencyRetryCount++;
      notifyListeners();

      if (emergencyRetryCount < 5) {
        if (!simulated && link.token.trim().isNotEmpty && !link.connected) {
          unawaited(link.connect().catchError((_) {}));
        }
      } else {
        t.cancel();
        await _startEmergencyCountdown();
      }
    });
  }

  Future<void> resolveEmergencyReconnected() async {
    _reconnectLoopTimer?.cancel();
    _emergencyCountdownTimer?.cancel();
    emergencyPhase = EmergencyPhase.none;
    emergencyRetryCount = 0;
    notifyListeners();
    log(
      'emergency_reconnected',
      'Đã kết nối lại kính thành công. Tiếp tục dẫn đường.',
    );
    await say('Đã kết nối lại với kính. Bạn có thể tiếp tục hành trình.');
  }

  Future<void> _startEmergencyCountdown() async {
    emergencyPhase = EmergencyPhase.countdown;
    emergencyCountdown = 10;
    notifyListeners();

    if (vibration) {
      HapticFeedback.heavyImpact();
    }
    log(
      'emergency_countdown',
      'Thử kết nối 5 lần thất bại. Đếm ngược 10 giây khẩn cấp.',
    );
    await say(
      'Kính đã hoàn toàn mất kết nối. Xin bạn hãy ở yên chỗ đang đứng, tìm một vị trí an toàn để đứng. '
      'Hệ thống sẽ tự động gửi vị trí khẩn cấp và gọi người giám hộ sau 10 giây. Hãy nói HỦY nếu bạn an toàn.',
      urgent: true,
    );

    _emergencyCountdownTimer?.cancel();
    _emergencyCountdownTimer = Timer.periodic(const Duration(seconds: 1), (
      t,
    ) async {
      if (_disposed || emergencyPhase != EmergencyPhase.countdown) {
        t.cancel();
        return;
      }
      emergencyCountdown--;
      if (emergencyCountdown > 0) {
        if (vibration && emergencyCountdown <= 3) {
          HapticFeedback.mediumImpact();
        }
        notifyListeners();
      } else {
        t.cancel();
        await _executeEmergencyAutomatedActions();
      }
    });
  }

  Future<void> cancelEmergency() async {
    _reconnectLoopTimer?.cancel();
    _emergencyCountdownTimer?.cancel();
    emergencyPhase = EmergencyPhase.cancelled;
    notifyListeners();
    log('emergency_cancelled', 'Người dùng đã hủy chế độ khẩn cấp.');
    await say('Đã hủy chế độ khẩn cấp.');
  }

  Future<void> _executeEmergencyAutomatedActions() async {
    emergencyPhase = EmergencyPhase.actionTaken;
    _emergencyDispatched = true;
    notifyListeners();

    log(
      'emergency_automated_actions',
      'Hết thời gian đếm ngược. Tự động gửi SMS vị trí và gọi người giám hộ ưu tiên số 1.',
    );
    if (!demo && caregiverLink.isConfigured) {
      unawaited(
        triggerCaregiverSos(
          'Mất kết nối kính khi đang di chuyển — kích hoạt khẩn cấp tự động.',
          silentTts: true,
        ),
      );
    }

    final lat = location?.latitude.toStringAsFixed(6);
    final lng = location?.longitude.toStringAsFixed(6);
    final mapLink = lat != null
        ? 'https://maps.google.com/?q=$lat,$lng'
        : 'GPS chưa xác định';
    final sosText =
        'SOS KHẨN CẤP! Thiết bị SecondSight của tôi mất kết nối khi đang di chuyển. Vị trí hiện tại: $mapLink';

    // 1. Send SMS to all ICE contacts
    if (emergencyContacts.isNotEmpty) {
      final phoneNumbers = emergencyContacts
          .map((c) => c.phone.trim())
          .where((p) => p.isNotEmpty)
          .join(',');
      if (phoneNumbers.isNotEmpty) {
        final smsUri = Uri(
          scheme: 'sms',
          path: phoneNumbers,
          queryParameters: {'body': sosText},
        );
        try {
          if (urlLauncherOverride != null) {
            await urlLauncherOverride!(smsUri);
          } else {
            await launchUrl(smsUri);
          }
          log(
            'emergency_sms_sent',
            'Đã bắn tin nhắn SMS khẩn cấp tới $phoneNumbers',
          );
        } catch (e) {
          log('emergency_sms_error', 'Lỗi gửi SMS khẩn cấp: $e');
          try {
            if (shareOverride != null) {
              await shareOverride!(sosText);
            }
          } catch (_) {}
        }
      }
    } else {
      log(
        'emergency_warning',
        'Danh sách người giám hộ ICE trống, không thể gửi SMS.',
      );
    }

    // 2. Call Primary Guardian (Priority #1)
    final primary = emergencyContacts.isNotEmpty
        ? emergencyContacts.first
        : null;
    if (primary != null && primary.phone.trim().isNotEmpty) {
      await say(
        'Đã gửi vị trí khẩn cấp. Đang tự động gọi cho người giám hộ ${primary.name.isNotEmpty ? primary.name : "số 1"}.',
        urgent: true,
      );
      final telUri = Uri.parse('tel:${primary.phone.trim()}');
      try {
        if (urlLauncherOverride != null) {
          await urlLauncherOverride!(telUri);
        } else {
          await launchUrl(telUri);
        }
        log(
          'emergency_call_primary',
          'Tự động quay số cho ${primary.name} (${primary.phone})',
        );
      } catch (e) {
        log('emergency_call_error', 'Lỗi quay số cho người giám hộ: $e');
        await say('Không thể tự động quay số. Xin hãy gọi khẩn cấp bằng tay.');
      }
    } else {
      await say(
        'Đã gửi vị trí khẩn cấp. Không có số người giám hộ ưu tiên để gọi.',
      );
    }
  }

  void dismissEmergencyBanner() {
    emergencyPhase = EmergencyPhase.none;
    emergencyRetryCount = 0;
    notifyListeners();
  }

  // ─── Caregiver Companion Relay Integration ──────────────────────
  Map<String, dynamic> get caregiverSnapshot {
    final relayState = switch (journey) {
      JourneyState.navigating || JourneyState.offRoute => 'navigating',
      JourneyState.routing || JourneyState.ready => 'ready',
      JourneyState.paused => 'paused',
      JourneyState.arrived => 'arrived',
      JourneyState.idle => 'idle',
    };
    return {
      ...snapshot,
      'state': relayState,
      'accuracy_m': accuracy.isFinite
          ? double.parse(accuracy.toStringAsFixed(1))
          : null,
    };
  }

  Future<void> _syncCaregiverState() async {
    if (demo || !caregiverLink.connected) return;
    try {
      await caregiverLink.post('/navigation/state', caregiverSnapshot);
    } catch (_) {}
  }

  /// Chụp 1 tấm ảnh tĩnh từ kính (nếu đang nối Pi) và gửi sang ứng dụng Người thân.
  Future<void> askCaregiverWithSnapshot([String? rawQuestion]) async {
    final question = (rawQuestion == null || rawQuestion.trim().isEmpty)
        ? 'Nhờ người thân kiểm tra hình ảnh phía trước giúp tôi.'
        : rawQuestion.trim();

    if (demo) {
      notice =
          'MÔ PHỎNG: Đã chụp ảnh kính và gửi câu hỏi tới ứng dụng Người thân.';
      log(
        'caregiver_assist_demo',
        'Mô phỏng gửi ảnh hỏi người thân: "$question"',
      );
      notifyListeners();
      await say('Đã gửi ảnh mô phỏng cho người thân. Vui lòng chờ phản hồi.');
      return;
    }

    if (!caregiverLink.isConfigured) {
      await say(
        'Chưa cấu hình địa chỉ Caregiver Relay. Hãy nhờ người thân tạo mã QR ghép đôi.',
      );
      return;
    }

    String? imageBase64;
    if (link.connected) {
      try {
        final snap = await link.postJson('/caregiver/snapshot', {
          'question': question,
          'broadcast': false,
        });
        if (snap['image_base64'] is String) {
          imageBase64 = snap['image_base64'] as String;
        }
      } catch (e) {
        log('caregiver_snapshot_warn', 'Không lấy được ảnh từ kính: $e');
      }
    }

    try {
      await caregiverLink.post('/assist/request', {
        'question': question,
        'position': location == null ? null : xy(location!),
        'accuracy_m': accuracy.isFinite ? accuracy : null,
        'image_base64': imageBase64,
      });
      notice = 'Đã gửi ảnh hiện trường cho người thân.';
      log('caregiver_assist_sent', 'Đã gửi yêu cầu xem ảnh cho người thân');
      notifyListeners();
      await say(
        imageBase64 != null
            ? 'Đã chụp ảnh từ kính và gửi cho người thân. Vui lòng chờ phản hồi.'
            : 'Đã gửi câu hỏi và vị trí cho người thân. Kính hiện chưa trả về ảnh chụp.',
      );
    } catch (e) {
      log('caregiver_assist_error', 'Lỗi gửi tới Caregiver Relay: $e');
      await say('Không gửi được yêu cầu tới ứng dụng người thân.');
    }
  }

  /// Gửi tín hiệu SOS kèm tọa độ GPS và ảnh chụp hiện trường sang ứng dụng Người thân.
  Future<void> triggerCaregiverSos(
    String message, {
    bool silentTts = false,
  }) async {
    if (demo) {
      notice =
          'MÔ PHỎNG: Đã phát tín hiệu SOS kèm ảnh tới ứng dụng Người thân.';
      log('caregiver_sos_demo', message);
      notifyListeners();
      if (!silentTts) {
        await say(
          'Mô phỏng: Đã gửi cảnh báo khẩn cấp và ảnh hiện trường cho người thân.',
        );
      }
      return;
    }

    if (!caregiverLink.isConfigured) {
      if (!silentTts) {
        await say('Chưa cấu hình kết nối ứng dụng người thân.');
      }
      return;
    }

    String? imageBase64;
    if (link.connected) {
      try {
        final snap = await link.postJson('/caregiver/snapshot', {
          'question': 'Ảnh hiện trường SOS khẩn cấp',
          'broadcast': false,
        });
        if (snap['image_base64'] is String) {
          imageBase64 = snap['image_base64'] as String;
        }
      } catch (_) {}
    }

    try {
      await caregiverLink.post('/sos/trigger', {
        'trigger': 'secondsight_wearer_app',
        'message': message,
        'position': location == null ? null : xy(location!),
        'accuracy_m': accuracy.isFinite ? accuracy : null,
        'image_base64': imageBase64,
      });
      log('caregiver_sos_sent', 'Đã bắn tín hiệu SOS sang Caregiver Relay');
      if (!silentTts) {
        await say(
          'Đã gửi tín hiệu khẩn cấp kèm vị trí và ảnh hiện trường tới người thân.',
          urgent: true,
        );
      }
    } catch (e) {
      log('caregiver_sos_error', 'Không gửi được SOS tới Caregiver Relay: $e');
      if (!silentTts) {
        await say(
          'Không kết nối được máy chủ người thân. Hãy gọi điện khẩn cấp.',
        );
      }
    }
  }

  @visibleForTesting
  void handleCaregiverMessage(Map<String, dynamic> msg) {
    final type = msg['type'];
    if (type == 'caregiver_reply') {
      final replyText = (msg['reply_text'] as String?)?.trim() ?? '';
      if (replyText.isEmpty) return;
      final sender = (msg['sender_name'] as String?)?.trim();
      final senderLabel = (sender == null || sender.isEmpty)
          ? 'Người thân'
          : sender;
      notice = '$senderLabel nhắn: "$replyText"';
      log('caregiver_reply', '$senderLabel: $replyText');
      notifyListeners();

      if (!demo && link.connected) {
        unawaited(
          link
              .post('/caregiver/speak', {
                'request_id': msg['request_id'] ?? '',
                'sender_name': senderLabel,
                'reply_text': replyText,
              })
              .catchError((Object _) {
                unawaited(say('$senderLabel nhắn: $replyText', urgent: true));
              }),
        );
      } else {
        unawaited(say('$senderLabel nhắn: $replyText', urgent: true));
      }
    } else if (type == 'destination_suggestion') {
      unawaited(_handleCaregiverDestinationSuggestion(msg));
    } else if (type == 'sos_resolved') {
      final by = (msg['resolved_by'] as String?) ?? 'Người thân';
      notice = '$by đã xác nhận tiếp nhận hỗ trợ SOS.';
      log('caregiver_sos_resolved', notice!);
      notifyListeners();
      unawaited(say('$by đã xác nhận hỗ trợ an toàn cho bạn.'));
    }
  }

  Future<void> _handleCaregiverDestinationSuggestion(
    Map<String, dynamic> msg,
  ) async {
    final name = (msg['name'] as String?)?.trim() ?? '';
    final rawPoint = msg['point'];
    if (name.isEmpty || rawPoint is! List || rawPoint.length < 2) return;
    final place = Place(
      name,
      coordinate(rawPoint),
      address: (msg['address'] as String?)?.trim() ?? '',
    );
    final sender = (msg['sender_name'] as String?)?.trim() ?? 'Người thân';
    final note = (msg['note'] as String?)?.trim() ?? '';
    log('caregiver_dest_received', '$sender gợi ý điểm đến: ${place.label}');

    if (active || offRoute || journey == JourneyState.paused) {
      notice =
          '$sender gợi ý đến $name (hãy dừng hành trình hiện tại nếu muốn đổi).';
      notifyListeners();
      await say(
        '$sender vừa gửi gợi ý điểm đến $name, nhưng bạn đang trong hành trình. Hãy nói dừng dẫn đường nếu muốn đổi điểm đến.',
      );
      return;
    }

    if (_voiceBusy || pendingConfirm != null) return;
    _voiceBusy = true;
    try {
      final prompt =
          '$sender gửi điểm đến $name'
          '${place.address.isNotEmpty ? " tại ${place.address}" : ""}'
          '${note.isNotEmpty ? ". Lời nhắn: $note" : ""}. '
          'Bạn có muốn lập tuyến đi bộ đến đây không? Hãy nói có hoặc không.';
      final answer = await _askYesNo(prompt, place);
      if (answer != YesNo.yes) {
        log(
          'caregiver_dest_declined',
          'Chưa xác nhận điểm đến từ người thân: $name',
        );
        await say('Đã bỏ qua gợi ý điểm đến từ $sender.');
        return;
      }
      choose(place);
      if (!demo) await plan();
      final r = route;
      if (r == null) return;
      if (!demo && !link.connected) {
        await say(
          'Đã lập tuyến đi bộ đến ${r.destination.name}, ${r.distance.round()} mét. Kết nối kính khi muốn bắt đầu đi.',
        );
        return;
      }
      await start();
      await say(
        'Đã xác nhận điểm đến từ $sender. Bắt đầu dẫn đường đến ${r.destination.name}.',
      );
    } catch (e) {
      error = e.toString().replaceFirst('Exception: ', '');
      notifyListeners();
    } finally {
      _voiceBusy = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _ticker?.cancel();
    _reconnectLoopTimer?.cancel();
    _emergencyCountdownTimer?.cancel();
    _gps?.cancel();
    link.onConnection = null;
    caregiverLink.onConnection = null;
    caregiverLink.dispose();
    link.dispose();
    routing.dispose();
    _speechOutput.dispose();
    super.dispose();
  }
}
