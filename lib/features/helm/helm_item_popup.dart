import 'package:flutter/material.dart';

import '../../core/database/database.dart';
import '../../core/helm/helm_source.dart';
import '../../shared/theme/keel_colors.dart';
import '../actions/action_form.dart';
import '../decisions/decision_form.dart';
import '../raid/assumption_form.dart';
import '../raid/dependency_form.dart';
import '../raid/issue_form.dart';
import '../raid/risk_form.dart';
import '../raid/risk_review_session_dialog.dart';
import '../timeline/gantt/programme_gantt_view.dart'
    show showPlanActivityEditor;

/// Opens the real item behind a Helm row, block or rock in a pop-up over
/// Helm: the same full form its own register (or Plan) uses, so anything
/// can be updated without leaving Helm or switching project. Returns
/// false when the item no longer exists (deleted since), so the caller
/// can say so.
Future<bool> openHelmSource(
  BuildContext context,
  AppDatabase db,
  HelmSource source,
) async {
  Future<bool> show(Widget? form) async {
    if (form == null) return false;
    if (!context.mounted) return true;
    await showDialog<void>(context: context, builder: (_) => form);
    return true;
  }

  switch (source.kind) {
    case HelmSourceKind.action:
      final a = await db.actionsDao.getActionById(source.id);
      return show(
        a == null
            ? null
            : ActionFormDialog(
                projectId: a.projectId,
                db: db,
                action: a,
                startInViewMode: true,
              ),
      );
    case HelmSourceKind.risk:
      final r = await db.raidDao.getRiskById(source.id);
      return show(
        r == null
            ? null
            : RiskFormDialog(
                projectId: r.projectId,
                db: db,
                risk: r,
                startInViewMode: true,
              ),
      );
    case HelmSourceKind.issue:
      final i = await db.raidDao.getIssueById(source.id);
      return show(
        i == null
            ? null
            : IssueFormDialog(
                projectId: i.projectId,
                db: db,
                issue: i,
                startInViewMode: true,
              ),
      );
    case HelmSourceKind.assumption:
      final a = await db.raidDao.getAssumptionById(source.id);
      return show(
        a == null
            ? null
            : AssumptionFormDialog(
                projectId: a.projectId,
                db: db,
                assumption: a,
                startInViewMode: true,
              ),
      );
    case HelmSourceKind.dependency:
      final d = await db.raidDao.getDependencyById(source.id);
      return show(
        d == null
            ? null
            : DependencyFormDialog(
                projectId: d.projectId,
                db: db,
                dependency: d,
                startInViewMode: true,
              ),
      );
    case HelmSourceKind.decision:
      final d = await db.decisionsDao.getDecisionById(source.id);
      return show(
        d == null
            ? null
            : DecisionFormDialog(
                projectId: d.projectId,
                db: db,
                decision: d,
                startInViewMode: true,
              ),
      );
    case HelmSourceKind.activity:
      if (!context.mounted) return true;
      return showPlanActivityEditor(context, db, source.id);
    case HelmSourceKind.reviewSession:
      if (!context.mounted) return true;
      await showRiskReviewSession(context, db, source.id);
      return true;
  }
}

/// [openHelmSource], with a short note when the item has gone.
Future<void> openHelmSourceOrSay(
  BuildContext context,
  AppDatabase db,
  HelmSource source,
) async {
  final found = await openHelmSource(context, db, source);
  if (!found && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('That ${source.noun} no longer exists.')),
    );
  }
}

/// A small "open the item" icon for rows that carry a source (rocks,
/// blocks). Opens it in a pop-up over Helm.
class HelmOpenSourceButton extends StatelessWidget {
  final AppDatabase db;
  final HelmSource source;
  final double size;

  const HelmOpenSourceButton({
    super.key,
    required this.db,
    required this.source,
    this.size = 14,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Open the ${source.noun}',
      child: InkWell(
        onTap: () => openHelmSourceOrSay(context, db, source),
        borderRadius: BorderRadius.circular(3),
        child: Padding(
          padding: const EdgeInsets.all(3),
          child: Icon(Icons.open_in_new, size: size, color: KColors.textDim),
        ),
      ),
    );
  }
}
