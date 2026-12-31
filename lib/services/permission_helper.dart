import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'notification_service.dart';

/// Strict mandatory Android permissions manager for Flash2Mart Delivery Partner.
/// Blocks entry to the Dashboard until Notifications, Location (While using app),
/// Background Location ("Allow all the time"), and Unrestricted Battery are enabled.
class PermissionHelper {
  static const MethodChannel _channel =
      MethodChannel('com.flash2mart.delivery/permissions');
  static bool _gateOpen = false;

  static Future<bool> areNotificationsEnabled() async {
    try {
      final bool? res = await _channel.invokeMethod('areNotificationsEnabled');
      return res ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> openNotificationSettings() async {
    try {
      await _channel.invokeMethod('openNotificationSettings');
    } catch (_) {}
  }

  static Future<bool> isIgnoringBatteryOptimizations() async {
    try {
      final bool? res =
          await _channel.invokeMethod('isIgnoringBatteryOptimizations');
      return res ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> requestIgnoreBatteryOptimization() async {
    try {
      await _channel.invokeMethod('requestIgnoreBatteryOptimization');
    } catch (_) {}
  }

  static Future<void> openAppSettings() async {
    try {
      await _channel.invokeMethod('openAppSettings');
    } catch (_) {}
  }

  /// Checks all critical permissions. If ANY is missing, pushes a strict
  /// non-dismissible full-screen gate that auto-unlocks once all are granted.
  static Future<void> showChecklistIfNeeded(BuildContext context) async {
    if (_gateOpen) return;
    try {
      final bool notifOk = await areNotificationsEnabled();
      final LocationPermission locPerm = await Geolocator.checkPermission();
      final bool fgLocOk = locPerm == LocationPermission.whileInUse ||
          locPerm == LocationPermission.always;
      final bool bgLocOk = locPerm == LocationPermission.always;
      final bool batteryOk = await isIgnoringBatteryOptimizations();

      if (notifOk && fgLocOk && bgLocOk && batteryOk) return;
      if (!context.mounted) return;

      _gateOpen = true;
      await Navigator.of(context).push(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => const MandatoryPermissionsScreen(),
        ),
      );
    } finally {
      _gateOpen = false;
    }
  }
}

class MandatoryPermissionsScreen extends StatefulWidget {
  const MandatoryPermissionsScreen({super.key});

  @override
  State<MandatoryPermissionsScreen> createState() =>
      _MandatoryPermissionsScreenState();
}

class _MandatoryPermissionsScreenState extends State<MandatoryPermissionsScreen>
    with WidgetsBindingObserver {
  static const Color _emerald = Color(0xFF00875A);
  static const Color _textDark = Color(0xFF0F172A);
  static const Color _textMuted = Color(0xFF64748B);

  bool _checking = true;
  bool _notifOk = false;
  bool _fgLocOk = false;
  bool _bgLocOk = false;
  bool _batteryOk = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshAndAutoContinue();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshAndAutoContinue();
    }
  }

  Future<void> _refreshAndAutoContinue() async {
    try {
      final bool notif = await PermissionHelper.areNotificationsEnabled();
      final LocationPermission loc = await Geolocator.checkPermission();
      final bool bat = await PermissionHelper.isIgnoringBatteryOptimizations();
      if (!mounted) return;
      final bool fgOk = loc == LocationPermission.whileInUse ||
          loc == LocationPermission.always;
      final bool bgOk = loc == LocationPermission.always;
      setState(() {
        _notifOk = notif;
        _fgLocOk = fgOk;
        _bgLocOk = bgOk;
        _batteryOk = bat;
        _checking = false;
      });
      if (notif && fgOk && bgOk && bat) {
        Future.delayed(const Duration(milliseconds: 250), () {
          if (mounted) Navigator.of(context).pop(true);
        });
      }
    } catch (_) {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _allowNotifications() async {
    await NotificationService.requestPermissions();
    final bool enabled = await PermissionHelper.areNotificationsEnabled();
    if (!enabled) {
      await PermissionHelper.openNotificationSettings();
    }
    await _refreshAndAutoContinue();
  }

  Future<void> _allowForegroundLocation() async {
    LocationPermission perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.deniedForever) {
      await PermissionHelper.openAppSettings();
    }
    await _refreshAndAutoContinue();
  }

  Future<void> _allowBackgroundLocation() async {
    final LocationPermission perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      await Geolocator.requestPermission();
    }
    await PermissionHelper.openAppSettings();
  }

  Future<void> _allowBattery() async {
    await PermissionHelper.requestIgnoreBatteryOptimization();
    await _refreshAndAutoContinue();
  }

  Widget _buildPermissionCard({
    required IconData icon,
    required String title,
    required String subtitle,
    required bool granted,
    required String buttonLabel,
    required VoidCallback onAllow,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: granted ? const Color(0xFFF0FDF4) : Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: granted ? const Color(0xFF86EFAC) : const Color(0xFFE2E8F0),
          width: granted ? 1.4 : 1,
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: granted
                  ? const Color(0xFFDCFCE7)
                  : const Color(0xFFF1F5F9),
              shape: BoxShape.circle,
            ),
            child: Icon(
              granted ? Icons.check_circle_rounded : icon,
              color: granted ? const Color(0xFF15803D) : const Color(0xFF334155),
              size: 22,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w800,
                    color: _textDark,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  granted ? 'Allowed' : subtitle,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: granted ? FontWeight.w700 : FontWeight.w500,
                    color: granted ? const Color(0xFF15803D) : _textMuted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (!granted)
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: _emerald,
                foregroundColor: Colors.white,
                elevation: 0,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                minimumSize: Size.zero,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onPressed: onAllow,
              child: Text(
                buttonLabel,
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool allGranted = _notifOk && _fgLocOk && _bgLocOk && _batteryOk;
    final int doneCount = [_notifOk, _fgLocOk, _bgLocOk, _batteryOk]
        .where((granted) => granted)
        .length;

    return PopScope(
      canPop: allGranted,
      child: Scaffold(
        backgroundColor: const Color(0xFFF8FAFC),
        body: SafeArea(
          child: _checking
              ? const Center(
                  child: CircularProgressIndicator(color: _emerald),
                )
              : Column(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              width: 52,
                              height: 52,
                              decoration: BoxDecoration(
                                color: const Color(0xFFECFDF5),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: const Icon(
                                Icons.shield_rounded,
                                color: _emerald,
                                size: 28,
                              ),
                            ),
                            const SizedBox(height: 16),
                            const Text(
                              'Required Partner Permissions',
                              style: TextStyle(
                                fontSize: 21,
                                fontWeight: FontWeight.w900,
                                color: _textDark,
                              ),
                            ),
                            const SizedBox(height: 6),
                            const Text(
                              'Enable all 4 permissions below to receive loud order ringtones & live GPS tracking. You cannot enter the app until all are allowed.',
                              style: TextStyle(
                                fontSize: 13,
                                color: _textMuted,
                                height: 1.4,
                              ),
                            ),
                            const SizedBox(height: 14),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(999),
                              child: LinearProgressIndicator(
                                value: doneCount / 4,
                                minHeight: 7,
                                backgroundColor: const Color(0xFFE2E8F0),
                                valueColor: const AlwaysStoppedAnimation<Color>(
                                    _emerald),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              '$doneCount of 4 permissions allowed',
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: _emerald,
                              ),
                            ),
                            const SizedBox(height: 18),
                            _buildPermissionCard(
                              icon: Icons.notifications_active_rounded,
                              title: '1. Order Ringtone & Notifications',
                              subtitle: 'Required for loud new order alerts',
                              granted: _notifOk,
                              buttonLabel: 'ALLOW',
                              onAllow: _allowNotifications,
                            ),
                            _buildPermissionCard(
                              icon: Icons.my_location_rounded,
                              title: '2. Location Access (GPS)',
                              subtitle: 'Allow GPS while using the app',
                              granted: _fgLocOk,
                              buttonLabel: 'ALLOW',
                              onAllow: _allowForegroundLocation,
                            ),
                            _buildPermissionCard(
                              icon: Icons.location_on_rounded,
                              title: '3. Location: Allow All The Time',
                              subtitle:
                                  'Tap ALLOW → Permissions → Location → Allow all the time',
                              granted: _bgLocOk,
                              buttonLabel: 'ALLOW',
                              onAllow: _allowBackgroundLocation,
                            ),
                            _buildPermissionCard(
                              icon: Icons.battery_charging_full_rounded,
                              title: '4. Unrestricted Battery / Background',
                              subtitle:
                                  'Keeps ringtone & live GPS running without closing',
                              granted: _batteryOk,
                              buttonLabel: 'ALLOW',
                              onAllow: _allowBattery,
                            ),
                          ],
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: const BoxDecoration(
                        color: Colors.white,
                        border: Border(
                          top: BorderSide(color: Color(0xFFE2E8F0)),
                        ),
                      ),
                      child: SizedBox(
                        width: double.infinity,
                        height: 48,
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: allGranted
                                ? _emerald
                                : const Color(0xFFCBD5E1),
                            foregroundColor: Colors.white,
                            elevation: 0,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12),
                            ),
                          ),
                          onPressed: allGranted
                              ? () => Navigator.of(context).pop(true)
                              : null,
                          child: Text(
                            allGranted
                                ? 'CONTINUE TO DASHBOARD'
                                : 'ALLOW ALL 4 TO CONTINUE ($doneCount/4)',
                            style: const TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 13.5,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}
