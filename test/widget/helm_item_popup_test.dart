import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keel/core/database/database.dart';
import 'package:keel/core/helm/helm_source.dart';
import 'package:keel/features/helm/helm_item_popup.dart';
import 'package:keel/providers/settings_provider.dart';
import 'package:keel/providers/sync_provider.dart';
import 'package:provider/provider.dart';

Future<AppDatabase> _seed() async {
  final db = AppDatabase.memory();
  await db.projectDao.insertProject(
    ProjectsCompanion.insert(id: 'p', name: 'TAC'),
  );
  await db.raidDao.upsertRisk(
    const RisksCompanion(
      id: Value('r1'),
      projectId: Value('p'),
      ref: Value('R19'),
      title: Value('Transit Gateway slips'),
      description: Value('If the Transit Gateway slips, SIT is compressed.'),
    ),
  );
  await db
      .into(db.timelineWorkPackages)
      .insert(
        TimelineWorkPackagesCompanion.insert(
          id: 'wp',
          projectId: 'p',
          name: 'Amazon Web Services',
          shortCode: const Value('AWS'),
        ),
      );
  await db
      .into(db.timelineActivities)
      .insert(
        TimelineActivitiesCompanion.insert(
          id: 'm1',
          workPackageId: 'wp',
          projectId: 'p',
          name: 'AWS Business Case Approved',
          activityType: const Value('dependency_marker'),
          status: const Value('at_risk'),
          startDate: const Value('2026-11-24'),
          endDate: const Value('2026-11-24'),
        ),
      );
  return db;
}

Future<void> _pumpOpener(
  WidgetTester tester,
  AppDatabase db,
  HelmSource source,
) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(1400, 1000);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: db),
        ChangeNotifierProvider<SettingsProvider>(
          create: (_) => SettingsProvider(),
        ),
        ChangeNotifierProvider<SyncProvider>(create: (_) => SyncProvider()),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () => openHelmSourceOrSay(context, db, source),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a risk opens its full form over Helm', (tester) async {
    final db = await _seed();
    addTearDown(db.close);
    await _pumpOpener(tester, db, const HelmSource(HelmSourceKind.risk, 'r1'));
    expect(find.byType(Dialog), findsOneWidget);
    expect(find.textContaining('Transit Gateway slips'), findsWidgets);
  });

  testWidgets('a plan marker opens Plan\'s own activity form', (tester) async {
    final db = await _seed();
    addTearDown(db.close);
    await _pumpOpener(
      tester,
      db,
      const HelmSource(HelmSourceKind.activity, 'm1'),
    );
    expect(find.byType(Dialog), findsOneWidget);
    // The name field holds the item's name, ready to edit.
    expect(
      find.widgetWithText(TextFormField, 'AWS Business Case Approved'),
      findsOneWidget,
    );
  });

  testWidgets('an item deleted since says so instead of failing', (
    tester,
  ) async {
    final db = await _seed();
    addTearDown(db.close);
    await _pumpOpener(
      tester,
      db,
      const HelmSource(HelmSourceKind.issue, 'gone'),
    );
    expect(find.byType(Dialog), findsNothing);
    expect(find.text('That issue no longer exists.'), findsOneWidget);
  });
}
