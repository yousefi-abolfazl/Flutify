import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../audio/audio_engine.dart';
import 'eme_player.dart' show EmePlayerState;

/// Android native DRM player: wraps the Kotlin-side ExoPlayer (Media3) +
/// Widevine over MethodChannel/EventChannel.
///
/// Why it exists: on some Android WebViews, EME never settles at the
/// createMediaKeys stage (seen on real devices), so the WebView path is
/// unusable; the native ExoPlayer uses the device's MediaDrm and isn't
/// limited by the WebView.
/// The native side only takes two addresses, "loopback HLS playlist URL +
/// license proxy URL"; downloading, auth and playlist localization all stay
/// in Dart for reuse. The API has the same shape as [EmePlayer].
class NativeDrmPlayer {
  static const MethodChannel _method = MethodChannel('flutify/native_drm');
  static const EventChannel _events = EventChannel('flutify/native_drm/events');

  final _positionController = StreamController<Duration>.broadcast();
  final _durationController = StreamController<Duration>.broadcast();
  final _stateController = StreamController<EmePlayerState>.broadcast();

  Stream<Duration> get positionStream => _positionController.stream;
  Stream<Duration> get durationStream => _durationController.stream;
  Stream<EmePlayerState> get stateStream => _stateController.stream;

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration get position => _position;
  Duration get duration => _duration;

  /// The most recent native playback error (updated with the error events on
  /// [stateStream]).
  EmePlaybackException? lastError;

  StreamSubscription<dynamic>? _eventSub;

  NativeDrmPlayer() {
    _eventSub = _events.receiveBroadcastStream().listen(
      _onEvent,
      onError: (Object e) => debugPrint('[ndrm] 事件流异常: $e'),
    );
  }

  /// Plays a track: the local loopback HLS playlist + the license/provision
  /// proxy addresses (on track changes the native side reuses the instance
  /// and calls setMediaItem again).
  ///
  /// When [offlineKeySetIdBase64] is provided, Media3's
  /// DefaultDrmSessionManager runs in MODE_PLAYBACK with that saved keySetId
  /// instead of requesting an online streaming license.
  Future<void> play({
    required String hlsUrl,
    required String licenseUrl,
    required String provisionUrl,
    bool autoplay = true,
    Duration initialPosition = Duration.zero,
    String? offlineKeySetIdBase64,
  }) async {
    lastError = null;
    debugPrint('[ndrm] play: $hlsUrl');
    try {
      await _safe('play', {
        'hlsUrl': hlsUrl,
        'licenseUrl': licenseUrl,
        'provisionUrl': provisionUrl,
        'autoplay': autoplay,
        'positionMs': initialPosition.inMilliseconds,
        if (offlineKeySetIdBase64 != null && offlineKeySetIdBase64.isNotEmpty)
          'offlineKeySetIdBase64': offlineKeySetIdBase64,
      });
    } on PlatformException catch (e) {
      if (e.code != widevineMissingCode) rethrow;
      // The device has no Widevine CDM (some car head units): decryption is
      // impossible, retrying won't help (issue #133).
      throw lastError = EmePlaybackException(
        '${e.code}: ${e.message}',
        isWidevineMissing: true,
        cause: e,
      );
    }
  }

  /// Phase 0 diagnostic probe: requests a Widevine KEY_TYPE_OFFLINE license
  /// via Media3's OfflineLicenseHelper and returns sanitized diagnostics plus
  /// the opaque keySetId (base64) for local persistence only.
  Future<NativeOfflineLicenseResult> acquireOfflineLicense({
    required String psshBase64,
    String? encryptionMethod,
    required String licenseUrl,
    required String provisionUrl,
  }) async {
    final raw = await _method.invokeMapMethod<String, dynamic>(
      'acquireOfflineLicense',
      {
        'psshBase64': psshBase64,
        if (encryptionMethod != null && encryptionMethod.isNotEmpty)
          'encryptionMethod': encryptionMethod,
        'licenseUrl': licenseUrl,
        'provisionUrl': provisionUrl,
      },
    );
    return NativeOfflineLicenseResult.fromMap(raw ?? const {});
  }

