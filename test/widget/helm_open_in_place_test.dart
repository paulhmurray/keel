import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keel/core/database/database.dart';
import 'package:keel/core/helm/day_plan_logic.dart';
import 'package:keel/features/helm/helm_view.dart';
import 'package:keel/providers/project_provider.dart';
import 'package:keel/providers/settings_provider.dart';
import 'package:keel/providers/sync_provider.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The real Helm screen: items open in place, blocks and rocks remember
/// where they came from.
const _pid = 'p-tac';
const _marker = 'AWS Business Case Approved';

String _iso(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

Future<void> _pump(WidgetTester tester, AppDatabase db) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(1600, 1000);
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: db),
        ChangeNotifierProvider<ProjectProvider>(
          create: (_) => ProjectProvider(db),
        ),
        ChangeNotifierProvider<SettingsProvider>(
          create: (_) => SettingsProvider(),
        ),
        ChangeNotifierProvider<SyncProvider>(create: (_) => SyncProvider()),
      ],
      child: const MaterialApp(home: Scaffold(body: HelmView())),
    ),
  );
  await _settle(tester);
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _teardown(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 100));
  tester.view.resetPhysicalSize();
  tester.view.resetDevicePixelRatio();
}

void main() {
  late AppDatabase db;
  late String todayIso;
  late String planId;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.memory();
    await db.projectDao.insertProject(
      ProjectsCompanion.insert(id: _pid, name: 'TAC'),
    );
    final now = DateTime.now();
    todayIso = _iso(now);
    // An overdue dependency marker, never marked complete: it sits in
    // Behind until someone updates it.
    await db
        .into(db.timelineWorkPackages)
        .insert(
          TimelineWorkPackagesCompanion.insert(
            id: 'wp',
            projectId: _pid,
            name: 'Amazon Web Services',
            shortCode: const Value('AWS'),
          ),
        );
    final past = _iso(now.subtract(const Duration(days: 30)));
    await db
        .into(db.timelineActivities)
        .insert(
          TimelineActivitiesCompanion.insert(
            id: 'm1',
            workPackageId: 'wp',
            projectId: _pid,
            name: _marker,
            activityType: const Value('dependency_marker'),
            status: const Value('at_risk'),
            startDate: Value(past),
            endDate: Value(past),
          ),
        );
    await db.raidDao.upsertRisk(
      const RisksCompanion(
        id: Value('r1'),
        projectId: Value(_pid),
        ref: Value('R19'),
        title: Value('Transit Gateway slips'),
        description: Value('If the Transit Gateway slips, SIT is compressed.'),
      ),
    );
    final plan = await db.dayPlanDao.getOrCreatePlanForDate(todayIso);
    planId = plan.id;
  });

  tearDown(() => db.close());

  testWidgets('a Behind marker opens Plan\'s form over Helm, and drops out '
      'of Behind once complete', (tester) async {
    await _pump(tester, db);
    final row = find.text('[AWS] $_marker');
    expect(row, findsWidgets);

    await tester.tap(row.first);
    await _settle(tester);
    expect(
      find.widgetWithText(TextFormField, _marker),
      findsOneWidget,
      reason: 'Plan\'s activity form, opened without leaving Helm',
    );
    expect(find.byType(HelmView), findsOneWidget);

    // Close it, mark the marker complete (as the form's save would), and
    // the row leaves Behind.
    await tester.tapAt(const Offset(5, 5));
    await _settle(tester);
    await (db.update(db.timelineActivities)..where((t) => t.id.equals('m1')))
        .write(const TimelineActivitiesCompanion(status: Value('complete')));
    await _settle(tester);
    expect(find.text('[AWS] $_marker'), findsNothing);
    expect(tester.takeException(), isNull);
    await _teardown(tester);
  });

  testWidgets('a block with a source shows "Open risk" and opens the risk', (
    tester,
  ) async {
    await db.dayPlanDao.insertBlock(
      planId: planId,
      revision: 0,
      startMinute: 600,
      endMinute: 660,
      label: 'Risk: Transit Gateway slips',
      projectId: _pid,
      sourceRef: 'risk:r1',
    );
    await _pump(tester, db);

    await tester.tap(find.text('Risk: Transit Gateway slips').first);
    await _settle(tester);
    expect(find.text('Open risk'), findsOneWidget);

    await tester.tap(find.text('Open risk'));
    await _settle(tester);
    expect(find.textContaining('Transit Gateway slips'), findsWidgets);
    expect(find.text('Open risk'), findsNothing, reason: 'block dialog closed');
    expect(tester.takeException(), isNull);
    await _teardown(tester);
  });

  testWidgets('a rock from a plan item carries it onto its placed block', (
    tester,
  ) async {
    final now = DateTime.now();
    final week = await db.weekPlanDao.getOrCreatePlanForWeek(
      _iso(mondayOf(now)),
    );
    await db.weekPlanDao.insertObjective(
      planId: week.id,
      label: '[AWS] $_marker',
      dayAllocationsJson: '{"${now.weekday - 1}":1}',
      projectId: _pid,
      sourceRef: 'activity:m1',
    );
    await _pump(tester, db);
    expect(
      find.byTooltip('Open the plan item'),
      findsWidgets,
      reason: 'the waiting rock has an open icon',
    );

    await tester.tap(find.text('Place').first);
    await _settle(tester);
    final blocks = await db.dayPlanDao.getBlocksForPlan(planId);
    expect(blocks.single.sourceRef, 'activity:m1');
    expect(tester.takeException(), isNull);
    await _teardown(tester);
  });
}
