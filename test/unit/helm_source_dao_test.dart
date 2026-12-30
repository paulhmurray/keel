import 'package:flutter_test/flutter_test.dart';
import 'package:keel/core/database/database.dart';

/// Every hand-written copy of a block keeps the item it came from.
void main() {
  late AppDatabase db;
  setUp(() async {
    db = AppDatabase.memory();
    await db.projectDao.insertProject(
      ProjectsCompanion.insert(id: 'p1', name: 'TAC'),
    );
  });
  tearDown(() => db.close());

  test('"Revise from now" copies keep source_ref', () async {
    final plan = await db.dayPlanDao.getOrCreatePlanForDate('2026-12-30');
    await db.dayPlanDao.insertBlock(
      planId: plan.id,
      revision: 0,
      startMinute: 600,
      endMinute: 630,
      label: 'Risk: Transit Gateway slips',
      projectId: 'p1',
      sourceRef: 'risk:r19',
    );
    final rev = await db.dayPlanDao.startRevision(plan.id, 540);
    final copies = (await db.dayPlanDao.getBlocksForPlan(
      plan.id,
    )).where((b) => b.revision == rev).toList();
    expect(copies.single.sourceRef, 'risk:r19');
  });

  test('deleting a project clears links into it, keeps the blocks', () async {
    final plan = await db.dayPlanDao.getOrCreatePlanForDate('2026-12-30');
    await db.dayPlanDao.insertBlock(
      planId: plan.id,
      revision: 0,
      startMinute: 600,
      endMinute: 630,
      label: 'Risk: gone soon',
      projectId: 'p1',
      sourceRef: 'risk:r19',
    );
    final week = await db.weekPlanDao.getOrCreatePlanForWeek('2026-12-28');
    await db.weekPlanDao.insertObjective(
      planId: week.id,
      label: 'rock',
      projectId: 'p1',
      sourceRef: 'activity:m1',
    );

    await db.deleteProjectCascade('p1');

    final b = (await db.dayPlanDao.getAllBlocks()).single;
    expect(b.label, 'Risk: gone soon');
    expect(b.sourceRef, isNull);
    final o = (await db.weekPlanDao.getObjectivesForPlan(week.id)).single;
    expect(o.sourceRef, isNull);
  });
}
