import 'dart:convert';
import 'dart:io';

import 'package:flutify_app/models/artist.dart';
import 'package:flutify_app/models/track.dart';
import 'package:flutify_app/services/audio/audio_engine.dart';
import 'package:flutify_app/services/eme/eme_player.dart';
import 'package:flutify_app/services/eme/license_client.dart';
import 'package:flutify_app/services/eme/native_drm_player.dart';
import 'package:flutify_app/services/eme/offline_license_probe.dart';
import 'package:flutify_app/services/protocol/track_audio_loader.dart';
import 'package:flutify_app/services/protocol/track_metadata.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _FakeEmePlayer implements EmePlayer {
  Future<Uint8List> Function(Uint8List request)? lastLicensePoster;
  Future<Uint8List> Function()? lastCertFetcher;
  File? lastM4a;
  String? lastM3u8;

  @override
  EmePlaybackException? lastError;

  @override
  Future<({String hlsUrl, String licenseUrl, String provisionUrl})>
  serveHlsForNative({
    required File m4a,
    required String m3u8,
    required Future<Uint8List> Function(Uint8List request) licensePoster,
    required Future<Uint8List> Function() certFetcher,
  }) async {
    lastM4a = m4a;
    lastM3u8 = m3u8;
    lastLicensePoster = licensePoster;
    lastCertFetcher = certFetcher;
    return (
      hlsUrl: 'http://127.0.0.1:43210/audio.m3u8',
      licenseUrl: 'http://127.0.0.1:43210/license',
      provisionUrl: 'http://127.0.0.1:43210/provision',
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methods = MethodChannel('flutify/native_drm');
  const events = MethodChannel('flutify/native_drm/events');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  const sampleTrack = SpotifyTrack(
    id: '4uLU6hMCjMI75M1A2tKUQC',
    name: 'Probe Song',
    uri: 'spotify:track:4uLU6hMCjMI75M1A2tKUQC',
    artists: [SpotifyArtist(id: 'a1', name: 'Test Artist')],
    durationMs: 210000,
  );
  const sampleFileId = '1111111111111111111111111111111111111111';
  final samplePssh = base64Encode(const [0, 0, 0, 20, 0x70, 0x73, 0x73, 0x68]);
  final sampleM3u8 = [
    '#EXTM3U',
    '#EXT-X-VERSION:7',
    '#EXT-X-KEY:METHOD=NONE',
    '#EXTINF:9.5,',
    'https://cdn.example/clear.m4a',
    '#EXT-X-KEY:METHOD=SAMPLE-AES-CTR,URI="data:text/plain;base64,$samplePssh",KEYFORMAT="com.widevine"',
    '#EXTINF:10.0,',
    'https://cdn.example/enc.m4a',
    '#EXT-X-ENDLIST',
  ].join('\n');

  late Directory tempRoot;
  late Directory probeDir;
  late File sourceM4a;
  late _FakeEmePlayer fakeServer;
  late NativeDrmPlayer nativePlayer;
  late List<MethodCall> methodCalls;
  late List<String> logs;
  late void Function(String?, {int? wrapWidth}) originalDebugPrint;
  var stopCount = 0;

  Future<LoadedAudio> fakeLoader(String trackId) async => LoadedAudio(
    file: sourceM4a,
    source: TrackAudioFile(
      fileId: Uint8List(20),
      format: AudioFileFormat.aac48,
    ),
    durationMs: sampleTrack.durationMs,
    trackId: trackId,
    emeContent: EmeTrackContent(
      m4aPath: sourceM4a.path,
      m3u8: sampleM3u8,
      fileIdHex: sampleFileId,
    ),
  );

  setUp(() async {
    tempRoot = await Directory.systemTemp.createTemp('flutify-offline-probe-');
    probeDir = Directory(p.join(tempRoot.path, 'offline_probe'));
    sourceM4a = File(p.join(tempRoot.path, '$sampleFileId.m4a'));
    await sourceM4a.writeAsBytes(const [1, 2, 3, 4, 5, 6, 7, 8]);
    fakeServer = _FakeEmePlayer();
    methodCalls = [];
    logs = [];
    stopCount = 0;
    originalDebugPrint = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) logs.add(message);
    };
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (_) async => null);
    nativePlayer = NativeDrmPlayer();
  });

  tearDown(() async {
    debugPrint = originalDebugPrint;
    await nativePlayer.dispose();
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockMethodCallHandler(events, null);
    if (await tempRoot.exists()) {
      await tempRoot.delete(recursive: true);
    }
  });

  group('extractWidevinePssh', () {
    test('skips clear lead-in METHOD=NONE and extracts Widevine data URI', () {
      final info = OfflineLicenseProbe.extractWidevinePssh(sampleM3u8);
      expect(info, isNotNull);
      expect(info!.psshBase64, samplePssh);
      expect(info.encryptionMethod, 'SAMPLE-AES-CTR');
    });

    test('returns null when only FairPlay skd:// or no key exists', () {
      const fairPlayM3u8 =
          '#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://abc"\n#EXT-X-ENDLIST';
      expect(OfflineLicenseProbe.extractWidevinePssh(fairPlayM3u8), isNull);
    });
  });

  test(
    'Outcome 1: HTTP 403 refusal is classified as httpRejected with no secret leaks',
    () async {
      messenger.setMockMethodCallHandler(methods, (call) async {
        methodCalls.add(call);
        if (call.method == 'acquireOfflineLicense') {
          try {
            await fakeServer.lastLicensePoster!(Uint8List.fromList([9, 9]));
          } catch (_) {}
          return {
            'ok': false,
            'relayHttpStatus': 500,
            'keySetIdLength': 0,
            'errorType': 'RelayHttpException',
            'errorMessage': 'DrmSessionException(code=6004) <- RelayHttp(status=500)',
          };
        }
        return null;
      });

      final probe = OfflineLicenseProbe(
        loadEmeTrack: fakeLoader,
        emePlayer: fakeServer,
        nativeDrmPlayer: nativePlayer,
        licensePoster: (_) async =>
            throw LicenseHttpException(403, isCertificate: false),
        certFetcher: () async => Uint8List(0),
        stopMainPlayback: () async => stopCount++,
        probeDirectory: probeDir,
      );

      final result = await probe.acquireForTrack(sampleTrack);
      expect(result.outcome, OfflineProbeOutcome.httpRejected);
      expect(result.httpStatus, 403);
      expect(result.keySetIdLength, 0);
      expect(result.hasPersistentKeySet, isFalse);
      expect(stopCount, 1);
      expect(logs.any((l) => l.contains('outcome=httpRejected')), isTrue);
      expect(logs.any((l) => l.contains('httpStatus=403')), isTrue);
    },
  );

  test(
    'Outcome 2: HTTP 200 without persistent keySetId is classified as nonPersistent',
    () async {
      messenger.setMockMethodCallHandler(methods, (call) async {
        methodCalls.add(call);
        if (call.method == 'acquireOfflineLicense') {
          await fakeServer.lastLicensePoster!(Uint8List.fromList([1, 2]));
          return {
            'ok': false,
            'relayHttpStatus': 200,
            'keySetIdLength': 0,
            'errorType': 'NonPersistentLicense',
            'errorMessage': 'No persistent keySetId returned by MediaDrm',
          };
        }
        return null;
      });

      final probe = OfflineLicenseProbe(
        loadEmeTrack: fakeLoader,
        emePlayer: fakeServer,
        nativeDrmPlayer: nativePlayer,
        licensePoster: (_) async => Uint8List.fromList([0xAA, 0xBB]),
        certFetcher: () async => Uint8List(0),
        stopMainPlayback: () async {},
        probeDirectory: probeDir,
      );

      final result = await probe.acquireForTrack(sampleTrack);
      expect(result.outcome, OfflineProbeOutcome.nonPersistent);
      expect(result.httpStatus, 200);
      expect(result.keySetIdLength, 0);
      expect(result.hasPersistentKeySet, isFalse);
    },
  );

  test(
    'Outcome 3: persistent keySetId survives reload, queries offline, plays with keySetId and never logs secrets',
    () async {
      const secretKeySetIdB64 = 'U0VDUkVUX0tFWV9TRVRfSURfQllURVM=';
      const secretKeySetLen = 23;
      const secretLicenseBody = 'SENSITIVE_LICENSE_PAYLOAD_DO_NOT_LOG';

      messenger.setMockMethodCallHandler(methods, (call) async {
        methodCalls.add(call);
        switch (call.method) {
          case 'acquireOfflineLicense':
            await fakeServer.lastLicensePoster!(Uint8List.fromList([1, 2, 3]));
            return {
              'ok': true,
              'relayHttpStatus': 200,
              'keySetIdBase64': secretKeySetIdB64,
              'keySetIdLength': secretKeySetLen,
              'licenseDurationSec': 86400,
              'playbackDurationSec': 43200,
            };
          case 'queryOfflineLicense':
            expect(call.arguments['keySetIdBase64'], secretKeySetIdB64);
            return {
              'ok': true,
              'keySetIdLength': secretKeySetLen,
              'licenseDurationSec': 72000,
              'playbackDurationSec': 36000,
            };
          case 'releaseOfflineLicense':
            return {'ok': true, 'keySetIdLength': secretKeySetLen};
        }
        return null;
      });

      final onlineProbe = OfflineLicenseProbe(
        loadEmeTrack: fakeLoader,
        emePlayer: fakeServer,
        nativeDrmPlayer: nativePlayer,
        licensePoster: (_) async =>
            Uint8List.fromList(utf8.encode(secretLicenseBody)),
        certFetcher: () async => Uint8List(0),
        stopMainPlayback: () async => stopCount++,
        probeDirectory: probeDir,
      );

      final acquired = await onlineProbe.acquireForTrack(sampleTrack);
      expect(acquired.outcome, OfflineProbeOutcome.persistentLicense);
      expect(acquired.httpStatus, 200);
      expect(acquired.keySetIdLength, secretKeySetLen);
      expect(acquired.licenseDurationSec, 86400);
      expect(acquired.playbackDurationSec, 43200);
      expect(acquired.hasPersistentKeySet, isTrue);

      // Simulate Force Stop + relaunch in Airplane Mode with a fresh instance
      // whose network callbacks must never be invoked.
      final offlineProbe = OfflineLicenseProbe(
        loadEmeTrack: (_) async => throw StateError('offline: must not load'),
        emePlayer: fakeServer,
        nativeDrmPlayer: nativePlayer,
        licensePoster: (_) async =>
            throw StateError('offline: must not call licensePoster'),
        certFetcher: () async =>
            throw StateError('offline: must not call certFetcher'),
        stopMainPlayback: () async => stopCount++,
        probeDirectory: probeDir,
      );

      final reloaded = await offlineProbe.loadSavedState();
      expect(reloaded, isNotNull);
      expect(reloaded!.trackId, sampleTrack.id);
      expect(reloaded.keySetIdLength, secretKeySetLen);
      expect(await offlineProbe.hasSavedMediaFiles(), isTrue);

      final queried = await offlineProbe.querySavedLicense();
      expect(queried.licenseDurationSec, 72000);
      expect(queried.playbackDurationSec, 36000);

      await offlineProbe.playSavedOffline(
        initialPosition: const Duration(seconds: 5),
      );
      final playCall = methodCalls.singleWhere((c) => c.method == 'play');
      expect(playCall.arguments['offlineKeySetIdBase64'], secretKeySetIdB64);
      expect(playCall.arguments['positionMs'], 5000);
      expect(offlineProbe.unexpectedNetworkLicenseAttempt, isFalse);

      // Verify offline playback blocks any accidental /license relay attempt.
      await expectLater(
        fakeServer.lastLicensePoster!(Uint8List(4)),
        throwsStateError,
      );
      expect(offlineProbe.unexpectedNetworkLicenseAttempt, isTrue);

      await offlineProbe.seekPlayback(const Duration(seconds: 35));
      final seekCall = methodCalls.singleWhere((c) => c.method == 'seek');
      expect(seekCall.arguments['positionMs'], 35000);

      await offlineProbe.releaseAndClear();
      expect(await probeDir.exists(), isFalse);

      // Privacy / sanitization check: neither keySetIdBase64 nor license body
      // may ever appear in logs or string representations.
      final allText = [...logs, acquired.toString(), queried.toString()].join(
        '\n',
      );
      expect(allText, isNot(contains(secretKeySetIdB64)));
      expect(allText, isNot(contains(secretLicenseBody)));
      expect(allText, contains('keySetIdLen=$secretKeySetLen'));
      expect(allText, contains('licenseDurationSec=86400'));
      expect(allText, contains('playbackDurationSec=43200'));
    },
  );
}
