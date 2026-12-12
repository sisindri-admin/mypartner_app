import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import '../constants/app_colors.dart';
import '../utils/parse_utils.dart';

class PartnerEarningsScreen extends StatefulWidget {
  final Map<String, dynamic> partnerData;
  final Future<void> Function() onRefreshSync;

  const PartnerEarningsScreen({
    super.key,
    required this.partnerData,
    required this.onRefreshSync,
  });

  @override
  State<PartnerEarningsScreen> createState() => _PartnerEarningsScreenState();
}

class _PartnerEarningsScreenState extends State<PartnerEarningsScreen> {
  late final String _uid;
  late final Stream<QuerySnapshot> _earningsStream;
  bool _weeklyExpanded = true;
  int _weekOffset = 0; // 0 = current week (Mon-Sun), -1 = previous week, etc.
  int? _selectedDayIndex; // 0 = Mon .. 6 = Sun, null = full week

  @override
  void initState() {
    super.initState();
    _uid = FirebaseAuth.instance.currentUser?.uid ?? '';
    _earningsStream = FirebaseFirestore.instance
        .collection('orders')
        .where('deliveryPartnerId', isEqualTo: _uid)
        .snapshots();
  }

  double _orderPayout(Map<String, dynamic> d) {
    final double explicitTotal = ParseUtils.toDouble(d['totalRiderPayout'], 0.0);
    if (explicitTotal > 0) return explicitTotal;
    return ParseUtils.toDouble(d['riderPayout'] ?? d['deliveryFee'], 35.0) +
        ParseUtils.toDouble(d['distancePay'], 0.0) +
        ParseUtils.toDouble(d['surgeBonus'] ?? d['surgeFee'], 0.0);
  }

  DateTime? _completedDate(Map<String, dynamic> d) {
    final dynamic ts = d['deliveredAt'] ?? d['updatedAt'] ?? d['createdAt'];
    if (ts is Timestamp) return ts.toDate();
    return null;
  }

  String _formatShortDate(DateTime dt) {
    const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    return '${dt.day} ${months[dt.month - 1]}';
  }

  String _formatTime(DateTime? dt) {
    if (dt == null) return '--:--';
    final int h24 = dt.hour;
    final String amPm = h24 >= 12 ? 'PM' : 'AM';
    final int h12 = h24 % 12 == 0 ? 12 : h24 % 12;
    final String m = dt.minute.toString().padLeft(2, '0');
    return '$h12:$m $amPm';
  }

