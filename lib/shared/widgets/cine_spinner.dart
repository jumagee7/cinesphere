import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../core/theme/app_colors.dart';

/// A hardware-accelerated, buttery-smooth spinner designed for media loading.
///
/// Unlike Flutter's default [CircularProgressIndicator], which uses an
/// erratic contracting/expanding arc that stutters under thread load,
/// [CineSpinner] uses:
/// 1. A constant-speed linear [RotationTransition] that never jerks.
/// 2. An isolated [RepaintBoundary] so animating the spinner NEVER forces
///    repaints of the background artwork, backdrop scrims, or parent trees.
/// 3. A static track ring and a clean sweep gradient arc with rounded caps.
class CineSpinner extends StatefulWidget {
  final double size;
  final double strokeWidth;
  final Color? color;
  final Color? trackColor;
  final Duration duration;

  const CineSpinner({
    super.key,
    this.size = 44,
    this.strokeWidth = 3.2,
    this.color,
    this.trackColor,
    this.duration = const Duration(milliseconds: 950),
  });

  @override
  State<CineSpinner> createState() => _CineSpinnerState();
}

class _CineSpinnerState extends State<CineSpinner> {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      // A loading indicator must keep animating when a host mutes tickers.
      vsync: const _AlwaysActiveTickerProvider(),
      duration: widget.duration,
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final activeColor = widget.color ?? AppColors.secondary;
    final track = widget.trackColor ?? activeColor.withValues(alpha: 0.16);

    return RepaintBoundary(
      child: SizedBox(
        width: widget.size,
        height: widget.size,
        child: Stack(
          alignment: Alignment.center,
          children: [
            // Static circular track
            CustomPaint(
              size: Size(widget.size, widget.size),
              painter: _TrackPainter(
                color: track,
                strokeWidth: widget.strokeWidth,
              ),
            ),
            // Continuously rotating gradient arc
            RotationTransition(
              turns: _controller,
              child: CustomPaint(
                size: Size(widget.size, widget.size),
                painter: _ArcPainter(
                  color: activeColor,
                  strokeWidth: widget.strokeWidth,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TrackPainter extends CustomPainter {
  final Color color;
  final double strokeWidth;

  const _TrackPainter({
    required this.color,
    required this.strokeWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke;

    final center = Offset(size.width / 2, size.height / 2);
    final radius = (size.width - strokeWidth) / 2;
    canvas.drawCircle(center, radius, paint);
  }

  @override
  bool shouldRepaint(covariant _TrackPainter oldDelegate) =>
      color != oldDelegate.color || strokeWidth != oldDelegate.strokeWidth;
}

class _ArcPainter extends CustomPainter {
  final Color color;
  final double strokeWidth;

  const _ArcPainter({
    required this.color,
    required this.strokeWidth,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromLTWH(
      strokeWidth / 2,
      strokeWidth / 2,
      size.width - strokeWidth,
      size.height - strokeWidth,
    );

    final gradient = SweepGradient(
      startAngle: 0.0,
      endAngle: math.pi * 1.5,
      colors: [
        color.withValues(alpha: 0.0),
        color.withValues(alpha: 0.45),
        color,
      ],
      stops: const [0.0, 0.4, 1.0],
      transform: const GradientRotation(-math.pi / 2),
    );

    final paint = Paint()
      ..shader = gradient.createShader(rect)
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    // Draw a 270-degree sweep arc
    canvas.drawArc(rect, -math.pi / 2, math.pi * 1.5, false, paint);
  }

  @override
  bool shouldRepaint(covariant _ArcPainter oldDelegate) =>
      color != oldDelegate.color || strokeWidth != oldDelegate.strokeWidth;
}

class _AlwaysActiveTickerProvider implements TickerProvider {
  const _AlwaysActiveTickerProvider();

  @override
  Ticker createTicker(TickerCallback onTick) => Ticker(onTick);
}
