import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keel/core/database/database.dart';
import 'package:keel/features/canvas/templates/instances/stakeholder_map/stakeholder_map_model.dart';
import 'package:keel/features/canvas/templates/instances/stakeholder_map/stakeholder_map_view.dart';
import 'package:provider/provider.dart';

Future<void> runStakeholderMapTest(
  WidgetTester tester,
  AppDatabase db,
  CanvasTemplate template,
  Future<void> Function() body,
) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(1600, 900);
  await tester.pumpWidget(
    Provider<AppDatabase>.value(
      value: db,
      child: MaterialApp(
        home: Scaffold(body: StakeholderMapView(template: template)),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  try {
    await body();
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 100));
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  }
}

void main() {
  late AppDatabase db;

  setUp(() async {
    db = AppDatabase.memory();
    await db.projectDao.insertProject(
      ProjectsCompanion.insert(id: 'p1', name: 'P1'),
    );
  });

  tearDown(() async => db.close());

  Future<void> insertPerson(String id, String name, {String? role}) {
    return db.peopleDao.insertPerson(
      PersonsCompanion.insert(
        id: id,
        projectId: 'p1',
        name: name,
        role: Value(role),
      ),
    );
  }

  Future<CanvasTemplate> insertTemplate(String content) async {
    await db.canvasTemplatesDao.insertTemplate(
      CanvasTemplatesCompanion.insert(
        id: 't1',
        projectId: 'p1',
        templateType: 'stakeholder_map',
        name: 'Map',
        content: content,
      ),
    );
    return (await db.canvasTemplatesDao.getTemplateById('t1'))!;
  }

  testWidgets(
    'renders axis labels and the four quadrant labels in faint text',
    (tester) async {
      final t = await insertTemplate('{}');
      await runStakeholderMapTest(tester, db, t, () async {
        expect(find.text('LOW INTEREST'), findsOneWidget);
        expect(find.text('HIGH INTEREST'), findsOneWidget);
        expect(find.text('MANAGE CLOSELY'), findsOneWidget);
        expect(find.text('KEEP SATISFIED'), findsOneWidget);
        expect(find.text('KEEP INFORMED'), findsOneWidget);
        expect(find.text('MONITOR'), findsOneWidget);
        // Add button visible.
        expect(find.text('Add stakeholder'), findsOneWidget);
      });
    },
  );

  Future<void> insertRole(String id, String name, {String? personId}) {
    return db.stakeholderRoleDao.upsert(
      StakeholderRolesCompanion.insert(
        id: id,
        projectId: 'p1',
        roleName: name,
        roleType: 'accountable',
        personId: Value(personId),
      ),
    );
  }

  Future<StakeholderMapContent> saved() async => StakeholderMapContent.decode(
    (await db.canvasTemplatesDao.getTemplateById('t1'))!.content,
  );

  Finder inDialog(Finder f) =>
      find.descendant(of: find.byType(Dialog), matching: f);

  Future<void> openAddAndType(WidgetTester tester, String text) async {
    await tester.tap(find.text('Add stakeholder'));
    await tester.pumpAndSettle();
    await tester.enterText(inDialog(find.byType(TextField)), text);
    await tester.pumpAndSettle();
  }

  testWidgets('Add searches people as you type; Enter places the top match', (
    tester,
  ) async {
    await insertPerson('person-a', 'Sarah Chen', role: 'CDO');
    await insertPerson('person-b', 'Jen Rebeiro', role: 'Programme Sponsor');
    final t = await insertTemplate('{}');
    await runStakeholderMapTest(tester, db, t, () async {
      await openAddAndType(tester, 'sar');
      expect(inDialog(find.text('Sarah Chen')), findsOneWidget);
      expect(inDialog(find.text('Jen Rebeiro')), findsNothing);

      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      final content = await saved();
      expect(content.stakeholders.single.personIds, ['person-a']);
      expect(content.stakeholders.single.positionX, 0.5);
      expect(content.stakeholders.single.positionY, 0.5);

      // Searching again marks her as already on the map.
      await openAddAndType(tester, 'sarah');
      expect(inDialog(find.text('on map')), findsOneWidget);
    });
  });

  testWidgets('a defined role shows who holds it, and is found by their name', (
    tester,
  ) async {
    await insertPerson('person-b', 'Jen Rebeiro');
    await insertRole('r1', 'Programme Sponsor', personId: 'person-b');
    final t = await insertTemplate('{}');
    await runStakeholderMapTest(tester, db, t, () async {
      await openAddAndType(tester, 'jen');
      // The role row names its holder; Jen's own row names her role.
      final roleRow = inDialog(find.text('Stakeholder role · Jen Rebeiro'));
      expect(roleRow, findsOneWidget);
      expect(inDialog(find.text('Programme Sponsor')), findsNWidgets(2));
      await tester.tap(roleRow);
      await tester.pumpAndSettle();

      final box = (await saved()).stakeholders.single;
      expect(box.roleId, 'r1');
      expect(box.personIds, isEmpty, reason: 'the holder lives on the role');
      // The side panel lists the holder.
      expect(find.text('ROLE'), findsOneWidget);
      expect(find.text('Jen Rebeiro'), findsOneWidget);
    });
  });

  testWidgets(
    'Create role adds it to People roles; adding a person fills the role',
    (tester) async {
      await insertPerson('person-a', 'Sarah Chen');
      final t = await insertTemplate('{}');
      await runStakeholderMapTest(tester, db, t, () async {
        await openAddAndType(tester, 'Change Lead');
        await tester.tap(inDialog(find.text('Create role “Change Lead”')));
        await tester.pumpAndSettle();

        final roles = await db.stakeholderRoleDao.getForProject('p1');
        expect(roles.single.roleName, 'Change Lead');
        expect(roles.single.roleType, 'active');
        expect((await saved()).stakeholders.single.roleId, roles.single.id);
        expect(find.text('No one in this role yet.'), findsOneWidget);

        await tester.tap(find.text('Add person'));
        await tester.pumpAndSettle();
        await tester.tap(inDialog(find.text('Sarah Chen')));
        await tester.pumpAndSettle();

        final role = (await db.stakeholderRoleDao.getForProject('p1')).single;
        expect(role.personId, 'person-a');
        expect(find.text('In the role'), findsOneWidget);
      });
    },
  );

  testWidgets('a group holds several people and writes no role', (
    tester,
  ) async {
    await insertPerson('person-a', 'Sarah Chen');
    await insertPerson('person-b', 'Jen Rebeiro');
    final t = await insertTemplate('{}');
    await runStakeholderMapTest(tester, db, t, () async {
      await openAddAndType(tester, 'Finance team');
      await tester.tap(inDialog(find.text('Add group “Finance team”')));
      await tester.pumpAndSettle();
      for (final name in ['Sarah Chen', 'Jen Rebeiro']) {
        await tester.tap(find.text('Add person'));
        await tester.pumpAndSettle();
        await tester.tap(inDialog(find.text(name)));
        await tester.pumpAndSettle();
      }
      final box = (await saved()).stakeholders.single;
      expect(box.label, 'Finance team');
      expect(box.personIds, ['person-a', 'person-b']);
      expect(await db.stakeholderRoleDao.getForProject('p1'), isEmpty);
    });
  });

  testWidgets('clearing a one-person group\'s name keeps it a group', (
    tester,
  ) async {
    await insertPerson('person-a', 'Sarah Chen');
    final t = await insertTemplate(
      const StakeholderMapContent(
        stakeholders: [
          StakeholderDot(
            id: 'g',
            label: 'Finance',
            group: true,
            personIds: ['person-a'],
          ),
        ],
      ).encode(),
    );
    await runStakeholderMapTest(tester, db, t, () async {
      await tester.tap(find.text('Finance'));
      await tester.pumpAndSettle();
      final name = find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == 'Group name',
      );
      await tester.enterText(name, '');
      await tester.pumpAndSettle();
      expect(find.text('GROUP'), findsOneWidget);
      expect(name, findsOneWidget);
      final box = (await saved()).stakeholders.single;
      expect(box.isGroup, isTrue);
      expect(box.label, isNull);
    });
  });

  testWidgets('a box in the far corner is whole and can be tapped', (
    tester,
  ) async {
    await insertPerson('person-a', 'Sarah Chen');
    final t = await insertTemplate(
      StakeholderMapContent(
        stakeholders: [
          StakeholderDot.person(
            id: 'd',
            personId: 'person-a',
            positionX: 1.0,
            positionY: 1.0,
          ),
        ],
      ).encode(),
    );
    await runStakeholderMapTest(tester, db, t, () async {
      final grid = tester.getRect(find.byType(Stack).first);
      final label = tester.getRect(find.text('Sarah Chen'));
      expect(label.right, lessThanOrEqualTo(grid.right));
      expect(label.bottom, lessThanOrEqualTo(grid.bottom));
      await tester.tap(find.text('Sarah Chen'));
      await tester.pumpAndSettle();
      expect(find.text('STAKEHOLDER'), findsOneWidget);
    });
  });

  testWidgets('moving people in and out of a role updates the role in People', (
    tester,
  ) async {
    await insertPerson('person-a', 'Sarah Chen');
    await insertPerson('person-b', 'Jen Rebeiro');
    await insertRole('r1', 'Programme Sponsor', personId: 'person-a');
    final t = await insertTemplate(
      const StakeholderMapContent(
        stakeholders: [
          StakeholderDot(
            id: 'b',
            roleId: 'r1',
            roleSource: StakeholderRoleSource.stakeholder,
            personIds: ['person-b'],
          ),
        ],
      ).encode(),
    );
    Future<String?> holder() async =>
        (await db.stakeholderRoleDao.getForProject('p1')).single.personId;
    await runStakeholderMapTest(tester, db, t, () async {
      await tester.tap(find.text('Programme Sponsor'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Put in the role'));
      await tester.pumpAndSettle();
      expect(await holder(), 'person-b');
      expect((await saved()).stakeholders.single.personIds, ['person-a']);

      await tester.tap(find.byTooltip('Take out of the role'));
      await tester.pumpAndSettle();
      expect(await holder(), 'person-a');
      expect((await saved()).stakeholders.single.personIds, isEmpty);

      await tester.tap(find.byTooltip('Take out of the role'));
      await tester.pumpAndSettle();
      expect(await holder(), isNull);
      expect(find.text('No one in this role yet.'), findsOneWidget);
    });
  });

  testWidgets('filling a team role writes the team role', (tester) async {
    await insertPerson('person-a', 'Sarah Chen');
    await db.teamRoleDao.upsert(
      TeamRolesCompanion.insert(
        id: 'tr',
        projectId: 'p1',
        roleName: 'Solution Architect',
        teamGroup: 'technology',
      ),
    );
    final t = await insertTemplate('{}');
    await runStakeholderMapTest(tester, db, t, () async {
      await openAddAndType(tester, 'architect');
      await tester.tap(inDialog(find.text('Solution Architect')));
      await tester.pumpAndSettle();
      expect(find.text('Team role in People'), findsOneWidget);
      await tester.tap(find.text('Add person'));
      await tester.pumpAndSettle();
      await tester.tap(inDialog(find.text('Sarah Chen')));
      await tester.pumpAndSettle();
      final role = (await db.teamRoleDao.getForProject('p1')).single;
      expect(role.personId, 'person-a');
      expect(
        (await saved()).stakeholders.single.roleSource,
        StakeholderRoleSource.team,
      );
    });
  });

  testWidgets('tapping a dot opens the side panel with name + role', (
    tester,
  ) async {
    await insertPerson('person-a', 'Sarah Chen', role: 'CDO');
    final t = await insertTemplate(
      StakeholderMapContent(
        stakeholders: [
          const StakeholderDot(
            id: 'd1',
            personIds: ['person-a'],
            positionX: 0.85,
            positionY: 0.85,
            notes: 'first note',
          ),
        ],
      ).encode(),
    );
    await runStakeholderMapTest(tester, db, t, () async {
      // Tap the dot label. (The label text is the only finder we know is
      // exactly the person's name and sits inside the dot widget.)
      await tester.tap(find.text('Sarah Chen').first);
      await tester.pumpAndSettle();
      // Side panel header appears.
      expect(find.text('STAKEHOLDER'), findsOneWidget);
      // Role appears in the panel.
      expect(find.text('CDO'), findsOneWidget);
      // Quadrant label reflects the dot position.
      expect(find.textContaining('Keep Informed'), findsOneWidget);
      // Notes pre-populated.
      expect(find.text('first note'), findsOneWidget);
    });
  });

  testWidgets('editing notes in the side panel persists to the dot JSON', (
    tester,
  ) async {
    await insertPerson('p1', 'Anna');
    final t = await insertTemplate(
      StakeholderMapContent(
        stakeholders: [
          const StakeholderDot(id: 'd1', personIds: ['p1']),
        ],
      ).encode(),
    );
    await runStakeholderMapTest(tester, db, t, () async {
      await tester.tap(find.text('Anna').first);
      await tester.pumpAndSettle();

      final notes = find.byWidgetPredicate(
        (w) =>
            w is TextField &&
            (w.decoration?.hintText ?? '').contains('Engagement strategy'),
      );
      expect(notes, findsOneWidget);
      await tester.enterText(notes, 'Follow up after legal review');
      await tester.pump();

      final content = StakeholderMapContent.decode(
        (await db.canvasTemplatesDao.getTemplateById('t1'))!.content,
      );
      expect(content.stakeholders.single.notes, 'Follow up after legal review');
    });
  });

  testWidgets('"Remove from map" deletes the dot and closes the side panel', (
    tester,
  ) async {
    await insertPerson('p1', 'Anna');
    final t = await insertTemplate(
      StakeholderMapContent(
        stakeholders: [
          const StakeholderDot(id: 'd1', personIds: ['p1']),
        ],
      ).encode(),
    );
    await runStakeholderMapTest(tester, db, t, () async {
      await tester.tap(find.text('Anna').first);
      await tester.pumpAndSettle();
      expect(find.text('STAKEHOLDER'), findsOneWidget);

      await tester.tap(find.text('Remove from map'));
      await tester.pumpAndSettle();

      // Dot gone from DB.
      final content = StakeholderMapContent.decode(
        (await db.canvasTemplatesDao.getTemplateById('t1'))!.content,
      );
      expect(content.stakeholders, isEmpty);
      // Side panel header no longer present.
      expect(find.text('STAKEHOLDER'), findsNothing);
    });
  });
}