  @override
  Widget build(BuildContext context) {
    final double settledCod = ParseUtils.toDouble(widget.partnerData['codSettledAmount']);

    return StreamBuilder<QuerySnapshot>(
      stream: _earningsStream,
      builder: (context, snap) {
        if (!snap.hasData && snap.connectionState == ConnectionState.waiting) {
          return const Center(child: CircularProgressIndicator(color: AppColors.primaryEmerald));
        }

        final docs = snap.hasData ? snap.data!.docs : <QueryDocumentSnapshot>[];
        final now = DateTime.now();
        final todayMidnight = DateTime(now.year, now.month, now.day);
        final currentWeekMonday = todayMidnight.subtract(Duration(days: todayMidnight.weekday - 1));
        final weekStart = currentWeekMonday.add(Duration(days: _weekOffset * 7));
        final weekEnd = weekStart.add(const Duration(days: 7));

        int todayCount = 0;
        int currentWeekCount = 0;
        int totalCount = 0;
        double totalCodCollected = 0;
        double todayEarnings = 0;
        double currentWeekEarnings = 0;

        final List<double> dayEarnings = List.filled(7, 0.0);
        final List<int> dayCounts = List.filled(7, 0);
        final List<QueryDocumentSnapshot> selectedWeekDocs = [];

        for (final doc in docs) {
          final d = doc.data() as Map<String, dynamic>;
          final s = (d['orderStatus'] ?? d['status'] ?? '').toString().toLowerCase();
          if (s != 'delivered' && s != 'completed') continue;

          totalCount++;
          final double payout = _orderPayout(d);
          final payment = (d['paymentMethod'] ?? 'COD').toString().toUpperCase();
          final bool isCod = !payment.contains('ONLINE') && !payment.contains('UPI');
          final double grandTotal = ParseUtils.toDouble(d['grandTotal'] ?? d['totalAmount']);
          if (isCod) totalCodCollected += grandTotal;

          final DateTime? dt = _completedDate(d);
          if (dt != null) {
            if (!dt.isBefore(todayMidnight)) {
              todayCount++;
              todayEarnings += payout;
            }
            if (!dt.isBefore(currentWeekMonday) && dt.isBefore(currentWeekMonday.add(const Duration(days: 7)))) {
              currentWeekCount++;
              currentWeekEarnings += payout;
            }
            if (!dt.isBefore(weekStart) && dt.isBefore(weekEnd)) {
              final int dayIdx = dt.difference(weekStart).inDays.clamp(0, 6);
              dayEarnings[dayIdx] += payout;
              dayCounts[dayIdx]++;
              selectedWeekDocs.add(doc);
            }
          }
        }

        selectedWeekDocs.sort((a, b) {
          final da = _completedDate(a.data() as Map<String, dynamic>) ?? DateTime.fromMillisecondsSinceEpoch(0);
          final db = _completedDate(b.data() as Map<String, dynamic>) ?? DateTime.fromMillisecondsSinceEpoch(0);
          return db.compareTo(da);
        });

        final List<QueryDocumentSnapshot> visibleOrders = _selectedDayIndex == null
            ? selectedWeekDocs
            : selectedWeekDocs.where((doc) {
                final dt = _completedDate(doc.data() as Map<String, dynamic>);
                if (dt == null) return false;
                return dt.difference(weekStart).inDays == _selectedDayIndex;
              }).toList();

        final double selectedWeekTotal = dayEarnings.fold(0.0, (a, b) => a + b);
        final double maxDayEarning = dayEarnings.fold(0.0, (a, b) => b > a ? b : a);
        final double pendingCod = (totalCodCollected - settledCod).clamp(0.0, double.infinity);
        const dayLabels = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
        final String weekRangeLabel = '${_formatShortDate(weekStart)} - ${_formatShortDate(weekEnd.subtract(const Duration(days: 1)))}';

        return RefreshIndicator(
          color: AppColors.primaryEmerald,
          onRefresh: widget.onRefreshSync,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(16),
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  gradient: const LinearGradient(colors: [AppColors.primaryDark, Color(0xFF1E293B)]),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Your Earnings & COD Summary', style: TextStyle(color: Colors.white70, fontSize: 12)),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        _heroStat('TODAY', '₹${todayEarnings.toStringAsFixed(0)}', '$todayCount deliveries', const Color(0xFF34D399)),
                        _heroStat('THIS WEEK', '₹${currentWeekEarnings.toStringAsFixed(0)}', '$currentWeekCount deliveries', const Color(0xFF38BDF8)),
                        _heroStat('ALL TIME', '$totalCount', 'Completed', Colors.amber),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // Weekly Earnings Report Dropdown with Bar Chart & Week Arrows
              Container(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.borderSubtle),
                ),
                child: Column(
                  children: [
                    InkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: () => setState(() => _weeklyExpanded = !_weeklyExpanded),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                        child: Row(
                          children: [
                            const Icon(Icons.bar_chart_rounded, color: AppColors.primaryEmerald, size: 22),
                            const SizedBox(width: 8),
                            const Expanded(
                              child: Text(
                                'Weekly Earnings Report',
                                style: TextStyle(fontWeight: FontWeight.w900, fontSize: 14.5, color: AppColors.primaryDark),
                              ),
                            ),
                            Text(
                              '₹${selectedWeekTotal.toStringAsFixed(0)}',
                              style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 14.5, color: AppColors.primaryEmerald),
                            ),
                            const SizedBox(width: 6),
                            Icon(
                              _weeklyExpanded ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                              color: AppColors.textMuted,
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_weeklyExpanded) ...[
                      const Divider(height: 1, color: AppColors.borderSubtle),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 10, 12, 14),
                        child: Column(
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: 'Previous Week',
                                  onPressed: () => setState(() {
                                    _weekOffset--;
                                    _selectedDayIndex = null;
                                  }),
                                  icon: const Icon(Icons.chevron_left_rounded, size: 26, color: AppColors.primaryDark),
                                ),
                                Column(
                                  children: [
                                    Text(
                                      _weekOffset == 0 ? 'This Week' : (_weekOffset == -1 ? 'Last Week' : '${-_weekOffset} Weeks Ago'),
                                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w900, color: AppColors.primaryDark),
                                    ),
                                    Text(
                                      weekRangeLabel,
                                      style: const TextStyle(fontSize: 11, color: AppColors.textMuted, fontWeight: FontWeight.w600),
                                    ),
                                  ],
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  tooltip: 'Next Week',
                                  onPressed: _weekOffset >= 0
                                      ? null
                                      : () => setState(() {
                                            _weekOffset++;
                                            _selectedDayIndex = null;
                                          }),
                                  icon: Icon(
                                    Icons.chevron_right_rounded,
                                    size: 26,
                                    color: _weekOffset >= 0 ? Colors.grey.shade300 : AppColors.primaryDark,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 12),
                            SizedBox(
                              height: 138,
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: List.generate(7, (i) {
                                  final double amt = dayEarnings[i];
                                  final double barHeight = maxDayEarning > 0 ? ((amt / maxDayEarning) * 82).clamp(amt > 0 ? 10.0 : 4.0, 82.0) : 4.0;
                                  final bool selected = _selectedDayIndex == i;
                                  return Expanded(
                                    child: GestureDetector(
                                      onTap: () => setState(() {
                                        _selectedDayIndex = selected ? null : i;
                                      }),
                                      child: Column(
                                        mainAxisAlignment: MainAxisAlignment.end,
                                        children: [
                                          Text(
                                            amt > 0 ? '₹${amt.toStringAsFixed(0)}' : '',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 9.5,
                                              fontWeight: FontWeight.w800,
                                              color: selected ? AppColors.primaryEmerald : AppColors.primaryDark,
                                            ),
                                          ),
                                          const SizedBox(height: 4),
                                          AnimatedContainer(
                                            duration: const Duration(milliseconds: 220),
                                            width: selected ? 26 : 20,
                                            height: barHeight,
                                            decoration: BoxDecoration(
                                              color: amt > 0
                                                  ? (selected ? AppColors.primaryEmerald : const Color(0xFF34D399).withAlpha(185))
                                                  : const Color(0xFFE2E8F0),
                                              borderRadius: BorderRadius.circular(6),
                                              border: selected ? Border.all(color: const Color(0xFF047857), width: 1.5) : null,
                                            ),
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            dayLabels[i],
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              fontWeight: selected ? FontWeight.w900 : FontWeight.w700,
                                              color: selected ? AppColors.primaryEmerald : AppColors.textMuted,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                }),
                              ),
                            ),
                            if (_selectedDayIndex != null) ...[
                              const SizedBox(height: 8),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Text(
                                    'Showing ${dayLabels[_selectedDayIndex!]} (${dayCounts[_selectedDayIndex!]} orders)',
                                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppColors.primaryEmerald),
                                  ),
                                  const SizedBox(width: 8),
                                  InkWell(
                                    onTap: () => setState(() => _selectedDayIndex = null),
                                    child: const Text(
                                      'Show All',
                                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900, color: AppColors.accentBlue, decoration: TextDecoration.underline),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 14),

              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: pendingCod > 0 ? AppColors.accentRedLight : AppColors.primaryLight,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: (pendingCod > 0 ? AppColors.accentRed : AppColors.primaryEmerald).withAlpha(80)),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.payments_rounded,
                      color: pendingCod > 0 ? AppColors.accentRed : AppColors.primaryEmerald,
                      size: 28,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Pending COD Cash to Deposit', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                          Text(
                            'Collected: ₹${totalCodCollected.toStringAsFixed(0)} • Settled: ₹${settledCod.toStringAsFixed(0)}',
                            style: const TextStyle(fontSize: 11, color: AppColors.textMuted),
                          ),
                        ],
                      ),
                    ),
                    Text(
                      '₹${pendingCod.toStringAsFixed(0)}',
                      style: TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 18,
                        color: pendingCod > 0 ? AppColors.accentRed : AppColors.primaryEmerald,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),

              Text(
                _selectedDayIndex == null
                    ? 'Order Details ($weekRangeLabel)'
                    : 'Order Details (${dayLabels[_selectedDayIndex!]})',
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
              ),
              const SizedBox(height: 8),
              if (visibleOrders.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 28),
                  child: Center(
                    child: Text('No completed deliveries for this period.', style: TextStyle(color: AppColors.textMuted)),
                  ),
                )
              else
                ...visibleOrders.map((doc) {
                  final d = doc.data() as Map<String, dynamic>;
                  final orderId = (d['orderId'] ?? doc.id).toString();
                  final store = (d['storeName'] ?? 'Store').toString();
                  final orderAmount = ParseUtils.toDouble(d['grandTotal'] ?? d['totalAmount']);
                  final double payout = _orderPayout(d);
                  final double distKm = ParseUtils.toDouble(d['actualDistanceKm'] ?? d['traveledKm'], 0.0);
                  final bool isMulti = d['isBatchedOrder'] == true;
                  final DateTime? completedDt = _completedDate(d);
                  final String timeStr = _formatTime(completedDt);

                  return Container(
                    margin: const EdgeInsets.only(bottom: 10),
                    padding: const EdgeInsets.all(13),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: isMulti ? const Color(0xFF818CF8) : AppColors.borderSubtle),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.inventory_2_rounded, size: 16, color: Color(0xFFEA580C)),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                store,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 13.5, color: AppColors.primaryDark),
                              ),
                            ),
                            if (isMulti) ...[
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                margin: const EdgeInsets.only(right: 6),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFEEF2FF),
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(color: const Color(0xFF6366F1).withAlpha(110)),
                                ),
                                child: const Text(
                                  'MULTI',
                                  style: TextStyle(fontSize: 9.5, fontWeight: FontWeight.w900, color: Color(0xFF4F46E5)),
                                ),
                              ),
                            ],
                            Text(
                              '+₹${payout.toStringAsFixed(0)}',
                              style: const TextStyle(fontWeight: FontWeight.w900, fontSize: 15, color: AppColors.primaryEmerald),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 12,
                          runSpacing: 4,
                          children: [
                            Text(
                              '#$orderId',
                              style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: AppColors.textMuted),
                            ),
                            Text(
                              'Order: ₹${orderAmount.toStringAsFixed(0)}',
                              style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: AppColors.primaryDark),
                            ),
                            Text(
                              'Done: $timeStr',
                              style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: AppColors.textMuted),
                            ),
                            Text(
                              '${distKm.toStringAsFixed(1)} km',
                              style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: Color(0xFF2563EB)),
                            ),
                          ],
                        ),
                      ],
                    ),
                  );
                }),
            ],
          ),
        );
      },
    );
  }

  Widget _heroStat(String label, String value, String sub, Color color) {
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(color: Colors.white60, fontSize: 10, fontWeight: FontWeight.bold)),
          const SizedBox(height: 2),
          Text(value, style: TextStyle(color: color, fontSize: 18, fontWeight: FontWeight.w900)),
          Text(sub, style: const TextStyle(color: Colors.white70, fontSize: 10.5)),
        ],
      ),
    );
  }
}
