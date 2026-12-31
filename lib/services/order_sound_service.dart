import 'dart:async';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Reliable Audio & Vibration Service for Incoming Delivery Orders.
/// Verifies actual playback state so Android silent MediaPlayer errors always
/// fall back to BytesSource -> SystemSound.alert + Haptic vibration.
class OrderSoundService {
  static AudioPlayer? _player;
  static StreamSubscription<void>? _completeSub;
  static Timer? _vibrationTimer;
  static Timer? _systemSoundTimer;
  static Timer? _watchdogTimer;
  static bool _isPlaying = false;
  static bool get isPlaying => _isPlaying;
  static bool _isStarting = false;
  static bool _isMuted = false;
  static Uint8List? _cachedAudioBytes;

  static bool get isMuted => _isMuted;

  static AudioContext _buildAudioContext() {
    return AudioContext(
      android: const AudioContextAndroid(
        isSpeakerphoneOn: false,
        stayAwake: true,
        contentType: AndroidContentType.sonification,
        usageType: AndroidUsageType.alarm,
        audioFocus: AndroidAudioFocus.gainTransient,
      ),
      iOS: AudioContextIOS(
        category: AVAudioSessionCategory.playback,
        options: const {
          AVAudioSessionOptions.duckOthers,
          AVAudioSessionOptions.defaultToSpeaker,
        },
      ),
    );
  }

  /// Attach a single clean completion listener (never leaks duplicates)
  static void _attachCompleteListener(AudioPlayer player) {
    _completeSub?.cancel();
    _completeSub = player.onPlayerComplete.listen((_) async {
      if (_isPlaying && !_isMuted && !_isStarting) {
        try {
          await _playBytesOrAsset(player);
        } catch (_) {
          _isPlaying = false;
          await startLoopingAlert();
        }
      }
    });
  }

  static Future<bool> _playBytesOrAsset(AudioPlayer player) async {
    // Strategy A: BytesSource (preloaded raw MP3 bytes — most reliable on Android 10-15)
    try {
      _cachedAudioBytes ??= (await rootBundle.load('assets/sounds/order_ringtone.mp3')).buffer.asUint8List();
      await player.setReleaseMode(ReleaseMode.loop);
      await player.setVolume(1.0);
      await player.play(BytesSource(_cachedAudioBytes!));
      await Future.delayed(const Duration(milliseconds: 220));
      if (player.state == PlayerState.playing) return true;
    } catch (e) {
      debugPrint('BytesSource playback failed: $e');
    }

    // Strategy B: AssetSource fallback
    try {
      await player.setReleaseMode(ReleaseMode.loop);
      await player.setVolume(1.0);
      await player.play(AssetSource('sounds/order_ringtone.mp3'));
      await Future.delayed(const Duration(milliseconds: 220));
      if (player.state == PlayerState.playing) return true;
    } catch (e) {
      debugPrint('AssetSource playback failed: $e');
    }

    return false;
  }

  /// Ensure ringtone is actively playing (never interrupts if already playing when 2nd order arrives)
  static Future<void> ensureLoopingAlert() async {
    if (_isStarting || _isMuted) return;
    if (!_isPlaying || _player == null) {
      _isPlaying = false;
      await startLoopingAlert();
      return;
    }
    try {
      final st = _player!.state;
      if (st == PlayerState.stopped || st == PlayerState.completed || st == PlayerState.disposed) {
        _isPlaying = false;
        await startLoopingAlert();
      } else if (st == PlayerState.paused) {
        await _player!.setVolume(1.0);
        await _player!.resume();
      } else {
        await _player!.setVolume(1.0);
      }
    } catch (_) {
      _isPlaying = false;
      await startLoopingAlert();
    }
  }

  /// Start continuous looping loud ringtone, vibration pulse, and system audio fallback
  static Future<void> startLoopingAlert() async {
    if (_isPlaying || _isStarting) return;
    _isStarting = true;
    _isPlaying = true;
    _isMuted = false;

    try {
      bool audioStarted = false;
      try {
        await _completeSub?.cancel();
        _completeSub = null;
        if (_player != null) {
          try { await _player!.stop(); } catch (_) {}
          try { await _player!.dispose(); } catch (_) {}
          _player = null;
        }
        final player = AudioPlayer();
        _player = player;
        try {
          await player.setAudioContext(_buildAudioContext());
        } catch (e) {
          debugPrint('setAudioContext warning: $e');
        }
        _attachCompleteListener(player);
        audioStarted = await _playBytesOrAsset(player);
      } catch (e) {
        debugPrint('AudioPlayer setup error: $e');
      }

      // Continuous tactile haptic vibration pulse every 1.2s
      _vibrationTimer?.cancel();
      _vibrationTimer = Timer.periodic(const Duration(milliseconds: 1200), (_) {
        if (_isPlaying && !_isMuted) {
          HapticFeedback.heavyImpact();
        }
      });

      // Fallback system alert sound if MediaPlayer failed silently
      _systemSoundTimer?.cancel();
      if (!audioStarted) {
        _systemSoundTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) {
          if (_isPlaying && !_isMuted) {
            SystemSound.play(SystemSoundType.alert);
          }
        });
      }

      // Watchdog: if Android pauses/kills MediaPlayer, restart cleanly
      _watchdogTimer?.cancel();
      _watchdogTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) async {
        if (!_isPlaying || _isMuted || _isStarting) return;
        try {
          final st = _player?.state;
          if (_player == null || st == PlayerState.stopped || st == PlayerState.completed || st == PlayerState.disposed) {
            _isPlaying = false;
            await startLoopingAlert();
          } else if (st == PlayerState.paused) {
            await _player!.resume();
          }
        } catch (_) {
          _isPlaying = false;
          await startLoopingAlert();
        }
      });
    } finally {
      _isStarting = false;
    }
  }

  /// Stop ringtone and cancel all timers
  static Future<void> stopAlert() async {
    _isPlaying = false;
    _vibrationTimer?.cancel();
    _vibrationTimer = null;
    _systemSoundTimer?.cancel();
    _systemSoundTimer = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    try {
      await _completeSub?.cancel();
      _completeSub = null;
      await _player?.stop();
      await _player?.dispose();
      _player = null;
    } catch (e) {
      debugPrint('Order audio stop error: $e');
    }
  }

  /// 1-Tap Mute / Unmute
  static Future<bool> toggleMute() async {
    _isMuted = !_isMuted;
    try {
      await _player?.setVolume(_isMuted ? 0.0 : 1.0);
    } catch (_) {}
    return _isMuted;
  }

  /// Test ringtone for 6 seconds to verify speaker volume
  static Future<void> testRingtone(BuildContext context) async {
    await startLoopingAlert();

    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: const Row(
            children: [
              Icon(Icons.volume_up_rounded, color: Colors.white, size: 22),
              SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Testing Incoming Order Ringtone!', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 13)),
                    Text('Playing loud alarm alert. Volume is max.', style: TextStyle(fontSize: 11)),
                  ],
                ),
              ),
            ],
          ),
          backgroundColor: const Color(0xFFEA580C),
          duration: const Duration(seconds: 6),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          action: SnackBarAction(
            label: 'STOP',
            textColor: Colors.white,
            onPressed: () => stopAlert(),
          ),
        ),
      );
    }

    Future.delayed(const Duration(seconds: 6), () {
      stopAlert();
    });
  }
}
