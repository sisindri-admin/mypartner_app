import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'notification_service.dart';

/// Guides the delivery partner through all critical Android permissions
/// (Notifications, Background "Allow all the time" GPS, and Unrestricted Battery)
/// so ringtones & live tracking keep running in Google Maps and lock screen.
class PermissionHelper {
  static const MethodChannel _channel =
      MethodChannel('com.flash2mart.delivery/permissions');
  static bool _sheetShownThisSession = false;

  static Future<bool> isIgnoringBatteryOptimizations() async {
    try {
      final bool? res = await _channel.invokeMethod('isIgnoringBatteryOptimizations');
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

  /// Requests basic runtime permissions immediately, then shows a clean
  /// checklist sheet if Background Location ("Allow all the time") or
  /// Unrestricted Battery is still missing.
  static Future<void> showChecklistIfNeeded(BuildContext context) async {
    if (_sheetShownThisSession) return;
    _sheetShownThisSession = true;

    try {
      await NotificationService.requestPermissions();
      LocationPermission locPerm = await Geolocator.checkPermission();
      if (locPerm == LocationPermission.denied) {
        locPerm = await Geolocator.requestPermission();
      }
      final bool batteryOk = await isIgnoringBatteryOptimizations();
      final bool bgLocOk = locPerm == LocationPermission.always;

      if (batteryOk && bgLocOk) return;
      if (!context.mounted) return;

      await showModalBottomSheet(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.white,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        builder: (ctx) => const _PermissionChecklistSheet(),
      );
    } catch (_) {}
  }
}

class _PermissionChecklistSheet extends StatefulWidget {
  const _PermissionChecklistSheet();

  @override
  State<_PermissionChecklistSheet> createState() =>
      _PermissionChecklistSheetState();
}

class _PermissionChecklistSheetState extends State<_PermissionChecklistSheet>
    with WidgetsBindingObserver {
  bool _bgLocOk = false;
  bool _batteryOk = false;
  bool _notifDone = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refreshStatus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _refreshStatus();
    }
  }

  Future<void> _refreshStatus() async {
    try {
      final loc = await Geolocator.checkPermission();
      final bat = await PermissionHelper.isIgnoringBatteryOptimizations();
      if (!mounted) return;
      setState(() {
        _bgLocOk = loc == LocationPermission.always;
        _batteryOk = bat;
      });
    } catch (_) {}
  }

  Widget _buildRow({
    required IconData icon,
    required String title,
    required String subtitle,
    required bool granted,
    required String actionLabel,
    required VoidCallback onTap,
  }) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: granted ? const Color(0xFFF0FDF4) : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: granted ? const Color(0xFF86EFAC) : const Color(0xFFE2E8F0),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: granted ? const Color(0xFFDCFCE7) : const Color(0xFFE2E8F0),
              shape: BoxShape.circle,
            ),
            child: Icon(
              granted ? Icons.check_circle_rounded : icon,
              color: granted ? const Color(0xFF15803D) : const Color(0xFF334155),
              size: 20,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF0F172A),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: const TextStyle(
                    fontSize: 11.5,
                    color: Color(0xFF64748B),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          if (!granted)
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF00875A),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                minimumSize: Size.zero,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onPressed: onTap,
              child: Text(
                actionLabel,
                style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800),
              ),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bool allDone = _bgLocOk && _batteryOk;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 14),
                decoration: BoxDecoration(
                  color: const Color(0xFFCBD5E1),
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
            const Text(
              'Enable Rider Permissions',
              style: TextStyle(
                fontSize: 17.5,
                fontWeight: FontWeight.w900,
                color: Color(0xFF0F172A),
              ),
            ),
            const SizedBox(height: 4),
            const Text(
              'For loud order ringtones & live GPS tracking while using Google Maps or screen lock:',
              style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B)),
            ),
            const SizedBox(height: 14),
            _buildRow(
              icon: Icons.notifications_active_rounded,
              title: 'Order Ringtone & Alerts',
              subtitle: 'Full-screen alarm ringtone on new orders',
              granted: _notifDone,
              actionLabel: 'ALLOW',
              onTap: () async {
                await NotificationService.requestPermissions();
                if (mounted) setState(() => _notifDone = true);
              },
            ),
            _buildRow(
              icon: Icons.location_on_rounded,
              title: 'Location: Allow All The Time',
              subtitle: 'Settings → Permissions → Location → Allow all the time',
              granted: _bgLocOk,
              actionLabel: 'SETTINGS',
              onTap: () => PermissionHelper.openAppSettings(),
            ),
            _buildRow(
              icon: Icons.battery_saver_rounded,
              title: 'Unrestricted Battery',
              subtitle: 'Prevents Android from killing ringtone & live GPS',
              granted: _batteryOk,
              actionLabel: 'ALLOW',
              onTap: () => PermissionHelper.requestIgnoreBatteryOptimization(),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              height: 46,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor:
                      allDone ? const Color(0xFF00875A) : const Color(0xFF0F172A),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                onPressed: () => Navigator.pop(context),
                child: Text(
                  allDone ? 'ALL SET — CONTINUE' : 'CONTINUE TO DASHBOARD',
                  style: const TextStyle(
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.3,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
