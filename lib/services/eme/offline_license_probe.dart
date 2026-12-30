import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../../models/track.dart';
import '../protocol/track_audio_loader.dart';
import 'eme_player.dart';
import 'license_client.dart';
import 'native_drm_player.dart';

/// Parsed Widevine PSSH initialization data from an HLS `#EXT-X-KEY` tag.
@immutable
class WidevinePsshInfo {
  final String psshBase64;
  final String encryptionMethod;

  const WidevinePsshInfo({
    required this.psshBase64,
    required this.encryptionMethod,
  });
}

/// Three mutually exclusive verdicts for the Phase 0 Widevine offline probe,
/// plus [error] for transport / local / rate-limit failures before a verdict.
enum OfflineProbeOutcome {
  /// Spotify rejected the `KEY_TYPE_OFFLINE` request with HTTP 400 or 403.
  httpRejected,

  /// Spotify answered HTTP 200, but MediaDrm did not persist a usable keySetId
  /// (non-persistent streaming-only license).
  nonPersistent,

  /// Spotify answered HTTP 200 and MediaDrm persisted a non-empty keySetId
  /// with positive remaining duration (ready for Airplane Mode + Force Stop
  /// playback verification).
  persistentLicense,

  /// Transport, throttling (HTTP 429), missing Widevine CDM, or local setup
  /// error before a clean server policy verdict could be established.
  error,
}

/// Persisted state for the single temporary Phase 0 probe slot.
///
/// Stored privately inside `<appSupportDir>/offline_probe/probe_state.json`.
/// [toString] and log formatters never include [keySetIdBase64].
@immutable
class OfflineProbeState {
  final String trackId;
  final String title;
  final String artist;
  final int durationMs;
  final String fileIdHex;
  final String encryptionMethod;
  final OfflineProbeOutcome outcome;
  final int? httpStatus;
  final String? keySetIdBase64;
  final int keySetIdLength;
  final int? licenseDurationSec;
  final int? playbackDurationSec;
  final int acquiredAtMs;
  final int? lastCheckedAtMs;
  final String? errorType;
  final String? errorMessage;

  const OfflineProbeState({
    required this.trackId,
    required this.title,
    required this.artist,
    required this.durationMs,
    required this.fileIdHex,
    required this.encryptionMethod,
    required this.outcome,
    this.httpStatus,
    this.keySetIdBase64,
    this.keySetIdLength = 0,
    this.licenseDurationSec,
    this.playbackDurationSec,
    required this.acquiredAtMs,
    this.lastCheckedAtMs,
    this.errorType,
    this.errorMessage,
  });

  bool get hasPersistentKeySet =>
      keySetIdBase64 != null &&
      keySetIdBase64!.isNotEmpty &&
      keySetIdLength > 0;

  OfflineProbeState copyWith({
    OfflineProbeOutcome? outcome,
    int? licenseDurationSec,
    int? playbackDurationSec,
    int? lastCheckedAtMs,
    String? errorType,
    String? errorMessage,
    bool clearError = false,
  }) => OfflineProbeState(
    trackId: trackId,
    title: title,
    artist: artist,
    durationMs: durationMs,
    fileIdHex: fileIdHex,
    encryptionMethod: encryptionMethod,
    outcome: outcome ?? this.outcome,
    httpStatus: httpStatus,
    keySetIdBase64: keySetIdBase64,
    keySetIdLength: keySetIdLength,
    licenseDurationSec: licenseDurationSec ?? this.licenseDurationSec,
    playbackDurationSec: playbackDurationSec ?? this.playbackDurationSec,
    acquiredAtMs: acquiredAtMs,
    lastCheckedAtMs: lastCheckedAtMs ?? this.lastCheckedAtMs,
    errorType: clearError ? null : (errorType ?? this.errorType),
    errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
  );

