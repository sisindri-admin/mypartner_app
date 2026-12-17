import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// High-priority Android Notification Service for Incoming Delivery Orders.
/// Uses a dedicated alarm-usage channel with bundled raw `order_ringtone.mp3`
/// so new orders buzz, ring, and pop up even when in another app or locked.
class NotificationService {
  static final FlutterLocalNotificationsPlugin _plugin = FlutterLocalNotificationsPlugin();
  static bool _initialized = false;

  static const String _orderChannelId = 'new_order_alerts_v3';
  static const String _orderChannelName = 'New Order Alerts';
  static const String _orderChannelDesc = 'Loud ringtone alerts when a new delivery order arrives';
  static const int _orderNotificationId = 9001;

  static Future<void> initialize() async {
    if (_initialized) return;
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    const initSettings = InitializationSettings(android: androidInit);
    try {
      await _plugin.initialize(initSettings);
      final androidPlugin = _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
      if (androidPlugin != null) {
        final channel = AndroidNotificationChannel(
          _orderChannelId,
          _orderChannelName,
          description: _orderChannelDesc,
          importance: Importance.max,
          playSound: true,
          sound: const RawResourceAndroidNotificationSound('order_ringtone'),
          enableVibration: true,
          vibrationPattern: Int64List.fromList([0, 600, 300, 600, 300, 800]),
          audioAttributesUsage: AudioAttributesUsage.alarm,
        );
        await androidPlugin.createNotificationChannel(channel);
      }
      _initialized = true;
    } catch (e) {
      debugPrint('NotificationService init error: $e');
    }
  }

  /// Request Android 13+ POST_NOTIFICATIONS runtime permission
  static Future<void> requestPermissions() async {
    try {
      await initialize();
      final androidPlugin = _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.requestNotificationsPermission();
      await androidPlugin?.requestFullScreenIntentPermission();
    } catch (e) {
      debugPrint('NotificationService permission error: $e');
    }
  }

  /// Show high-priority heads-up notification with custom ringtone sound
  static Future<void> showNewOrderAlert({
    required String title,
    required String body,
  }) async {
    try {
      await initialize();
      final androidDetails = AndroidNotificationDetails(
        _orderChannelId,
        _orderChannelName,
        channelDescription: _orderChannelDesc,
        importance: Importance.max,
        priority: Priority.max,
        category: AndroidNotificationCategory.call,
        fullScreenIntent: true,
        ongoing: true,
        autoCancel: false,
        playSound: true,
        sound: const RawResourceAndroidNotificationSound('order_ringtone'),
        enableVibration: true,
        vibrationPattern: Int64List.fromList([0, 600, 300, 600, 300, 800]),
        audioAttributesUsage: AudioAttributesUsage.alarm,
        visibility: NotificationVisibility.public,
        additionalFlags: Int32List.fromList(<int>[4]), // FLAG_INSISTENT: repeat ringtone until accepted/dismissed
      );
      await _plugin.show(
        _orderNotificationId,
        title,
        body,
        NotificationDetails(android: androidDetails),
      );
    } catch (e) {
      debugPrint('NotificationService show error: $e');
    }
  }

  /// Dismiss active incoming order notification
  static Future<void> cancelOrderAlert() async {
    try {
      await _plugin.cancel(_orderNotificationId);
    } catch (_) {}
  }
}
