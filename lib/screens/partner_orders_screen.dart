import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'delivery_completion_processing_screen.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:qr_flutter/qr_flutter.dart';
import '../constants/app_colors.dart';
import '../utils/parse_utils.dart';

class PartnerOrdersScreen extends StatefulWidget {
  final bool showAvailablePool;
  final Map<String, dynamic> partnerData;
  final Future<void> Function() onRefreshSync;
  final void Function(String docId)? onOrderAccepted;
  final VoidCallback? onBackToHome;

  const PartnerOrdersScreen({
    super.key,
    required this.showAvailablePool,
    required this.partnerData,
    required this.onRefreshSync,
    this.onOrderAccepted,
    this.onBackToHome,
  });

  @override
  State<PartnerOrdersScreen> createState() => _PartnerOrdersScreenState();
}

class _PartnerOrdersScreenState extends State<PartnerOrdersScreen> {
  late final Stream<QuerySnapshot> _ordersStream;
  final Set<String> _expandedMapIds = {};
  final Map<String, Map<String, String>> _customerCache = {};
  final Set<String> _customerFetching = {};
  final Map<String, String> _storeNameCache = {};
  final Map<String, String> _storeAddressCache = {};
  final Set<String> _storeFetching = {};
  final Set<String> _productLookupFetching = {};
  int _todayTrips = 0;
  double _todayPay = 0;
  Timer? _onlineTickTimer;

  void _ensureStoreLoaded(String merchantId) {
    if (merchantId.isEmpty ||
        (_storeNameCache.containsKey(merchantId) && _storeAddressCache.containsKey(merchantId)) ||
        _storeFetching.contains(merchantId)) {
      return;
    }
    _storeFetching.add(merchantId);
    Future<void>(() async {
      try {
        final doc = await FirebaseFirestore.instance.collection('merchants').doc(merchantId).get();
        if (!doc.exists) return;
        final d = doc.data() ?? {};
        final name = _firstNonEmpty([
          d['storeName'],
          d['shopName'],
          d['merchantName'],
          d['businessName'],
          d['name'],
        ]);
        final addr = _firstNonEmpty([
          d['address'],
          d['fullAddress'],
          d['locationAddress'],
          d['storeAddress'],
          d['shopAddress'],
          d['streetAddress'],
          d['landmark'],
        ]);
        if ((name.isNotEmpty || addr.isNotEmpty) && mounted) {
          setState(() {
            if (name.isNotEmpty) _storeNameCache[merchantId] = name;
            if (addr.isNotEmpty) _storeAddressCache[merchantId] = addr;
          });
        }
      } catch (_) {}
    });
  }

  /// Resolves storeName & storeAddress even if merchantId is missing on the order doc
  /// by inspecting items[0].id -> products/{baseId} -> merchants/{merchantId}.
  void _ensureStoreFromOrder(String orderKey, Map<String, dynamic> data) {
    final mId = _firstNonEmpty([
      data['merchantId'],
      data['merchantUid'],
      data['vendorId'],
      data['storeId'],
    ]);
    if (mId.isNotEmpty) {
      _ensureStoreLoaded(mId);
      return;
    }
    if (_storeNameCache.containsKey(orderKey) || _productLookupFetching.contains(orderKey)) {
      return;
    }
    final items = data['items'];
    if (items is! List || items.isEmpty) return;
    final first = items.first;
    if (first is! Map) return;
    final rawProdId = (first['id'] ?? first['productId'] ?? '').toString().trim();
    if (rawProdId.isEmpty) return;
    final baseProdId = rawProdId.contains('__') ? rawProdId.split('__').first : rawProdId;

    _productLookupFetching.add(orderKey);
    Future<void>(() async {
      try {
        final pDoc = await FirebaseFirestore.instance.collection('products').doc(baseProdId).get();
        if (!pDoc.exists) return;
        final pd = pDoc.data() ?? {};
        final pStoreName = _firstNonEmpty([pd['storeName'], pd['shopName'], pd['merchantName']]);
        final pMerchantId = _firstNonEmpty([pd['merchantId'], pd['merchantUid'], pd['vendorId']]);
        if (pStoreName.isNotEmpty && mounted) {
          setState(() => _storeNameCache[orderKey] = pStoreName);
        }
        if (pMerchantId.isNotEmpty) {
          final mDoc = await FirebaseFirestore.instance.collection('merchants').doc(pMerchantId).get();
          if (mDoc.exists && mounted) {
            final md = mDoc.data() ?? {};
            final mName = _firstNonEmpty([md['storeName'], md['shopName'], md['merchantName'], md['businessName'], md['name']]);
            final mAddr = _firstNonEmpty([md['address'], md['fullAddress'], md['locationAddress'], md['storeAddress'], md['shopAddress'], md['streetAddress']]);
            setState(() {
              if (mName.isNotEmpty) {
                _storeNameCache[orderKey] = mName;
                _storeNameCache[pMerchantId] = mName;
              }
              if (mAddr.isNotEmpty) {
                _storeAddressCache[orderKey] = mAddr;
                _storeAddressCache[pMerchantId] = mAddr;
              }
            });
          }
        }
      } catch (_) {}
    });
  }

  void _ensureCustomerLoaded(String userId) {
    if (userId.isEmpty || _customerCache.containsKey(userId) || _customerFetching.contains(userId)) return;
    _customerFetching.add(userId);
    Future<void>(() async {
      try {
        var doc = await FirebaseFirestore.instance.collection('customers').doc(userId).get();
        if (!doc.exists) {
          doc = await FirebaseFirestore.instance.collection('users').doc(userId).get();
        }
        if (!doc.exists) return;
        final d = doc.data() ?? {};
        final name = _firstNonEmpty([d['name'], d['fullName'], d['displayName']]);
        final phone = _firstNonEmpty([d['phone'], d['phoneNumber'], d['mobile'], d['userPhone']]);
        if (mounted) {
          setState(() {
            _customerCache[userId] = {'name': name, 'phone': phone};
          });
        }
      } catch (_) {}
    });
  }

  @override
  void initState() {
    super.initState();
    _ordersStream = FirebaseFirestore.instance
        .collection('orders')
        .where('orderStatus', whereNotIn: const [
          'Delivered',
          'Completed',
          'Cancelled',
          'Rejected',
          'delivered',
          'completed',
          'cancelled',
          'rejected',
        ])
        .snapshots();
    _loadTodayStats();
    _onlineTickTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted && !widget.showAvailablePool && widget.partnerData['isOnline'] == true) {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _onlineTickTimer?.cancel();
    super.dispose();
  }

  String _formatTodayOnlineTime(Map<String, dynamic> pData) {
    final now = DateTime.now();
    final todayKey = '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    final savedDate = (pData['onlineStatsDate'] ?? '').toString();
    if (savedDate != todayKey) {
      return '0m';
    }
    int totalSecs = ParseUtils.toInt(pData['todayOnlineSeconds'], 0);
    if (pData['isOnline'] == true && pData['onlineSessionStartedAt'] is Timestamp) {
      final startedAt = (pData['onlineSessionStartedAt'] as Timestamp).toDate();
      final todayStart = DateTime(now.year, now.month, now.day);
      if (!startedAt.isBefore(todayStart)) {
        totalSecs += now.difference(startedAt).inSeconds.clamp(0, 86400);
      }
    }
    final int mins = totalSecs ~/ 60;
    final int h = mins ~/ 60;
    final int m = mins % 60;
    if (h > 0) return '${h}h ${m}m';
    return '${m}m';
  }

