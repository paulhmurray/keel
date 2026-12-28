import 'package:flutter_test/flutter_test.dart';
import 'package:keel/core/database/database.dart';
import 'package:keel/core/status/status_calculator.dart';

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

TimelineActivity _activity({
  required String id,
  required int startMonth,
  int? endMonth,
  String workPackageId = 'wp-1',
  String activityType = 'milestone',
  String status = 'not_started',
}) {
  final now = DateTime(2026, 1, 1);
  return TimelineActivity(
    id: id,
    workPackageId: workPackageId,
    projectId: 'p-test',
    name: id,
    activityType: activityType,
    startMonth: startMonth,
    endMonth: endMonth,
    status: status,
    isCritical: false,
    isBaseline: false,
    sortOrder: 0,
    createdAt: now,
    updatedAt: now,
  );
}

TimelineWorkPackage _wp({
  String id = 'wp-1',
  String rag = 'not_started',
  int? cascadeStartMonth,
  int? cascadeEndMonth,
}) {
  final now = DateTime(2026, 1, 1);
  return TimelineWorkPackage(
    id: id,
    projectId: 'p-test',
    name: id,
    colourTheme: 'wp1',
    sortOrder: 0,
    ragStatus: rag,
    cascadeStartMonth: cascadeStartMonth,
    cascadeEndMonth: cascadeEndMonth,
    createdAt: now,
    updatedAt: now,
  );
}

List<String> _ids(List<TimelineActivity> acts) =>
    acts.map((a) => a.id).toList();

