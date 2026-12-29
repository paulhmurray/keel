import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keel/features/timeline/gantt/wp_status_menu.dart';
import 'package:keel/shared/theme/keel_colors.dart';

void main() {
  Future<List<String>> pumpMenu(WidgetTester tester, String status) async {
    final picked = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: WpStatusMenu(status: status, onChanged: picked.add),
          ),
        ),
      ),
    );
    return picked;
  }

  testWidgets('offers every status, Complete included', (tester) async {
    await pumpMenu(tester, 'green');
    await tester.tap(find.byType(WpStatusMenu));
    await tester.pumpAndSettle();
    for (final s in kWpRagStatuses) {
      expect(find.text(kWpRagLabels[s]!), findsOneWidget, reason: s);
    }
  });

  testWidgets('choosing Complete reports it in one click', (tester) async {
    final picked = await pumpMenu(tester, 'amber');
    await tester.tap(find.byType(WpStatusMenu));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Complete ✓'));
    await tester.pumpAndSettle();
    expect(picked, ['complete']);
  });

  testWidgets('the current status is bold in the menu', (tester) async {
    await pumpMenu(tester, 'red');
    await tester.tap(find.byType(WpStatusMenu));
    await tester.pumpAndSettle();
    final current = tester.widget<Text>(find.text('Red – Off Track'));
    final other = tester.widget<Text>(find.text('Green – On Track'));
    expect(current.style?.fontWeight, FontWeight.w700);
    expect(other.style?.fontWeight, isNot(FontWeight.w700));
  });

  testWidgets('a complete work package shows a blue tick, not a dot', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: WpStatusDot('complete'))),
    );
    final icon = tester.widget<Icon>(find.byIcon(Icons.check_circle));
    expect(icon.color, KColors.blue);
  });

  testWidgets('the tooltip names the status in words', (tester) async {
    await pumpMenu(tester, 'complete');
    final menu = tester.widget<PopupMenuButton<String>>(
      find.byType(PopupMenuButton<String>),
    );
    expect(menu.tooltip, 'Status: Complete ✓');
  });
}