  Map<String, Object?> toJson() => {
    'trackId': trackId,
    'title': title,
    'artist': artist,
    'durationMs': durationMs,
    'fileIdHex': fileIdHex,
    'encryptionMethod': encryptionMethod,
    'outcome': outcome.name,
    'httpStatus': httpStatus,
    'keySetIdBase64': keySetIdBase64,
    'keySetIdLength': keySetIdLength,
    'licenseDurationSec': licenseDurationSec,
    'playbackDurationSec': playbackDurationSec,
    'acquiredAtMs': acquiredAtMs,
    'lastCheckedAtMs': lastCheckedAtMs,
    'errorType': errorType,
    'errorMessage': errorMessage,
  };

  static OfflineProbeState? fromJson(Map<String, dynamic> map) {
    final trackId = map['trackId'];
    final fileIdHex = map['fileIdHex'];
    if (trackId is! String ||
        trackId.isEmpty ||
        fileIdHex is! String ||
        fileIdHex.isEmpty) {
      return null;
    }
    final outcomeName = map['outcome'] as String?;
    final outcome = OfflineProbeOutcome.values.firstWhere(
      (v) => v.name == outcomeName,
      orElse: () => OfflineProbeOutcome.error,
    );
    return OfflineProbeState(
      trackId: trackId,
      title: map['title'] as String? ?? '',
      artist: map['artist'] as String? ?? '',
      durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
      fileIdHex: fileIdHex,
      encryptionMethod: map['encryptionMethod'] as String? ?? 'SAMPLE-AES-CTR',
      outcome: outcome,
      httpStatus: (map['httpStatus'] as num?)?.toInt(),
      keySetIdBase64: map['keySetIdBase64'] as String?,
      keySetIdLength: (map['keySetIdLength'] as num?)?.toInt() ?? 0,
      licenseDurationSec: (map['licenseDurationSec'] as num?)?.toInt(),
      playbackDurationSec: (map['playbackDurationSec'] as num?)?.toInt(),
      acquiredAtMs: (map['acquiredAtMs'] as num?)?.toInt() ?? 0,
      lastCheckedAtMs: (map['lastCheckedAtMs'] as num?)?.toInt(),
      errorType: map['errorType'] as String?,
      errorMessage: map['errorMessage'] as String?,
    );
  }

  /// Sanitized single-line summary safe for diagnostic logs and UI.
  String toSanitizedLogLine(String stage) =>
      '[widevine-offline-probe] $stage: outcome=${outcome.name} '
      'ok=${outcome == OfflineProbeOutcome.persistentLicense} '
      'httpStatus=${httpStatus ?? -1} '
      'keySetIdLen=$keySetIdLength '
      'licenseDurationSec=${licenseDurationSec ?? -1} '
      'playbackDurationSec=${playbackDurationSec ?? -1}'
      '${errorType == null ? '' : ' drmError=$errorType'
                '${errorMessage == null || errorMessage!.isEmpty ? '' : ' ($errorMessage)'}'}';

  @override
  String toString() => toSanitizedLogLine('state');
}

/// Phase 0 diagnostic controller for testing whether Spotify's current
/// Widevine endpoint (`widevine-license/v1/audio/license`) issues a persistent
/// offline license (`KEY_TYPE_OFFLINE`) on Android.
///
/// Scope is intentionally limited to a single user-selected track stored in a
/// dedicated temporary directory (`<appSupportDir>/offline_probe/`). It does
/// not implement queues, playlists, an offline store, or Desktop API/PlayPlay.
class OfflineLicenseProbe {
  final Future<LoadedAudio> Function(String trackId) _loadEmeTrack;
  final EmePlayer _emePlayer;
  final NativeDrmPlayer _nativeDrmPlayer;
  final Future<Uint8List> Function(Uint8List request) _licensePoster;
  final Future<Uint8List> Function() _certFetcher;
  final Future<void> Function() _stopMainPlayback;
  final Directory _probeDirectory;

  bool _unexpectedNetworkLicenseAttempt = false;

