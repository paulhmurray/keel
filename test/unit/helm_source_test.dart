import 'package:flutter_test/flutter_test.dart';
import 'package:keel/core/helm/helm_source.dart';
import 'package:keel/core/helm/planning_horizon.dart';

PlanningItem _item(PlanningKind kind, {String id = 'x1'}) => PlanningItem(
  kind: kind,
  id: id,
  projectId: 'p1',
  projectName: 'TAC',
  label: 'L',
  dateKind: 'K',
  dueIso: '2026-12-30',
);

void main() {
  test('round trip for every kind', () {
    for (final k in HelmSourceKind.values) {
      final s = HelmSource(k, 'abc-123');
      expect(HelmSource.decode(s.encode()), s);
    }
  });

  test('ids may contain colons (cascaded rows)', () {
    const id = 'cascade:activity:p9:a1';
    final s = HelmSource.decode('activity:$id');
    expect(s?.kind, HelmSourceKind.activity);
    expect(s?.id, id);
  });

  test('bad values decode to null, never throw', () {
    for (final bad in [null, '', 'risk', 'risk:', ':x', 'nope:x']) {
      expect(HelmSource.decode(bad), isNull, reason: '$bad');
    }
  });

  test('every horizon row maps to the item it opens', () {
    expect(
      sourceForPlanningItem(_item(PlanningKind.action)).kind,
      HelmSourceKind.action,
    );
    expect(
      sourceForPlanningItem(_item(PlanningKind.riskTreatment)).kind,
      HelmSourceKind.risk,
    );
    expect(
      sourceForPlanningItem(_item(PlanningKind.riskReview)).kind,
      HelmSourceKind.risk,
    );
    expect(
      sourceForPlanningItem(_item(PlanningKind.issue)).kind,
      HelmSourceKind.issue,
    );
    expect(
      sourceForPlanningItem(_item(PlanningKind.decision)).kind,
      HelmSourceKind.decision,
    );
    expect(
      sourceForPlanningItem(_item(PlanningKind.dependency)).kind,
      HelmSourceKind.dependency,
    );
    for (final k in [
      PlanningKind.milestone,
      PlanningKind.activityStart,
      PlanningKind.activityEnd,
    ]) {
      expect(
        sourceForPlanningItem(_item(k)),
        const HelmSource(HelmSourceKind.activity, 'x1'),
      );
    }
    // The rolled-up review row opens that project's review session.
    expect(
      sourceForPlanningItem(_item(PlanningKind.riskReviewSession)),
      const HelmSource(HelmSourceKind.reviewSession, 'p1'),
    );
  });

  test('a block or rock without a source falls back to its action', () {
    expect(
      effectiveSource(sourceRef: null, linkedActionId: 'a1'),
      const HelmSource(HelmSourceKind.action, 'a1'),
    );
    expect(
      effectiveSource(sourceRef: 'risk:r1', linkedActionId: 'a1'),
      const HelmSource(HelmSourceKind.risk, 'r1'),
    );
    expect(effectiveSource(sourceRef: null, linkedActionId: null), isNull);
  });

  test('every kind has a noun for its Open button', () {
    for (final k in HelmSourceKind.values) {
      expect(HelmSource(k, 'x').noun, isNotEmpty);
    }
  });
}
