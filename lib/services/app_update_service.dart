import 'dart:async';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

/// Zero-plugin In-App Update Service backed by Firestore (`app_settings/delivery_app`).
/// Downloads the APK directly inside the app with live percentage (0% → 100%)
/// and opens the native Android installer immediately via FileProvider.
class AppUpdateService {
  static const MethodChannel _channel =
      MethodChannel('com.flash2mart.delivery/permissions');
  static bool _checkedThisSession = false;

  static Future<Map<String, dynamic>> _getInstalledVersion() async {
    try {
      final res =
          await _channel.invokeMapMethod<String, dynamic>('getAppVersion');
      if (res != null) return res;
    } catch (_) {}
    return {'versionName': '1.0.0', 'buildNumber': 1};
  }

  static Future<String?> _getCacheDir() async {
    try {
      return await _channel.invokeMethod<String>('getCacheDir');
    } catch (_) {
      return null;
    }
  }

  static Future<bool> _canInstallPackages() async {
    try {
      final bool? res = await _channel.invokeMethod<bool>('canInstallPackages');
      return res ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> _openInstallUnknownAppsSettings() async {
    try {
      await _channel.invokeMethod('openInstallUnknownAppsSettings');
    } catch (_) {}
  }

  static Future<bool> _installApk(String filePath) async {
    try {
      final bool? ok = await _channel.invokeMethod<bool>(
        'installApk',
        {'path': filePath},
      );
      return ok ?? false;
    } catch (_) {
      return false;
    }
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
      final String latestVersion =
          (data['latestVersion'] ?? '').toString().trim();
      final String apkUrl = (data['apkUrl'] ?? '').toString().trim();
      final String releaseNotes =
          (data['releaseNotes'] ?? '').toString().trim();
      final bool forceUpdate = data['forceUpdate'] == true;

      if (apkUrl.isEmpty || latestBuild <= 0) return;

      final installed = await _getInstalledVersion();
      final int currentBuild = (installed['buildNumber'] is num)
          ? (installed['buildNumber'] as num).toInt()
          : 1;
      final String currentVersion =
          (installed['versionName'] ?? '1.0.0').toString();

      if (latestBuild <= currentBuild) return;
      if (!context.mounted) return;

      await showDialog(
        context: context,
        barrierDismissible: !forceUpdate,
        builder: (dCtx) => _InAppUpdateDialog(
          currentVersion: currentVersion,
          latestVersion:
              latestVersion.isNotEmpty ? latestVersion : 'Build $latestBuild',
          apkUrl: apkUrl,
          releaseNotes: releaseNotes,
          forceUpdate: forceUpdate,
        ),
      );
    } catch (_) {}
  }
}

class _InAppUpdateDialog extends StatefulWidget {
  final String currentVersion;
  final String latestVersion;
  final String apkUrl;
  final String releaseNotes;
  final bool forceUpdate;

  const _InAppUpdateDialog({
    required this.currentVersion,
    required this.latestVersion,
    required this.apkUrl,
    required this.releaseNotes,
    required this.forceUpdate,
  });