  OfflineLicenseProbe({
    required Future<LoadedAudio> Function(String trackId) loadEmeTrack,
    required EmePlayer emePlayer,
    required NativeDrmPlayer nativeDrmPlayer,
    required Future<Uint8List> Function(Uint8List request) licensePoster,
    required Future<Uint8List> Function() certFetcher,
    required Future<void> Function() stopMainPlayback,
    required Directory probeDirectory,
  }) : _loadEmeTrack = loadEmeTrack,
       _emePlayer = emePlayer,
       _nativeDrmPlayer = nativeDrmPlayer,
       _licensePoster = licensePoster,
       _certFetcher = certFetcher,
       _stopMainPlayback = stopMainPlayback,
       _probeDirectory = probeDirectory;

  File get _stateFile => File(p.join(_probeDirectory.path, 'probe_state.json'));
  File get _m4aFile => File(p.join(_probeDirectory.path, 'probe.m4a'));
  File get _m3u8File => File(p.join(_probeDirectory.path, 'probe.m3u8'));

  Stream<Duration> get positionStream => _nativeDrmPlayer.positionStream;
  Stream<Duration> get durationStream => _nativeDrmPlayer.durationStream;
  Stream<EmePlayerState> get stateStream => _nativeDrmPlayer.stateStream;
  Duration get position => _nativeDrmPlayer.position;
  Duration get duration => _nativeDrmPlayer.duration;
  EmePlaybackException? get lastPlaybackError => _nativeDrmPlayer.lastError;

  /// True if ExoPlayer attempted to hit the local `/license` relay while
  /// playing back the saved offline probe track.
  bool get unexpectedNetworkLicenseAttempt => _unexpectedNetworkLicenseAttempt;

  /// Extracts Widevine PSSH base64 and encryption method from Spotify's HLS
  /// manifest. Skips clear lead-in `#EXT-X-KEY:METHOD=NONE` lines and FairPlay
  /// `skd://` entries.
  static WidevinePsshInfo? extractWidevinePssh(String m3u8) {
    final uriPattern = RegExp(r'URI="([^"]+)"');
    final methodPattern = RegExp(r'METHOD=([A-Z0-9-]+)');
    for (final rawLine in m3u8.split('\n')) {
      final line = rawLine.trim();
      if (!line.startsWith('#EXT-X-KEY:')) continue;
      final method = methodPattern.firstMatch(line)?.group(1) ?? '';
      if (method == 'NONE') continue;
      final uri = uriPattern.firstMatch(line)?.group(1);
      if (uri == null || !uri.startsWith('data:')) continue;
      final comma = uri.indexOf(',');
      if (comma < 0 || comma + 1 >= uri.length) continue;
      final psshBase64 = uri.substring(comma + 1).trim();
      if (psshBase64.isEmpty) continue;
      return WidevinePsshInfo(
        psshBase64: psshBase64,
        encryptionMethod: method.isEmpty ? 'SAMPLE-AES-CTR' : method,
      );
    }
    return null;
  }

  /// Classifies the acquisition outcome strictly from the upstream HTTP status
  /// and MediaDrm's returned keySetId / duration metadata.
  static OfflineProbeOutcome classifyAcquire({
    required int? httpStatus,
    required bool nativeOk,
    required int keySetIdLength,
    required int? licenseDurationSec,
    required String? errorType,
  }) {
    if (httpStatus == 400 || httpStatus == 403) {
      return OfflineProbeOutcome.httpRejected;
    }
    if (httpStatus == 200) {
      if (nativeOk &&
          keySetIdLength > 0 &&
          (licenseDurationSec == null || licenseDurationSec > 0)) {
        return OfflineProbeOutcome.persistentLicense;
      }
      if (keySetIdLength == 0 ||
          errorType == 'NonPersistentLicense' ||
          (licenseDurationSec != null && licenseDurationSec <= 0)) {
        return OfflineProbeOutcome.nonPersistent;
      }
    }
    return OfflineProbeOutcome.error;
  }

