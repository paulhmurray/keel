// Where a Helm block or week rock came from, as a short "kind:id" string
// stored in day_plan_blocks.source_ref / week_plan_objectives.source_ref.
// It lets Helm open the real item (a risk, an action, a plan milestone…)
// in place, long after the block was made — a block or rock otherwise
// keeps only its label.
import 'planning_horizon.dart';

enum HelmSourceKind {
  action,
  risk,
  issue,
  assumption,
  dependency,
  decision,

  /// A plan activity, task, milestone, gate, deadline or dependency marker
  /// (all timeline_activities rows).
  activity,

  /// A project's rolled-up overdue risk reviews; the id is the project id.
  reviewSession,
}

class HelmSource {
  final HelmSourceKind kind;
  final String id;
  const HelmSource(this.kind, this.id);

  String encode() => '${kind.name}:$id';

  /// Null for anything unreadable, so a bad value never breaks Helm.
  static HelmSource? decode(String? ref) {
    if (ref == null) return null;
    final i = ref.indexOf(':');
    if (i <= 0 || i == ref.length - 1) return null;
    final name = ref.substring(0, i);
    final kind = HelmSourceKind.values.where((k) => k.name == name).firstOrNull;
    if (kind == null) return null;
    return HelmSource(kind, ref.substring(i + 1));
  }

  /// What the "Open …" button says.
  String get noun => switch (kind) {
    HelmSourceKind.action => 'action',
    HelmSourceKind.risk => 'risk',
    HelmSourceKind.issue => 'issue',
    HelmSourceKind.assumption => 'assumption',
    HelmSourceKind.dependency => 'dependency',
    HelmSourceKind.decision => 'decision',
    HelmSourceKind.activity => 'plan item',
    HelmSourceKind.reviewSession => 'risk review',
  };

  @override
  bool operator ==(Object other) =>
      other is HelmSource && other.kind == kind && other.id == id;

  @override
  int get hashCode => Object.hash(kind, id);

  @override
  String toString() => encode();
}

/// The source of a rail horizon row.
HelmSource sourceForPlanningItem(PlanningItem it) => switch (it.kind) {
  PlanningKind.action => HelmSource(HelmSourceKind.action, it.id),
  PlanningKind.decision => HelmSource(HelmSourceKind.decision, it.id),
  PlanningKind.dependency => HelmSource(HelmSourceKind.dependency, it.id),
  PlanningKind.riskTreatment ||
  PlanningKind.riskReview => HelmSource(HelmSourceKind.risk, it.id),
  PlanningKind.riskReviewSession => HelmSource(
    HelmSourceKind.reviewSession,
    it.projectId,
  ),
  PlanningKind.issue => HelmSource(HelmSourceKind.issue, it.id),
  PlanningKind.activityStart ||
  PlanningKind.activityEnd ||
  PlanningKind.milestone => HelmSource(HelmSourceKind.activity, it.id),
};

/// The source a block or rock opens: its own, else (for older rows) the
/// action it links to.
HelmSource? effectiveSource({String? sourceRef, String? linkedActionId}) =>
    HelmSource.decode(sourceRef) ??
    (linkedActionId == null
        ? null
        : HelmSource(HelmSourceKind.action, linkedActionId));
