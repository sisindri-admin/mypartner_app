import 'dart:async';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Professional Audio & Vibration Service for Incoming Orders
/// Features:
/// 1. Loud alarm audio routing via AudioContext (bypasses silent/media mute on Android)
/// 2. Direct rootBundle Uint8List streaming via BytesSource (failsafe across all Android versions)
/// 3. Looping alert ringtone + continuous haptic vibration
/// 4. Built-in SystemSound alert fallback
/// 5. 1-Tap speaker test for merchants
class OrderSoundService {
  static AudioPlayer? _player;
  static StreamSubscription<void>? _completeSub;
  static Timer? _vibrationTimer;
  static Timer? _systemSoundTimer;
  static Timer? _watchdogTimer;
  static bool _isPlaying = false;
  static bool _isStarting = false;
  static bool _isMuted = false;
  static Uint8List? _cachedAudioBytes;

  static bool get isPlaying => _isPlaying;
  static bool get isMuted => _isMuted;

  static AudioContext _buildAudioContext() {
    return AudioContext(
      android: AudioContextAndroid(
        isSpeakerphoneOn: false,
        stayAwake: true,
        contentType: AndroidContentType.sonification,
        usageType: AndroidUsageType.alarm,
        audioFocus: AndroidAudioFocus.gainTransientMayDuck,
      ),
      iOS: AudioContextIOS(
        category: AVAudioSessionCategory.playback,
        options: {
          AVAudioSessionOptions.duckOthers,
          AVAudioSessionOptions.defaultToSpeaker,
        },
      ),
    );
  }

  /// Configure Audio Context for loud alarm stream
  static Future<void> _configureAudioContext() async {
    try {
      await AudioPlayer.global.setAudioContext(_buildAudioContext());
    } catch (e) {
      debugPrint('Audio context config error: $e');
    }
  }

  /// Ensure ringtone is actively playing (never interrupts if already playing)
  static Future<void> ensureLoopingAlert() async {
    if (_isStarting || _isMuted) return;
    if (!_isPlaying || _player == null) {
      _isPlaying = false;
      await startLoopingAlert();
      return;
    }
    try {
      final st = _player!.state;
      // Only restart if actually stopped/completed/disposed (never interrupt playing/buffering when 2nd order arrives)
      if (st == PlayerState.stopped || st == PlayerState.completed || st == PlayerState.disposed) {
        _isPlaying = false;
        await startLoopingAlert();
      } else {
        await _player!.setVolume(1.0);
        _completeSub = _player!.onPlayerComplete.listen((_) async {
          if (_isPlaying && !_isMuted && !_isStarting) {
            try {
              await _player?.resume();
            } catch (_) {
              _isPlaying = false;
              await startLoopingAlert();
            }
          }
        });
        if (st == PlayerState.paused) {
          await _player!.resume();
        }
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
      await _configureAudioContext();

      bool audioStarted = false;
      try {
        await _completeSub?.cancel();
        _completeSub = null;
        if (_player != null) {
          try { await _player!.stop(); } catch (_) {}
          try { await _player!.dispose(); } catch (_) {}
          _player = null;
        }
        _player = AudioPlayer();
        await _player!.setAudioContext(_buildAudioContext());
        await _player!.setReleaseMode(ReleaseMode.loop);
        await _player!.setVolume(1.0);

        // Strategy A: AssetSource primary
        try {
          await _player!.play(AssetSource('sounds/order_ringtone.mp3'));
          audioStarted = true;
        } catch (e) {
          debugPrint('AssetSource playback failed: $e. Falling back to BytesSource.');
        }

        // Strategy B: Fallback to BytesSource via rootBundle
        if (!audioStarted) {
          try {
            _cachedAudioBytes ??= (await rootBundle.load('assets/sounds/order_ringtone.mp3')).buffer.asUint8List();
            await _player!.play(BytesSource(_cachedAudioBytes!));
            audioStarted = true;
          } catch (_) {}
        }
      } catch (e) {
        debugPrint('AudioPlayer setup error: $e');
      }

      // 3. Tactile Haptic Vibration Pulses every 1.2s
      _vibrationTimer?.cancel();
      _vibrationTimer = Timer.periodic(const Duration(milliseconds: 1200), (_) {
        HapticFeedback.heavyImpact();
      });

      // 3b. Watchdog: if Android stops MediaPlayer, cleanly recreate and restart
      _watchdogTimer?.cancel();
      _watchdogTimer = Timer.periodic(const Duration(seconds: 3), (_) async {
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

      // 4. Guaranteed Native System Sound Fallback if AudioPlayer failed
      if (!audioStarted) {
        _systemSoundTimer?.cancel();
        _systemSoundTimer = Timer.periodic(const Duration(milliseconds: 1500), (_) {
          SystemSound.play(SystemSoundType.alert);
        });
      }
    } finally {
      _isStarting = false;
    }
  }

  /// Stop ringtone and cancel all alerts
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

  /// Test ringtone for 6 seconds to let merchant verify speaker volume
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
                    Text('🔊 Testing Incoming Order Ringtone!', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 13)),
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

    // Auto-stop after 6 seconds
    Future.delayed(const Duration(seconds: 6), () {
      stopAlert();
    });
  }
}