  /// Phase 0 diagnostic probe: queries remaining license & playback duration
  /// of a saved offline keySetId without using the network.
  Future<NativeOfflineLicenseQueryResult> queryOfflineLicense(
    String keySetIdBase64,
  ) async {
    final raw = await _method.invokeMapMethod<String, dynamic>(
      'queryOfflineLicense',
      {'keySetIdBase64': keySetIdBase64},
    );
    return NativeOfflineLicenseQueryResult.fromMap(raw ?? const {});
  }

  /// Phase 0 diagnostic probe: releases a saved offline keySetId in MediaDrm.
  Future<NativeOfflineLicenseReleaseResult> releaseOfflineLicense({
    required String keySetIdBase64,
    String? licenseUrl,
    String? provisionUrl,
  }) async {
    final raw = await _method.invokeMapMethod<String, dynamic>(
      'releaseOfflineLicense',
      {
        'keySetIdBase64': keySetIdBase64,
        if (licenseUrl != null) 'licenseUrl': licenseUrl,
        if (provisionUrl != null) 'provisionUrl': provisionUrl,
      },
    );
    return NativeOfflineLicenseReleaseResult.fromMap(raw ?? const {});
  }

  /// Error code of a native play call refused because the device has no
  /// Widevine CDM (matches NativeDrmPlugin.WIDEVINE_MISSING).
  static const String widevineMissingCode = 'ndrm_widevine_missing';

  Future<void> pause() => _safe('pause');
  Future<void> resume() => _safe('resume');
  Future<void> seek(Duration pos) =>
      _safe('seek', {'positionMs': pos.inMilliseconds});
  Future<void> setVolume(double v) =>
      _safe('setVolume', {'volume': v.clamp(0.0, 1.0)});
  Future<void> stop() => _safe('stop');

  Future<void> _safe(String method, [Map<String, dynamic>? args]) async {
    try {
      await _method.invokeMethod<void>(method, args);
    } catch (e) {
      debugPrint('[ndrm] $method 调用失败: $e');
      rethrow;
    }
  }

  void _onEvent(dynamic raw) {
    if (raw is! Map) return;
    switch (raw['type']) {
      case 'position':
        _position = Duration(
          milliseconds: (raw['position'] as num?)?.toInt() ?? 0,
        );
        final dur = (raw['duration'] as num?)?.toInt() ?? 0;
        if (dur > 0) {
          final d = Duration(milliseconds: dur);
          if (d != _duration) {
            _duration = d;
            _durationController.add(d);
          }
        }
        _positionController.add(_position);
      case 'state':
        // System audio focus or unplugging headphones can also trigger a
        // pause, so we can't rely only on Dart's pause command.
        switch (raw['state']) {
          case 'buffering':
            _stateController.add(EmePlayerState.buffering);
          case 'ready':
            if (raw['playing'] == true) {
              _stateController.add(EmePlayerState.playing);
            } else if (raw['suppressed'] == true) {
              // A transient audio focus loss holds playback back while it is
              // still meant to play: report it as buffering so the session
              // stays active and the Android media service keeps the
              // foreground (it could not enter it again from the
              // background once focus returns).
              _stateController.add(EmePlayerState.buffering);
            } else {
              _stateController.add(EmePlayerState.paused);
            }
          case 'ended':
            _stateController.add(EmePlayerState.ended);
        }
      case 'log':
        // Native DRM / decoder / audio output diagnostics (no keys or
        // tokens), kept in the shared diagnostic log.
        final message = raw['message'];
        if (message is String && message.isNotEmpty) {
          debugPrint('[ndrm] $message');
        }
      case 'error':
        final msg = '${raw['code']}: ${raw['message']}';
        debugPrint('[ndrm] 播放错误: $msg');
        // Native errors also cover media and provisioning. Authentication is
        // classified by the Dart relay, not by digits in this generic message.
        lastError = EmePlaybackException(
          msg,
          // No audio track could be selected because the DRM scheme isn't
          // supported: same as a missing CDM for the user.
          isWidevineMissing: raw['widevineMissing'] == true,
        );
        _stateController.add(EmePlayerState.error);
    }
  }

