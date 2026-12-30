import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../../models/track.dart';
import '../../../services/eme/eme_player.dart';
import '../../../services/eme/offline_license_probe.dart';
import '../app_button.dart';
import '../app_modal.dart';
import '../flutify_dialog.dart';
import '../flutify_progress.dart';

/// Temporary minimal diagnostic dialog for Phase 0 Widevine offline license
/// verification on Android.
///
/// Only shows sanitized diagnostics (HTTP status, keySetId length, license and
/// playback durations, MediaDrm error class/code) and minimal single-track
/// offline playback + seek controls.
class OfflineLicenseProbeDialog extends StatefulWidget {
  final OfflineLicenseProbe probe;
  final SpotifyTrack? track;

  const OfflineLicenseProbeDialog({super.key, required this.probe, this.track});

  static OfflineLicenseProbe? _maybeProbe(BuildContext context) {
    try {
      return context.read<OfflineLicenseProbe?>();
    } catch (_) {
      return null;
    }
  }

  /// Available only when [OfflineLicenseProbe] is wired (Android only) and
  /// [track] is a regular music track.
  static bool isAvailable(BuildContext context, SpotifyTrack track) {
    if (track.id.isEmpty ||
        track.uri.contains(':episode:') ||
        track.uri.contains('/episode/')) {
      return false;
    }
    return _maybeProbe(context) != null;
  }

  /// Available in Settings -> About whenever [OfflineLicenseProbe] is wired
  /// (Android only), even offline after Force Stop.
  static bool isSavedEntryAvailable(BuildContext context) =>
      _maybeProbe(context) != null;

  static Future<void> showForTrack(BuildContext context, SpotifyTrack track) {
    final probe = _maybeProbe(context);
    if (probe == null) return Future.value();
    return showAppDialog<void>(
      context: context,
      builder: (_) => OfflineLicenseProbeDialog(probe: probe, track: track),
    );
  }

  static Future<void> showSaved(BuildContext context) {
    final probe = _maybeProbe(context);
    if (probe == null) return Future.value();
    return showAppDialog<void>(
      context: context,
      builder: (_) => OfflineLicenseProbeDialog(probe: probe),
    );
  }

  @override
  State<OfflineLicenseProbeDialog> createState() =>
      _OfflineLicenseProbeDialogState();
}

class _OfflineLicenseProbeDialogState extends State<OfflineLicenseProbeDialog> {
  OfflineProbeState? _saved;
  bool _hasMedia = false;
  bool _busy = false;
  String? _statusMessage;

  EmePlayerState? _playState;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _probePlaybackActive = false;

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration>? _durSub;
  StreamSubscription<EmePlayerState>? _stateSub;

  @override
  void initState() {
    super.initState();
    _posSub = widget.probe.positionStream.listen((pos) {
      if (mounted && _probePlaybackActive) setState(() => _position = pos);
    });
    _durSub = widget.probe.durationStream.listen((dur) {
      if (mounted && _probePlaybackActive) setState(() => _duration = dur);
    });
    _stateSub = widget.probe.stateStream.listen((state) {
      if (!mounted || !_probePlaybackActive) return;
      setState(() {
        _playState = state;
        if (state == EmePlayerState.error) {
          final err = widget.probe.lastPlaybackError;
          _statusMessage =
              'Playback error: ${err?.runtimeType ?? 'EmePlaybackException'}'
              '${widget.probe.unexpectedNetworkLicenseAttempt ? ' (network license requested!)' : ''}';
        }
      });
    });
    unawaited(_reloadSaved());
  }

  @override
  void dispose() {
    _posSub?.cancel();
    _durSub?.cancel();
    _stateSub?.cancel();
    if (_probePlaybackActive) {
      unawaited(widget.probe.stopPlayback());
    }
    super.dispose();
  }

  Future<void> _reloadSaved() async {
    final saved = await widget.probe.loadSavedState();
    final hasMedia = await widget.probe.hasSavedMediaFiles();
    if (!mounted) return;
    setState(() {
      _saved = saved;
      _hasMedia = hasMedia;
      if (saved != null && saved.durationMs > 0 && _duration == Duration.zero) {
        _duration = Duration(milliseconds: saved.durationMs);
      }
    });
  }