  @override
  State<_InAppUpdateDialog> createState() => _InAppUpdateDialogState();
}

class _InAppUpdateDialogState extends State<_InAppUpdateDialog>
    with WidgetsBindingObserver {
  static const Color _emerald = Color(0xFF00875A);

  bool _isDownloading = false;
  bool _waitingForInstallPermission = false;
  bool _downloadComplete = false;
  bool _cancelled = false;
  double _progress = 0.0;
  int _receivedBytes = 0;
  int _totalBytes = 0;
  String? _downloadedPath;
  String? _errorMsg;
  HttpClient? _activeClient;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelled = true;
    _activeClient?.close(force: true);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _waitingForInstallPermission &&
        _downloadedPath != null) {
      _waitingForInstallPermission = false;
      _triggerInstaller(_downloadedPath!);
    }
  }

  String _formatMb(int bytes) {
    return (bytes / (1024 * 1024)).toStringAsFixed(1);
  }

  Future<void> _startDownload() async {
    setState(() {
      _isDownloading = true;
      _downloadComplete = false;
      _cancelled = false;
      _progress = 0.0;
      _receivedBytes = 0;
      _totalBytes = 0;
      _errorMsg = null;
    });

    IOSink? sink;
    try {
      final String? cacheDir = await AppUpdateService._getCacheDir();
      if (cacheDir == null || cacheDir.isEmpty) {
        throw Exception('Storage cache unavailable.');
      }

      final String savePath = '$cacheDir/flash2mart_update.apk';
      final File targetFile = File(savePath);
      if (await targetFile.exists()) {
        await targetFile.delete();
      }

      final HttpClient client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 20);
      _activeClient = client;

      final Uri uri = Uri.parse(widget.apkUrl);
      final HttpClientRequest request = await client.getUrl(uri);
      request.followRedirects = true;
      request.maxRedirects = 8;
      final HttpClientResponse response = await request.close();

      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Exception('Download failed (HTTP ${response.statusCode}).');
      }

      final int total = response.contentLength;
      if (mounted) {
        setState(() => _totalBytes = total > 0 ? total : 0);
      }

      final IOSink fileSink = targetFile.openWrite();
      sink = fileSink;
      int received = 0;
      int lastUiUpdate = 0;

      await for (final List<int> chunk in response) {
        if (_cancelled) {
          await fileSink.close();
          sink = null;
          client.close(force: true);
          return;
        }
        fileSink.add(chunk);
        received += chunk.length;
        final int now = DateTime.now().millisecondsSinceEpoch;
        if (now - lastUiUpdate > 80 || (total > 0 && received >= total)) {
          lastUiUpdate = now;
          if (mounted) {
            setState(() {
              _receivedBytes = received;
              _progress = total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;
            });
          }
        }
      }

      await fileSink.flush();
      await fileSink.close();
      sink = null;
      client.close();
      _activeClient = null;

      if (!mounted || _cancelled) return;
      setState(() {
        _isDownloading = false;
        _downloadComplete = true;
        _progress = 1.0;
        _downloadedPath = savePath;
      });

      await _triggerInstaller(savePath);
    } catch (e) {
      await sink?.close();
      _activeClient?.close(force: true);
      _activeClient = null;
      if (!mounted || _cancelled) return;
      setState(() {
        _isDownloading = false;
        _errorMsg = 'Download failed. Please check internet and retry.';
      });
    }
  }

  Future<void> _triggerInstaller(String path) async {
    final bool canInstall = await AppUpdateService._canInstallPackages();
    if (!canInstall) {
      _waitingForInstallPermission = true;
      await AppUpdateService._openInstallUnknownAppsSettings();
      return;
    }
    final bool opened = await AppUpdateService._installApk(path);
    if (!opened && mounted) {
      setState(() {
        _errorMsg = 'Could not open installer. Tap Retry or Download in Browser.';
      });
    }
  }

  Future<void> _openInBrowserFallback() async {
    final uri = Uri.tryParse(widget.apkUrl);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  @override
  Widget build(BuildContext context) {
    final int percent = (_progress * 100).round().clamp(0, 100);
    return PopScope(
      canPop: !widget.forceUpdate && !_isDownloading,
      child: AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: const BoxDecoration(
                color: Color(0xFFECFDF5),
                shape: BoxShape.circle,
              ),
              child: Icon(
                _downloadComplete
                    ? Icons.check_circle_rounded
                    : Icons.system_update_rounded,
                color: _emerald,
                size: 22,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _downloadComplete
                        ? 'Ready to Install!'
                        : _isDownloading
                            ? 'Downloading Update...'
                            : 'New Update Available!',
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF0F172A),
                    ),
                  ),
                  Text(
                    'v${widget.currentVersion} → v${widget.latestVersion}',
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
            if (!_isDownloading && !_downloadComplete && _errorMsg == null) ...[
              Text(
                widget.releaseNotes.isNotEmpty
                    ? widget.releaseNotes
                    : 'New features, faster performance & bug fixes are ready. Tap Update Now to download and install directly inside the app.',
                style: const TextStyle(
                  fontSize: 13.5,
                  height: 1.4,
                  color: Color(0xFF475569),
                ),
              ),
              if (widget.forceUpdate) ...[
                const SizedBox(height: 10),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF2F2),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    'This update is required to continue using Flash2Mart.',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFB91C1C),
                    ),
                  ),
                ),
              ],
            ],
            if (_isDownloading || _downloadComplete) ...[
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    _downloadComplete
                        ? 'Download complete (100%)'
                        : _totalBytes > 0
                            ? '${_formatMb(_receivedBytes)} MB / ${_formatMb(_totalBytes)} MB'
                            : '${_formatMb(_receivedBytes)} MB downloaded',
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF334155),
                    ),
                  ),
                  Text(
                    '$percent%',
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w900,
                      color: _emerald,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  value: _totalBytes > 0 || _downloadComplete ? _progress : null,
                  minHeight: 9,
                  backgroundColor: const Color(0xFFE2E8F0),
                  valueColor: const AlwaysStoppedAnimation<Color>(_emerald),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                _downloadComplete
                    ? 'Tap "Install Now" if the Android installer did not open automatically.'
                    : 'Please keep this screen open. The installer opens automatically at 100%.',
                style: const TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
              ),
            ],
            if (_errorMsg != null) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF2F2),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFECACA)),
                ),
                child: Text(
                  _errorMsg!,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF991B1B),
                  ),
                ),
              ),
              const SizedBox(height: 6),
              TextButton.icon(
                onPressed: _openInBrowserFallback,
                icon: const Icon(Icons.open_in_browser_rounded, size: 16),
                label: const Text(
                  'Download in Browser instead',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ],
        ),
        actions: [
          if (_isDownloading)
            TextButton(
              onPressed: () {
                _cancelled = true;
                _activeClient?.close(force: true);
                setState(() => _isDownloading = false);
                if (!widget.forceUpdate) Navigator.pop(context);
              },
              child: const Text(
                'Cancel',
                style: TextStyle(
                  color: Color(0xFF64748B),
                  fontWeight: FontWeight.w700,
                ),
              ),
            )
          else if (_downloadComplete && _downloadedPath != null)
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: _emerald,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              onPressed: () => _triggerInstaller(_downloadedPath!),
              icon: const Icon(Icons.install_mobile_rounded, size: 18),
              label: const Text(
                'INSTALL NOW',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
            )
          else ...[
            if (!widget.forceUpdate)
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text(
                  'Later',
                  style: TextStyle(
                    color: Color(0xFF64748B),
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: _emerald,
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              onPressed: _startDownload,
              icon: const Icon(Icons.download_rounded, size: 18),
              label: Text(
                _errorMsg != null ? 'RETRY' : 'UPDATE NOW',
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
