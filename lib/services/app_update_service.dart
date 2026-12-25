import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

/// Zero-cost In-App Update Checker backed by Firestore (`app_settings/delivery_app`).
class AppUpdateService {
  static const MethodChannel _channel =
      MethodChannel('com.flash2mart.delivery/permissions');
  static bool _checkedThisSession = false;

  static Future<Map<String, dynamic>> _getInstalledVersion() async {
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>('getAppVersion');
      if (res != null) return res;
    } catch (_) {}
    return {'versionName': '1.0.0', 'buildNumber': 1};
  }

  static Future<void> checkForUpdate(
    BuildContext context, {
    bool forceCheck = false,
  }) async {
    if (_checkedThisSession && !forceCheck) return;
    _checkedThisSession = true;

    try {
      final doc = await FirebaseFirestore.instance
          .collection('app_settings')
          .doc('delivery_app')
          .get()
          .timeout(const Duration(seconds: 4));

      if (!doc.exists || doc.data() == null) return;
      final data = doc.data()!;

      final int latestBuild = (data['latestBuild'] is num)
          ? (data['latestBuild'] as num).toInt()
          : int.tryParse((data['latestBuild'] ?? '').toString()) ?? 0;
      final String latestVersion = (data['latestVersion'] ?? '').toString().trim();
      final String apkUrl = (data['apkUrl'] ?? '').toString().trim();
      final String releaseNotes = (data['releaseNotes'] ?? '').toString().trim();
      final bool forceUpdate = data['forceUpdate'] == true;

      if (apkUrl.isEmpty || latestBuild <= 0) return;

      final installed = await _getInstalledVersion();
      final int currentBuild = (installed['buildNumber'] is num)
          ? (installed['buildNumber'] as num).toInt()
          : 1;
      final String currentVersion = (installed['versionName'] ?? '1.0.0').toString();

      if (latestBuild <= currentBuild) return;
      if (!context.mounted) return;

      await showDialog(
        context: context,
        barrierDismissible: !forceUpdate,
        builder: (dCtx) => PopScope(
          canPop: !forceUpdate,
          child: AlertDialog(
            backgroundColor: Colors.white,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: Row(
              children: [
                Container(
                  width: 40,
                  height: 40,
                  decoration: const BoxDecoration(
                    color: Color(0xFFECFDF5),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    Icons.system_update_rounded,
                    color: Color(0xFF00875A),
                    size: 22,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'Rider App Update!',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFF0F172A),
                        ),
                      ),
                      Text(
                        'v$currentVersion → v${latestVersion.isNotEmpty ? latestVersion : latestBuild}',
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF059669),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  releaseNotes.isNotEmpty
                      ? releaseNotes
                      : 'New rider updates, improved GPS & order alerts are ready. Tap Update Now to install.',
                  style: const TextStyle(fontSize: 13.5, height: 1.4, color: Color(0xFF475569)),
                ),
                if (forceUpdate) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEF2F2),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Text(
                      'This update is required to continue receiving orders.',
                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: Color(0xFFB91C1C)),
                    ),
                  ),
                ],
              ],
            ),
            actions: [
              if (!forceUpdate)
                TextButton(
                  onPressed: () => Navigator.pop(dCtx),
                  child: const Text(
                    'Later',
                    style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.w700),
                  ),
                ),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF00875A),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: () async {
                  final uri = Uri.tryParse(apkUrl);
                  if (uri != null) {
                    await launchUrl(uri, mode: LaunchMode.externalApplication);
                  }
                },
                icon: const Icon(Icons.download_rounded, size: 18),
                label: const Text('UPDATE NOW', style: TextStyle(fontWeight: FontWeight.w800)),
              ),
            ],
          ),
        ),
      );
    } catch (_) {}
  }
}