void main() {
  // Fixed "today" for all tests: 5 Aug 2026. Month index 0 = Jun 2026,
  // so index 2 = Aug (current), 3 = Sep, 4 = Oct, 6 = Dec.
  final now = DateTime(2026, 8, 5);
  const month0 = '2026-06-01';
  final labels = [
    'Jun 26', 'Jul 26', 'Aug 26', 'Sep 26', 'Oct 26', 'Nov 26', 'Dec 26',
  ];

  group('work package Complete', () {
    Rag prog(List<String> rags) => StatusCalculator.computeProgrammeRag([
          for (var i = 0; i < rags.length; i++) _wp(id: 'w$i', rag: rags[i]),
        ]);

    test('round-trips as a status value', () {
      expect(ragFromString('complete'), Rag.complete);
      expect(Rag.complete.value, 'complete');
      expect(Rag.complete.label, 'Complete');
    });

    test('a finished work package never colours the programme', () {
      expect(prog(['complete', 'green']), Rag.green);
      expect(prog(['complete', 'amber', 'green']), Rag.amber);
      expect(prog(['complete', 'not_started']), Rag.notStarted);
    });

    test('the programme is complete only when every work package is', () {
      expect(prog(['complete', 'complete']), Rag.complete);
      expect(prog(['complete', 'red']), Rag.red);
    });

    test('finishing a work package reads as an improvement', () {
      expect(
        StatusCalculator.computeTrend(Rag.complete, Rag.green),
        RagTrend.improved,
      );
    });
  });

  group('upcomingMilestones — month0Date anchor', () {
    test('includes milestones inside the 90-day window', () {
      final acts = [
        _activity(id: 'sep', startMonth: 3),
        _activity(id: 'oct', startMonth: 4),
        _activity(id: 'dec', startMonth: 6),
      ];
      final result = StatusCalculator.upcomingMilestones(
          acts, labels, month0Date: month0, now: now);
      expect(_ids(result), ['sep', 'oct']);
    });

    test('a milestone later this month is still upcoming', () {
      final acts = [_activity(id: 'aug', startMonth: 2)];
      final result = StatusCalculator.upcomingMilestones(
          acts, labels, month0Date: month0, now: now);
      expect(_ids(result), ['aug']);
    });

    test('past months are excluded', () {
      final acts = [_activity(id: 'jul', startMonth: 1)];
      final result = StatusCalculator.upcomingMilestones(
          acts, labels, month0Date: month0, now: now);
      expect(result, isEmpty);
    });

    test('completed milestones are excluded', () {
      final acts = [
        _activity(id: 'sep-done', startMonth: 3, status: 'complete'),
        _activity(id: 'sep-open', startMonth: 3),
      ];
      final result = StatusCalculator.upcomingMilestones(
          acts, labels, month0Date: month0, now: now);
      expect(_ids(result), ['sep-open']);
    });

    test('only milestone-type activities are considered', () {
      final acts = [
        _activity(id: 'task', startMonth: 3, activityType: 'activity'),
        _activity(id: 'gate', startMonth: 3, activityType: 'gate'),
        _activity(
            id: 'deadline', startMonth: 4, activityType: 'hard_deadline'),
      ];
      final result = StatusCalculator.upcomingMilestones(
          acts, labels, month0Date: month0, now: now);
      expect(_ids(result), ['gate', 'deadline']);
    });

    test('anchor wins over unparseable labels', () {
      final acts = [_activity(id: 'sep', startMonth: 3)];
      final placeholders = List.generate(12, (i) => 'M$i');
      final result = StatusCalculator.upcomingMilestones(
          acts, placeholders, month0Date: month0, now: now);
      expect(_ids(result), ['sep']);
    });

    test('results sort by month index', () {
      final acts = [
        _activity(id: 'oct', startMonth: 4),
        _activity(id: 'sep', startMonth: 3),
      ];
      final result = StatusCalculator.upcomingMilestones(
          acts, labels, month0Date: month0, now: now);
      expect(_ids(result), ['sep', 'oct']);
    });
  });

  group('upcomingMilestones — label fallback (no month0Date)', () {
    test('parses "MMM yy" labels as generated by the Gantt header', () {
      final acts = [
        _activity(id: 'sep', startMonth: 3),
        _activity(id: 'dec', startMonth: 6),
      ];
      final result =
          StatusCalculator.upcomingMilestones(acts, labels, now: now);
      expect(_ids(result), ['sep']);
    });

    test('parses "MMM YYYY" labels', () {
      final acts = [_activity(id: 'sep', startMonth: 1)];
      final result = StatusCalculator.upcomingMilestones(
          acts, ['Aug 2026', 'Sep 2026'], now: now);
      expect(_ids(result), ['sep']);
    });

    test('bare "MMM" labels assume current or next year', () {
      final acts = [_activity(id: 'sep', startMonth: 1)];
      final result = StatusCalculator.upcomingMilestones(
          acts, ['Aug', 'Sep'], now: now);
      expect(_ids(result), ['sep']);
    });

    test('placeholder "M3" labels yield no matches rather than crashing', () {
      final acts = [_activity(id: 'sep', startMonth: 3)];
      final placeholders = List.generate(12, (i) => 'M$i');
      final result =
          StatusCalculator.upcomingMilestones(acts, placeholders, now: now);
      expect(result, isEmpty);
    });

    test('out-of-range month index is skipped', () {
      final acts = [_activity(id: 'beyond', startMonth: 40)];
      final result =
          StatusCalculator.upcomingMilestones(acts, labels, now: now);
      expect(result, isEmpty);
    });
  });

  group('wpMonthSpan', () {
    test('spans min activity start to max activity end, own WP only', () {
      final acts = [
        _activity(id: 'a', startMonth: 2, endMonth: 4),
        _activity(id: 'b', startMonth: 1),
        _activity(id: 'c', startMonth: 6, endMonth: 8),
        _activity(id: 'other', startMonth: 0, endMonth: 11,
            workPackageId: 'wp-other'),
      ];
      final span = StatusCalculator.wpMonthSpan(_wp(), acts);
      expect(span, (start: 1, end: 8));
    });

    test('cascaded WP with private activities falls back to the '
        'cascade span', () {
      final span = StatusCalculator.wpMonthSpan(
          _wp(cascadeStartMonth: 3, cascadeEndMonth: 7), const []);
      expect(span, (start: 3, end: 7));
    });

    test('no months anywhere → null', () {
      expect(StatusCalculator.wpMonthSpan(_wp(), const []), isNull);
    });
  });
}