  Future<void> _loadTodayStats() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;
    try {
      final snap = await FirebaseFirestore.instance
          .collection('orders')
          .where('deliveryPartnerId', isEqualTo: uid)
          .get();
      final now = DateTime.now();
      final todayStart = DateTime(now.year, now.month, now.day);
      int trips = 0;
      double pay = 0;
      for (final d in snap.docs) {
        final m = d.data();
        final s = (m['orderStatus'] ?? m['status'] ?? '').toString().toLowerCase();
        if (s != 'delivered' && s != 'completed') continue;
        final dynamic ts = m['deliveredAt'] ?? m['updatedAt'] ?? m['createdAt'];
        if (ts is Timestamp && !ts.toDate().isBefore(todayStart)) {
          trips++;
          final double explicitTotal = ParseUtils.toDouble(m['totalRiderPayout'], 0.0);
          pay += explicitTotal > 0
              ? explicitTotal
              : (ParseUtils.toDouble(m['riderPayout'] ?? m['deliveryFee'], 35.0) +
                  ParseUtils.toDouble(m['distancePay'], 0.0) +
                  ParseUtils.toDouble(m['surgeBonus'] ?? m['surgeFee'], 0.0));
        }
      }
      if (mounted) {
        setState(() {
          _todayTrips = trips;
          _todayPay = pay;
        });
      }
    } catch (_) {}
  }

  Future<void> _handleRefresh() async {
    await Future.wait([widget.onRefreshSync(), _loadTodayStats()]);
  }

  bool _isPickedUpStatus(String rawStatus) {
    final s = rawStatus.toLowerCase().replaceAll(' ', '_');
    return s == 'picked_up' || s == 'out_for_delivery' || s == 'customer_location_reached';
  }

  LatLng _resolveStorePoint(Map<String, dynamic> data) {
    LatLng pt = _extractPoint(data['storeLocation'] ?? data['merchantLocation'], const LatLng(0, 0));
    if (pt.latitude == 0) {
      final sLat = ParseUtils.toDouble(data['storeLat'] ?? data['merchantLat']);
      final sLng = ParseUtils.toDouble(data['storeLng'] ?? data['merchantLng']);
      pt = (sLat != 0 && sLng != 0) ? LatLng(sLat, sLng) : const LatLng(14.4485, 79.9890);
    }
    return pt;
  }

  LatLng _resolveCustomerPoint(Map<String, dynamic> data) {
    LatLng pt = _extractPoint(data['customerLocation'] ?? data['deliveryLocation'], const LatLng(0, 0));
    if (pt.latitude == 0) {
      final cLat = ParseUtils.toDouble(data['customerLat'] ?? data['latitude']);
      final cLng = ParseUtils.toDouble(data['customerLng'] ?? data['longitude']);
      pt = (cLat != 0 && cLng != 0) ? LatLng(cLat, cLng) : const LatLng(14.4328, 79.9772);
    }
    return pt;
  }

  LatLng _extractPoint(dynamic val, LatLng fallback) {
    if (val is GeoPoint && val.latitude != 0 && val.longitude != 0) {
      return LatLng(val.latitude, val.longitude);
    }
    if (val is Map) {
      final lat = ParseUtils.toDouble(val['latitude'] ?? val['lat']);
      final lng = ParseUtils.toDouble(val['longitude'] ?? val['lng']);
      if (lat != 0 && lng != 0) return LatLng(lat, lng);
    }
    return fallback;
  }

  double _haversineKm(LatLng a, LatLng b) {
    const double r = 6371.0;
    final dLat = (b.latitude - a.latitude) * math.pi / 180.0;
    final dLon = (b.longitude - a.longitude) * math.pi / 180.0;
    final lat1 = a.latitude * math.pi / 180.0;
    final lat2 = b.latitude * math.pi / 180.0;
    final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) * math.cos(lat2) * math.sin(dLon / 2) * math.sin(dLon / 2);
    return 2 * r * math.asin(math.sqrt(h));
  }

  Future<void> _callPhone(String phone) async {
    final clean = phone.replaceAll(RegExp(r'[^\d+]'), '');
    if (clean.isEmpty) return;
    final uri = Uri(scheme: 'tel', path: clean);
    try {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    } catch (_) {}
  }

  Future<void> _callMerchant(BuildContext context, Map<String, dynamic> data) async {
    final direct = (data['storePhone'] ?? data['merchantPhone'] ?? '').toString().trim();
    if (direct.isNotEmpty) {
      await _callPhone(direct);
      return;
    }
    final merchantId = (data['merchantId'] ?? '').toString().trim();
    if (merchantId.isNotEmpty) {
      final doc = await FirebaseFirestore.instance.collection('merchants').doc(merchantId).get();
      final phone = (doc.data()?['phone'] ?? doc.data()?['phoneNumber'] ?? '').toString().trim();
      if (phone.isNotEmpty) {
        await _callPhone(phone);
        return;
      }
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Store phone number not available.')),
      );
    }
  }

  String _firstNonEmpty(List<dynamic> values) {
    for (final v in values) {
      final s = (v ?? '').toString().trim();
      if (s.isNotEmpty && s.toLowerCase() != 'null') return s;
    }
    return '';
  }

  Future<void> _callCustomer(BuildContext context, Map<String, dynamic> data, String cachedPhone) async {
    String phone = _firstNonEmpty([
      data['userPhone'],
      data['customerPhone'],
      data['phone'],
      data['phoneNumber'],
      data['mobile'],
      cachedPhone,
    ]);
    if (phone.isEmpty) {
      final custUid = _firstNonEmpty([data['userId'], data['customerId']]);
      if (custUid.isNotEmpty) {
        try {
          var doc = await FirebaseFirestore.instance.collection('customers').doc(custUid).get();
          if (!doc.exists) {
            doc = await FirebaseFirestore.instance.collection('users').doc(custUid).get();
          }
          if (doc.exists) {
            final d = doc.data() ?? {};
            phone = _firstNonEmpty([d['phone'], d['phoneNumber'], d['mobile'], d['userPhone']]);
            final name = _firstNonEmpty([d['name'], d['fullName'], d['displayName']]);
            if (mounted && (phone.isNotEmpty || name.isNotEmpty)) {
              setState(() {
                _customerCache[custUid] = {'name': name, 'phone': phone};
              });
            }
          }
        } catch (_) {}
      }
    }
    if (phone.isNotEmpty) {
      await _callPhone(phone);
      return;
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Customer phone number not available.')),
      );
    }
  }

  Future<void> _openMaps(LatLng dest, {String label = ''}) async {
    final cleanLabel = label.trim().isNotEmpty
        ? label.trim()
        : '${dest.latitude.toStringAsFixed(5)}, ${dest.longitude.toStringAsFixed(5)}';
    final geoUri = Uri.parse(
      'geo:${dest.latitude},${dest.longitude}?q=${dest.latitude},${dest.longitude}(${Uri.encodeComponent(cleanLabel)})',
    );
    try {
      if (await launchUrl(geoUri, mode: LaunchMode.externalApplication)) {
        return;
      }
    } catch (_) {}

    final webUri = Uri.parse(
      'https://www.google.com/maps/dir/?api=1&destination=${dest.latitude},${dest.longitude}&travelmode=driving',
    );
    await launchUrl(webUri, mode: LaunchMode.externalApplication);
  }

  Future<void> _openSmartOrderMap(
    Map<String, dynamic> data,
    bool isOutForDeliveryOrLater,
    LatLng fallbackStore,
    LatLng fallbackCustomer,
  ) async {
    if (isOutForDeliveryOrLater) {
      final custAddr = (data['deliveryAddress'] ?? data['address'] ?? 'Customer Location').toString().trim();
      await _openMaps(fallbackCustomer, label: 'Customer • $custAddr');
      return;
    }

    LatLng storeDest = fallbackStore;
    String storeName = (data['storeName'] ?? 'Flash2Mart Store').toString().trim();
    String storeAddr = (data['storeAddress'] ?? data['merchantLocationAddress'] ?? '').toString().trim();

    final hasDirectStore = data['storeLocation'] != null ||
        data['merchantLocation'] != null ||
        (data['storeLat'] is num && data['storeLng'] is num);
    if (!hasDirectStore || storeAddr.isEmpty) {
      final mid = (data['merchantId'] ?? '').toString().trim();
      if (mid.isNotEmpty) {
        try {
          final mDoc = await FirebaseFirestore.instance.collection('merchants').doc(mid).get();
          if (mDoc.exists) {
            final md = mDoc.data() ?? {};
            if (storeAddr.isEmpty) {
              storeAddr = (md['address'] ?? md['fullAddress'] ?? md['locationAddress'] ?? '').toString().trim();
            }
            if ((md['storeName'] ?? '').toString().trim().isNotEmpty) {
              storeName = md['storeName'].toString().trim();
            }
            if (!hasDirectStore) {
              final pt = _extractPoint(md['storeLocation'] ?? md['location'], const LatLng(0, 0));
              if (pt.latitude != 0 && pt.longitude != 0) {
                storeDest = pt;
              } else if (md['storeLat'] is num && md['storeLng'] is num) {
                storeDest = LatLng((md['storeLat'] as num).toDouble(), (md['storeLng'] as num).toDouble());
              } else if (md['latitude'] is num && md['longitude'] is num) {
                storeDest = LatLng((md['latitude'] as num).toDouble(), (md['longitude'] as num).toDouble());
              }
            }
          }
        } catch (_) {}
      }
    }

    final storeLabel = storeAddr.isNotEmpty ? '$storeName • $storeAddr' : storeName;
    await _openMaps(storeDest, label: storeLabel);
  }

  void _showReportIssueDialog(BuildContext context, String docId) {
    final reasons = [
      'Customer Not Answering Phone',
      'Wrong / Incomplete Address',
      'Store Item Out of Stock',
      'Vehicle / Traffic Delay',
    ];
    String selected = reasons.first;

    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: const Text('Report Delivery Issue'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: reasons.map((r) {
              return ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  selected == r ? Icons.radio_button_checked : Icons.radio_button_off,
                  color: selected == r ? AppColors.accentRed : AppColors.textMuted,
                ),
                title: Text(r, style: const TextStyle(fontSize: 13)),
                onTap: () => setDialogState(() => selected = r),
              );
            }).toList(),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('CANCEL')),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.accentRed, foregroundColor: Colors.white),
              onPressed: () async {
                final messenger = ScaffoldMessenger.of(context);
                Navigator.pop(ctx);
                widget.onOrderAccepted?.call(docId);
    await FirebaseFirestore.instance.collection('orders').doc(docId).update({
                  'riderIssue': selected,
                  'riderIssueAt': FieldValue.serverTimestamp(),
                  'trackingHistory': FieldValue.arrayUnion([
                    {
                      'status': 'Issue Reported',
                      'title': 'Rider Issue: $selected',
                      'timestamp': DateTime.now().toIso8601String(),
                      'updatedBy': 'DeliveryPartner',
                    }
                  ]),
                });
                messenger.showSnackBar(
                  SnackBar(content: Text('⚠️ Issue reported to Admin: $selected'), backgroundColor: AppColors.accentOrange),
                );
              },
              child: const Text('SEND ALERT'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _acceptPoolOrder(
    BuildContext context,
    String docId,
    Map<String, dynamic> data,
    int currentActiveCount, {
    bool hasPickedUpOrder = false,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    if (hasPickedUpOrder) {
      messenger.showSnackBar(
        const SnackBar(
          content: Text('Complete your current delivery before accepting new orders!'),
          backgroundColor: AppColors.accentOrange,
        ),
      );
      return;
    }
    if (currentActiveCount >= 2) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Max 2 active orders allowed at a time!'), backgroundColor: AppColors.accentOrange),
      );
      return;
    }
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    final pName = _firstNonEmpty([
      widget.partnerData['fullName'],
      widget.partnerData['name'],
      widget.partnerData['partnerName'],
      widget.partnerData['displayName'],
      user.displayName,
    ]);
    final resolvedPartnerName = pName.isNotEmpty ? pName : 'Delivery Partner';
    final pPhone = _firstNonEmpty([
      widget.partnerData['phone'],
      widget.partnerData['phoneNumber'],
      widget.partnerData['mobile'],
      user.phoneNumber,
    ]);
    final vNo = _firstNonEmpty([
      widget.partnerData['vehicleNumber'],
      widget.partnerData['bikeNumber'],
      widget.partnerData['vehicleNo'],
    ]);
    final pPhoto = _firstNonEmpty([
      widget.partnerData['photoUrl'],
      widget.partnerData['profileImage'],
      widget.partnerData['avatarUrl'],
    ]);

    int newSeq = 1;
    String linkedOrderId = '';
    if (currentActiveCount >= 1) {
      final activeSnap = await FirebaseFirestore.instance
          .collection('orders')
          .where('deliveryPartnerId', isEqualTo: user.uid)
          .get();
      final newStore = _extractPoint(data['storeLocation'] ?? data['merchantLocation'], const LatLng(14.4485, 79.9890));
      final newCust = _extractPoint(data['customerLocation'] ?? data['deliveryLocation'], const LatLng(14.4328, 79.9772));
      final distNew = _haversineKm(newStore, newCust);
      for (final ed in activeSnap.docs) {
        if (ed.id == docId) continue;
        final edData = ed.data();
        final esRaw = (edData['orderStatus'] ?? edData['status'] ?? '').toString();
        final es = esRaw.toLowerCase().replaceAll(' ', '_');
        if (es == 'delivered' || es == 'completed' || es == 'cancelled' || es == 'rejected') continue;
        if (_isPickedUpStatus(esRaw)) {
          messenger.showSnackBar(
            const SnackBar(
              content: Text('Pickup already completed! Finish current delivery first.'),
              backgroundColor: AppColors.accentOrange,
            ),
          );
          return;
        }
        final exStore = _extractPoint(edData['storeLocation'] ?? edData['merchantLocation'], const LatLng(14.4485, 79.9890));
        final exCust = _extractPoint(edData['customerLocation'] ?? edData['deliveryLocation'], const LatLng(14.4328, 79.9772));
        final distEx = _haversineKm(exStore, exCust);
        linkedOrderId = ed.id;
        if (distNew < distEx) {
          newSeq = 1;
          await ed.reference.update({'isBatchedOrder': true, 'batchSequence': 2, 'batchedWithOrderId': docId});
        } else {
          newSeq = 2;
          await ed.reference.update({'isBatchedOrder': true, 'batchSequence': 1, 'batchedWithOrderId': docId});
        }
        break;
      }
    }

    await FirebaseFirestore.instance.collection('orders').doc(docId).update({
      'deliveryPartnerId': user.uid,
      'deliveryPartnerName': resolvedPartnerName,
      'deliveryPartnerPhone': pPhone,
      if (pPhoto.isNotEmpty) 'deliveryPartnerPhoto': pPhoto,
      if (vNo.isNotEmpty) 'vehicleNumber': vNo,
      'deliveryPartner': {
        'id': user.uid,
        'name': resolvedPartnerName,
        'fullName': resolvedPartnerName,
        'phone': pPhone,
        if (vNo.isNotEmpty) 'vehicleNumber': vNo,
        if (pPhoto.isNotEmpty) 'photoUrl': pPhoto,
      },
      if (widget.partnerData['currentLocation'] != null) 'deliveryPartnerLocation': widget.partnerData['currentLocation'],
      'orderStatus': 'Accepted',
      'status': 'Accepted',
      'currentStatus': 'Accepted',
      'isBatchedOrder': currentActiveCount >= 1,
      'batchSequence': newSeq,
      if (linkedOrderId.isNotEmpty) 'batchedWithOrderId': linkedOrderId,
      'updatedAt': FieldValue.serverTimestamp(),
      'trackingHistory': FieldValue.arrayUnion([
        {
          'status': 'Accepted',
          'title': 'Accepted by $resolvedPartnerName',
          'timestamp': DateTime.now().toIso8601String(),
          'updatedBy': 'DeliveryPartner',
        }
      ]),
    });

    messenger.showSnackBar(
      SnackBar(content: Text('✅ Order #$docId accepted!'), backgroundColor: AppColors.primaryEmerald),
    );
  }


  Future<double> _getLiveDistanceMeters(
    LatLng target,
    LatLng fallbackRider, {
    BuildContext? context,
    String subtitle = 'Verifying your live GPS position...',
    Color accentColor = AppColors.primaryEmerald,
  }) async {
    bool overlayOpen = false;
    if (context != null && context.mounted) {
      overlayOpen = true;
      showGeneralDialog(
        context: context,
        barrierDismissible: false,
        barrierColor: Colors.white,
        transitionDuration: const Duration(milliseconds: 160),
        pageBuilder: (ctx, _, _) => PopScope(
          canPop: false,
          child: Scaffold(
            backgroundColor: Colors.white,
            body: SafeArea(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 84,
                        height: 84,
                        decoration: BoxDecoration(
                          color: accentColor.withAlpha(24),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(Icons.my_location_rounded, size: 42, color: accentColor),
                      ),
                      const SizedBox(height: 24),
                      const Text(
                        'Fetching your current location...',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w900,
                          color: AppColors.primaryDark,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        subtitle,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textMuted,
                        ),
                      ),
                      const SizedBox(height: 28),
                      SizedBox(
                        width: 210,
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: LinearProgressIndicator(
                            minHeight: 5,
                            backgroundColor: accentColor.withAlpha(35),
                            color: accentColor,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }
    LatLng current = fallbackRider;
    final sw = Stopwatch()..start();
    try {
      final perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.always || perm == LocationPermission.whileInUse) {
        final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
        ).timeout(const Duration(seconds: 4));
        current = LatLng(pos.latitude, pos.longitude);
      }
    } catch (_) {} finally {
      final remMs = 250 - sw.elapsedMilliseconds;
      if (remMs > 0) {
        await Future.delayed(Duration(milliseconds: remMs));
      }
      if (overlayOpen && context != null && context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
    }
    return _haversineKm(current, target) * 1000.0;
  }

  Future<void> _showMilestoneSuccessScreen(BuildContext context, String message) async {
    if (!context.mounted) return;
    bool closed = false;
    Future.delayed(const Duration(milliseconds: 1800), () {
      if (!closed && context.mounted) {
        closed = true;
        Navigator.of(context, rootNavigator: true).maybePop();
      }
    });
    await showGeneralDialog(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Success',
      barrierColor: Colors.white,
      pageBuilder: (ctx, _, _) => GestureDetector(
        onTap: () {
          if (!closed) {
            closed = true;
            Navigator.pop(ctx);
          }
        },
        child: Scaffold(
          backgroundColor: Colors.white,
          body: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: 48,
                        height: 48,
                        decoration: const BoxDecoration(
                          color: AppColors.primaryEmerald,
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.check_rounded, color: Colors.white, size: 30),
                      ),
                      const SizedBox(width: 14),
                      Flexible(
                        child: Text(
                          message,
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w900,
                            color: AppColors.primaryDark,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  const Text(
                    'Safe Ride 🛵',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: AppColors.primaryEmerald,
                      letterSpacing: 0.4,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _handleReachedPickupLocation(
    BuildContext context,
    String docId,
    String storeName,
    LatLng storeLatLng,
    LatLng riderLatLng,
  ) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        contentPadding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Are you sure you are arriving at store?',
              style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800, color: AppColors.primaryDark, height: 1.3),
            ),
            const SizedBox(height: 6),
            Text(
              'Store: $storeName',
              style: const TextStyle(fontSize: 12, color: AppColors.textMuted, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: TextButton(
                    style: TextButton.styleFrom(
                      backgroundColor: const Color(0xFFFFF1EB),
                      foregroundColor: const Color(0xFFEA580C),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Cancel', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFEA580C),
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('OK', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    if (confirmed != true || !context.mounted) return;

    final distMeters = await _getLiveDistanceMeters(
      storeLatLng,
      riderLatLng,
      context: context,
      subtitle: 'Checking distance to $storeName...',
      accentColor: const Color(0xFFEA580C),
    );
    if (!context.mounted) return;
    if (distMeters > 100.0) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: const Row(
            children: [
              Icon(Icons.location_off_rounded, color: AppColors.accentRed),
              SizedBox(width: 8),
              Expanded(child: Text('Outside 100m Store Zone', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold))),
            ],
          ),
          content: Text(
            'You are currently ${distMeters.round()}m away from $storeName.\n\nPlease move within 100m of the pickup location to confirm arrival.',
            style: const TextStyle(fontSize: 13.5),
          ),
          actions: [
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.primaryEmerald, foregroundColor: Colors.white),
              onPressed: () => Navigator.pop(ctx),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      return;
    }
    await _advanceStatus(context, docId, 'Reached Store', 'Delivery Partner reached $storeName');
  }

  Future<void> _confirmPickupCompleted(
    BuildContext context,
    String docId,
    String storeName,
    LatLng storeLatLng,
    LatLng riderLatLng,
    int itemCount,
    bool isCod,
    double grandTotal, {
    int pickupOrderNum = 1,
  }) async {
    final distMeters = await _getLiveDistanceMeters(
      storeLatLng,
      riderLatLng,
      context: context,
      subtitle: 'Verifying store pickup zone...',
      accentColor: const Color(0xFF4F46E5),
    );
    if (!context.mounted) return;
    if (distMeters > 100.0) {
      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          title: const Row(
            children: [
              Icon(Icons.location_off_rounded, color: AppColors.accentRed),
              SizedBox(width: 8),
              Expanded(child: Text('Outside 100m Store Zone', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold))),
            ],
          ),
          content: Text(
            'You are currently ${distMeters.round()}m away from $storeName.\n\nYou must be within 100m of the store to mark Pickup Completed.',
            style: const TextStyle(fontSize: 13.5),
          ),
          actions: [
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: AppColors.primaryEmerald, foregroundColor: Colors.white),
              onPressed: () => Navigator.pop(ctx),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      return;
    }
    await _advanceStatus(context, docId, 'Out for Delivery', 'Order picked up from $storeName');
    if (context.mounted) {
      await _showMilestoneSuccessScreen(context, '$pickupOrderNum Order Pickup Completed');
    }
  }

  Future<void> _showCustomerArrivalInfoDialog(
    BuildContext context, {
    required String orderId,
    required bool isCod,
    required double grandTotal,
    required String instructions,
    required int deliveryOrderNum,
    required int batchTotal,
  }) async {
    if (!context.mounted) return;
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: Row(
          children: [
            const Icon(Icons.location_on_rounded, color: AppColors.primaryEmerald, size: 26),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                batchTotal > 1 ? 'Delivery $deliveryOrderNum of $batchTotal • Arrived' : 'Reached Customer Location',
                style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 16),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildHighlightedOrderId(orderId),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: isCod ? AppColors.accentOrangeLight : AppColors.primaryLight,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: isCod ? AppColors.accentOrange : AppColors.primaryEmerald),
              ),
              child: Row(
                children: [
                  Icon(
                    isCod ? Icons.payments_rounded : Icons.verified_rounded,
                    color: isCod ? AppColors.accentRed : AppColors.primaryEmerald,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      isCod
                          ? 'COD Amount to Collect: ₹${grandTotal.toStringAsFixed(0)}'
                          : 'Paid Online • Collect ₹0',
                      style: TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 13.5,
                        color: isCod ? AppColors.accentRed : AppColors.primaryEmerald,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            const Text('📝 Customer Instructions:', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12.5, color: AppColors.primaryDark)),
            const SizedBox(height: 4),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: AppColors.bgLight,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: AppColors.borderSubtle),
              ),
              child: Text(
                instructions.trim().isNotEmpty ? instructions.trim() : 'No special delivery instructions.',
                style: const TextStyle(fontSize: 12.5, color: AppColors.textDark, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.primaryEmerald, foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx),
            child: const Text('OK', style: TextStyle(fontWeight: FontWeight.w900)),
          ),
        ],
      ),
    );
  }

  Future<void> _handleReachedCustomerLocation(
    BuildContext context,
    String docId,
    String orderId,
    LatLng customerLatLng,
    LatLng riderLatLng, {
    required bool isCod,
    required double grandTotal,
    required String instructions,
    required int deliveryOrderNum,
    required int batchTotal,
  }) async {
    final bool? askArrive = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        contentPadding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Are you sure you are arriving at customer location?',
              style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w800, color: AppColors.primaryDark, height: 1.3),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: TextButton(
                    style: TextButton.styleFrom(
                      backgroundColor: const Color(0xFFF1F5F9),
                      foregroundColor: AppColors.primaryDark,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Cancel', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.primaryEmerald,
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('OK', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14)),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
    if (askArrive != true || !context.mounted) return;

    final distMeters = await _getLiveDistanceMeters(
      customerLatLng,
      riderLatLng,
      context: context,
      subtitle: 'Verifying customer drop location...',
      accentColor: AppColors.primaryEmerald,
    );
    if (!context.mounted) return;
    if (distMeters <= 100.0) {
      await _advanceStatus(context, docId, 'Customer Location Reached', 'Partner arrived at customer doorstep');
      if (context.mounted) {
        await _showCustomerArrivalInfoDialog(
          context,
          orderId: orderId,
          isCod: isCod,
          grandTotal: grandTotal,
          instructions: instructions,
          deliveryOrderNum: deliveryOrderNum,
          batchTotal: batchTotal,
        );
      }
      return;
    }

    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        title: const Row(
          children: [
            Icon(Icons.wrong_location_rounded, color: AppColors.accentOrange),
            SizedBox(width: 8),
            Expanded(child: Text('Customer Different Location?', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold))),
          ],
        ),
        content: Text(
          'You are ${distMeters.round()}m away from the pinned customer location (> 100m).\n\nIs the customer at a different/nearby location? Tap OK to confirm arrival.',
          style: const TextStyle(fontSize: 13.5),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('CANCEL')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.primaryEmerald, foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('OK, ARRIVED'),
          ),
        ],
      ),
    );

    if (confirmed == true && context.mounted) {
      await _advanceStatus(
        context,
        docId,
        'Customer Location Reached',
        'Partner arrived at customer location (~${distMeters.round()}m from pin - different location)',
        extraFields: {
          'arrivedDifferentLocation': true,
          'arrivalDistanceMeters': distMeters.round(),
        },
      );
      if (context.mounted) {
        await _showCustomerArrivalInfoDialog(
          context,
          orderId: orderId,
          isCod: isCod,
          grandTotal: grandTotal,
          instructions: instructions,
          deliveryOrderNum: deliveryOrderNum,
          batchTotal: batchTotal,
        );
      }
    }
  }

  Future<void> _advanceStatus(BuildContext context, String docId, String nextStatus, String title, {Map<String, dynamic>? extraFields}) async {
    final messenger = ScaffoldMessenger.of(context);
    final Map<String, dynamic> payload = {
      'orderStatus': nextStatus,
      'status': nextStatus,
      'currentStatus': nextStatus,
      'updatedAt': FieldValue.serverTimestamp(),
      'trackingHistory': FieldValue.arrayUnion([
        {
          'status': nextStatus,
          'title': title,
          'timestamp': DateTime.now().toIso8601String(),
          'updatedBy': 'DeliveryPartner',
        }
      ]),
    };

    if (extraFields != null) {
      payload.addAll(extraFields);
    }
    if (nextStatus == 'Delivered') {
      payload['paymentStatus'] = 'Paid';
      payload['deliveredAt'] = FieldValue.serverTimestamp();
    }

    await FirebaseFirestore.instance.collection('orders').doc(docId).update(payload);
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid != null && uid.isNotEmpty) {
      try {
        if (_isPickedUpStatus(nextStatus)) {
          await FirebaseFirestore.instance.collection('delivery_partners').doc(uid).update({
            'isOutForDelivery': true,
            'acceptingBatch': false,
            'updatedAt': FieldValue.serverTimestamp(),
          });
        } else if (nextStatus == 'Delivered') {
          final remSnap = await FirebaseFirestore.instance
              .collection('orders')
              .where('deliveryPartnerId', isEqualTo: uid)
              .get();
          final bool stillDelivering = remSnap.docs.any((d) {
            if (d.id == docId) return false;
            final m = d.data();
            final s = (m['orderStatus'] ?? m['status'] ?? '').toString();
            final sl = s.toLowerCase();
            if (sl == 'delivered' || sl == 'completed' || sl == 'cancelled' || sl == 'rejected') return false;
            return _isPickedUpStatus(s);
          });
          await FirebaseFirestore.instance.collection('delivery_partners').doc(uid).update({
            'isOutForDelivery': stillDelivering,
            'acceptingBatch': !stillDelivering,
            'updatedAt': FieldValue.serverTimestamp(),
          });
        }
      } catch (_) {}
    }
    messenger.showSnackBar(
      SnackBar(content: Text('✅ Order #$docId → $nextStatus'), backgroundColor: AppColors.primaryEmerald),
    );
  }

  Future<Map<String, double>> _calculateAndSaveOrderEarnings({
    required String docId,
    required double currentOrderPayout,
    required bool isMultiAllDone,
    required String batchWithOrderId,
  }) async {
    double perKmRate = 8.0;
    double globalSurge = 0.0;

    try {
      final pricingDoc = await FirebaseFirestore.instance.collection('app_settings').doc('pricing').get();
      if (pricingDoc.exists) {
        final pd = pricingDoc.data() ?? {};
        perKmRate = ParseUtils.toDouble(pd['riderPerKmRate'], 8.0);
        if (pd['isSurgeActive'] == true) {
          globalSurge = ParseUtils.toDouble(pd['surgeFee'], 0.0);
        }
      }
    } catch (_) {}

    Future<Map<String, double>> processSingleOrder(String id, {double? fallbackBase}) async {
      double base = fallbackBase ?? 35.0;
      double km = 0.0;
      double surge = globalSurge;
      try {
        final snap = await FirebaseFirestore.instance.collection('orders').doc(id).get();
        if (snap.exists) {
          final d = snap.data() ?? {};
          base = fallbackBase ?? ParseUtils.toDouble(d['riderPayout'] ?? d['deliveryFee'], 35.0);
          final double tracked = ParseUtils.toDouble(d['traveledKm'], 0.0);
          final sPt = _resolveStorePoint(d);
          final cPt = _resolveCustomerPoint(d);
          final double estRoadKm = _haversineKm(sPt, cPt) * 1.25;
          km = tracked >= 0.25 ? tracked : estRoadKm;
          if (surge <= 0) {
            surge = ParseUtils.toDouble(d['surgeFee'] ?? d['surgeBonus'], 0.0);
          }
          final double distPay = (km * perKmRate).roundToDouble();
          final double total = base + distPay + surge;
          await FirebaseFirestore.instance.collection('orders').doc(id).update({
            'actualDistanceKm': double.parse(km.toStringAsFixed(2)),
            'riderPerKmRate': perKmRate,
            'distancePay': distPay,
            'surgeBonus': surge,
            'totalRiderPayout': total,
          });
          return {'base': base, 'km': km, 'distPay': distPay, 'surge': surge, 'total': total};
        }
      } catch (_) {}
      final double distPay = (km * perKmRate).roundToDouble();
      return {'base': base, 'km': km, 'distPay': distPay, 'surge': surge, 'total': base + distPay + surge};
    }

    final first = await processSingleOrder(docId, fallbackBase: currentOrderPayout);
    double basePay = first['base'] ?? currentOrderPayout;
    double distanceKm = first['km'] ?? 0.0;
    double distancePay = first['distPay'] ?? 0.0;
    double surgeBonus = first['surge'] ?? 0.0;
    double totalEarned = first['total'] ?? currentOrderPayout;

    if (isMultiAllDone) {
      String partnerOrderId = batchWithOrderId.trim();
      if (partnerOrderId.isEmpty) {
        try {
          final uid = FirebaseAuth.instance.currentUser?.uid;
          if (uid != null && uid.isNotEmpty) {
            final recentSnap = await FirebaseFirestore.instance
                .collection('orders')
                .where('deliveryPartnerId', isEqualTo: uid)
                .get();
            final cutoff = DateTime.now().subtract(const Duration(hours: 2));
            DateTime? latestDt;
            for (final rd in recentSnap.docs) {
              if (rd.id == docId) continue;
              final rm = rd.data();
              final rs = (rm['orderStatus'] ?? rm['status'] ?? '').toString().toLowerCase();
              if (rs != 'delivered' && rs != 'completed') continue;
              final dynamic ts = rm['deliveredAt'] ?? rm['updatedAt'];
              final dt = ts is Timestamp ? ts.toDate() : null;
              if (dt == null || dt.isBefore(cutoff)) continue;
              final bool linkedToCurrent = (rm['batchedWithOrderId'] ?? '').toString() == docId;
              final bool markedBatched = rm['isBatchedOrder'] == true;
              if (linkedToCurrent) {
                partnerOrderId = rd.id;
                break;
              }
              if (markedBatched && (latestDt == null || dt.isAfter(latestDt))) {
                latestDt = dt;
                partnerOrderId = rd.id;
              }
            }
          }
        } catch (_) {}
      }
      if (partnerOrderId.isNotEmpty) {
        final second = await processSingleOrder(partnerOrderId);
        basePay += second['base'] ?? 0.0;
        distanceKm += second['km'] ?? 0.0;
        distancePay += second['distPay'] ?? 0.0;
        surgeBonus += second['surge'] ?? 0.0;
        totalEarned += second['total'] ?? 0.0;
      }
    }

    await _loadTodayStats();

    return {
      'basePay': basePay,
      'distanceKm': distanceKm,
      'perKmRate': perKmRate,
      'distancePay': distancePay,
      'surgeBonus': surgeBonus,
      'totalEarned': totalEarned,
    };
  }

  Future<void> _showEarnedAmountScreen(
    BuildContext context, {
    required String docId,
    required double currentOrderPayout,
    required bool isMultiAllDone,
    required String batchWithOrderId,
  }) async {
    if (!context.mounted) return;
    final Future<Map<String, double>> earningsFuture = _calculateAndSaveOrderEarnings(
      docId: docId,
      currentOrderPayout: currentOrderPayout,
      isMultiAllDone: isMultiAllDone,
      batchWithOrderId: batchWithOrderId,
    );

    await Navigator.of(context).push(
      MaterialPageRoute(
        fullscreenDialog: true,
        builder: (eCtx) => Scaffold(
          backgroundColor: Colors.white,
          body: SafeArea(
            child: FutureBuilder<Map<String, double>>(
              future: earningsFuture,
              builder: (ctx, snap) {
                final bool loading = snap.connectionState == ConnectionState.waiting && !snap.hasData;
                final data = snap.data ??
                    {
                      'basePay': currentOrderPayout,
                      'distanceKm': 0.0,
                      'perKmRate': 8.0,
                      'distancePay': 0.0,
                      'surgeBonus': 0.0,
                      'totalEarned': currentOrderPayout,
                    };
                final double totalEarned = data['totalEarned'] ?? currentOrderPayout;
                final double basePay = data['basePay'] ?? currentOrderPayout;
                final double distanceKm = data['distanceKm'] ?? 0.0;
                final double perKmRate = data['perKmRate'] ?? 8.0;
                final double distancePay = data['distancePay'] ?? 0.0;
                final double surgeBonus = data['surgeBonus'] ?? 0.0;

                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(26),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          width: 84,
                          height: 84,
                          decoration: const BoxDecoration(
                            color: AppColors.primaryLight,
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(Icons.check_circle_rounded, color: AppColors.primaryEmerald, size: 54),
                        ),
                        const SizedBox(height: 18),
                        Text(
                          isMultiAllDone ? 'All Batch Orders Delivered!' : 'Order Delivered!',
                          style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w900, color: AppColors.primaryDark),
                        ),
                        const SizedBox(height: 8),
                        Text(
                          loading
                              ? 'Calculating distance & surge earnings...'
                              : (isMultiAllDone ? 'Total Earned for Both Orders' : 'Order Earnings Credited'),
                          style: const TextStyle(fontSize: 13.5, color: AppColors.textMuted, fontWeight: FontWeight.w600),
                        ),
                        const SizedBox(height: 20),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 26, vertical: 16),
                          decoration: BoxDecoration(
                            color: AppColors.primaryLight,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: AppColors.primaryEmerald.withAlpha(110), width: 1.5),
                          ),
                          child: loading
                              ? const SizedBox(
                                  width: 28,
                                  height: 28,
                                  child: CircularProgressIndicator(color: AppColors.primaryEmerald, strokeWidth: 3),
                                )
                              : Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(Icons.payments_rounded, color: AppColors.primaryEmerald, size: 32),
                                    const SizedBox(width: 10),
                                    Text(
                                      '₹${totalEarned.toStringAsFixed(0)}',
                                      style: const TextStyle(
                                        fontSize: 34,
                                        fontWeight: FontWeight.w900,
                                        color: AppColors.primaryEmerald,
                                      ),
                                    ),
                                  ],
                                ),
                        ),
                        if (!loading) ...[
                          const SizedBox(height: 18),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(14),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF8FAFC),
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: AppColors.borderSubtle),
                            ),
                            child: Column(
                              children: [
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    const Text('Base Order Pay', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.textMuted)),
                                    Text('₹${basePay.toStringAsFixed(0)}', style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: AppColors.primaryDark)),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    Text(
                                      'Distance Pay (${distanceKm.toStringAsFixed(1)} km × ₹${perKmRate.toStringAsFixed(0)})',
                                      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.textMuted),
                                    ),
                                    Text('+₹${distancePay.toStringAsFixed(0)}', style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: Color(0xFF2563EB))),
                                  ],
                                ),
                                if (surgeBonus > 0) ...[
                                  const SizedBox(height: 8),
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      const Text('Surge Bonus', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.textMuted)),
                                      Text('+₹${surgeBonus.toStringAsFixed(0)}', style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w900, color: Color(0xFFEA580C))),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 30),
                        SizedBox(
                          width: double.infinity,
                          height: 52,
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppColors.primaryEmerald,
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                            ),
                            onPressed: () => Navigator.pop(eCtx),
                            child: const Text(
                              'GET NEXT ORDER',
                              style: TextStyle(fontSize: 15.5, fontWeight: FontWeight.w900, letterSpacing: 0.6),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openDeliveryCompletionScreen(
    BuildContext context, {
    required String docId,
    required String orderId,
    required String expectedOtp,
    required bool isCod,
    required double grandTotal,
    required double currentOrderPayout,
    required int deliveryOrderNum,
    required int batchTotal,
    required String batchWithOrderId,
  }) async {
    final bool? completed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _DeliveryCompletionScreen(
          docId: docId,
          orderId: orderId,
          expectedOtp: expectedOtp,
          isCod: isCod,
          grandTotal: grandTotal,
          partnerData: widget.partnerData,
          deliveryOrderNum: deliveryOrderNum,
          batchTotal: batchTotal,
          onSubmitDelivery: (collectedAmt, note) async {
            final titleMsg = note.isNotEmpty
                ? 'Delivered ($note)'
                : 'Order Delivered & Verified with OTP';
            await _advanceStatus(
              context,
              docId,
              'Delivered',
              titleMsg,
              extraFields: isCod
                  ? {
                      'collectedCashAmount': collectedAmt,
                      'cashCollectedConfirmed': true,
                    }
                  : null,
            );
          },
        ),
      ),
    );

    if (completed == true && context.mounted) {
      final bool isMultiAllDone = batchTotal > 1 && deliveryOrderNum >= batchTotal;
      if (batchTotal == 1 || isMultiAllDone) {
        if (context.mounted) {
          await _showEarnedAmountScreen(
            context,
            docId: docId,
            currentOrderPayout: currentOrderPayout,
            isMultiAllDone: isMultiAllDone,
            batchWithOrderId: batchWithOrderId,
          );
        }
      } else {
        // 1st order of a multi-order batch: save its earnings immediately in background
        await _calculateAndSaveOrderEarnings(
          docId: docId,
          currentOrderPayout: currentOrderPayout,
          isMultiAllDone: false,
          batchWithOrderId: batchWithOrderId,
        );
      }
      await _loadTodayStats();
    }
  }

  @override
  Widget build(BuildContext context) {
    final uid = FirebaseAuth.instance.currentUser?.uid ?? '';
    final riderLatLng = _extractPoint(widget.partnerData['currentLocation'], const LatLng(14.4426, 79.9865));

    return StreamBuilder<QuerySnapshot>(
      stream: _ordersStream,
      builder: (context, snap) {
        if (!snap.hasData && snap.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator(color: AppColors.primaryEmerald));
        }
        final allDocs = snap.hasData ? snap.data!.docs : <QueryDocumentSnapshot>[];

        final myActiveOrders = allDocs.where((d) {
          final data = d.data() as Map<String, dynamic>;
          final pid = (data['deliveryPartnerId'] ?? data['driverId'] ?? '').toString().trim();
          final s = (data['orderStatus'] ?? data['status'] ?? '').toString().toLowerCase();
          return pid == uid && s != 'delivered' && s != 'completed' && s != 'cancelled' && s != 'rejected';
        }).toList();

        final bool hasPickedUpOrder = myActiveOrders.any((d) {
          final m = d.data() as Map<String, dynamic>;
          return _isPickedUpStatus((m['orderStatus'] ?? m['status'] ?? '').toString());
        });

        final bool allBatchPickedUp = myActiveOrders.isNotEmpty &&
            myActiveOrders.every((d) {
              final m = d.data() as Map<String, dynamic>;
              return _isPickedUpStatus((m['orderStatus'] ?? m['status'] ?? '').toString());
            });

        if (myActiveOrders.length > 1) {
          myActiveOrders.sort((a, b) {
            final da = a.data() as Map<String, dynamic>;
            final db = b.data() as Map<String, dynamic>;
            if (!allBatchPickedUp) {
              final pickedA = _isPickedUpStatus((da['orderStatus'] ?? da['status'] ?? '').toString());
              final pickedB = _isPickedUpStatus((db['orderStatus'] ?? db['status'] ?? '').toString());
              if (pickedA != pickedB) return pickedA ? 1 : -1;

              final sa = _resolveStorePoint(da);
              final sb = _resolveStorePoint(db);
              final distStoreA = _haversineKm(riderLatLng, sa);
              final distStoreB = _haversineKm(riderLatLng, sb);
              if ((distStoreA - distStoreB).abs() > 0.05) {
                return distStoreA.compareTo(distStoreB);
              }
              final seqA = ParseUtils.toInt(da['batchSequence'], 99);
              final seqB = ParseUtils.toInt(db['batchSequence'], 99);
              return seqA.compareTo(seqB);
            } else {
              final ca = _resolveCustomerPoint(da);
              final cb = _resolveCustomerPoint(db);
              return _haversineKm(riderLatLng, ca).compareTo(_haversineKm(riderLatLng, cb));
            }
          });
        }

        final availableOrders = allDocs.where((d) {
          final data = d.data() as Map<String, dynamic>;
          final pid = (data['deliveryPartnerId'] ?? data['driverId'] ?? '').toString().trim();
          final s = (data['orderStatus'] ?? data['status'] ?? '').toString().toLowerCase();
          return pid.isEmpty && s != 'delivered' && s != 'completed' && s != 'cancelled' && s != 'rejected';
        }).toList();

        final list = widget.showAvailablePool ? availableOrders : myActiveOrders;


        final bool isOnline = widget.partnerData['isOnline'] == true;

        Widget summaryHeader() {
          return Container(
            margin: const EdgeInsets.fromLTRB(14, 12, 14, 4),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.borderSubtle),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withAlpha(8),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text('TODAY PAY', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, color: AppColors.textMuted, letterSpacing: 0.3)),
                      const SizedBox(height: 2),
                      Text('₹${_todayPay.toStringAsFixed(0)}', style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w900, color: AppColors.primaryEmerald)),
                    ],
                  ),
                ),
                Container(width: 1, height: 28, color: AppColors.borderSubtle),
                Expanded(
                  child: Column(
                    children: [
                      const Text('ONLINE TIME', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, color: AppColors.textMuted, letterSpacing: 0.3)),
                      const SizedBox(height: 2),
                      Text(
                        _formatTodayOnlineTime(widget.partnerData),
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w900,
                          color: isOnline ? AppColors.primaryEmerald : AppColors.textMuted,
                        ),
                      ),
                    ],
                  ),
                ),
                Container(width: 1, height: 28, color: AppColors.borderSubtle),
                Expanded(
                  child: Column(
                    children: [
                      const Text('DELIVERED', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, color: AppColors.textMuted, letterSpacing: 0.3)),
                      const SizedBox(height: 2),
                      Text('$_todayTrips Trips', style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w900, color: AppColors.primaryDark)),
                    ],
                  ),
                ),
                Container(width: 1, height: 28, color: AppColors.borderSubtle),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        widget.showAvailablePool ? 'POOL' : 'ACTIVE',
                        style: const TextStyle(fontSize: 9.5, fontWeight: FontWeight.w800, color: AppColors.textMuted, letterSpacing: 0.3),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${list.length}',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w900,
                          color: widget.showAvailablePool ? AppColors.accentIndigo : AppColors.primaryDark,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        }

        if (list.isEmpty) {
          final bool showSplitPool = !widget.showAvailablePool && availableOrders.isNotEmpty;
          final Color radarAccent = widget.showAvailablePool ? const Color(0xFF4F46E5) : AppColors.primaryEmerald;

          Widget buildRadarColumn({required bool compact}) {
            final double size = compact ? 112.0 : 184.0;
            final double iconCircle = compact ? 44.0 : 66.0;
            return Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (!compact) ...[
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                    decoration: BoxDecoration(
                      color: isOnline ? radarAccent.withAlpha(18) : const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(
                        color: isOnline ? radarAccent.withAlpha(90) : AppColors.borderSubtle,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: isOnline ? radarAccent : const Color(0xFF94A3B8),
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          isOnline
                              ? (widget.showAvailablePool ? 'LIVE POOL SCANNER' : 'RADAR ACTIVE • LIVE GPS')
                              : 'DUTY OFF • RADAR PAUSED',
                          style: TextStyle(
                            color: isOnline ? radarAccent : AppColors.textMuted,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w800,
                            letterSpacing: 0.6,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 22),
                ],
                SizedBox(
                  width: size,
                  height: size,
                  child: CustomPaint(
                    painter: _RadarPulsePainter(
                      isActive: isOnline,
                      color: radarAccent,
                    ),
                    child: Center(
                      child: Container(
                        width: iconCircle,
                        height: iconCircle,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: isOnline
                                ? (widget.showAvailablePool
                                    ? [const Color(0xFF6366F1), const Color(0xFF4F46E5)]
                                    : [const Color(0xFF10B981), const Color(0xFF059669)])
                                : [const Color(0xFF94A3B8), const Color(0xFF64748B)],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: (isOnline ? radarAccent : const Color(0xFF94A3B8)).withAlpha(70),
                              blurRadius: compact ? 10 : 16,
                              spreadRadius: compact ? 1 : 2,
                            ),
                          ],
                          border: Border.all(color: Colors.white, width: 2.5),
                        ),
                        child: Icon(
                          widget.showAvailablePool ? Icons.explore_rounded : Icons.two_wheeler_rounded,
                          color: Colors.white,
                          size: compact ? 22 : 32,
                        ),
                      ),
                    ),
                  ),
                ),
                SizedBox(height: compact ? 12 : 20),
                Text(
                  isOnline
                      ? (widget.showAvailablePool ? 'Scanning Order Pool...' : 'Searching for orders...')
                      : 'You are Offline',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: AppColors.primaryDark,
                    fontWeight: FontWeight.w900,
                    fontSize: compact ? 13 : 19,
                    letterSpacing: 0.1,
                  ),
                ),
                if (!compact) ...[
                  const SizedBox(height: 7),
                  Text(
                    isOnline
                        ? 'Looking for nearby store pickups.\nNew orders will alert & ring automatically.'
                        : 'Tap the ON/OFF button at the top right\nto activate radar and receive deliveries.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 12.5,
                      height: 1.45,
                    ),
                  ),
                ],
                SizedBox(height: compact ? 12 : 22),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: isOnline ? radarAccent.withAlpha(18) : const Color(0xFFF1F5F9),
                    foregroundColor: isOnline ? radarAccent : AppColors.primaryDark,
                    elevation: 0,
                    side: BorderSide(color: isOnline ? radarAccent.withAlpha(80) : AppColors.borderSubtle),
                    padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 20, vertical: compact ? 7 : 11),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                  ),
                  onPressed: _handleRefresh,
                  icon: Icon(Icons.radar_rounded, size: compact ? 14 : 18, color: isOnline ? radarAccent : AppColors.textMuted),
                  label: Text(
                    compact ? 'Refresh' : 'Refresh Radar & GPS',
                    style: TextStyle(fontWeight: FontWeight.w800, fontSize: compact ? 11 : 12.5),
                  ),
                ),
              ],
            );
          }

          Widget buildPoolCard(QueryDocumentSnapshot oDoc) {
            final od = oDoc.data() as Map<String, dynamic>;
            final oMerchantId = _firstNonEmpty([od['merchantId'], od['merchantUid'], od['vendorId'], od['storeId']]);
            _ensureStoreFromOrder(oDoc.id, od);
            final rawSName = _firstNonEmpty([
              od['storeName'],
              od['shopName'],
              od['merchantName'],
              _storeNameCache[oMerchantId],
              _storeNameCache[oDoc.id],
            ]);
            final sName = rawSName.isNotEmpty ? rawSName : 'Flash2Mart Store';
            final sAddr = _firstNonEmpty([
              od['storeAddress'],
              od['shopAddress'],
              od['merchantLocationAddress'],
              od['pickupAddress'],
              _storeAddressCache[oMerchantId],
              _storeAddressCache[oDoc.id],
            ]);
            final dAddr = (od['deliveryAddress'] ?? 'Nellore').toString();
            final sPt = _resolveStorePoint(od);
            final cPt = _resolveCustomerPoint(od);
            final double riderToStoreKm = _haversineKm(riderLatLng, sPt);
            final double storeToCustKm = _haversineKm(sPt, cPt);
            final bool canAccept = isOnline && !hasPickedUpOrder && myActiveOrders.length < 2;

            return Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.borderSubtle),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withAlpha(8),
                    blurRadius: 6,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.inventory_2_rounded, size: 13.5, color: Color(0xFFEA580C)),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              sName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w900, color: AppColors.primaryDark),
                            ),
                            if (sAddr.isNotEmpty)
                              Text(
                                sAddr,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w500, color: AppColors.textMuted),
                              ),
                          ],
                        ),
                      ),
                      Text(
                        '${riderToStoreKm.toStringAsFixed(1)} km',
                        style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: Color(0xFFEA580C)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 5),
                  Row(
                    children: [
                      const Icon(Icons.location_on_rounded, size: 13.5, color: AppColors.primaryEmerald),
                      const SizedBox(width: 5),
                      Expanded(
                        child: Text(
                          dAddr,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: AppColors.textMuted),
                        ),
                      ),
                      Text(
                        '${storeToCustKm.toStringAsFixed(1)} km',
                        style: const TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: AppColors.primaryEmerald),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  SizedBox(
                    width: double.infinity,
                    height: 30,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: canAccept ? AppColors.primaryEmerald : const Color(0xFFCBD5E1),
                        foregroundColor: Colors.white,
                        elevation: 0,
                        padding: EdgeInsets.zero,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                      onPressed: canAccept
                          ? () {
                              widget.onOrderAccepted?.call(oDoc.id);
                              _acceptPoolOrder(
                                context,
                                oDoc.id,
                                od,
                                myActiveOrders.length,
                                hasPickedUpOrder: hasPickedUpOrder,
                              );
                            }
                          : null,
                      child: Text(
                        isOnline ? 'ACCEPT' : 'OFFLINE',
                        style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w900, letterSpacing: 0.4),
                      ),
                    ),
                  ),
                ],
              ),
            );
          }

          return Container(
            color: Colors.white,
            child: RefreshIndicator(
              color: AppColors.primaryEmerald,
              onRefresh: _handleRefresh,
              child: LayoutBuilder(
                builder: (context, constraints) => SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: constraints.maxHeight),
                    child: Column(
                      children: [
                        summaryHeader(),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 14),
                          child: Container(
                            width: double.infinity,
                            constraints: BoxConstraints(minHeight: (constraints.maxHeight - 120).clamp(320.0, 560.0)),
                            padding: EdgeInsets.symmetric(horizontal: showSplitPool ? 10 : 20, vertical: showSplitPool ? 14 : 26),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF8FAFC),
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(color: AppColors.borderSubtle),
                            ),
                            child: showSplitPool
                                ? Row(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Expanded(
                                        flex: 4,
                                        child: Padding(
                                          padding: const EdgeInsets.only(top: 16, right: 8),
                                          child: buildRadarColumn(compact: true),
                                        ),
                                      ),
                                      Container(
                                        width: 1,
                                        height: (constraints.maxHeight - 160).clamp(260.0, 500.0),
                                        color: AppColors.borderSubtle,
                                      ),
                                      Expanded(
                                        flex: 6,
                                        child: Padding(
                                          padding: const EdgeInsets.only(left: 10),
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Row(
                                                children: [
                                                  Container(
                                                    width: 7,
                                                    height: 7,
                                                    decoration: const BoxDecoration(
                                                      color: AppColors.primaryEmerald,
                                                      shape: BoxShape.circle,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Text(
                                                    'ORDER POOL (${availableOrders.length})',
                                                    style: const TextStyle(
                                                      fontSize: 10.5,
                                                      fontWeight: FontWeight.w900,
                                                      color: AppColors.primaryDark,
                                                      letterSpacing: 0.5,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 10),
                                              ...availableOrders.map(buildPoolCard),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  )
                                : buildRadarColumn(compact: false),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          );
        }

        if (!widget.showAvailablePool) {
          final doc = list.first;
          final data = doc.data() as Map<String, dynamic>;
          final orderId = (data['orderId'] ?? doc.id).toString();
          final rawStatus = (data['orderStatus'] ?? data['status'] ?? 'Placed').toString();
          final merchantId = _firstNonEmpty([
            data['merchantId'],
            data['merchantUid'],
            data['vendorId'],
            data['storeId'],
          ]);
          _ensureStoreFromOrder(doc.id, data);
          final resolvedStoreName = _firstNonEmpty([
            data['storeName'],
            data['shopName'],
            data['merchantName'],
            _storeNameCache[merchantId],
            _storeNameCache[doc.id],
          ]);
          final storeName = resolvedStoreName.isNotEmpty ? resolvedStoreName : 'Flash2Mart Store';
          final storeAddress = _firstNonEmpty([
            data['storeAddress'],
            data['shopAddress'],
            data['merchantLocationAddress'],
            data['pickupAddress'],
            data['merchantAddress'],
            _storeAddressCache[merchantId],
            _storeAddressCache[doc.id],
          ]);
          final address = (data['deliveryAddress'] ?? 'Nellore, AP').toString();
          final custUid = (data['userId'] ?? data['customerId'] ?? '').toString().trim();
          if (custUid.isNotEmpty) _ensureCustomerLoaded(custUid);
          final cachedCust = _customerCache[custUid] ?? const <String, String>{};
          final rawCustName = _firstNonEmpty([
            data['customerName'],
            data['userName'],
            data['deliveryName'],
            cachedCust['name'],
          ]);
          final displayCustomerName = rawCustName.isNotEmpty ? rawCustName : 'Customer';
          final phone = _firstNonEmpty([
            data['userPhone'],
            data['customerPhone'],
            data['phone'],
            data['phoneNumber'],
            cachedCust['phone'],
          ]);
          final paymentMethod = (data['paymentMethod'] ?? 'COD').toString();
          final paymentStatus = (data['paymentStatus'] ?? '').toString().toLowerCase();
          final bool isCod = !paymentMethod.toUpperCase().contains('ONLINE') &&
              !paymentMethod.toUpperCase().contains('UPI') &&
              paymentStatus != 'paid';
          final grandTotal = ParseUtils.toDouble(data['grandTotal'] ?? data['totalAmount'] ?? data['itemTotal']);
          final otp = (data['deliveryOtp'] ?? '').toString();
          final List items = (data['items'] is List) ? data['items'] as List : [];

          final storeLatLng = _resolveStorePoint(data);
          final customerLatLng = _resolveCustomerPoint(data);

          final sLower = rawStatus.toLowerCase().replaceAll(' ', '_');
          final bool isStoreReachedOrLater = sLower == 'reached_store' ||
              sLower == 'picked_up' ||
              sLower == 'out_for_delivery' ||
              sLower == 'customer_location_reached';
          final bool isOutForDeliveryOrLater = sLower == 'picked_up' ||
              sLower == 'out_for_delivery' ||
              sLower == 'customer_location_reached';
          final bool isMerchantReady = data['merchantReady'] == true ||
              data['isReadyForPickup'] == true ||
              sLower == 'ready' ||
              sLower == 'ready_for_pickup' ||
              sLower == 'packed' ||
              sLower == 'packing_ready';

          final int pickedUpCount = myActiveOrders.where((d) {
            final m = d.data() as Map<String, dynamic>;
            return _isPickedUpStatus((m['orderStatus'] ?? m['status'] ?? '').toString());
          }).length;
          final int pickupOrderNum = pickedUpCount + 1;
          final int batchTotal = myActiveOrders.length > 1
              ? myActiveOrders.length
              : (data['isBatchedOrder'] == true ? 2 : 1);
          final int deliveryOrderNum = batchTotal > 1
              ? (myActiveOrders.length == 1 ? batchTotal : 1)
              : 1;

          String btnLabel = batchTotal > 1
              ? (pickupOrderNum == 1 ? 'Reached 1st pickup location' : 'Reached 2nd pickup location')
              : 'Reached pickup location';
          String nextStatus = 'REACHED_PICKUP';

          if (sLower == 'reached_store') {
            btnLabel = 'PICKUP COMPLETED';
            nextStatus = 'PICKUP_COMPLETED';
          } else if (sLower == 'picked_up' || sLower == 'out_for_delivery') {
            btnLabel = 'REACHED CUSTOMER LOCATION';
            nextStatus = 'REACHED_CUSTOMER';
          } else if (sLower == 'customer_location_reached') {
            btnLabel = batchTotal > 1 ? '$deliveryOrderNum DELIVERY COMPLETED' : 'DELIVERY COMPLETED';
            nextStatus = 'OTP';
          }

          // Distinct stage theme colors so each milestone feels visually distinct
          final Color stageColor;
          final Color stageBg;
          if (sLower == 'customer_location_reached') {
            stageColor = const Color(0xFF047857);
            stageBg = const Color(0xFFD1FAE5);
          } else if (isOutForDeliveryOrLater) {
            stageColor = AppColors.primaryEmerald;
            stageBg = const Color(0xFFECFDF5);
          } else if (sLower == 'reached_store') {
            stageColor = const Color(0xFF4F46E5);
            stageBg = const Color(0xFFEEF2FF);
          } else {
            stageColor = const Color(0xFFEA580C);
            stageBg = const Color(0xFFFFF7ED);
          }

          return Container(
            color: Colors.white,
            child: SafeArea(
              bottom: false,
              child: Column(
                children: [
                  // Ultra-Clean Top Bar: Back Arrow + 3-line Menu on Left, Floating Hover SOS & Help on Right
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Row(
                          children: [
                            if (widget.onBackToHome != null) ...[
                              Container(
                                decoration: BoxDecoration(
                                  color: Colors.white,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(color: AppColors.borderSubtle),
                                  boxShadow: [
                                    BoxShadow(color: Colors.black.withAlpha(14), blurRadius: 8, offset: const Offset(0, 2)),
                                  ],
                                ),
                                child: IconButton(
                                  tooltip: 'Back to Home',
                                  onPressed: widget.onBackToHome,
                                  icon: const Icon(Icons.arrow_back_rounded, size: 22, color: AppColors.primaryDark),
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            Container(
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: AppColors.borderSubtle),
                                boxShadow: [
                                  BoxShadow(color: Colors.black.withAlpha(14), blurRadius: 8, offset: const Offset(0, 2)),
                                ],
                              ),
                              child: IconButton(
                                tooltip: 'Task List',
                                onPressed: () => _showTaskListSheet(context, myActiveOrders),
                                icon: const Icon(Icons.menu_rounded, size: 24, color: AppColors.primaryDark),
                              ),
                            ),
                          ],
                        ),
                        Row(
                          children: [
                            Container(
                              decoration: BoxDecoration(
                                color: const Color(0xFFFEF2F2),
                                borderRadius: BorderRadius.circular(22),
                                border: Border.all(color: AppColors.accentRed.withAlpha(70)),
                                boxShadow: [
                                  BoxShadow(color: AppColors.accentRed.withAlpha(24), blurRadius: 10, offset: const Offset(0, 3)),
                                ],
                              ),
                              child: TextButton.icon(
                                style: TextButton.styleFrom(
                                  foregroundColor: AppColors.accentRed,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  minimumSize: Size.zero,
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
                                ),
                                onPressed: () => _showSosDialog(context),
                                icon: const Icon(Icons.emergency_rounded, size: 16),
                                label: const Text('SOS', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 12)),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              decoration: BoxDecoration(
                                color: Colors.white,
                                borderRadius: BorderRadius.circular(22),
                                border: Border.all(color: AppColors.borderSubtle),
                                boxShadow: [
                                  BoxShadow(color: Colors.black.withAlpha(18), blurRadius: 10, offset: const Offset(0, 3)),
                                ],
                              ),
                              child: TextButton.icon(
                                style: TextButton.styleFrom(
                                  foregroundColor: AppColors.primaryDark,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                  minimumSize: Size.zero,
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
                                ),
                                onPressed: () => _showReportIssueDialog(context, doc.id),
                                icon: const Icon(Icons.headset_mic_rounded, size: 16),
                                label: const Text('Help', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12)),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  Container(height: 2, color: stageColor.withAlpha(110)),
                Expanded(
                  child: RefreshIndicator(
                    color: stageColor,
                    onRefresh: _handleRefresh,
                    child: LayoutBuilder(
                      builder: (ctx, constraints) => SingleChildScrollView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(minHeight: constraints.maxHeight - 24),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  if (batchTotal > 1)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 10),
                                      child: Row(
                                        children: [
                                          Container(
                                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                            decoration: BoxDecoration(
                                              color: stageBg,
                                              borderRadius: BorderRadius.circular(8),
                                              border: Border.all(color: stageColor.withAlpha(90)),
                                            ),
                                            child: Text(
                                              allBatchPickedUp
                                                  ? 'Delivery $deliveryOrderNum of $batchTotal'
                                                  : 'Pickup $pickupOrderNum of $batchTotal',
                                              style: TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w900,
                                                color: stageColor,
                                              ),
                                            ),
                                          ),
                                          const Spacer(),
                                          Text(
                                            rawStatus.toUpperCase(),
                                            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: stageColor),
                                          ),
                                        ],
                                      ),
                                    ),
                                  if (!isOutForDeliveryOrLater) ...[
                                    Container(
                                      width: double.infinity,
                                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                                      margin: const EdgeInsets.only(bottom: 14),
                                      decoration: BoxDecoration(
                                        color: isMerchantReady ? const Color(0xFFD1FAE5) : const Color(0xFFFEF3C7),
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Row(
                                        mainAxisAlignment: MainAxisAlignment.center,
                                        children: [
                                          Icon(
                                            isMerchantReady ? Icons.check_circle_rounded : Icons.hourglass_top_rounded,
                                            size: 16,
                                            color: isMerchantReady ? const Color(0xFF047857) : const Color(0xFFB45309),
                                          ),
                                          const SizedBox(width: 6),
                                          Text(
                                            isMerchantReady ? 'Ready for pickup!' : 'Order preparing at store...',
                                            style: TextStyle(
                                              fontWeight: FontWeight.w900,
                                              fontSize: 13,
                                              color: isMerchantReady ? const Color(0xFF047857) : const Color(0xFFB45309),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (isStoreReachedOrLater) ...[
                                      _buildHighlightedOrderId(orderId),
                                      const SizedBox(height: 14),
                                    ],
                                    const Text(
                                      'PICKUP ADDRESS',
                                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: AppColors.textMuted, letterSpacing: 0.7),
                                    ),
                                    const SizedBox(height: 6),
                                    Row(
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.all(7),
                                          decoration: BoxDecoration(
                                            color: stageBg,
                                            borderRadius: BorderRadius.circular(10),
                                          ),
                                          child: Icon(Icons.inventory_2_rounded, size: 20, color: stageColor),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: Text(
                                            storeName,
                                            style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w900, color: AppColors.primaryDark),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 5),
                                    Text(
                                      storeAddress.isNotEmpty ? storeAddress : 'Store pickup location',
                                      style: const TextStyle(fontSize: 13.5, color: AppColors.textDark, height: 1.4),
                                    ),
                                    const SizedBox(height: 14),
                                    Row(
                                      children: [
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            foregroundColor: AppColors.primaryDark,
                                            side: const BorderSide(color: AppColors.borderSubtle, width: 1.3),
                                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                          ),
                                          onPressed: () => _callMerchant(context, data),
                                          icon: Icon(Icons.call_rounded, size: 18, color: stageColor),
                                          label: const Text('Call', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5)),
                                        ),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: ElevatedButton.icon(
                                            style: ElevatedButton.styleFrom(
                                              backgroundColor: const Color(0xFF2563EB),
                                              foregroundColor: Colors.white,
                                              elevation: 0,
                                              padding: const EdgeInsets.symmetric(vertical: 13),
                                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                            ),
                                            onPressed: () => _openSmartOrderMap(data, false, storeLatLng, customerLatLng),
                                            icon: const Icon(Icons.map_rounded, size: 22),
                                            label: const Text(
                                              'MAPS',
                                              style: TextStyle(fontWeight: FontWeight.w900, fontSize: 14.5, letterSpacing: 0.5),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (isStoreReachedOrLater && items.isNotEmpty) ...[
                                      ..._buildOrderItemsSection(items),
                                    ],
                                  ] else ...[
                                    // After pickup completed: hide pickup details and show ONLY Delivery details
                                    Container(
                                      width: double.infinity,
                                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                      margin: const EdgeInsets.only(bottom: 12),
                                      decoration: BoxDecoration(
                                        color: isCod ? const Color(0xFFFEF2F2) : stageBg,
                                        borderRadius: BorderRadius.circular(10),
                                      ),
                                      child: Row(
                                        mainAxisAlignment: MainAxisAlignment.center,
                                        children: [
                                          Icon(
                                            isCod ? Icons.payments_rounded : Icons.verified_rounded,
                                            size: 20,
                                            color: isCod ? AppColors.accentRed : stageColor,
                                          ),
                                          const SizedBox(width: 8),
                                          Text(
                                            isCod
                                                ? 'COD COLLECT: ₹${grandTotal.toStringAsFixed(0)}'
                                                : 'PAID ONLINE ($paymentMethod) • ₹0',
                                            style: TextStyle(
                                              fontWeight: FontWeight.w900,
                                              fontSize: 14,
                                              color: isCod ? AppColors.accentRed : stageColor,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    _buildHighlightedOrderId(orderId),
                                    const SizedBox(height: 14),
                                    const Text(
                                      'DELIVERY ADDRESS',
                                      style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: AppColors.textMuted, letterSpacing: 0.6),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      address,
                                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: AppColors.primaryDark, height: 1.4),
                                    ),
                                    const SizedBox(height: 14),
                                    Row(
                                      children: [
                                        CircleAvatar(
                                          radius: 20,
                                          backgroundColor: stageBg,
                                          child: Icon(Icons.person_rounded, color: stageColor, size: 22),
                                        ),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              const Text(
                                                'Customer Details',
                                                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppColors.textMuted),
                                              ),
                                              Text(
                                                displayCustomerName,
                                                style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w900, color: AppColors.primaryDark),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 12),
                                    Row(
                                      children: [
                                        OutlinedButton.icon(
                                          style: OutlinedButton.styleFrom(
                                            foregroundColor: stageColor,
                                            side: BorderSide(color: stageColor, width: 1.3),
                                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                          ),
                                          onPressed: () => _callCustomer(context, data, phone),
                                          icon: const Icon(Icons.call_rounded, size: 18),
                                          label: const Text('Call', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5)),
                                        ),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: ElevatedButton.icon(
                                            style: ElevatedButton.styleFrom(
                                              backgroundColor: const Color(0xFF2563EB),
                                              foregroundColor: Colors.white,
                                              elevation: 0,
                                              padding: const EdgeInsets.symmetric(vertical: 13),
                                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                                            ),
                                            onPressed: () => _openSmartOrderMap(data, true, storeLatLng, customerLatLng),
                                            icon: const Icon(Icons.map_rounded, size: 22),
                                            label: const Text(
                                              'CUSTOMER MAP',
                                              style: TextStyle(fontWeight: FontWeight.w900, fontSize: 14.5, letterSpacing: 0.5),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    if (items.isNotEmpty) ...[
                                      ..._buildOrderItemsSection(items),
                                    ],
                                  ],
                                ],
                              ),
                              // Before pickup completed: compact small Delivery Details pushed to bottom edge
                              if (!isOutForDeliveryOrLater)
                                Container(
                                  width: double.infinity,
                                  margin: const EdgeInsets.only(top: 16),
                                  padding: const EdgeInsets.only(top: 10),
                                  decoration: const BoxDecoration(
                                    border: Border(top: BorderSide(color: AppColors.borderSubtle)),
                                  ),
                                  child: Row(
                                    children: [
                                      const Icon(Icons.location_on_outlined, size: 15, color: AppColors.textMuted),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              'DELIVERY: $displayCustomerName',
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: AppColors.textDark),
                                            ),
                                            Text(
                                              address,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: const TextStyle(fontSize: 10.5, color: AppColors.textMuted),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      TextButton.icon(
                                        style: TextButton.styleFrom(
                                          foregroundColor: AppColors.primaryEmerald,
                                          backgroundColor: AppColors.primaryLight,
                                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                          minimumSize: Size.zero,
                                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                        ),
                                        onPressed: () => _callCustomer(context, data, phone),
                                        icon: const Icon(Icons.call_rounded, size: 13),
                                        label: const Text('Call', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 11)),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                SafeArea(
                  top: false,
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      border: Border(top: BorderSide(color: stageColor.withAlpha(70))),
                    ),
                    child: SizedBox(
                      width: double.infinity,
                      height: 52,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: stageColor,
                          foregroundColor: Colors.white,
                          elevation: 0,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        ),
                          onPressed: () {
                            if (nextStatus == 'REACHED_PICKUP') {
                              _handleReachedPickupLocation(context, doc.id, storeName, storeLatLng, riderLatLng);
                            } else if (nextStatus == 'PICKUP_COMPLETED') {
                              _confirmPickupCompleted(context, doc.id, storeName, storeLatLng, riderLatLng, items.length, isCod, grandTotal, pickupOrderNum: pickupOrderNum);
                            } else if (nextStatus == 'REACHED_CUSTOMER') {
                              final custInst = (data['deliveryInstructions'] ?? data['instructions'] ?? data['note'] ?? data['customerNote'] ?? '').toString();
                              _handleReachedCustomerLocation(
                                context,
                                doc.id,
                                orderId,
                                customerLatLng,
                                riderLatLng,
                                isCod: isCod,
                                grandTotal: grandTotal,
                                instructions: custInst,
                                deliveryOrderNum: deliveryOrderNum,
                                batchTotal: batchTotal,
                              );
                            } else if (nextStatus == 'OTP') {
                              final orderPayout = ParseUtils.toDouble(data['riderPayout'] ?? data['deliveryFee'], 35.0);
                              final batchWithId = (data['batchedWithOrderId'] ?? '').toString();
                              _openDeliveryCompletionScreen(
                                context,
                                docId: doc.id,
                                orderId: orderId,
                                expectedOtp: otp,
                                isCod: isCod,
                                grandTotal: grandTotal,
                                currentOrderPayout: orderPayout,
                                deliveryOrderNum: deliveryOrderNum,
                                batchTotal: batchTotal,
                                batchWithOrderId: batchWithId,
                              );
                            }
                          },
                          child: Text(
                            btnLabel,
                            style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 15),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        return RefreshIndicator(
          color: AppColors.primaryEmerald,
          onRefresh: _handleRefresh,
          child: Column(
            children: [
              summaryHeader(),
              Expanded(
                child: ListView.builder(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
                  itemCount: (!widget.showAvailablePool && list.isNotEmpty) ? 1 : list.length,
            itemBuilder: (context, idx) {
              final doc = list[idx];
              final data = doc.data() as Map<String, dynamic>;
              final orderId = (data['orderId'] ?? doc.id).toString();
              final rawStatus = (data['orderStatus'] ?? data['status'] ?? 'Placed').toString();
              final cardMerchantId = _firstNonEmpty([
                data['merchantId'],
                data['merchantUid'],
                data['vendorId'],
                data['storeId'],
              ]);
              _ensureStoreFromOrder(doc.id, data);
              final storeName = _firstNonEmpty([
                data['storeName'],
                data['shopName'],
                data['merchantName'],
                _storeNameCache[cardMerchantId],
                _storeNameCache[doc.id],
              ]);
              final displayStoreName = storeName.isNotEmpty ? storeName : 'Flash2Mart Store';
              final displayStoreAddress = _firstNonEmpty([
                data['storeAddress'],
                data['shopAddress'],
                data['merchantLocationAddress'],
                data['pickupAddress'],
                _storeAddressCache[cardMerchantId],
                _storeAddressCache[doc.id],
              ]);
              final address = (data['deliveryAddress'] ?? 'Nellore, AP').toString();
              final custUid = (data['userId'] ?? data['customerId'] ?? '').toString().trim();
              if (!widget.showAvailablePool && custUid.isNotEmpty) {
                _ensureCustomerLoaded(custUid);
              }
              final cachedCust = _customerCache[custUid] ?? const <String, String>{};
              final rawCustName = (data['customerName'] ?? data['userName'] ?? data['deliveryName'] ?? cachedCust['name'] ?? '').toString().trim();
              final displayCustomerName = rawCustName.isNotEmpty ? rawCustName : 'Customer';
              final rawPhone = (data['userPhone'] ?? data['customerPhone'] ?? cachedCust['phone'] ?? '').toString().trim();
              final phone = rawPhone;
              final paymentMethod = (data['paymentMethod'] ?? 'COD').toString();
              final paymentStatus = (data['paymentStatus'] ?? '').toString().toLowerCase();
              final bool isCod = !paymentMethod.toUpperCase().contains('ONLINE') &&
                  !paymentMethod.toUpperCase().contains('UPI') &&
                  paymentStatus != 'paid';
              final grandTotal = ParseUtils.toDouble(data['grandTotal'] ?? data['totalAmount'] ?? data['itemTotal']);
              final otp = (data['deliveryOtp'] ?? '').toString();
              final bool isBatched = data['isBatchedOrder'] == true || (!widget.showAvailablePool && myActiveOrders.length > 1);
              final List items = (data['items'] is List) ? data['items'] as List : [];

              LatLng storeLatLng = _extractPoint(
                data['storeLocation'] ?? data['merchantLocation'],
                const LatLng(0, 0),
              );
              if (storeLatLng.latitude == 0) {
                final sLat = ParseUtils.toDouble(data['storeLat'] ?? data['merchantLat']);
                final sLng = ParseUtils.toDouble(data['storeLng'] ?? data['merchantLng']);
                storeLatLng = (sLat != 0 && sLng != 0) ? LatLng(sLat, sLng) : const LatLng(14.4485, 79.9890);
              }
              LatLng customerLatLng = _extractPoint(
                data['customerLocation'] ?? data['deliveryLocation'],
                const LatLng(0, 0),
              );
              if (customerLatLng.latitude == 0) {
                final cLat = ParseUtils.toDouble(data['customerLat'] ?? data['latitude']);
                final cLng = ParseUtils.toDouble(data['customerLng'] ?? data['longitude']);
                customerLatLng = (cLat != 0 && cLng != 0) ? LatLng(cLat, cLng) : const LatLng(14.4328, 79.9772);
              }

              final sLower = rawStatus.toLowerCase().replaceAll(' ', '_');
              final bool isStoreReachedOrLater = sLower == 'reached_store' ||
                  sLower == 'picked_up' ||
                  sLower == 'out_for_delivery' ||
                  sLower == 'customer_location_reached';
              final bool isOutForDeliveryOrLater = sLower == 'picked_up' ||
                  sLower == 'out_for_delivery' ||
                  sLower == 'customer_location_reached';

              final bool isMerchantReady = data['merchantReady'] == true ||
                  data['isReadyForPickup'] == true ||
                  sLower == 'ready' ||
                  sLower == 'ready_for_pickup' ||
                  sLower == 'packed' ||
                  sLower == 'packing_ready';

              final int pickedUpCount = myActiveOrders.where((d) {
                final m = d.data() as Map<String, dynamic>;
                return _isPickedUpStatus((m['orderStatus'] ?? m['status'] ?? '').toString());
              }).length;
              final int pickupOrderNum = pickedUpCount + 1;
              final int batchTotal = myActiveOrders.length > 1
                  ? myActiveOrders.length
                  : (data['isBatchedOrder'] == true ? 2 : 1);
              final int deliveryOrderNum = batchTotal > 1
                  ? (myActiveOrders.length == 1 ? batchTotal : 1)
                  : 1;

              String btnLabel = (!widget.showAvailablePool && batchTotal > 1)
                  ? (pickupOrderNum == 1 ? 'Reached 1st pickup location' : 'Reached 2nd pickup location')
                  : 'Reached pickup location';
              String nextStatus = 'REACHED_PICKUP';

              if (sLower == 'reached_store') {
                btnLabel = 'PICKUP COMPLETED';
                nextStatus = 'PICKUP_COMPLETED';
              } else if (sLower == 'picked_up' || sLower == 'out_for_delivery') {
                btnLabel = 'REACHED CUSTOMER LOCATION';
                nextStatus = 'REACHED_CUSTOMER';
              } else if (sLower == 'customer_location_reached') {
                btnLabel = batchTotal > 1
                    ? '$deliveryOrderNum DELIVERY COMPLETED'
                    : 'DELIVERY COMPLETED';
                nextStatus = 'OTP';
              }

              return Card(
                margin: const EdgeInsets.only(bottom: 14),
                color: Colors.white,
                elevation: 1,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(color: isBatched ? AppColors.accentIndigo : AppColors.borderSubtle, width: isBatched ? 1.4 : 1),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [

                      if (!widget.showAvailablePool && !isOutForDeliveryOrLater)
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          margin: const EdgeInsets.only(bottom: 10),
                          decoration: BoxDecoration(
                            color: isMerchantReady ? const Color(0xFFD1FAE5) : const Color(0xFFFEF3C7),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                isMerchantReady ? Icons.check_circle_rounded : Icons.hourglass_top_rounded,
                                size: 16,
                                color: isMerchantReady ? const Color(0xFF047857) : const Color(0xFFB45309),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                isMerchantReady ? 'Ready for pickup!' : 'Order preparing at store...',
                                style: TextStyle(
                                  fontWeight: FontWeight.w900,
                                  fontSize: 13,
                                  color: isMerchantReady ? const Color(0xFF047857) : const Color(0xFFB45309),
                                ),
                              ),
                            ],
                          ),
                        ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Expanded(
                            child: Wrap(
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                if (widget.showAvailablePool || isStoreReachedOrLater)
                                  _buildHighlightedOrderId(orderId),
                                if (!widget.showAvailablePool && batchTotal > 1)
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                                    decoration: BoxDecoration(
                                      color: allBatchPickedUp ? AppColors.accentIndigo : const Color(0xFFFFEDD5),
                                      borderRadius: BorderRadius.circular(6),
                                      border: allBatchPickedUp ? null : Border.all(color: const Color(0xFFEA580C)),
                                    ),
                                    child: Text(
                                      allBatchPickedUp
                                          ? 'Delivery $deliveryOrderNum of $batchTotal'
                                          : 'Pickup $pickupOrderNum of $batchTotal',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w900,
                                        color: allBatchPickedUp ? Colors.white : const Color(0xFFEA580C),
                                      ),
                                    ),
                                  )
                                else if (isBatched)
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(color: AppColors.accentIndigoLight, borderRadius: BorderRadius.circular(6)),
                                    child: const Text('BATCHED', style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w900, color: AppColors.accentIndigo)),
                                  ),
                              ],
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(color: AppColors.primaryLight, borderRadius: BorderRadius.circular(8)),
                            child: Text(rawStatus.toUpperCase(),
                                style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w900, color: AppColors.primaryEmerald)),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),

                      if (!widget.showAvailablePool && isOutForDeliveryOrLater)
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                          margin: const EdgeInsets.only(bottom: 10),
                          decoration: BoxDecoration(
                            color: isCod ? const Color(0xFFFEF2F2) : AppColors.primaryLight,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: isCod ? AppColors.accentRed : AppColors.primaryEmerald,
                              width: 1.3,
                            ),
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                isCod ? Icons.payments_rounded : Icons.verified_rounded,
                                size: 20,
                                color: isCod ? AppColors.accentRed : AppColors.primaryEmerald,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                isCod
                                    ? 'COD COLLECT: ₹${grandTotal.toStringAsFixed(0)}'
                                    : 'PAID ONLINE ($paymentMethod) • ₹0',
                                style: TextStyle(
                                  fontWeight: FontWeight.w900,
                                  fontSize: 14,
                                  color: isCod ? AppColors.accentRed : AppColors.primaryEmerald,
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (!widget.showAvailablePool) ...[
                        Builder(builder: (_) {
                          final targetPt = isOutForDeliveryOrLater ? customerLatLng : storeLatLng;
                          final distM = (_haversineKm(riderLatLng, targetPt) * 1000).round();
                          final within100 = distM <= 100;
                          return Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                            decoration: BoxDecoration(
                              color: within100 ? AppColors.primaryLight : const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.near_me_rounded,
                                  size: 14,
                                  color: within100 ? AppColors.primaryEmerald : AppColors.textMuted,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  '${distM}m from ${isOutForDeliveryOrLater ? 'Customer' : 'Store'}${within100 ? ' (Within 100m ✓)' : ''}',
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                    color: within100 ? AppColors.primaryEmerald : AppColors.textMuted,
                                  ),
                                ),
                              ],
                            ),
                          );
                        }),
                      ],

                      if (!widget.showAvailablePool) ...[
                        InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () {
                            setState(() {
                              if (_expandedMapIds.contains(doc.id)) {
                                _expandedMapIds.remove(doc.id);
                              } else {
                                _expandedMapIds.add(doc.id);
                              }
                            });
                          },
                          child: Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF1F5F9),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: AppColors.borderSubtle),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Row(
                                  children: [
                                    Icon(Icons.map_outlined, size: 16, color: AppColors.accentBlue),
                                    SizedBox(width: 6),
                                    Text(
                                      'Mini Route Map (Battery Saver: Tap to View)',
                                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppColors.primaryDark),
                                    ),
                                  ],
                                ),
                                Icon(
                                  _expandedMapIds.contains(doc.id)
                                      ? Icons.keyboard_arrow_up_rounded
                                      : Icons.keyboard_arrow_down_rounded,
                                  size: 20,
                                  color: AppColors.textMuted,
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (_expandedMapIds.contains(doc.id)) ...[
                          ClipRRect(
                            borderRadius: BorderRadius.circular(12),
                            child: SizedBox(
                              height: 145,
                              child: FlutterMap(
                                key: ValueKey('order_map_${doc.id}'),
                                options: MapOptions(initialCenter: storeLatLng, initialZoom: 13.2),
                                children: [
                                  TileLayer(
                                    urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                                    userAgentPackageName: 'com.flash2mart.delivery',
                                  ),
                                  PolylineLayer(
                                    polylines: [
                                      Polyline(points: [riderLatLng, storeLatLng, customerLatLng], strokeWidth: 3.5, color: AppColors.primaryEmerald),
                                    ],
                                  ),
                                  MarkerLayer(
                                    markers: [
                                      Marker(point: riderLatLng, width: 32, height: 32, child: _pin(Icons.delivery_dining_rounded, AppColors.primaryEmerald)),
                                      Marker(point: storeLatLng, width: 32, height: 32, child: _pin(Icons.storefront_rounded, AppColors.accentIndigo)),
                                      Marker(point: customerLatLng, width: 32, height: 32, child: _pin(Icons.location_on_rounded, AppColors.accentRed)),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                        ],
                      ],

                      Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '🏪 Pickup: $displayStoreName',
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13.5),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  displayStoreAddress.isNotEmpty
                                      ? displayStoreAddress
                                      : 'Store pickup location',
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 11.5, color: AppColors.textMuted),
                                ),
                              ],
                            ),
                          ),
                          if (!widget.showAvailablePool)
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                minimumSize: Size.zero,
                                backgroundColor: AppColors.accentIndigoLight,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                              ),
                              onPressed: () => _callMerchant(context, data),
                              icon: const Icon(Icons.call_rounded, size: 15, color: AppColors.accentIndigo),
                              label: const Text('Call Store', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: AppColors.accentIndigo)),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text('📍 Drop: $address', style: const TextStyle(fontSize: 12, color: AppColors.textMuted)),
                      if (!widget.showAvailablePool && isStoreReachedOrLater) ...[
                        const SizedBox(height: 10),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF8FAFC),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: AppColors.borderSubtle),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const CircleAvatar(
                                radius: 20,
                                backgroundColor: AppColors.primaryLight,
                                child: Icon(Icons.person_rounded, color: AppColors.primaryEmerald, size: 22),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      'Customer Details',
                                      style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w800, color: AppColors.textMuted),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      displayCustomerName,
                                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w900, color: AppColors.primaryDark),
                                    ),
                                    const SizedBox(height: 6),
                                    ElevatedButton.icon(
                                      style: ElevatedButton.styleFrom(
                                        backgroundColor: AppColors.primaryEmerald,
                                        foregroundColor: Colors.white,
                                        elevation: 0,
                                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                                        minimumSize: Size.zero,
                                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                      ),
                                      onPressed: () {
                                        if (phone.isNotEmpty) {
                                          _callPhone(phone);
                                        } else {
                                          ScaffoldMessenger.of(context).showSnackBar(
                                            const SnackBar(content: Text('Customer phone number not available.')),
                                          );
                                        }
                                      },
                                      icon: const Icon(Icons.call_rounded, size: 15),
                                      label: const Text('Call', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],

                      if (items.isNotEmpty && !widget.showAvailablePool && isStoreReachedOrLater) ...[
                        const SizedBox(height: 8),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(9),
                          decoration: BoxDecoration(
                            color: AppColors.bgLight,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: AppColors.borderSubtle),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('📦 Order Details (${items.length} items)',
                                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 11.5, color: AppColors.textDark)),
                              const SizedBox(height: 4),
                              ...items.map((item) {
                                final m = (item is Map) ? item : <String, dynamic>{};
                                final name = (m['name'] ?? m['title'] ?? 'Item').toString();
                                final qty = ParseUtils.toInt(m['qty'] ?? m['quantity'], 1);
                                return Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 1.5),
                                  child: Text('• $qty x $name', style: const TextStyle(fontSize: 11.5, color: AppColors.textMuted)),
                                );
                              }),
                            ],
                          ),
                        ),
                      ],

                      const SizedBox(height: 6),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                              minimumSize: Size.zero,
                            ),
                            onPressed: () => _callMerchant(context, data),
                            icon: const Icon(Icons.store_rounded, size: 16, color: AppColors.accentIndigo),
                            label: const Text('Store', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: AppColors.accentIndigo)),
                          ),
                          if (phone.isNotEmpty)
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                minimumSize: Size.zero,
                              ),
                              onPressed: () => _callPhone(phone),
                              icon: const Icon(Icons.call_rounded, color: AppColors.primaryEmerald, size: 16),
                              label: const Text('Customer', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: AppColors.primaryEmerald)),
                            ),
                          if (!widget.showAvailablePool)
                            TextButton.icon(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                minimumSize: Size.zero,
                              ),
                              onPressed: () => _showReportIssueDialog(context, doc.id),
                              icon: const Icon(Icons.report_problem_outlined, color: AppColors.accentRed, size: 16),
                              label: const Text('Issue', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: AppColors.accentRed)),
                            ),
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                              minimumSize: Size.zero,
                            ),
                            onPressed: () => _openSmartOrderMap(
                              data,
                              isOutForDeliveryOrLater,
                              storeLatLng,
                              customerLatLng,
                            ),
                            icon: const Icon(Icons.directions_rounded, color: AppColors.accentBlue, size: 18),
                            label: Text(
                              isOutForDeliveryOrLater ? 'Customer Map' : 'Store Map',
                              style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold, color: AppColors.accentBlue),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: widget.showAvailablePool
                                ? (hasPickedUpOrder || myActiveOrders.length >= 2 ? Colors.grey.shade400 : AppColors.accentIndigo)
                                : (nextStatus == 'REACHED_PICKUP' ? const Color(0xFFEA580C) : AppColors.primaryEmerald),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                          ),
                          onPressed: (widget.showAvailablePool && (hasPickedUpOrder || myActiveOrders.length >= 2))
                              ? null
                              : () {
                            if (widget.showAvailablePool) {
                              _acceptPoolOrder(context, doc.id, data, myActiveOrders.length, hasPickedUpOrder: hasPickedUpOrder);
                            } else if (nextStatus == 'REACHED_PICKUP') {
                              _handleReachedPickupLocation(context, doc.id, storeName, storeLatLng, riderLatLng);
                            } else if (nextStatus == 'PICKUP_COMPLETED') {
                              _confirmPickupCompleted(context, doc.id, storeName, storeLatLng, riderLatLng, items.length, isCod, grandTotal, pickupOrderNum: pickupOrderNum);
                            } else if (nextStatus == 'REACHED_CUSTOMER') {
                              final custInst = (data['deliveryInstructions'] ?? data['instructions'] ?? data['note'] ?? data['customerNote'] ?? '').toString();
                              _handleReachedCustomerLocation(
                                context,
                                doc.id,
                                orderId,
                                customerLatLng,
                                riderLatLng,
                                isCod: isCod,
                                grandTotal: grandTotal,
                                instructions: custInst,
                                deliveryOrderNum: deliveryOrderNum,
                                batchTotal: batchTotal,
                              );
                            } else if (nextStatus == 'OTP') {
                              final orderPayout = ParseUtils.toDouble(data['riderPayout'] ?? data['deliveryFee'], 35.0);
                              final batchWithId = (data['batchedWithOrderId'] ?? '').toString();
                              _openDeliveryCompletionScreen(
                                context,
                                docId: doc.id,
                                orderId: orderId,
                                expectedOtp: otp,
                                isCod: isCod,
                                grandTotal: grandTotal,
                                currentOrderPayout: orderPayout,
                                deliveryOrderNum: deliveryOrderNum,
                                batchTotal: batchTotal,
                                batchWithOrderId: batchWithId,
                              );
                            }
                          },
                          child: Text(
                            widget.showAvailablePool ? 'ACCEPT ORDER' : btnLabel,
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),

      ],
    ),
  );
},
    );
  }

  void _showTaskListSheet(BuildContext context, List<QueryDocumentSnapshot> activeOrders) {
    for (final o in activeOrders) {
      final d = o.data() as Map<String, dynamic>;
      final cUid = (d['userId'] ?? d['customerId'] ?? '').toString().trim();
      if (cUid.isNotEmpty) _ensureCustomerLoaded(cUid);
    }
    showGeneralDialog(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Task List',
      barrierColor: Colors.black54,
      transitionDuration: const Duration(milliseconds: 240),
      transitionBuilder: (ctx, anim, _, child) {
        final offsetAnim = Tween<Offset>(begin: const Offset(-1, 0), end: Offset.zero).animate(
          CurvedAnimation(parent: anim, curve: Curves.easeOutCubic),
        );
        return SlideTransition(position: offsetAnim, child: child);
      },
      pageBuilder: (ctx, _, _) => Align(
        alignment: Alignment.centerLeft,
        child: Material(
          color: Colors.white,
          child: SizedBox(
            width: MediaQuery.of(ctx).size.width * 0.80,
            height: double.infinity,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 18, 22),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Task List', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: AppColors.primaryDark)),
                        IconButton(
                          onPressed: () => Navigator.pop(ctx),
                          icon: const Icon(Icons.close_rounded, color: AppColors.textMuted),
                        ),
                      ],
                    ),
                    const Divider(height: 20, color: AppColors.borderSubtle),
                    Expanded(
                      child: ListView.separated(
                        itemCount: activeOrders.length,
                        separatorBuilder: (_, _) => const Divider(height: 28, color: AppColors.borderSubtle),
                        itemBuilder: (_, i) {
                          final d = activeOrders[i].data() as Map<String, dynamic>;
                          final sName = (d['storeName'] ?? 'Store').toString();
                          final cUid = (d['userId'] ?? d['customerId'] ?? '').toString().trim();
                          final cached = _customerCache[cUid] ?? const <String, String>{};
                          final cName = _firstNonEmpty([d['customerName'], d['userName'], d['deliveryName'], cached['name'], 'Customer']);
                          final rawS = (d['orderStatus'] ?? d['status'] ?? '').toString();
                          final picked = _isPickedUpStatus(rawS);
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (activeOrders.length > 1)
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 8),
                                  child: Text(
                                    'ORDER ${i + 1} OF ${activeOrders.length}',
                                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: AppColors.accentIndigo, letterSpacing: 0.5),
                                  ),
                                ),
                              Row(
                                children: [
                                  Icon(
                                    picked ? Icons.check_circle_rounded : Icons.storefront_rounded,
                                    color: picked ? AppColors.primaryEmerald : const Color(0xFFEA580C),
                                    size: 22,
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        const Text('Pickup from', style: TextStyle(fontSize: 11, color: AppColors.textMuted, fontWeight: FontWeight.w600)),
                                        Text(sName, style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: AppColors.primaryDark)),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                              Container(
                                margin: const EdgeInsets.only(left: 10, top: 3, bottom: 3),
                                width: 2,
                                height: 28,
                                color: picked ? AppColors.primaryEmerald : AppColors.borderSubtle,
                              ),
                              Row(
                                children: [
                                  const Icon(Icons.location_on_rounded, color: AppColors.accentRed, size: 22),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        const Text('Deliver to', style: TextStyle(fontSize: 11, color: AppColors.textMuted, fontWeight: FontWeight.w600)),
                                        Text(cName.isNotEmpty ? cName : 'Customer', style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: AppColors.primaryDark)),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _showSosDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: const Row(
          children: [
            Icon(Icons.emergency_rounded, color: AppColors.accentRed, size: 28),
            SizedBox(width: 8),
            Text('Emergency SOS', style: TextStyle(fontWeight: FontWeight.w900, color: AppColors.accentRed)),
          ],
        ),
        content: const Text(
          'Need immediate emergency assistance? Tap below to call Emergency Services (112).',
          style: TextStyle(fontSize: 13.5),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('CANCEL')),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.accentRed, foregroundColor: Colors.white),
            onPressed: () {
              Navigator.pop(ctx);
              _callPhone('112');
            },
            icon: const Icon(Icons.call_rounded, size: 18),
            label: const Text('CALL 112', style: TextStyle(fontWeight: FontWeight.w900)),
          ),
        ],
      ),
    );
  }

  Widget _buildHighlightedOrderId(String orderId) {
    final clean = orderId.trim();
    if (clean.length <= 4) {
      return Text(
        '#$clean',
        style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 19, color: Colors.black),
      );
    }
    final prefix = clean.substring(0, clean.length - 4);
    final last4 = clean.substring(clean.length - 4);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: const Color(0xFFF1F5F9),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.primaryDark.withAlpha(45)),
      ),
      child: RichText(
        text: TextSpan(
          children: [
            TextSpan(
              text: 'Order #$prefix',
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: AppColors.textMuted),
            ),
            TextSpan(
              text: last4,
              style: const TextStyle(
                fontSize: 19,
                fontWeight: FontWeight.w900,
                color: Colors.black,
                letterSpacing: 1.0,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _pin(IconData icon, Color color) {
    return Container(
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 2),
      ),
      child: Icon(icon, color: Colors.white, size: 17),
    );
  }

  List<Widget> _buildOrderItemsSection(List items) {
    int totalUnits = 0;
    for (final item in items) {
      final m = (item is Map) ? item : <String, dynamic>{};
      totalUnits += ParseUtils.toInt(m['qty'] ?? m['quantity'], 1);
    }
    final String headerText = totalUnits > items.length
        ? 'ORDER ITEMS (${items.length} • $totalUnits units total)'
        : 'ORDER ITEMS (${items.length})';

    return [
      const Padding(
        padding: EdgeInsets.symmetric(vertical: 14),
        child: Divider(height: 1, color: AppColors.borderSubtle),
      ),
      Text(
        headerText,
        style: const TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w900,
          color: AppColors.textMuted,
          letterSpacing: 0.5,
        ),
      ),
      const SizedBox(height: 8),
      ...items.map((item) {
        final m = (item is Map) ? item : <String, dynamic>{};
        final name = (m['name'] ?? m['title'] ?? 'Item').toString().trim();
        final qty = ParseUtils.toInt(m['qty'] ?? m['quantity'], 1);
        final unitRaw = (m['unit'] ?? m['weight'] ?? m['packSize'] ?? m['variant'] ?? m['measure'] ?? '').toString().trim();
        final bool hasUnit = unitRaw.isNotEmpty && unitRaw.toLowerCase() != 'null';

        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: const Color(0xFFECFDF5),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: const Color(0xFFA7F3D0)),
                ),
                child: Text(
                  '${qty}x',
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w900,
                    color: Color(0xFF047857),
                  ),
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  name.isNotEmpty ? name : 'Item',
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.primaryDark,
                  ),
                ),
              ),
              if (hasUnit) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: Text(
                    unitRaw,
                    style: const TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: Color(0xFF334155),
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      }),
    ];
  }
}