  /// Loads the persisted single-track probe record if present on disk.
  Future<OfflineProbeState?> loadSavedState() async {
    try {
      if (!await _stateFile.exists()) return null;
      final raw = jsonDecode(await _stateFile.readAsString());
      if (raw is! Map<String, dynamic>) return null;
      return OfflineProbeState.fromJson(raw);
    } catch (_) {
      return null;
    }
  }

  /// Whether the encrypted `.m4a` and `.m3u8` files for the saved probe exist.
  Future<bool> hasSavedMediaFiles() async =>
      await _m4aFile.exists() &&
      await _m3u8File.exists() &&
      (await _m4aFile.length()) > 0;

  /// Online step: downloads full encrypted `.m4a` + `.m3u8` for one selected
  /// track via the Widevine EME path, then requests a `KEY_TYPE_OFFLINE`
  /// license through Media3's `OfflineLicenseHelper`.
  Future<OfflineProbeState> acquireForTrack(SpotifyTrack track) async {
    await _stopMainPlayback();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    LoadedAudio loaded;
    try {
      loaded = await _loadEmeTrack(track.id);
    } catch (e) {
      final (errType, errMsg) = _sanitizeDartError(e);
      final failed = OfflineProbeState(
        trackId: track.id,
        title: track.name,
        artist: track.artistNames,
        durationMs: track.durationMs,
        fileIdHex: 'unavailable',
        encryptionMethod: 'unknown',
        outcome: OfflineProbeOutcome.error,
        acquiredAtMs: nowMs,
        errorType: errType,
        errorMessage: errMsg,
      );
      debugPrint(failed.toSanitizedLogLine('acquire'));
      return failed;
    }

    final eme = loaded.emeContent;
    if (eme == null) {
      final failed = OfflineProbeState(
        trackId: track.id,
        title: track.name,
        artist: track.artistNames,
        durationMs: loaded.durationMs ?? track.durationMs,
        fileIdHex: 'none',
        encryptionMethod: 'none',
        outcome: OfflineProbeOutcome.error,
        acquiredAtMs: nowMs,
        errorType: 'MissingEmeContent',
        errorMessage: 'Track did not load via Widevine EME path',
      );
      debugPrint(failed.toSanitizedLogLine('acquire'));
      return failed;
    }

    final pssh = extractWidevinePssh(eme.m3u8);
    if (pssh == null) {
      final failed = OfflineProbeState(
        trackId: track.id,
        title: track.name,
        artist: track.artistNames,
        durationMs: loaded.durationMs ?? track.durationMs,
        fileIdHex: eme.fileIdHex,
        encryptionMethod: 'unknown',
        outcome: OfflineProbeOutcome.error,
        acquiredAtMs: nowMs,
        errorType: 'MissingWidevinePssh',
        errorMessage: 'No Widevine EXT-X-KEY data URI found in HLS manifest',
      );
      debugPrint(failed.toSanitizedLogLine('acquire'));
      return failed;
    }

    await _probeDirectory.create(recursive: true);
    await _atomicCopy(File(eme.m4aPath), _m4aFile);
    await _atomicWriteString(_m3u8File, eme.m3u8);

    int? upstreamHttpStatus;
    Future<Uint8List> trackedLicensePoster(Uint8List request) async {
      try {
        final response = await _licensePoster(request);
        upstreamHttpStatus = 200;
        return response;
      } on LicenseHttpException catch (e) {
        upstreamHttpStatus = e.statusCode;
        rethrow;
      }
    }

    final urls = await _emePlayer.serveHlsForNative(
      m4a: _m4aFile,
      m3u8: eme.m3u8,
      licensePoster: trackedLicensePoster,
      certFetcher: _certFetcher,
    );

    NativeOfflineLicenseResult native;
    try {
      native = await _nativeDrmPlayer.acquireOfflineLicense(
        psshBase64: pssh.psshBase64,
        encryptionMethod: pssh.encryptionMethod,
        licenseUrl: urls.licenseUrl,
        provisionUrl: urls.provisionUrl,
      );
    } catch (e) {
      final (errType, errMsg) = _sanitizeDartError(e);
      native = NativeOfflineLicenseResult(
        ok: false,
        relayHttpStatus: upstreamHttpStatus,
        errorType: errType,
        errorMessage: errMsg,
      );
    }

    final effectiveHttpStatus = upstreamHttpStatus ?? native.relayHttpStatus;
    final outcome = classifyAcquire(
      httpStatus: effectiveHttpStatus,
      nativeOk: native.ok,
      keySetIdLength: native.keySetIdLength,
      licenseDurationSec: native.licenseDurationSec,
      errorType: native.errorType,
    );

    final state = OfflineProbeState(
      trackId: track.id,
      title: track.name,
      artist: track.artistNames,
      durationMs: loaded.durationMs ?? track.durationMs,
      fileIdHex: eme.fileIdHex,
      encryptionMethod: pssh.encryptionMethod,
      outcome: outcome,
      httpStatus: effectiveHttpStatus,
      keySetIdBase64: outcome == OfflineProbeOutcome.persistentLicense
          ? native.keySetIdBase64
          : null,
      keySetIdLength: native.keySetIdLength,
      licenseDurationSec: native.licenseDurationSec,
      playbackDurationSec: native.playbackDurationSec,
      acquiredAtMs: nowMs,
      lastCheckedAtMs: nowMs,
      errorType: outcome == OfflineProbeOutcome.persistentLicense
          ? null
          : (native.errorType ??
                (outcome == OfflineProbeOutcome.httpRejected
                    ? 'Http$effectiveHttpStatus'
                    : null)),
      errorMessage: outcome == OfflineProbeOutcome.persistentLicense
          ? native.queryError
          : native.errorMessage,
    );

    await _saveState(state);
    debugPrint(state.toSanitizedLogLine('acquire'));
    return state;
  }

