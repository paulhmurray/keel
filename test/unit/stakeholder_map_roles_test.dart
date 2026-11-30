import 'package:flutter_test/flutter_test.dart';
import 'package:keel/core/database/database.dart';
import 'package:keel/features/canvas/templates/instances/stakeholder_map/stakeholder_map_model.dart';
import 'package:keel/features/canvas/templates/instances/stakeholder_map/stakeholder_map_roles.dart';

Person _p(String id, String name, {String? role, String? org}) => Person(
  id: id,
  projectId: 'p',
  name: name,
  role: role,
  organisation: org,
  personType: 'colleague',
  isStakeholder: false,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

MapRole _role(
  String id,
  String name, {
  String? holder,
  bool readOnly = false,
}) => MapRole(
  id: id,
  source: StakeholderRoleSource.stakeholder,
  name: name,
  holderId: holder,
  readOnly: readOnly,
);

void main() {
  group('JSON', () {
    test('a role box round-trips; old one-person dots still load', () {
      const box = StakeholderDot(
        id: 'b',
        label: 'Sponsor',
        roleId: 'r1',
        roleSource: StakeholderRoleSource.team,
        personIds: ['x', 'y'],
      );
      final back = StakeholderMapContent.decode(
        const StakeholderMapContent(stakeholders: [box]).encode(),
      ).stakeholders.single;
      expect(back.label, 'Sponsor');
      expect(back.roleId, 'r1');
      expect(back.roleSource, StakeholderRoleSource.team);
      expect(back.personIds, ['x', 'y']);

      final old = StakeholderMapContent.decode(
        '{"stakeholders":[{"id":"d","person_id":"p1"}]}',
      ).stakeholders.single;
      expect(old.personIds, ['p1']);
      expect(old.isPersonBox, isTrue);
    });

    test('a one-person group with no name stays a group', () {
      const g = StakeholderDot(id: 'g', group: true, personIds: ['a']);
      expect(g.isPersonBox, isFalse);
      final back = StakeholderMapContent.decode(
        const StakeholderMapContent(stakeholders: [g]).encode(),
      ).stakeholders.single;
      expect(back.isGroup, isTrue);
      expect(back.isPersonBox, isFalse);
      expect(
        const StakeholderMapContent(stakeholders: [g]).containsPerson('a'),
        isFalse,
      );
    });

    test('still writes person_id for older Keel builds', () {
      final raw = StakeholderMapContent(
        stakeholders: [StakeholderDot.person(id: 'd', personId: 'p1')],
      ).encode();
      expect(raw, contains('"person_id":"p1"'));
    });
  });

  group('box membership', () {
    const box = StakeholderDot(id: 'b', roleId: 'r');

    test('the first person fills an empty role', () {
      final c = addPersonToBox(box, _role('r', 'Sponsor'), 'a');
      expect(c.holderChanged, isTrue);
      expect(c.holderId, 'a');
      expect(c.box.personIds, isEmpty);
    });

    test('later people join beside the holder', () {
      final c = addPersonToBox(box, _role('r', 'Sponsor', holder: 'a'), 'b');
      expect(c.holderChanged, isFalse);
      expect(c.box.personIds, ['b']);
      expect(boxPeople(c.box, _role('r', 'Sponsor', holder: 'a')), ['a', 'b']);
    });

    test('removing the holder hands the role on, or leaves it vacant', () {
      final role = _role('r', 'Sponsor', holder: 'a');
      final full = box.copyWith(personIds: ['b', 'c']);
      final c = removePersonFromBox(full, role, 'a');
      expect(c.holderId, 'b');
      expect(c.box.personIds, ['c']);

      final alone = removePersonFromBox(box, role, 'a');
      expect(alone.holderChanged, isTrue);
      expect(alone.holderId, isNull);
    });

    test('make lead swaps the holder into the box', () {
      final role = _role('r', 'Sponsor', holder: 'a');
      final c = makeBoxLead(box.copyWith(personIds: ['b']), role, 'b');
      expect(c.holderId, 'b');
      expect(c.box.personIds, ['a']);
    });

    test('a read-only (linked project) role is never written', () {
      final role = _role('r', 'Sponsor', readOnly: true);
      final c = addPersonToBox(box, role, 'a');
      expect(c.holderChanged, isFalse);
      expect(c.box.personIds, ['a']);
      final held = _role('r', 'Sponsor', holder: 'a', readOnly: true);
      expect(removePersonFromBox(box, held, 'a').holderChanged, isFalse);
    });

    test('a group just keeps its list', () {
      const g = StakeholderDot(id: 'g', label: 'Finance');
      final c = addPersonToBox(g, null, 'a');
      expect(c.box.personIds, ['a']);
      expect(addPersonToBox(c.box, null, 'a').box.personIds, ['a']);
      expect(removePersonFromBox(c.box, null, 'a').box.personIds, isEmpty);
    });
  });

  group('buildAddOptions', () {
    final people = [
      _p('a', 'Sarah Chen', role: 'CDO'),
      _p('b', 'Jen Rebeiro', org: 'Deloitte'),
      _p('c', 'Rosa Sarandon'),
    ];
    final roles = [
      _role('r1', 'Programme Sponsor', holder: 'b'),
      _role('r2', 'Change Lead'),
    ];
    List<AddOption> run(String q, {StakeholderMapContent? content}) =>
        buildAddOptions(
          query: q,
          people: people,
          roles: roles,
          content: content ?? const StakeholderMapContent(),
        );

    test('empty query lists roles, then people', () {
      final o = run('');
      expect(o.map((x) => x.kind).toList(), [
        AddOptionKind.role,
        AddOptionKind.role,
        AddOptionKind.person,
        AddOptionKind.person,
        AddOptionKind.person,
      ]);
    });

    test('name prefix beats a later word, which beats other fields', () {
      final o = run('sar');
      expect(o.first.person?.name, 'Sarah Chen');
      expect(o[1].person?.name, 'Rosa Sarandon');
    });

    test('a role is found by its holder and shows them', () {
      final o = run('jen');
      final role = o.firstWhere((x) => x.kind == AddOptionKind.role);
      expect(role.role!.name, 'Programme Sponsor');
      expect(role.holder!.name, 'Jen Rebeiro');
      // The person row names the role she holds.
      final person = o.firstWhere((x) => x.kind == AddOptionKind.person);
      expect(person.holds, ['Programme Sponsor']);
    });

    test('people are found by organisation', () {
      expect(
        run(
          'deloitte',
        ).where((x) => x.kind == AddOptionKind.person).single.person?.name,
        'Jen Rebeiro',
      );
    });

    test('new text offers a role and a group; an existing role does not', () {
      final o = run('Finance team');
      expect(o.map((x) => x.kind), [
        AddOptionKind.createRole,
        AddOptionKind.createGroup,
      ]);
      expect(
        run('change lead').where((x) => x.kind == AddOptionKind.createRole),
        isEmpty,
      );
    });

    test('items already on the map point at their box', () {
      final content = StakeholderMapContent(
        stakeholders: [
          StakeholderDot.person(id: 'd1', personId: 'a'),
          const StakeholderDot(id: 'd2', roleId: 'r2'),
        ],
      );
      final o = run('', content: content);
      expect(o.firstWhere((x) => x.person?.id == 'a').existing?.id, 'd1');
      expect(o.firstWhere((x) => x.role?.id == 'r2').existing?.id, 'd2');
      expect(o.firstWhere((x) => x.person?.id == 'b').existing, isNull);
    });

    test('an N/A role name still offers a group, not a duplicate role', () {
      final o = buildAddOptions(
        query: 'legal',
        people: const [],
        roles: [
          const MapRole(
            id: 'x',
            source: StakeholderRoleSource.stakeholder,
            name: 'Legal',
            applicable: false,
          ),
        ],
        content: const StakeholderMapContent(),
      );
      expect(o.map((x) => x.kind), [AddOptionKind.createGroup]);
    });

    test('roles marked N/A are left out', () {
      final o = buildAddOptions(
        query: '',
        people: const [],
        roles: [
          const MapRole(
            id: 'x',
            source: StakeholderRoleSource.stakeholder,
            name: 'Legal',
            applicable: false,
          ),
        ],
        content: const StakeholderMapContent(),
      );
      expect(o, isEmpty);
    });
  });
}