  Future<void> dispose() async {
    await _eventSub?.cancel();
    await _safe('dispose');
  }
}

/// Sanitized result of [NativeDrmPlayer.acquireOfflineLicense].
/// [toString] never prints [keySetIdBase64].
class NativeOfflineLicenseResult {
  final bool ok;
  final int? relayHttpStatus;
  final String? keySetIdBase64;
  final int keySetIdLength;
  final int? licenseDurationSec;
  final int? playbackDurationSec;
  final String? queryError;
  final String? errorType;
  final String? errorMessage;

  const NativeOfflineLicenseResult({
    required this.ok,
    this.relayHttpStatus,
    this.keySetIdBase64,
    this.keySetIdLength = 0,
    this.licenseDurationSec,
    this.playbackDurationSec,
    this.queryError,
    this.errorType,
    this.errorMessage,
  });

  factory NativeOfflineLicenseResult.fromMap(Map<String, dynamic> map) =>
      NativeOfflineLicenseResult(
        ok: map['ok'] == true,
        relayHttpStatus: (map['relayHttpStatus'] as num?)?.toInt(),
        keySetIdBase64: map['keySetIdBase64'] as String?,
        keySetIdLength: (map['keySetIdLength'] as num?)?.toInt() ?? 0,
        licenseDurationSec: (map['licenseDurationSec'] as num?)?.toInt(),
        playbackDurationSec: (map['playbackDurationSec'] as num?)?.toInt(),
        queryError: map['queryError'] as String?,
        errorType: map['errorType'] as String?,
        errorMessage: map['errorMessage'] as String?,
      );

  @override
  String toString() =>
      'NativeOfflineLicenseResult(ok=$ok, relayHttp=$relayHttpStatus, '
      'keySetIdLen=$keySetIdLength, licenseDurationSec=$licenseDurationSec, '
      'playbackDurationSec=$playbackDurationSec, errorType=$errorType)';
}

/// Sanitized result of [NativeDrmPlayer.queryOfflineLicense].
class NativeOfflineLicenseQueryResult {
  final bool ok;
  final int keySetIdLength;
  final int? licenseDurationSec;
  final int? playbackDurationSec;
  final String? errorType;
  final String? errorMessage;

  const NativeOfflineLicenseQueryResult({
    required this.ok,
    this.keySetIdLength = 0,
    this.licenseDurationSec,
    this.playbackDurationSec,
    this.errorType,
    this.errorMessage,
  });

  factory NativeOfflineLicenseQueryResult.fromMap(Map<String, dynamic> map) =>
      NativeOfflineLicenseQueryResult(
        ok: map['ok'] == true,
        keySetIdLength: (map['keySetIdLength'] as num?)?.toInt() ?? 0,
        licenseDurationSec: (map['licenseDurationSec'] as num?)?.toInt(),
        playbackDurationSec: (map['playbackDurationSec'] as num?)?.toInt(),
        errorType: map['errorType'] as String?,
        errorMessage: map['errorMessage'] as String?,
      );

  @override
  String toString() =>
      'NativeOfflineLicenseQueryResult(ok=$ok, keySetIdLen=$keySetIdLength, '
      'licenseDurationSec=$licenseDurationSec, '
      'playbackDurationSec=$playbackDurationSec, errorType=$errorType)';
}

/// Sanitized result of [NativeDrmPlayer.releaseOfflineLicense].
class NativeOfflineLicenseReleaseResult {
  final bool ok;
  final int keySetIdLength;
  final String? errorType;
  final String? errorMessage;

  const NativeOfflineLicenseReleaseResult({
    required this.ok,
    this.keySetIdLength = 0,
    this.errorType,
    this.errorMessage,
  });

  factory NativeOfflineLicenseReleaseResult.fromMap(Map<String, dynamic> map) =>
      NativeOfflineLicenseReleaseResult(
        ok: map['ok'] == true,
        keySetIdLength: (map['keySetIdLength'] as num?)?.toInt() ?? 0,
        errorType: map['errorType'] as String?,
        errorMessage: map['errorMessage'] as String?,
      );
}