class _RadarPulsePainter extends CustomPainter {
  final bool isActive;
  final Color color;

  const _RadarPulsePainter({
    required this.isActive,
    required this.color,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final maxRadius = size.width / 2;
    final baseColor = isActive ? color : const Color(0xFF94A3B8);

    final ringAlphas = isActive ? [130, 85, 50] : [75, 50, 30];
    final ringFractions = [0.50, 0.74, 0.98];

    for (int i = 0; i < 3; i++) {
      final ringPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = i == 0 ? 1.8 : 1.3
        ..color = baseColor.withAlpha(ringAlphas[i]);
      canvas.drawCircle(center, maxRadius * ringFractions[i], ringPaint);
    }

    if (isActive) {
      final glowPaint = Paint()
        ..shader = RadialGradient(
          colors: [color.withAlpha(55), color.withAlpha(0)],
        ).createShader(Rect.fromCircle(center: center, radius: maxRadius));
      canvas.drawCircle(center, maxRadius * 0.96, glowPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _RadarPulsePainter oldDelegate) {
    return oldDelegate.isActive != isActive || oldDelegate.color != color;
  }
}


class _DeliveryCompletionScreen extends StatefulWidget {
  final String docId;
  final String orderId;
  final String expectedOtp;
  final bool isCod;
  final double grandTotal;
  final Map<String, dynamic> partnerData;
  final int deliveryOrderNum;
  final int batchTotal;
  final Future<void> Function(double collectedAmt, String note) onSubmitDelivery;

  const _DeliveryCompletionScreen({
    required this.docId,
    required this.orderId,
    required this.expectedOtp,
    required this.isCod,
    required this.grandTotal,
    required this.partnerData,
    required this.deliveryOrderNum,
    required this.batchTotal,
    required this.onSubmitDelivery,
  });

  @override
  State<_DeliveryCompletionScreen> createState() => _DeliveryCompletionScreenState();
}

class _DeliveryCompletionScreenState extends State<_DeliveryCompletionScreen> {
  final _amountCtrl = TextEditingController();
  final _reAmountCtrl = TextEditingController();
  final _otpCtrl = TextEditingController();
  final _noteCtrl = TextEditingController();
  String _upiId = '';
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    _upiId = (widget.partnerData['upiId'] ?? '').toString().trim();
  }

  @override
  void dispose() {
    _amountCtrl.dispose();
    _reAmountCtrl.dispose();
    _otpCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  Future<void> _editUpiScanner() async {
    final upiCtrl = TextEditingController(text: _upiId);
    final String? saved = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text('Add / Update UPI Scanner', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 16)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'Enter your UPI ID (e.g. name@ybl, phone@okicici) to generate your live payment QR scanner.',
              style: TextStyle(fontSize: 12, color: AppColors.textMuted),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: upiCtrl,
              decoration: const InputDecoration(
                labelText: 'Your UPI ID',
                hintText: '9876543210@ybl',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('CANCEL')),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: AppColors.primaryEmerald, foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(ctx, upiCtrl.text.trim()),
            child: const Text('SAVE QR'),
          ),
        ],
      ),
    );

