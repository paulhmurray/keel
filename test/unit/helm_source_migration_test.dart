import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keel/core/database/database.dart';

/// v70 (local_meta) and v71 (Helm source_ref) must upgrade from BOTH
/// starting points in use: a 1.4.4 database (v69), and one already opened
/// by the web-parity branch (v70 with local_meta, no source_ref). If the
/// Helm column had taken v70, the second would skip it and Helm would fail.
void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('keel_helm_src_mig_');
  });
  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  /// Builds a current database, then strips it back to [version].
  Future<File> seedAt(int version) async {
    final file = File('${dir.path}/keel.db');
    final db = AppDatabase.forTesting(NativeDatabase(file));
    final plan = await db.dayPlanDao.getOrCreatePlanForDate('2026-12-29');
    await db.dayPlanDao.insertBlock(
      planId: plan.id,
      revision: 0,
      startMinute: 510,
      endMinute: 540,
      label: '[AWS] AWS Business Case Appoved',
    );
    await db.customStatement(
      'ALTER TABLE day_plan_blocks DROP COLUMN source_ref',
    );
    await db.customStatement(
      'ALTER TABLE week_plan_objectives DROP COLUMN source_ref',
    );
    if (version < 70) await db.customStatement('DROP TABLE local_meta');
    await db.customStatement('PRAGMA user_version = $version');
    await db.close();
    return file;
  }

  for (final from in [69, 70]) {
    test(
      'upgrades from v$from: blocks keep their rows and gain source_ref',
      () async {
        final file = await seedAt(from);
        final db = AppDatabase.forTesting(NativeDatabase(file));
        addTearDown(db.close);

        final blocks = await db.dayPlanDao.getAllBlocks();
        expect(blocks.single.label, '[AWS] AWS Business Case Appoved');
        expect(blocks.single.sourceRef, isNull);

        // The new column is writable, and local_meta exists.
        final plan = await db.dayPlanDao.getOrCreatePlanForDate('2026-12-30');
        await db.dayPlanDao.insertBlock(
          planId: plan.id,
          revision: 0,
          startMinute: 540,
          endMinute: 570,
          label: 'x',
          sourceRef: 'activity:m1',
        );
        expect(
          (await db.dayPlanDao.getAllBlocks()).map((b) => b.sourceRef),
          contains('activity:m1'),
        );
        final week = await db.weekPlanDao.getOrCreatePlanForWeek('2026-12-28');
        await db.weekPlanDao.insertObjective(
          planId: week.id,
          label: 'r',
          sourceRef: 'risk:r1',
        );
        expect(
          (await db.weekPlanDao.getObjectivesForPlan(week.id)).single.sourceRef,
          'risk:r1',
        );
        await db.setOwnerUserId('u1');
        expect(await db.ownerUserId(), 'u1');
      },
    );
  }
}
