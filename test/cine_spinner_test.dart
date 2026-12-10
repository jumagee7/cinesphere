import 'package:cinesphere/shared/widgets/cine_spinner.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('keeps animating when an ancestor mutes tickers',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: TickerMode(
          enabled: false,
          child: CineSpinner(),
        ),
      ),
    );
    final before = tester
        .widget<RotationTransition>(find.byType(RotationTransition))
        .turns
        .value;
    await tester.pump(const Duration(milliseconds: 300));
    final after = tester
        .widget<RotationTransition>(find.byType(RotationTransition))
        .turns
        .value;
    expect(after, isNot(before));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