    if (saved != null && saved.isNotEmpty) {
      setState(() => _upiId = saved);
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid != null) {
        await FirebaseFirestore.instance.collection('delivery_partners').doc(uid).set({
          'upiId': saved,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
    }
  }

  Future<void> _submit() async {
    final enteredOtp = _otpCtrl.text.trim();
    if (widget.expectedOtp.isNotEmpty && enteredOtp != widget.expectedOtp) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('❌ Incorrect OTP! Please check with customer.'), backgroundColor: AppColors.accentRed),
      );
      return;
    }

    double collectedAmt = 0;
    if (widget.isCod) {
      collectedAmt = ParseUtils.toDouble(_amountCtrl.text.trim());
      final reEnteredAmt = ParseUtils.toDouble(_reAmountCtrl.text.trim());
      if (collectedAmt < widget.grandTotal.roundToDouble()) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Enter full amount ₹${widget.grandTotal.toStringAsFixed(0)}'),
            backgroundColor: AppColors.accentRed,
          ),
        );
        return;
      }
      if (reEnteredAmt != collectedAmt) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('❌ Collected amount and Re-entered amount do not match!'),
            backgroundColor: AppColors.accentRed,
          ),
        );
        return;
      }
    }

    final bool? confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dCtx) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        title: const Row(
          children: [
            Icon(Icons.check_circle_outline_rounded, color: AppColors.primaryEmerald, size: 24),
            SizedBox(width: 8),
            Expanded(
              child: Text(
                'Confirm Delivery Completion',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w900, color: Color(0xFF0F172A)),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.isCod
                  ? 'Order Amount: ₹${widget.grandTotal.toStringAsFixed(0)}\nCash Collected: ₹${collectedAmt.toStringAsFixed(0)}\nOTP Verified: Yes'
                  : 'Order Amount: ₹${widget.grandTotal.toStringAsFixed(0)}\nPayment: Paid Online\nOTP Verified: Yes',
              style: const TextStyle(fontSize: 13.5, height: 1.5, color: Color(0xFF334155), fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 10),
            const Text(
              'Do you want to complete this delivery now?',
              style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B)),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dCtx, false),
            child: const Text('CANCEL', style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.w700)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.primaryEmerald,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () => Navigator.pop(dCtx, true),
            child: const Text('OK, COMPLETE', style: TextStyle(fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _submitting = true);
    try {
      final bool? completed = await Navigator.of(context).push<bool>(
        MaterialPageRoute(
          fullscreenDialog: true,
          builder: (_) => DeliveryCompletionProcessingScreen(
            grandTotal: widget.grandTotal,
            collectedAmount: collectedAmt,
            isCod: widget.isCod,
            task: () => widget.onSubmitDelivery(collectedAmt, _noteCtrl.text.trim()),
          ),
        ),
      );
      if (completed == true && mounted) {
        Navigator.pop(context, true);
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final String partnerName = (widget.partnerData['name'] ?? 'Flash2Mart Partner').toString();
    final String upiUri =
        'upi://pay?pa=$_upiId&pn=${Uri.encodeComponent(partnerName)}&am=${widget.grandTotal.toStringAsFixed(0)}&cu=INR';
    final String btnTitle = widget.batchTotal > 1
        ? '${widget.deliveryOrderNum} DELIVERY COMPLETED'
        : 'DELIVERY COMPLETED';

    return Scaffold(
      backgroundColor: AppColors.bgLight,
      appBar: AppBar(
        backgroundColor: AppColors.primaryDark,
        foregroundColor: Colors.white,
        title: Text(
          widget.batchTotal > 1 ? 'Complete Delivery (${widget.deliveryOrderNum} of ${widget.batchTotal})' : 'Complete Delivery',
          style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16),
        ),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: widget.isCod ? const Color(0xFFFEF2F2) : AppColors.primaryLight,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: widget.isCod ? AppColors.accentRed : AppColors.primaryEmerald,
                  width: 1.4,
                ),
              ),
              child: Column(
                children: [
                  Text(
                    widget.isCod ? 'AMOUNT TO COLLECT (COD)' : 'PAID ONLINE',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w900,
                      color: widget.isCod ? AppColors.accentRed : AppColors.primaryEmerald,
                      letterSpacing: 0.6,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        widget.isCod ? Icons.payments_rounded : Icons.verified_rounded,
                        color: widget.isCod ? AppColors.accentRed : AppColors.primaryEmerald,
                        size: 28,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        widget.isCod ? '₹${widget.grandTotal.toStringAsFixed(0)}' : '₹0',
                        style: TextStyle(
                          fontSize: 30,
                          fontWeight: FontWeight.w900,
                          color: widget.isCod ? AppColors.accentRed : AppColors.primaryEmerald,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            if (widget.isCod) ...[
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppColors.borderSubtle),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    TextField(
                      controller: _amountCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: 'Enter Collected Amount (₹${widget.grandTotal.toStringAsFixed(0)})',
                        prefixText: '₹ ',
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _reAmountCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: 'Re-enter Collected Amount',
                        prefixText: '₹ ',
                        border: const OutlineInputBorder(),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppColors.borderSubtle),
                ),
                child: Column(
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('📱 UPI Scanner', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 14)),
                        TextButton.icon(
                          onPressed: _editUpiScanner,
                          icon: const Icon(Icons.qr_code_2_rounded, size: 18),
                          label: Text(_upiId.isEmpty ? 'Add UPI Scanner' : 'Change UPI', style: const TextStyle(fontWeight: FontWeight.bold)),
                        ),
                      ],
                    ),
                    if (_upiId.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      QrImageView(
                        data: upiUri,
                        version: QrVersions.auto,
                        size: 170,
                        backgroundColor: Colors.white,
                      ),
                      const SizedBox(height: 6),
                      Text('UPI ID: $_upiId', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: AppColors.textMuted)),
                    ] else
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12),
                        child: Text(
                          'Tap "Add UPI Scanner" above to add your UPI ID and show a scannable QR code to the customer.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 12, color: AppColors.textMuted),
                        ),
                      ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: AppColors.borderSubtle),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('🔐 Enter Delivery OTP', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 14)),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _otpCtrl,
                    keyboardType: TextInputType.number,
                    maxLength: 4,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: 8),
                    decoration: const InputDecoration(hintText: '••••', border: OutlineInputBorder()),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _noteCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Doorstep Note (Optional)',
                      hintText: 'e.g. Handed to customer',
                      border: OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              height: 52,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primaryEmerald,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                onPressed: _submitting ? null : _submit,
                child: _submitting
                    ? const CircularProgressIndicator(color: Colors.white)
                    : Text(btnTitle, style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 15)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