  /// Offline-safe query of remaining `licenseDurationSec` and
  /// `playbackDurationSec` via Media3 `OfflineLicenseHelper`.
  Future<OfflineProbeState> querySavedLicense() async {
    final saved = await loadSavedState();
    if (saved == null || !saved.hasPersistentKeySet) {
      throw StateError('No saved offline keySetId to query');
    }
    final res = await _nativeDrmPlayer.queryOfflineLicense(
      saved.keySetIdBase64!,
    );
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final updated = res.ok
        ? saved.copyWith(
            licenseDurationSec: res.licenseDurationSec,
            playbackDurationSec: res.playbackDurationSec,
            lastCheckedAtMs: nowMs,
            clearError: true,
          )
        : saved.copyWith(
            lastCheckedAtMs: nowMs,
            errorType: res.errorType ?? 'QueryFailed',
            errorMessage: res.errorMessage,
          );
    await _saveState(updated);
    debugPrint(updated.toSanitizedLogLine('query'));
    return updated;
  }

  /// Offline playback of the single saved probe track using its persisted
  /// `keySetId`. Completely bypasses `PlaybackRegionGate`, `track-playback`,
  /// `WebTokenService`, and blocks any accidental network license relay.
  Future<void> playSavedOffline({
    Duration initialPosition = Duration.zero,
  }) async {
    final saved = await loadSavedState();
    if (saved == null || !saved.hasPersistentKeySet) {
      throw StateError('No saved offline keySetId available for playback');
    }
    if (!await hasSavedMediaFiles()) {
      throw StateError('Saved encrypted probe media files are missing');
    }
    await _stopMainPlayback();
    _unexpectedNetworkLicenseAttempt = false;
    final m3u8 = await _m3u8File.readAsString();
    final urls = await _emePlayer.serveHlsForNative(
      m4a: _m4aFile,
      m3u8: m3u8,
      licensePoster: (_) async {
        _unexpectedNetworkLicenseAttempt = true;
        debugPrint(
          '[widevine-offline-probe] playback: blocked unexpected network license request',
        );
        throw StateError('Offline probe blocks network license requests');
      },
      certFetcher: () async {
        _unexpectedNetworkLicenseAttempt = true;
        throw StateError('Offline probe blocks network certificate requests');
      },
    );
    debugPrint(
      '[widevine-offline-probe] playback start: keySetIdLen=${saved.keySetIdLength}',
    );
    await _nativeDrmPlayer.play(
      hlsUrl: urls.hlsUrl,
      licenseUrl: urls.licenseUrl,
      provisionUrl: urls.provisionUrl,
      autoplay: true,
      initialPosition: initialPosition,
      offlineKeySetIdBase64: saved.keySetIdBase64,
    );
  }

