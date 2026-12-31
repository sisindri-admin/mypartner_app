import 'dart:async';
import 'package:flutter/material.dart';

/// Clean full-screen white processing page shown after partner confirms
/// "Complete Delivery". Runs distance (km), cash, earnings & Firestore writes
/// in the background while showing crisp step-by-step progress.
class DeliveryCompletionProcessingScreen extends StatefulWidget {
  final double grandTotal;
  final double collectedAmount;
  final bool isCod;
  final Future<void> Function() task;

  const DeliveryCompletionProcessingScreen({
    super.key,
    required this.grandTotal,
    required this.collectedAmount,
    required this.isCod,
    required this.task,
  });

  @override
  State<DeliveryCompletionProcessingScreen> createState() =>
      _DeliveryCompletionProcessingScreenState();
}

class _DeliveryCompletionProcessingScreenState
    extends State<DeliveryCompletionProcessingScreen> {
  static const Color _emerald = Color(0xFF00875A);
  static const Color _textDark = Color(0xFF0F172A);
  static const Color _textMuted = Color(0xFF64748B);

  final List<String> _steps = const [
    'Calculating trip distance (km)...',
    'Updating order amount & partner earnings...',
    'Finalizing delivery record...',
  ];

  int _activeStep = 0;
  bool _completed = false;
  String? _errorMessage;
  Timer? _stepTimer;

  @override
  void initState() {
    super.initState();
    _stepTimer = Timer.periodic(const Duration(milliseconds: 700), (timer) {
      if (!mounted || _completed || _errorMessage != null) {
        timer.cancel();
        return;
      }
      if (_activeStep < _steps.length - 1) {
        setState(() => _activeStep++);
      }
    });
    _runBackgroundCompletion();
  }

  @override
  void dispose() {
    _stepTimer?.cancel();
    super.dispose();
  }

  Future<void> _runBackgroundCompletion() async {
    try {
      await widget.task();
      if (!mounted) return;
      _stepTimer?.cancel();
      setState(() {
        _activeStep = _steps.length - 1;
        _completed = true;
      });
      await Future.delayed(const Duration(milliseconds: 1200));
      if (mounted) {
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (!mounted) return;
      _stepTimer?.cancel();
      setState(() {
        _errorMessage = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: _errorMessage != null,
      child: Scaffold(
        backgroundColor: Colors.white,
        body: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 28),
              child: _errorMessage != null
                  ? _buildErrorView()
                  : _completed
                      ? _buildSuccessView()
                      : _buildLoadingView(),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLoadingView() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(
          width: 64,
          height: 64,
          child: CircularProgressIndicator(
            strokeWidth: 4.5,
            color: _emerald,
            backgroundColor: Color(0xFFECFDF5),
          ),
        ),
        const SizedBox(height: 24),
        const Text(
          'Completing Delivery...',
          style: TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.w900,
            color: _textDark,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          _steps[_activeStep],
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w600,
            color: _emerald,
          ),
        ),
        const SizedBox(height: 24),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFFF8FAFC),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: const Color(0xFFE2E8F0)),
          ),
          child: Column(
            children: List.generate(_steps.length, (idx) {
              final bool done = idx < _activeStep;
              final bool current = idx == _activeStep;
              return Padding(
                padding: EdgeInsets.only(bottom: idx == _steps.length - 1 ? 0 : 10),
                child: Row(
                  children: [
                    Icon(
                      done
                          ? Icons.check_circle_rounded
                          : current
                              ? Icons.radio_button_checked_rounded
                              : Icons.radio_button_unchecked_rounded,
                      size: 18,
                      color: (done || current) ? _emerald : const Color(0xFFCBD5E1),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _steps[idx],
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: (done || current)
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: (done || current) ? _textDark : _textMuted,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }),
          ),
        ),
        const SizedBox(height: 16),
        Text(
          widget.isCod
              ? 'Order Amount: ₹${widget.grandTotal.toStringAsFixed(0)} • Cash Collected: ₹${widget.collectedAmount.toStringAsFixed(0)}'
              : 'Order Amount: ₹${widget.grandTotal.toStringAsFixed(0)} • Paid Online',
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 12,
            color: _textMuted,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        const Text(
          'Please do not press back or close the app.',
          style: TextStyle(fontSize: 11.5, color: Color(0xFF94A3B8)),
        ),
      ],
    );
  }

  Widget _buildSuccessView() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 76,
          height: 76,
          decoration: const BoxDecoration(
            color: Color(0xFFECFDF5),
            shape: BoxShape.circle,
          ),
          child: const Icon(
            Icons.check_circle_rounded,
            color: _emerald,
            size: 48,
          ),
        ),
        const SizedBox(height: 18),
        const Text(
          'Delivery Completed!',
          style: TextStyle(
            fontSize: 21,
            fontWeight: FontWeight.w900,
            color: _textDark,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          widget.isCod
              ? '₹${widget.collectedAmount.toStringAsFixed(0)} cash recorded & trip km updated.'
              : 'Trip distance (km) & earnings updated successfully.',
          textAlign: TextAlign.center,
          style: const TextStyle(
            fontSize: 13.5,
            color: _textMuted,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }

  Widget _buildErrorView() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 68,
          height: 68,
          decoration: const BoxDecoration(
            color: Color(0xFFFEF2F2),
            shape: BoxShape.circle,
          ),
          child: const Icon(
            Icons.error_outline_rounded,
            color: Color(0xFFDC2626),
            size: 40,
          ),
        ),
        const SizedBox(height: 16),
        const Text(
          'Could Not Complete Delivery',
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w900,
            color: _textDark,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          _errorMessage ?? 'Please check your internet and try again.',
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: 13, color: _textMuted),
        ),
        const SizedBox(height: 20),
        SizedBox(
          width: double.infinity,
          height: 46,
          child: ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: _emerald,
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            onPressed: () {
              setState(() {
                _errorMessage = null;
                _activeStep = 0;
              });
              _stepTimer = Timer.periodic(const Duration(milliseconds: 700), (timer) {
                if (!mounted || _completed || _errorMessage != null) {
                  timer.cancel();
                  return;
                }
                if (_activeStep < _steps.length - 1) {
                  setState(() => _activeStep++);
                }
              });
              _runBackgroundCompletion();
            },
            child: const Text(
              'RETRY',
              style: TextStyle(fontWeight: FontWeight.w800),
            ),
          ),
        ),
        const SizedBox(height: 8),
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text(
            'Go Back',
            style: TextStyle(color: _textMuted, fontWeight: FontWeight.w700),
          ),
        ),
      ],
    );
  }
}