  Future<void> _acquire() async {
    final track = widget.track;
    if (track == null || _busy) return;
    setState(() {
      _busy = true;
      _probePlaybackActive = false;
      _playState = null;
      _statusMessage = 'Loading encrypted audio & requesting KEY_TYPE_OFFLINE…';
    });
    try {
      final result = await widget.probe.acquireForTrack(track);
      final hasMedia = await widget.probe.hasSavedMediaFiles();
      if (!mounted) return;
      setState(() {
        _saved = result;
        _hasMedia = hasMedia;
        _duration = Duration(milliseconds: result.durationMs);
        _statusMessage = _outcomeSummary(result);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMessage = 'Acquire failed: ${e.runtimeType}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _query() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _statusMessage = 'Querying saved offline license…';
    });
    try {
      final updated = await widget.probe.querySavedLicense();
      if (!mounted) return;
      setState(() {
        _saved = updated;
        _statusMessage = updated.errorType == null
            ? 'License query OK (remaining: ${_fmtSec(updated.licenseDurationSec)} / playback: ${_fmtSec(updated.playbackDurationSec)})'
            : 'License query failed: ${updated.errorType}';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _statusMessage = 'Query failed: ${e.runtimeType}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _playOffline() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _probePlaybackActive = true;
      _position = Duration.zero;
      _playState = EmePlayerState.buffering;
      _statusMessage = 'Starting offline playback with saved keySetId…';
    });
    try {
      await widget.probe.playSavedOffline();
      if (!mounted) return;
      setState(() {
        _statusMessage = 'Offline playback started (restoring saved keySetId)';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _probePlaybackActive = false;
        _playState = EmePlayerState.error;
        _statusMessage = 'Offline play failed: ${e.runtimeType}';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _togglePause() async {
    if (_playState == EmePlayerState.playing) {
      await widget.probe.pausePlayback();
    } else {
      await widget.probe.resumePlayback();
    }
  }

  Future<void> _seekBy(Duration delta) async {
    final maxMs = _duration.inMilliseconds > 0
        ? _duration.inMilliseconds
        : (_saved?.durationMs ?? 0);
    final nextMs = (_position.inMilliseconds + delta.inMilliseconds).clamp(
      0,
      maxMs > 0 ? maxMs : 1 << 30,
    );
    final target = Duration(milliseconds: nextMs);
    setState(() => _position = target);
    await widget.probe.seekPlayback(target);
  }

  Future<void> _stopOffline() async {
    await widget.probe.stopPlayback();
    if (!mounted) return;
    setState(() {
      _probePlaybackActive = false;
      _playState = null;
      _position = Duration.zero;
      _statusMessage = 'Stopped';
    });
  }

  Future<void> _clear() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _probePlaybackActive = false;
      _playState = null;
      _statusMessage = 'Releasing & clearing probe…';
    });
    try {
      await widget.probe.releaseAndClear();
      if (!mounted) return;
      setState(() {
        _saved = null;
        _hasMedia = false;
        _position = Duration.zero;
        _statusMessage = 'Probe cleared';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  static String _outcomeSummary(OfflineProbeState s) => switch (s.outcome) {
    OfflineProbeOutcome.httpRejected =>
      'Outcome 1: Server rejected KEY_TYPE_OFFLINE (HTTP ${s.httpStatus})',
    OfflineProbeOutcome.nonPersistent =>
      'Outcome 2: HTTP 200 but no persistent keySetId (streaming-only)',
    OfflineProbeOutcome.persistentLicense =>
      'Outcome 3 (Acquire OK): Persistent keySetId stored. Ready for Airplane Mode + Force Stop test.',
    OfflineProbeOutcome.error =>
      'Error: ${s.errorType ?? 'unknown'} (HTTP ${s.httpStatus ?? '-'})',
  };

  static String _fmtSec(int? sec) => sec == null ? '-' : '${sec}s';

  static String _fmtDuration(Duration d) {
    final total = d.inSeconds;
    final m = total ~/ 60;
    final s = (total % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final saved = _saved;
    final canPlayOffline =
        !_busy && saved != null && saved.hasPersistentKeySet && _hasMedia;
    final canQuery = !_busy && saved != null && saved.hasPersistentKeySet;
    final totalMs = _duration.inMilliseconds > 0
        ? _duration.inMilliseconds
        : (saved?.durationMs ?? 0);

    return FlutifyDialog(
      icon: const Icon(Icons.science_outlined),
      title: 'Widevine Offline Probe (Phase 0)',
      content: Material(
        type: MaterialType.transparency,
        child: SizedBox(
          width: 380,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (widget.track != null) ...[
                  Text(
                    'Selected track: ${widget.track!.name} — ${widget.track!.artistNames}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                  AppButton.filled(
                    enabled: !_busy,
                    onPressed: _busy ? null : _acquire,
                    child: const Text('Acquire KEY_TYPE_OFFLINE (1 Track)'),
                  ),
                  const SizedBox(height: 12),
                ],
                if (_busy) ...[
                  const FlutifyLinearProgress(),
                  const SizedBox(height: 8),
                ],
                if (_statusMessage != null) ...[
                  Text(_statusMessage!, style: theme.textTheme.bodySmall),
                  const SizedBox(height: 8),
                ],
                if (saved != null) ...[
                  const Divider(height: 16),
                  Text(
                    'Saved probe: ${saved.title.isEmpty ? saved.trackId : saved.title}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelLarge,
                  ),
                  const SizedBox(height: 4),
                  SelectableText(
                    'outcome: ${saved.outcome.name}\n'
                    'httpStatus: ${saved.httpStatus ?? '-'}\n'
                    'keySetIdLength: ${saved.keySetIdLength}\n'
                    'licenseDurationSec: ${_fmtSec(saved.licenseDurationSec)}\n'
                    'playbackDurationSec: ${_fmtSec(saved.playbackDurationSec)}\n'
                    'mediaSaved: $_hasMedia\n'
                    'drmError: ${saved.errorType ?? '-'}'
                    '${saved.errorMessage == null || saved.errorMessage!.isEmpty ? '' : ' (${saved.errorMessage})'}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      fontFamily: 'monospace',
                    ),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      AppButton.filled(
                        enabled: canPlayOffline,
                        onPressed: canPlayOffline ? _playOffline : null,
                        child: const Text('Play Offline'),
                      ),
                      AppButton.text(
                        enabled: canQuery,
                        onPressed: canQuery ? _query : null,
                        child: const Text('Check License'),
                      ),
                      AppButton.text(
                        enabled: !_busy,
                        onPressed: _busy ? null : _clear,
                        child: const Text('Release & Clear'),
                      ),
                    ],
                  ),
                ] else if (widget.track == null) ...[
                  Text(
                    'No saved offline probe yet. Open any song menu (⋮) while online and choose "Widevine Offline Probe (Phase 0)".',
                    style: theme.textTheme.bodySmall,
                  ),
                ],
                if (_probePlaybackActive) ...[
                  const Divider(height: 20),
                  Text(
                    'Offline player: ${_playState?.name ?? 'idle'} '
                    '(${_fmtDuration(_position)} / ${_fmtDuration(Duration(milliseconds: totalMs))})'
                    '${widget.probe.unexpectedNetworkLicenseAttempt ? '\nWARNING: Network license was requested!' : ''}',
                    style: theme.textTheme.bodySmall,
                  ),
                  if (totalMs > 0)
                    Slider(
                      value: _position.inMilliseconds
                          .clamp(0, totalMs)
                          .toDouble(),
                      max: totalMs.toDouble(),
                      onChanged: (v) {
                        final target = Duration(milliseconds: v.round());
                        setState(() => _position = target);
                        unawaited(widget.probe.seekPlayback(target));
                      },
                    ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      AppButton.text(
                        onPressed: _togglePause,
                        child: Text(
                          _playState == EmePlayerState.playing
                              ? 'Pause'
                              : 'Resume',
                        ),
                      ),
                      AppButton.text(
                        onPressed: () => _seekBy(const Duration(seconds: -15)),
                        child: const Text('-15s'),
                      ),
                      AppButton.text(
                        onPressed: () => _seekBy(const Duration(seconds: 30)),
                        child: const Text('+30s'),
                      ),
                      AppButton.text(
                        onPressed: _stopOffline,
                        child: const Text('Stop'),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: [
        AppButton.text(
          enabled: !_busy,
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}