  Future<void> pausePlayback() => _nativeDrmPlayer.pause();
  Future<void> resumePlayback() => _nativeDrmPlayer.resume();
  Future<void> seekPlayback(Duration position) =>
      _nativeDrmPlayer.seek(position);
  Future<void> stopPlayback() => _nativeDrmPlayer.stop();

  /// Releases the saved offline license (best-effort if offline) and deletes
  /// the temporary `<appSupportDir>/offline_probe/` directory.
  Future<void> releaseAndClear() async {
    await _nativeDrmPlayer.stop();
    final saved = await loadSavedState();
    if (saved != null && saved.hasPersistentKeySet) {
      try {
        String? licenseUrl;
        String? provisionUrl;
        if (await hasSavedMediaFiles()) {
          final urls = await _emePlayer.serveHlsForNative(
            m4a: _m4aFile,
            m3u8: await _m3u8File.readAsString(),
            licensePoster: _licensePoster,
            certFetcher: _certFetcher,
          );
          licenseUrl = urls.licenseUrl;
          provisionUrl = urls.provisionUrl;
        }
        final res = await _nativeDrmPlayer.releaseOfflineLicense(
          keySetIdBase64: saved.keySetIdBase64!,
          licenseUrl: licenseUrl,
          provisionUrl: provisionUrl,
        );
        debugPrint(
          '[widevine-offline-probe] clear release: ok=${res.ok} '
          'keySetIdLen=${res.keySetIdLength}'
          '${res.errorType == null ? '' : ' drmError=${res.errorType}'}',
        );
      } catch (e) {
        final (errType, _) = _sanitizeDartError(e);
        debugPrint(
          '[widevine-offline-probe] clear release skipped: error=$errType',
        );
      }
    }
    try {
      if (await _probeDirectory.exists()) {
        await _probeDirectory.delete(recursive: true);
      }
    } catch (_) {}
  }

  Future<void> _saveState(OfflineProbeState state) async {
    await _probeDirectory.create(recursive: true);
    await _atomicWriteString(_stateFile, jsonEncode(state.toJson()));
  }

  static Future<void> _atomicWriteString(File target, String content) async {
    final tmp = File('${target.path}.tmp');
    await tmp.writeAsString(content, flush: true);
    if (target.existsSync()) await target.delete();
    await tmp.rename(target.path);
  }

  static Future<void> _atomicCopy(File source, File target) async {
    final tmp = File('${target.path}.tmp');
    await source.copy(tmp.path);
    if (target.existsSync()) await target.delete();
    await tmp.rename(target.path);
  }

  /// Extracts only safe error types / codes, never tokens, cookies, URLs, or
  /// response bodies.
  static (String type, String message) _sanitizeDartError(Object e) =>
      switch (e) {
        LicenseHttpException(:final statusCode) => (
          'LicenseHttpException',
          'HTTP $statusCode',
        ),
        TrackPlaybackException(:final kind) => (
          'TrackPlaybackException',
          kind.name,
        ),
        PlatformException(:final code) => ('PlatformException', code),
        TimeoutException() => ('TimeoutException', 'timeout'),
        SocketException() => ('SocketException', 'network_unreachable'),
        _ => (e.runtimeType.toString(), e.runtimeType.toString()),
      };
}
