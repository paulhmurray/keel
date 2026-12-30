import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:provider/provider.dart';

import '../../core/database/database.dart';
import '../../core/helm/day_plan_logic.dart';
import '../../shared/utils/date_utils.dart' as du;
import '../../core/helm/combine_latest.dart';
import '../../core/helm/helm_lens.dart';
import '../../core/helm/helm_source.dart';
import '../../core/helm/planning_horizon.dart';
import 'helm_item_popup.dart';
import 'helm_lens_chip.dart';
import '../../core/helm/project_headline.dart';
import '../../providers/settings_provider.dart';
import '../../providers/project_provider.dart';
import '../../core/raid/risk_rating.dart';
import '../../shared/theme/keel_colors.dart';
import '../../core/helm/week_ritual.dart';
import 'helm_quarter_view.dart';
import 'helm_week_view.dart';
import 'week_ritual_dialog.dart';

/// The three planning wavelengths. Day allocates hours, week allocates
/// intent, quarter allocates direction — never an hour grid above day.
enum HelmScale { day, week, quarter }

// ---------------------------------------------------------------------------
// Helm — the global daily time-blocking planner (Cal Newport style).
//
// One page per day: a time grid of 30-minute slots from 06:00 to 21:00,
// one column per revision. The morning ritual builds revision 0; when the
// day breaks, "Revise from now" opens a new column governing the rest of
// the day while the old column stays as the honest record. The rail on
// the right surfaces raw material from EVERY project — carry-over,
// overdue and due-today actions, unowned risks, pending decisions — to
// drag onto the grid.
// ---------------------------------------------------------------------------

const int kHelmDayStart = 6 * 60; // 06:00
const int kHelmDayEnd = 21 * 60; // 21:00
const int kHelmSlotMinutes = 30;
const double kHelmSlotHeight = 30.0;
const double kHelmColumnWidth = 216.0;

const List<(String, String)> kBlockKinds = [
  ('focus', 'Focus'),
  ('meeting', 'Meeting'),
  ('admin', 'Admin'),
  ('break', 'Break'),
  // Life outside work that the plan must protect — school pickup, an
  // appointment. Blocking it stops work from silently eating it.
  ('home', 'Home'),
];

Color blockKindColor(String kind) => switch (kind) {
  'meeting' => KColors.blue,
  'admin' => KColors.amber,
  'break' => KColors.textMuted,
  'home' => KColors.violet,
  _ => KColors.phosphor,
};

Color blockKindDimColor(String kind) => switch (kind) {
  'meeting' => KColors.blueDim,
  'admin' => KColors.amberDim,
  'break' => KColors.surface2,
  'home' => KColors.violetDim,
  _ => KColors.phosDim,
};

String _isoDate(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-'
    '${d.month.toString().padLeft(2, '0')}-'
    '${d.day.toString().padLeft(2, '0')}';

int _nowMinute() {
  final now = DateTime.now();
  return now.hour * 60 + now.minute;
}

/// Payload for dragging a rail item onto the grid (or, in week mode,
/// onto the objectives panel — which reads label/projectId/linkedActionId
/// dynamically).
class _RailDrag {
  final String label;
  final String kind;
  final String? projectId;
  final String? linkedActionId;
  final String? objectiveId;

  /// The item this came from (`risk:<id>`, core/helm/helm_source.dart),
  /// so the block or rock it makes can open it later. The week view reads
  /// it dynamically, like the other fields.
  final String? sourceRef;

  /// How long a block the drop makes. Null means one grid slot; a rock
  /// from the week plan carries its allocated length.
  final int? lengthMinutes;
  const _RailDrag({
    required this.label,
    required this.kind,
    this.projectId,
    this.linkedActionId,
    this.objectiveId,
    this.sourceRef,
    this.lengthMinutes,
  });
}

class HelmView extends StatefulWidget {
  // Rail item click-through. Items come from EVERY project; the shell
  // opens each in a pop-up over Helm without switching project.
  final void Function(ProjectAction)? onOpenAction;
  final void Function(Risk)? onOpenRisk;
  final void Function(Issue)? onOpenIssue;
  final void Function(Assumption)? onOpenAssumption;
  final void Function(ProgramDependency)? onOpenDependency;
  final void Function(Decision)? onOpenDecision;

  const HelmView({
    super.key,
    this.onOpenAction,
    this.onOpenRisk,
    this.onOpenIssue,
    this.onOpenAssumption,
    this.onOpenDependency,
    this.onOpenDecision,
  });

  @override
  State<HelmView> createState() => _HelmViewState();
}

class _HelmViewState extends State<HelmView> {
  // The two side columns around the day grid, and the focus toggle that
  // hides both once the day is charted.
  bool _leftOpen = true;
  bool _rightOpen = true;
  bool _focus = false;
  DateTime _date = DateTime.now();
  Timer? _clock;
  HelmScale _scale = HelmScale.day;

  // Streams are memoized, NOT created in build: the minute tick calls
  // setState, and a rebuild that hands StreamBuilder a fresh stream makes
  // it resubscribe and drop to its no-data state — a whole-page flicker
  // every minute. Reusing the same stream instance keeps rebuilds paint-only.
  Stream<DayPlan?>? _planStream;
  String? _planStreamDate;
  Stream<List<DayPlanBlock>>? _blocksStream;
  String? _blocksStreamPlanId;
  // This week's plan — feeds the day view its mission line and rocks.
  Stream<WeekPlan?>? _weekPlanStream;
  String? _weekPlanMondayIso;
  Stream<List<WeekPlanObjective>>? _weekObjectivesStream;
  String? _weekObjectivesPlanId;
  // The Monday/Friday nudge, once dismissed, stays quiet for the session.
  bool _nudgeDismissed = false;

  bool get _isToday => _isoDate(_date) == _isoDate(DateTime.now());

  @override
  void initState() {
    super.initState();
    // Minute tick keeps the now-line and NOW highlight honest.
    _clock = Timer.periodic(const Duration(minutes: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _clock?.cancel();
    super.dispose();
  }

  Stream<DayPlan?> _planStreamFor(AppDatabase db, String dateIso) {
    if (_planStreamDate != dateIso) {
      _planStreamDate = dateIso;
      _planStream = db.dayPlanDao.watchPlanForDate(dateIso);
      _blocksStreamPlanId = null;
      _blocksStream = null;
    }
    return _planStream!;
  }

  Stream<List<DayPlanBlock>> _blocksStreamFor(AppDatabase db, String planId) {
    if (_blocksStreamPlanId != planId) {
      _blocksStreamPlanId = planId;
      _blocksStream = db.dayPlanDao.watchBlocksForPlan(planId);
    }
    return _blocksStream!;
  }

  Stream<WeekPlan?> _weekPlanStreamFor(AppDatabase db) {
    final mondayIso = _isoDate(mondayOf(_date));
    if (_weekPlanMondayIso != mondayIso) {
      _weekPlanMondayIso = mondayIso;
      _weekPlanStream = db.weekPlanDao.watchPlanForWeek(mondayIso);
      _weekObjectivesPlanId = null;
      _weekObjectivesStream = null;
    }
    return _weekPlanStream!;
  }

  Stream<List<WeekPlanObjective>> _weekObjectivesFor(
    AppDatabase db,
    String planId,
  ) {
    if (_weekObjectivesPlanId != planId) {
      _weekObjectivesPlanId = planId;
      _weekObjectivesStream = db.weekPlanDao.watchObjectivesForPlan(planId);
    }
    return _weekObjectivesStream!;
  }

  /// Starts a day: creates its plan, and nothing else. The rocks the
  /// week allocated to this day wait in the Today column until they are
  /// dragged onto the grid or placed — the week decides what, the
  /// morning decides when. An existing plan is never touched.
  Future<void> _chartDay(AppDatabase db, String dateIso) async {
    final existing = await db.dayPlanDao.getPlanForDate(dateIso);
    if (existing != null) return;
    await db.dayPlanDao.getOrCreatePlanForDate(dateIso);
  }

  /// The Monday and Friday nudges for the current week. Quiet on other
  /// days of the week once the plan exists, and after a dismiss.
  Widget _weekNudge(AppDatabase db) {
    if (_nudgeDismissed || !_isToday) return const SizedBox.shrink();
    return StreamBuilder<WeekPlan?>(
      stream: _weekPlanStreamFor(db),
      builder: (context, planSnap) {
        if (planSnap.connectionState == ConnectionState.waiting) {
          return const SizedBox.shrink();
        }
        final plan = planSnap.data;
        Widget banner(
          String text,
          String action, {
          bool forNextWeek = false,
        }) => Container(
          margin: const EdgeInsets.fromLTRB(16, 10, 16, 0),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(
            color: KColors.amber.withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: KColors.amber.withValues(alpha: 0.5)),
          ),
          child: Row(
            children: [
              Icon(Icons.view_week_outlined, size: 14, color: KColors.amber),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  style: TextStyle(color: KColors.text, fontSize: 12),
                ),
              ),
              TextButton(
                onPressed: () => showWeekRitual(
                  context,
                  db: db,
                  // The Friday ritual looks back at THIS week and charts
                  // the next, so it runs for next Monday.
                  date: forNextWeek
                      ? _date.add(const Duration(days: 7))
                      : _date,
                ),
                child: Text(
                  action,
                  style: TextStyle(color: KColors.amber, fontSize: 12),
                ),
              ),
              IconButton(
                icon: Icon(Icons.close, size: 14, color: KColors.textMuted),
                tooltip: 'Not now',
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                onPressed: () => setState(() => _nudgeDismissed = true),
              ),
            ],
          ),
        );
        if (plan == null) {
          return banner(
            _date.weekday == DateTime.monday
                ? 'It\'s Monday. Chart the week before the day.'
                : 'This week has no plan yet. The day is easier with one.',
            'Chart the week',
          );
        }
        return StreamBuilder<List<WeekPlanObjective>>(
          stream: _weekObjectivesFor(db, plan.id),
          builder: (context, objSnap) {
            final objectives = objSnap.data ?? const <WeekPlanObjective>[];
            if (weekNeedsCharting(plan, objectives)) {
              return banner(
                _date.weekday == DateTime.monday
                    ? 'It\'s Monday. Chart the week before the day.'
                    : 'This week has no rocks yet. The day is easier with some.',
                'Chart the week',
              );
            }
            if (weekNeedsReview(plan, objectives, _date)) {
              return banner(
                'The week is ending. Review it and chart the next.',
                'Review and chart',
                forNextWeek: true,
              );
            }
            return const SizedBox.shrink();
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final db = context.read<AppDatabase>();
    final dateIso = _isoDate(_date);

    final anchorMonth = context
        .watch<SettingsProvider>()
        .settings
        .quarterAnchorMonth;

    void navigate(int direction) {
      setState(() {
        switch (_scale) {
          case HelmScale.day:
            _date = _date.add(Duration(days: direction));
          case HelmScale.week:
            _date = _date.add(Duration(days: 7 * direction));
          case HelmScale.quarter:
            final qs = quarterStartOf(_date, anchorMonth);
            _date = DateTime(qs.year, qs.month + 3 * direction, 1);
        }
      });
    }

    final isCurrent = switch (_scale) {
      HelmScale.day => _isToday,
      HelmScale.week =>
        _isoDate(mondayOf(_date)) == _isoDate(mondayOf(DateTime.now())),
      HelmScale.quarter =>
        quarterStartOf(_date, anchorMonth) ==
            quarterStartOf(DateTime.now(), anchorMonth),
    };

    Widget scaledBody(Widget mainView, {double railMinWidth = 760}) {
      return Expanded(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final showRail = constraints.maxWidth >= railMinWidth;
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: mainView),
                if (showRail) ...[
                  Container(width: 1, color: KColors.border),
                  _PlanningRail(
                    db: db,
                    date: _date,
                    onOpenAction: widget.onOpenAction,
                    onOpenRisk: widget.onOpenRisk,
                    onOpenIssue: widget.onOpenIssue,
                    onOpenAssumption: widget.onOpenAssumption,
                    onOpenDependency: widget.onOpenDependency,
                    onOpenDecision: widget.onOpenDecision,
                  ),
                ],
              ],
            );
          },
        ),
      );
    }

    return Column(
      children: [
        _HelmHeader(
          date: _date,
          scale: _scale,
          anchorMonth: anchorMonth,
          isCurrent: isCurrent,
          onPrev: () => navigate(-1),
          onNext: () => navigate(1),
          onToday: () => setState(() => _date = DateTime.now()),
          onScale: (s) => setState(() => _scale = s),
          focus: _focus,
          onFocus: _scale == HelmScale.day
              ? () => setState(() => _focus = !_focus)
              : null,
        ),
        if (_scale == HelmScale.quarter)
          scaledBody(
            HelmQuarterView(
              db: db,
              date: _date,
              anchorMonth: anchorMonth,
              onOpenWeek: (monday) => setState(() {
                _date = monday;
                _scale = HelmScale.week;
              }),
            ),
          )
        else if (_scale == HelmScale.week)
          scaledBody(
            HelmWeekView(
              db: db,
              date: _date,
              anchorMonth: anchorMonth,
              onOpenDay: (day) => setState(() {
                _date = day;
                _scale = HelmScale.day;
              }),
            ),
          )
        else
          Expanded(
            child: StreamBuilder<DayPlan?>(
              stream: _planStreamFor(db, dateIso),
              builder: (context, planSnap) {
                if (planSnap.connectionState == ConnectionState.waiting) {
                  return const Center(
                    child: CircularProgressIndicator(strokeWidth: 1.5),
                  );
                }
                final plan = planSnap.data;
                return StreamBuilder<List<DayPlanBlock>>(
                  stream: plan == null
                      ? const Stream<List<DayPlanBlock>>.empty()
                      : _blocksStreamFor(db, plan.id),
                  builder: (context, blockSnap) {
                    final blocks = blockSnap.data ?? const <DayPlanBlock>[];
                    final prefs = context.watch<SettingsProvider>().settings;
                    final window = effectiveDayWindow(
                      start: prefs.helmDayStartMinute,
                      end: prefs.helmDayEndMinute,
                      blocks: [
                        for (final b in blocks)
                          (startMinute: b.startMinute, endMinute: b.endMinute),
                      ],
                    );
                    return StreamBuilder<WeekPlan?>(
                      stream: _weekPlanStreamFor(db),
                      builder: (context, weekSnap) {
                        final week = weekSnap.data;
                        final mission = week == null
                            ? null
                            : parseDayMissions(
                                week.dayMissionsJson,
                              )[_date.weekday - 1];
                        Widget withObjectives(
                          Widget Function(List<WeekPlanObjective>) build,
                        ) => week == null
                            ? build(const [])
                            : StreamBuilder<List<WeekPlanObjective>>(
                                stream: _weekObjectivesFor(db, week.id),
                                builder: (_, s) => build(s.data ?? const []),
                              );
                        return withObjectives((objectives) {
                          return LayoutBuilder(
                            builder: (context, constraints) {
                              // Three columns: Today | grid | Ahead. The
                              // right column folds first as the window
                              // narrows, then the left; Focus folds both.
                              final w = constraints.maxWidth;
                              final leftRoom = w >= 800;
                              final rightRoom = w >= 1100;
                              final showLeft = leftRoom && !_focus && _leftOpen;
                              final showRight =
                                  rightRoom && !_focus && _rightOpen;
                              final grid = plan == null
                                  ? _EmptyDay(
                                      isToday: _isToday,
                                      onChart: () => _chartDay(db, dateIso),
                                    )
                                  : _TimeGrid(
                                      plan: plan,
                                      blocks: blocks,
                                      isToday: _isToday,
                                      db: db,
                                      mission: mission,
                                      dayStart: window.start,
                                      dayEnd: window.end,
                                    );
                              _PlanningRail rail(_RailSide side) =>
                                  _PlanningRail(
                                    db: db,
                                    date: _date,
                                    side: side,
                                    plan: plan,
                                    blocks: blocks,
                                    objectives: objectives,
                                    dayStart: window.start,
                                    dayEnd: window.end,
                                    onCollapse: () => setState(() {
                                      if (side == _RailSide.today) {
                                        _leftOpen = false;
                                      } else {
                                        _rightOpen = false;
                                      }
                                    }),
                                    onOpenAction: widget.onOpenAction,
                                    onOpenRisk: widget.onOpenRisk,
                                    onOpenIssue: widget.onOpenIssue,
                                    onOpenAssumption: widget.onOpenAssumption,
                                    onOpenDependency: widget.onOpenDependency,
                                    onOpenDecision: widget.onOpenDecision,
                                  );
                              return Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (leftRoom && !_focus) ...[
                                    if (showLeft)
                                      rail(_RailSide.today)
                                    else
                                      _RailStrip(
                                        label: 'TODAY',
                                        icon: Icons.today_outlined,
                                        // Rocks still off the grid live in
                                        // this column; say so while it is
                                        // folded.
                                        badge: plan == null
                                            ? 0
                                            : dayRocks(
                                                objectives: objectives,
                                                weekday: _date.weekday - 1,
                                                planId: plan.id,
                                                blocks: blocks,
                                                revisionStarts:
                                                    parseRevisionStarts(
                                                      plan.revisionStartsJson,
                                                    ),
                                              ).where((r) => !r.onGrid).length,
                                        onTap: () =>
                                            setState(() => _leftOpen = true),
                                      ),
                                    Container(width: 1, color: KColors.border),
                                  ],
                                  Expanded(
                                    child: Column(
                                      children: [
                                        _weekNudge(db),
                                        Expanded(child: grid),
                                      ],
                                    ),
                                  ),
                                  if (rightRoom && !_focus) ...[
                                    Container(width: 1, color: KColors.border),
                                    if (showRight)
                                      rail(_RailSide.ahead)
                                    else
                                      _RailStrip(
                                        label: 'AHEAD',
                                        icon: Icons.next_week_outlined,
                                        onTap: () =>
                                            setState(() => _rightOpen = true),
                                      ),
                                  ],
                                ],
                              );
                            },
                          );
                        });
                      },
                    );
                  },
                );
              },
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Header
// ---------------------------------------------------------------------------

class _HelmHeader extends StatelessWidget {
  final DateTime date;
  final HelmScale scale;
  final int anchorMonth;
  final bool isCurrent; // today / this week / this quarter
  final VoidCallback onPrev, onNext, onToday;
  final ValueChanged<HelmScale> onScale;
  // Day scale only: hide both side columns so the grid stands alone.
  final bool focus;
  final VoidCallback? onFocus;

  const _HelmHeader({
    required this.date,
    required this.scale,
    required this.anchorMonth,
    required this.isCurrent,
    required this.onPrev,
    required this.onNext,
    required this.onToday,
    required this.onScale,
    this.focus = false,
    this.onFocus,
  });

  static const _weekdays = [
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday',
    'Sunday',
  ];
  static const _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 56,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      decoration: BoxDecoration(
        color: KColors.surface,
        border: Border(bottom: BorderSide(color: KColors.border)),
      ),
      // The centre pane can get narrow with both side panels open —
      // shed the legend first, then the weekday, then the wordmark and the
      // lens label, then shrink Today and the arrows, rather than overflow.
      child: LayoutBuilder(
        builder: (context, constraints) {
          final showLegend =
              constraints.maxWidth >= 1240 && scale == HelmScale.day;
          final compactDate = constraints.maxWidth < 760;
          final narrow = constraints.maxWidth < 880;
          final tight = constraints.maxWidth < 540;
          final arrowDensity = tight
              ? VisualDensity.compact
              : VisualDensity.standard;
          final todayLabel = switch (scale) {
            HelmScale.day => 'Today',
            HelmScale.week => 'This week',
            HelmScale.quarter => 'This quarter',
          };
          final monday = mondayOf(date);
          final label = switch (scale) {
            HelmScale.quarter => quarterLabel(
              quarterStartOf(date, anchorMonth),
              anchorMonth,
            ),
            HelmScale.week =>
              'Week of ${monday.day} ${_months[monday.month - 1]} ${monday.year}',
            HelmScale.day =>
              compactDate
                  ? '${date.day} ${_months[date.month - 1]} ${date.year}'
                  : '${_weekdays[date.weekday - 1]} ${date.day} '
                        '${_months[date.month - 1]} ${date.year}',
          };
          return Row(
            children: [
              if (!narrow) ...[
                Text(
                  'HELM',
                  style: GoogleFonts.syne(
                    color: KColors.amber,
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                    letterSpacing: 0.2,
                  ),
                ),
                const SizedBox(width: 12),
              ],
              for (final (s, chipLabel) in const [
                (HelmScale.day, 'Day'),
                (HelmScale.week, 'Week'),
                (HelmScale.quarter, 'Quarter'),
              ]) ...[
                _RailModeChip(
                  label: chipLabel,
                  selected: scale == s,
                  onTap: () => onScale(s),
                ),
                const SizedBox(width: 4),
              ],
              SizedBox(width: tight ? 4 : 12),
              IconButton(
                visualDensity: arrowDensity,
                icon: Icon(
                  Icons.chevron_left,
                  size: 18,
                  color: KColors.textDim,
                ),
                onPressed: onPrev,
                tooltip: switch (scale) {
                  HelmScale.day => 'Previous day',
                  HelmScale.week => 'Previous week',
                  HelmScale.quarter => 'Previous quarter',
                },
              ),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: GoogleFonts.jetBrainsMono(
                    color: KColors.text,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                visualDensity: arrowDensity,
                icon: Icon(
                  Icons.chevron_right,
                  size: 18,
                  color: KColors.textDim,
                ),
                onPressed: onNext,
                tooltip: switch (scale) {
                  HelmScale.day => 'Next day',
                  HelmScale.week => 'Next week',
                  HelmScale.quarter => 'Next quarter',
                },
              ),
              if (!isCurrent)
                tight
                    ? IconButton(
                        visualDensity: VisualDensity.compact,
                        icon: Icon(Icons.today, size: 16, color: KColors.amber),
                        tooltip: todayLabel,
                        onPressed: onToday,
                      )
                    : TextButton(
                        onPressed: onToday,
                        child: Text(
                          todayLabel,
                          style: TextStyle(color: KColors.amber, fontSize: 12),
                        ),
                      ),
              SizedBox(width: tight ? 4 : 10),
              // Icon-only keeps its size; the labelled chip ellipsizes.
              if (narrow)
                const HelmLensChip(compact: true)
              else
                const Flexible(child: HelmLensChip()),
              const Spacer(),
              if (onFocus != null)
                Tooltip(
                  message: focus
                      ? 'Show the planning columns'
                      : 'Focus: hide both planning columns, grid only',
                  child: IconButton(
                    icon: Icon(
                      focus
                          ? Icons.center_focus_strong
                          : Icons.center_focus_weak,
                      size: 18,
                      color: focus ? KColors.amber : KColors.textDim,
                    ),
                    onPressed: onFocus,
                  ),
                ),
              if (showLegend)
                for (final (kind, label) in kBlockKinds) ...[
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: blockKindColor(kind),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    label,
                    style: TextStyle(color: KColors.textDim, fontSize: 11),
                  ),
                  const SizedBox(width: 12),
                ],
            ],
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Empty state
// ---------------------------------------------------------------------------

class _EmptyDay extends StatelessWidget {
  final bool isToday;
  final VoidCallback onChart;

  const _EmptyDay({required this.isToday, required this.onChart});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.explore_outlined, size: 48, color: KColors.textMuted),
          const SizedBox(height: 16),
          Text(
            isToday ? 'Chart your day' : 'No plan for this day',
            style: GoogleFonts.syne(
              color: KColors.text,
              fontSize: 18,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: 380,
            child: Text(
              'Block the day in 30-minute slots — meetings, focus work on '
              'actions, admin. Any rocks your week put on this day wait in '
              'the Today column; drag each onto its hour. When the day '
              'changes course, revise the remainder in a new column and '
              'keep the original as the record.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: KColors.textDim,
                fontSize: 12,
                height: 1.5,
              ),
            ),
          ),
          const SizedBox(height: 20),
          ElevatedButton.icon(
            onPressed: onChart,
            icon: const Icon(Icons.grid_on_outlined, size: 16),
            label: Text(isToday ? 'Start today\'s plan' : 'Plan this day'),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Time grid — one column per revision
// ---------------------------------------------------------------------------

class _TimeGrid extends StatelessWidget {
  final DayPlan plan;
  final List<DayPlanBlock> blocks;
  final bool isToday;
  final AppDatabase db;
  // The day's one-line mission from the weekly plan, when set.
  final String? mission;
  final int dayStart;
  final int dayEnd;

  const _TimeGrid({
    required this.plan,
    required this.blocks,
    required this.isToday,
    required this.db,
    required this.dayStart,
    required this.dayEnd,
    this.mission,
  });

  @override
  Widget build(BuildContext context) {
    final starts = parseRevisionStarts(plan.revisionStartsJson);
    final revisions = plan.currentRevision + 1;
    final gridHeight = (dayEnd - dayStart) / kHelmSlotMinutes * kHelmSlotHeight;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Row(
            children: [
              if (mission != null) ...[
                Icon(Icons.flag, size: 12, color: KColors.amber),
                const SizedBox(width: 5),
                Flexible(
                  flex: 2,
                  child: Text(
                    mission!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: KColors.text,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
              ],
              Flexible(child: _focusSummary(starts)),
              const Spacer(),
              if (isToday)
                Tooltip(
                  message:
                      'The day changed course? Redraw the remainder in a '
                      'new column — the original plan stays as the record.',
                  child: OutlinedButton.icon(
                    onPressed: () => _reviseFromNow(context, starts),
                    icon: Icon(Icons.alt_route, size: 14, color: KColors.amber),
                    label: Text(
                      'Revise from now',
                      style: TextStyle(color: KColors.amber, fontSize: 12),
                    ),
                    style: OutlinedButton.styleFrom(
                      side: BorderSide(color: KColors.amber, width: 1),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _TimeAxis(
                    height: gridHeight,
                    dayStart: dayStart,
                    dayEnd: dayEnd,
                  ),
                  for (var r = 0; r < revisions; r++)
                    Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: _RevisionColumn(
                        plan: plan,
                        revision: r,
                        isLatest: r == plan.currentRevision,
                        revisionStarts: starts,
                        blocks: blocks.where((b) => b.revision == r).toList(),
                        isToday: isToday,
                        db: db,
                        dayStart: dayStart,
                        dayEnd: dayEnd,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _focusSummary(List<int> starts) {
    final schedule = effectiveSchedule(blocks, starts);
    final focusMinutes = schedule
        .where((b) => b.kind == 'focus')
        .fold<int>(0, (sum, b) => sum + (b.endMinute - b.startMinute));
    final meetingMinutes = schedule
        .where((b) => b.kind == 'meeting')
        .fold<int>(0, (sum, b) => sum + (b.endMinute - b.startMinute));
    String fmt(int m) => m % 60 == 0 ? '${m ~/ 60}h' : '${m ~/ 60}h${m % 60}m';
    return Text(
      'Focus ${fmt(focusMinutes)} · Meetings ${fmt(meetingMinutes)}',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: GoogleFonts.jetBrainsMono(color: KColors.textDim, fontSize: 12),
    );
  }

  Future<void> _reviseFromNow(BuildContext context, List<int> starts) async {
    var at = (_nowMinute() ~/ kHelmSlotMinutes) * kHelmSlotMinutes;
    at = at.clamp(dayStart, dayEnd - kHelmSlotMinutes);
    final lastStart = starts.isEmpty ? dayStart : starts.last;
    if (at <= lastStart) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Already revised from this point — adjust the latest '
            'column instead.',
          ),
        ),
      );
      return;
    }
    await db.dayPlanDao.startRevision(plan.id, at);
  }
}

class _TimeAxis extends StatelessWidget {
  final double height;
  final int dayStart;
  final int dayEnd;
  const _TimeAxis({
    required this.height,
    required this.dayStart,
    required this.dayEnd,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 48,
      height: height + 20,
      child: Stack(
        children: [
          for (var m = dayStart; m <= dayEnd; m += 60)
            Positioned(
              top: (m - dayStart) / kHelmSlotMinutes * kHelmSlotHeight + 14,
              right: 6,
              child: Text(
                formatMinute(m),
                style: GoogleFonts.jetBrainsMono(
                  color: KColors.textMuted,
                  fontSize: 10,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _RevisionColumn extends StatelessWidget {
  final DayPlan plan;
  final int revision;
  final bool isLatest;
  final List<int> revisionStarts;
  final List<DayPlanBlock> blocks;
  final bool isToday;
  final AppDatabase db;
  final int dayStart;
  final int dayEnd;

  const _RevisionColumn({
    required this.plan,
    required this.revision,
    required this.isLatest,
    required this.revisionStarts,
    required this.blocks,
    required this.isToday,
    required this.db,
    required this.dayStart,
    required this.dayEnd,
  });

  /// The minute this column starts governing (rev 0 = start of day).
  int get _columnStart =>
      revision == 0 ? dayStart : revisionStarts[revision - 1];

  @override
  Widget build(BuildContext context) {
    final gridHeight = (dayEnd - dayStart) / kHelmSlotMinutes * kHelmSlotHeight;
    final slotCount = (dayEnd - dayStart) ~/ kHelmSlotMinutes;
    final nowMin = _nowMinute();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: 20,
          child: Text(
            revision == 0
                ? 'PLAN'
                : 'REV $revision · from ${formatMinute(_columnStart)}',
            style: GoogleFonts.jetBrainsMono(
              color: isLatest ? KColors.amber : KColors.textMuted,
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
            ),
          ),
        ),
        Container(
          width: kHelmColumnWidth,
          height: gridHeight,
          decoration: BoxDecoration(
            border: Border.all(
              color: isLatest ? KColors.border2 : KColors.border,
            ),
            borderRadius: BorderRadius.circular(4),
            color: isLatest ? KColors.surface : KColors.bg,
          ),
          child: Stack(
            children: [
              // Slot lattice — drop targets + tap-to-create on the
              // latest column, from its governing start onward.
              for (var s = 0; s < slotCount; s++) _slotCell(context, s),
              // Blocks
              for (final b in blocks) _positionedBlock(context, b),
              // Now line
              if (isToday && nowMin >= dayStart && nowMin <= dayEnd)
                Positioned(
                  top: (nowMin - dayStart) / kHelmSlotMinutes * kHelmSlotHeight,
                  left: 0,
                  right: 0,
                  child: Container(height: 1.5, color: KColors.red),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _slotCell(BuildContext context, int slotIndex) {
    final minute = dayStart + slotIndex * kHelmSlotMinutes;
    final editable = isLatest && minute >= _columnStart;
    final isHour = minute % 60 == 0;
    final cell = Positioned(
      top: slotIndex * kHelmSlotHeight,
      left: 0,
      right: 0,
      height: kHelmSlotHeight,
      child: DragTarget<Object>(
        onWillAcceptWithDetails: (d) =>
            editable && (d.data is _RailDrag || d.data is DayPlanBlock),
        onAcceptWithDetails: (d) => _dropOnSlot(d.data, minute),
        builder: (context, candidates, _) {
          return InkWell(
            onTap: editable ? () => _createAt(context, minute) : null,
            child: Container(
              decoration: BoxDecoration(
                color: candidates.isNotEmpty
                    ? KColors.amber.withValues(alpha: 0.15)
                    : (editable
                          ? Colors.transparent
                          : KColors.bg.withValues(alpha: 0.4)),
                border: Border(
                  top: BorderSide(
                    color: isHour ? KColors.border2 : KColors.border,
                    width: slotIndex == 0 ? 0 : 1,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
    return cell;
  }

  Future<void> _dropOnSlot(Object payload, int minute) async {
    if (payload is DayPlanBlock) {
      await db.dayPlanDao.moveBlock(plan.id, payload.id, minute);
    } else if (payload is _RailDrag) {
      await db.dayPlanDao.insertBlock(
        planId: plan.id,
        revision: revision,
        startMinute: minute,
        endMinute: droppedBlockEnd(
          startMinute: minute,
          lengthMinutes: payload.lengthMinutes ?? kHelmSlotMinutes,
          dayEnd: dayEnd,
          slotMinutes: kHelmSlotMinutes,
        ),
        label: payload.label,
        kind: payload.kind,
        projectId: payload.projectId,
        linkedActionId: payload.linkedActionId,
        objectiveId: payload.objectiveId,
        sourceRef: payload.sourceRef,
      );
    }
  }

  Future<void> _createAt(BuildContext context, int minute) async {
    final result = await showDialog<_BlockDialogResult>(
      context: context,
      builder: (_) => _BlockDialog(
        dayStart: dayStart,
        dayEnd: dayEnd,
        startMinute: minute,
        endMinute: minute + kHelmSlotMinutes,
      ),
    );
    if (result == null || result.deleted) return;
    await db.dayPlanDao.insertBlock(
      planId: plan.id,
      revision: revision,
      startMinute: result.startMinute,
      endMinute: result.endMinute,
      label: result.label,
      kind: result.kind,
    );
  }

  Widget _positionedBlock(BuildContext context, DayPlanBlock b) {
    final superseded = isBlockSuperseded(b, revisionStarts);
    final top = (b.startMinute - dayStart) / kHelmSlotMinutes * kHelmSlotHeight;
    final height =
        (b.endMinute - b.startMinute) / kHelmSlotMinutes * kHelmSlotHeight;

    final card = _BlockCard(
      block: b,
      superseded: superseded,
      height: height,
      onToggleDone: superseded
          ? null
          : () => db.dayPlanDao.setBlockDone(plan.id, b.id, !b.done),
      onTap: superseded ? null : () => _editBlock(context, b),
    );

    Widget child = card;
    // Only the latest column is a live plan — its blocks can be dragged
    // to another slot when the schedule shifts slightly (bigger changes
    // deserve a revision).
    if (isLatest && !superseded) {
      child = Draggable<Object>(
        data: b,
        feedback: Material(
          color: Colors.transparent,
          child: SizedBox(
            width: kHelmColumnWidth - 8,
            child: Opacity(opacity: 0.85, child: card),
          ),
        ),
        childWhenDragging: Opacity(opacity: 0.3, child: card),
        child: card,
      );
    }

    return Positioned(
      top: top + 1,
      left: 3,
      right: 3,
      height: height - 2,
      child: child,
    );
  }

  Future<void> _editBlock(BuildContext context, DayPlanBlock b) async {
    // A block opens its own source, else its rock's (blocks placed before
    // blocks carried a source still find it through the rock).
    var source = effectiveSource(
      sourceRef: b.sourceRef,
      linkedActionId: b.linkedActionId,
    );
    if (source == null && b.objectiveId != null) {
      final rock = await db.weekPlanDao.getObjectiveById(b.objectiveId!);
      if (rock != null) {
        source = effectiveSource(
          sourceRef: rock.sourceRef,
          linkedActionId: rock.linkedActionId,
        );
      }
    }
    if (!context.mounted) return;
    final result = await showDialog<_BlockDialogResult>(
      context: context,
      builder: (_) => _BlockDialog(
        dayStart: dayStart,
        dayEnd: dayEnd,
        startMinute: b.startMinute,
        endMinute: b.endMinute,
        label: b.label,
        kind: b.kind,
        isEdit: true,
        source: source,
      ),
    );
    if (result == null) return;
    if (result.openSource) {
      if (source != null && context.mounted) {
        await openHelmSourceOrSay(context, db, source);
      }
      return;
    }
    if (result.deleted) {
      await db.dayPlanDao.deleteBlock(plan.id, b.id);
      return;
    }
    await db.dayPlanDao.updateBlock(
      plan.id,
      DayPlanBlocksCompanion(
        id: Value(b.id),
        startMinute: Value(result.startMinute),
        endMinute: Value(result.endMinute),
        label: Value(result.label),
        kind: Value(result.kind),
      ),
    );
  }
}

class _BlockCard extends StatelessWidget {
  final DayPlanBlock block;
  final bool superseded;
  final double height;
  final VoidCallback? onToggleDone;
  final VoidCallback? onTap;

  const _BlockCard({
    required this.block,
    required this.superseded,
    required this.height,
    this.onToggleDone,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color = blockKindColor(block.kind);
    final showTime = height >= kHelmSlotHeight * 2 - 4;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        decoration: BoxDecoration(
          color: superseded
              ? KColors.surface2.withValues(alpha: 0.5)
              : blockKindDimColor(block.kind),
          border: Border(
            left: BorderSide(
              color: superseded
                  ? KColors.textMuted.withValues(alpha: 0.4)
                  : color,
              width: 2,
            ),
          ),
          borderRadius: BorderRadius.circular(3),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    block.label,
                    maxLines: showTime ? 2 : 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: superseded ? KColors.textMuted : KColors.text,
                      fontSize: 11,
                      height: 1.2,
                      decoration: superseded || block.done
                          ? TextDecoration.lineThrough
                          : null,
                      decorationColor: KColors.textMuted,
                    ),
                  ),
                  if (showTime)
                    Text(
                      '${formatMinute(block.startMinute)}–${formatMinute(block.endMinute)}',
                      style: GoogleFonts.jetBrainsMono(
                        color: KColors.textMuted,
                        fontSize: 9,
                      ),
                    ),
                ],
              ),
            ),
            if (onToggleDone != null)
              InkWell(
                onTap: onToggleDone,
                child: Icon(
                  block.done
                      ? Icons.check_circle
                      : Icons.radio_button_unchecked,
                  size: 13,
                  color: block.done ? KColors.phosphor : KColors.textMuted,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Block create/edit dialog
// ---------------------------------------------------------------------------

class _BlockDialogResult {
  final String label;
  final String kind;
  final int startMinute;
  final int endMinute;
  final bool deleted;

  /// Closed with "Open …": open the block's source item instead.
  final bool openSource;
  const _BlockDialogResult({
    required this.label,
    required this.kind,
    required this.startMinute,
    required this.endMinute,
    this.deleted = false,
    this.openSource = false,
  });
}

class _BlockDialog extends StatefulWidget {
  final int startMinute;
  final int endMinute;
  final String label;
  final String kind;
  final bool isEdit;
  final int dayStart;
  final int dayEnd;

  /// The block's source item, when it has one: shows an "Open …" button.
  final HelmSource? source;

  const _BlockDialog({
    required this.startMinute,
    required this.endMinute,
    required this.dayStart,
    required this.dayEnd,
    this.label = '',
    this.kind = 'focus',
    this.isEdit = false,
    this.source,
  });

  @override
  State<_BlockDialog> createState() => _BlockDialogState();
}

class _BlockDialogState extends State<_BlockDialog> {
  late final TextEditingController _labelCtrl;
  late String _kind;
  late int _start;
  late int _end;

  @override
  void initState() {
    super.initState();
    _labelCtrl = TextEditingController(text: widget.label);
    _kind = widget.kind;
    _start = widget.startMinute;
    _end = widget.endMinute;
  }

  @override
  void dispose() {
    _labelCtrl.dispose();
    super.dispose();
  }

  List<DropdownMenuItem<int>> _timeItems(int from, int to) => [
    for (var m = from; m <= to; m += kHelmSlotMinutes)
      DropdownMenuItem(
        value: m,
        child: Text(
          formatMinute(m),
          style: GoogleFonts.jetBrainsMono(fontSize: 12),
        ),
      ),
  ];

  void _save() {
    final label = _labelCtrl.text.trim();
    if (label.isEmpty || _end <= _start) return;
    Navigator.of(context).pop(
      _BlockDialogResult(
        label: label,
        kind: _kind,
        startMinute: _start,
        endMinute: _end,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.isEdit ? 'Edit block' : 'New block'),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _labelCtrl,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: 'What are you doing?',
              ),
              onSubmitted: (_) => _save(),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              value: _kind,
              decoration: const InputDecoration(labelText: 'Kind'),
              items: [
                for (final (value, label) in kBlockKinds)
                  DropdownMenuItem(value: value, child: Text(label)),
              ],
              onChanged: (v) => setState(() => _kind = v ?? 'focus'),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: DropdownButtonFormField<int>(
                    value: _start,
                    decoration: const InputDecoration(labelText: 'Start'),
                    items: _timeItems(
                      widget.dayStart,
                      widget.dayEnd - kHelmSlotMinutes,
                    ),
                    onChanged: (v) => setState(() {
                      _start = v ?? _start;
                      if (_end <= _start) {
                        _end = _start + kHelmSlotMinutes;
                      }
                    }),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: DropdownButtonFormField<int>(
                    value: _end,
                    decoration: const InputDecoration(labelText: 'End'),
                    items: _timeItems(
                      widget.dayStart + kHelmSlotMinutes,
                      widget.dayEnd,
                    ),
                    onChanged: (v) => setState(() => _end = v ?? _end),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        if (widget.source case final src?)
          TextButton.icon(
            onPressed: () => Navigator.of(context).pop(
              const _BlockDialogResult(
                label: '',
                kind: '',
                startMinute: 0,
                endMinute: 0,
                openSource: true,
              ),
            ),
            icon: const Icon(Icons.open_in_new, size: 16),
            label: Text('Open ${src.noun}'),
          ),
        if (widget.isEdit)
          TextButton(
            onPressed: () => Navigator.of(context).pop(
              const _BlockDialogResult(
                label: '',
                kind: '',
                startMinute: 0,
                endMinute: 0,
                deleted: true,
              ),
            ),
            child: Text('Delete', style: TextStyle(color: KColors.red)),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ElevatedButton(onPressed: _save, child: const Text('Save')),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// Planning rail — raw material from every project
// ---------------------------------------------------------------------------

/// Folds the six register streams into one [PlanningHorizon] stream.
/// Shared with replay, because more than one widget reads it (the rail's
/// sections and the "this project" layer) and some of them subscribe
/// late — the project layer only builds once the current project is
/// known, and must still see the horizon already computed.
Stream<PlanningHorizon> horizonStream(
  DateTime date,
  List<Stream<Object>> sources,
) => shareReplay(
  combineLatest<Object>(sources).map(
    (lists) => buildPlanningHorizon(
      today: date,
      actions: (lists[0] as List).cast<HelmActionItem>(),
      decisions: (lists[1] as List).cast<HelmDecisionItem>(),
      dependencies: (lists[2] as List).cast<HelmDependencyItem>(),
      risks: (lists[3] as List).cast<HelmRiskItem>(),
      issues: (lists[4] as List).cast<HelmIssueItem>(),
      activities: (lists[5] as List).cast<HelmActivityItem>(),
    ),
  ),
);

/// A horizon row as a draggable rail card.
Widget planningItemCard(
  PlanningItem it,
  Color bar, {
  required VoidCallback? onTap,
  bool showProject = true,
  bool highlight = false,
}) {
  final isAction = it.kind == PlanningKind.action;
  final dueLabel = du.formatDate(it.dueIso);
  return _RailItem(
    label: it.label,
    detail: showProject
        ? '${highlight ? '● ' : ''}${it.projectName} · ${it.dateKind} · $dueLabel'
        : '${it.dateKind} · $dueLabel',
    barColor: bar,
    payload: _RailDrag(
      label: isAction ? it.label : '${it.dateKind}: ${it.label}',
      kind: isAction ? 'focus' : 'admin',
      projectId: it.projectId,
      linkedActionId: it.linkedActionId,
      sourceRef: sourceForPlanningItem(it).encode(),
    ),
    onTap: onTap,
  );
}

/// What the week put on this day, at the top of the Today column: one
/// row per rock with its slot squares and progress. A rock not yet on
/// the grid is a draggable — drop it on the hour you want and it makes a
/// block of its full allocated length — or Place puts it in the first
/// free gap. "Place all" does that for every waiting rock at once, which
/// is what starting the day used to do unasked.
class _PlannedForDay extends StatelessWidget {
  final AppDatabase db;
  final DayPlan plan;
  final List<DayPlanBlock> blocks;
  final List<WeekPlanObjective> objectives;
  final int weekday;
  final int dayStart;
  final int dayEnd;
  final bool isToday;

  const _PlannedForDay({
    required this.db,
    required this.plan,
    required this.blocks,
    required this.objectives,
    required this.weekday,
    required this.dayStart,
    required this.dayEnd,
    required this.isToday,
  });

  @override
  Widget build(BuildContext context) {
    final starts = parseRevisionStarts(plan.revisionStartsJson);
    final rocks = dayRocks(
      objectives: objectives,
      weekday: weekday,
      planId: plan.id,
      blocks: blocks,
      revisionStarts: starts,
    );
    if (rocks.isEmpty) return const SizedBox.shrink();
    final waiting = [
      for (final r in rocks)
        if (!r.onGrid) r,
    ];
    return Container(
      margin: const EdgeInsets.fromLTRB(10, 10, 10, 4),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
      decoration: BoxDecoration(
        color: KColors.surface,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: KColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.view_week_outlined, size: 12, color: KColors.amber),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  isToday ? 'PLANNED FOR TODAY' : 'PLANNED FOR THIS DAY',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: KColors.textDim,
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.6,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (waiting.isNotEmpty)
                Tooltip(
                  message:
                      'Put every waiting rock on the grid, biggest first, '
                      'in the first free gaps',
                  child: InkWell(
                    onTap: () =>
                        _place([for (final r in waiting) r.objective], starts),
                    borderRadius: BorderRadius.circular(3),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      child: Text(
                        'Place all',
                        style: TextStyle(
                          color: KColors.amber,
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                )
              else
                Text(
                  '${rocks.fold<int>(0, (n, r) => n + r.done)}/'
                  '${rocks.fold<int>(0, (n, r) => n + r.slots)} blocks',
                  style: GoogleFonts.jetBrainsMono(
                    color: KColors.textMuted,
                    fontSize: 10,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          for (final r in rocks)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: r.onGrid ? _placedRow(r) : _waitingRow(r, starts),
            ),
          if (waiting.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                waiting.length == 1
                    ? 'Drag it onto the hour you want, or Place.'
                    : '${waiting.length} waiting — drag each onto the hour '
                          'you want, or Place.',
                style: TextStyle(color: KColors.textMuted, fontSize: 10),
              ),
            ),
        ],
      ),
    );
  }

  Widget _placedRow(DayRock r) =>
      RockProgressRow(label: r.objective.label, slots: r.slots, done: r.done);

  /// A rock with no block yet: its row is the drag handle, with Place as
  /// the one-click alternative.
  Widget _waitingRow(DayRock r, List<int> starts) {
    final row = Row(
      children: [
        Expanded(
          child: RockProgressRow(
            label: r.objective.label,
            slots: r.slots,
            done: r.done,
          ),
        ),
        Text(
          '${r.lengthMinutes} min',
          style: GoogleFonts.jetBrainsMono(
            color: KColors.textMuted,
            fontSize: 10,
          ),
        ),
        const SizedBox(width: 6),
        Tooltip(
          message:
              'Not on the grid yet — place ${r.lengthMinutes} minutes in '
              'the first free gap',
          child: SizedBox(
            height: 22,
            child: OutlinedButton(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                side: BorderSide(color: KColors.border2),
                visualDensity: VisualDensity.compact,
              ),
              onPressed: () => _place([r.objective], starts),
              child: Text(
                'Place',
                style: TextStyle(color: KColors.amber, fontSize: 11),
              ),
            ),
          ),
        ),
        if (effectiveSource(
              sourceRef: r.objective.sourceRef,
              linkedActionId: r.objective.linkedActionId,
            )
            case final src?)
          HelmOpenSourceButton(db: db, source: src),
        const SizedBox(width: 4),
        Icon(Icons.drag_indicator, size: 14, color: KColors.textMuted),
      ],
    );
    return Draggable<Object>(
      data: _RailDrag(
        label: r.objective.label,
        kind: 'focus',
        projectId: r.objective.projectId,
        linkedActionId: r.objective.linkedActionId,
        objectiveId: r.objective.id,
        sourceRef: r.objective.sourceRef,
        lengthMinutes: r.lengthMinutes,
      ),
      feedback: Material(
        color: Colors.transparent,
        child: Container(
          width: 260,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: KColors.surface2,
            border: Border.all(color: KColors.amber),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            '${r.objective.label} · ${r.lengthMinutes} min',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: KColors.text, fontSize: 12),
          ),
        ),
      ),
      childWhenDragging: Opacity(opacity: 0.4, child: row),
      child: MouseRegion(cursor: SystemMouseCursors.grab, child: row),
    );
  }

  /// Places [rocks] into the first free gaps of the current revision,
  /// biggest first, never before the revision's own start — a rock
  /// placed mid-afternoon must not land in a morning that is already
  /// history.
  Future<void> _place(List<WeekPlanObjective> rocks, List<int> starts) async {
    final schedule = effectiveSchedule(blocks, starts);
    final revision = plan.currentRevision;
    final floor = revision == 0 || starts.length < revision
        ? dayStart
        : starts[revision - 1];
    final draft = prefillBlocks(
      objectives: rocks,
      weekday: weekday,
      dayStart: floor,
      dayEnd: dayEnd,
      existing: [
        for (final b in schedule)
          (startMinute: b.startMinute, endMinute: b.endMinute),
      ],
    );
    for (final b in draft) {
      await db.dayPlanDao.insertBlock(
        planId: plan.id,
        revision: revision,
        startMinute: b.startMinute,
        endMinute: b.endMinute,
        label: b.label,
        projectId: b.projectId,
        linkedActionId: b.linkedActionId,
        objectiveId: b.objectiveId,
        sourceRef: b.sourceRef,
      );
    }
  }
}

/// A folded side column: a thin strip with its name, click to reopen.
class _RailStrip extends StatelessWidget {
  final String label;
  final IconData icon;
  final VoidCallback onTap;

  /// Items waiting behind the fold (rocks not yet on the grid); zero hides it.
  final int badge;

  const _RailStrip({
    required this.label,
    required this.icon,
    required this.onTap,
    this.badge = 0,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: badge > 0
          ? 'Show $label — $badge rock${badge == 1 ? '' : 's'} waiting '
                'to be placed on the grid'
          : 'Show $label',
      child: InkWell(
        onTap: onTap,
        child: Container(
          width: 32,
          color: KColors.surface,
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Column(
            children: [
              Icon(icon, size: 14, color: KColors.textDim),
              if (badge > 0) ...[
                const SizedBox(height: 6),
                Container(
                  width: 16,
                  height: 16,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: KColors.amberDim,
                    border: Border.all(color: KColors.amber),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '$badge',
                    style: TextStyle(
                      color: KColors.amber,
                      fontSize: 9,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              RotatedBox(
                quarterTurns: 3,
                child: Text(
                  label,
                  style: TextStyle(
                    color: KColors.textDim,
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.8,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Which column a rail renders: the material for the day being planned,
/// or what is coming and the full open books.
enum _RailSide { today, ahead }

/// Which slice of the dated horizon a column shows.
enum _HorizonPart { now, ahead }

class _PlanningRail extends StatefulWidget {
  final AppDatabase db;
  final DateTime date;
  final void Function(ProjectAction)? onOpenAction;
  final void Function(Risk)? onOpenRisk;
  final void Function(Issue)? onOpenIssue;
  final void Function(Assumption)? onOpenAssumption;
  final void Function(ProgramDependency)? onOpenDependency;
  final void Function(Decision)? onOpenDecision;

  final _RailSide side;
  // The day being planned, for the Today column's planned-rocks panel.
  final DayPlan? plan;
  final List<DayPlanBlock> blocks;
  final List<WeekPlanObjective> objectives;
  final int dayStart;
  final int dayEnd;
  final VoidCallback? onCollapse;

  const _PlanningRail({
    required this.db,
    required this.date,
    this.side = _RailSide.today,
    this.plan,
    this.blocks = const [],
    this.objectives = const [],
    this.dayStart = 7 * 60,
    this.dayEnd = 20 * 60,
    this.onCollapse,
    this.onOpenAction,
    this.onOpenRisk,
    this.onOpenIssue,
    this.onOpenAssumption,
    this.onOpenDependency,
    this.onOpenDecision,
  });

  @override
  State<_PlanningRail> createState() => _PlanningRailState();
}

class _PlanningRailState extends State<_PlanningRail> {
  // Collapsible sections (the full open books start folded).
  final Set<String> _expandedSections = {};

  // Memoized streams — the parent's minute tick rebuilds this subtree,
  // and inline-created streams would make every section resubscribe and
  // blink empty once a minute. Re-anchored only when the date changes.
  late Stream<List<HelmRiskItem>> _unownedRisks;
  late Stream<List<HelmDecisionItem>> _pendingDecisions;
  late Stream<List<HelmActionItem>> _allActions;
  late Stream<List<HelmRiskItem>> _allRisks;
  late Stream<List<HelmIssueItem>> _allIssues;
  late Stream<List<HelmAssumptionItem>> _allAssumptions;
  late Stream<List<HelmDependencyItem>> _allDependencies;
  late Stream<List<HelmActivityItem>> _datedActivities;
  // Everything with a date across every project, bucketed for planning.
  late Stream<PlanningHorizon> _horizon;
  // The lens the streams were built through; null until the first
  // dependency pass. Streams are rebuilt only when it changes.
  HelmLens? _lens;
  Stream<DayPlan?>? _carryPlanStream;
  String? _carryDateIso;
  Stream<List<DayPlanBlock>>? _carryBlocksStream;
  String? _carryPlanId;
  // This week's objectives — the top of the suggested rail, so the
  // morning ritual starts from the week's big rocks.
  Stream<WeekPlan?>? _weekPlanStream;
  String? _weekMondayIso;
  Stream<List<WeekPlanObjective>>? _weekObjectivesStream;
  String? _weekObjectivesPlanId;

  AppDatabase get db => widget.db;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Settings and the project list both notify often; only a changed
    // lens re-anchors the streams (which blinks the sections once).
    final lens = context
        .watch<SettingsProvider>()
        .settings
        .helmLens
        .restrictedTo(
          context.watch<ProjectProvider>().projects.map((p) => p.id),
        );
    if (lens != _lens) {
      _lens = lens;
      _initStreams();
    }
  }

  @override
  void didUpdateWidget(covariant _PlanningRail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.date != widget.date) {
      // Day navigation re-anchors the "today"-relative queries.
      _initStreams();
      _carryDateIso = null;
      _carryPlanStream = null;
      _carryPlanId = null;
      _carryBlocksStream = null;
      _weekMondayIso = null;
      _weekPlanStream = null;
      _weekObjectivesPlanId = null;
      _weekObjectivesStream = null;
    }
  }

  void _initStreams() {
    final dao = db.dayPlanDao;
    // Risks parked until a review after this week are not offered as
    // things to take on: they come back when the day being planned
    // reaches their review week.
    List<HelmRiskItem> unparked(List<HelmRiskItem> items) => items
        .where((i) => !parkedUntilReview(i.risk.nextReviewAt, widget.date))
        .toList();
    // Every register is read for all projects, then looked at through
    // the lens (a local choice of projects — see HelmLens).
    final lens = _lens ?? HelmLens.all;
    List<T> Function(List<T>) through<T>(String Function(T) projectIdOf) =>
        (items) => lens.apply(items, projectIdOf);
    _unownedRisks = dao
        .watchUnownedOpenRisksAllProjects()
        .map(through<HelmRiskItem>((i) => i.risk.projectId))
        .map(unparked);
    _pendingDecisions = dao.watchPendingDecisionsAllProjects().map(
      through<HelmDecisionItem>((i) => i.decision.projectId),
    );
    _allActions = dao.watchOpenActionsAllProjects().map(
      through<HelmActionItem>((i) => i.action.projectId),
    );
    _allRisks = dao
        .watchOpenRisksAllProjects()
        .map(through<HelmRiskItem>((i) => i.risk.projectId))
        .map(unparked);
    _allIssues = dao.watchOpenIssuesAllProjects().map(
      through<HelmIssueItem>((i) => i.issue.projectId),
    );
    _allAssumptions = dao.watchOpenAssumptionsAllProjects().map(
      through<HelmAssumptionItem>((i) => i.assumption.projectId),
    );
    _allDependencies = dao.watchOpenDependenciesAllProjects().map(
      through<HelmDependencyItem>((i) => i.dependency.projectId),
    );
    _datedActivities = dao.watchDatedActivitiesAllProjects().map(
      through<HelmActivityItem>((i) => i.activity.projectId),
    );
    _horizon = horizonStream(widget.date, [
      _allActions,
      _pendingDecisions,
      _allDependencies,
      _allRisks,
      _allIssues,
      _datedActivities,
    ]);
  }

  bool _isExpanded(String key) => _expandedSections.contains(key);

  void _toggleSection(String key) {
    setState(() {
      if (!_expandedSections.remove(key)) _expandedSections.add(key);
    });
  }

  @override
  Widget build(BuildContext context) {
    final yesterdayIso = _isoDate(
      widget.date.subtract(const Duration(days: 1)),
    );
    final today = widget.side == _RailSide.today;
    return Container(
      width: 300,
      color: KColors.surface,
      child: SingleChildScrollView(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 12, 6, 0),
              child: Row(
                children: [
                  Icon(
                    today ? Icons.today_outlined : Icons.next_week_outlined,
                    size: 13,
                    color: KColors.textDim,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      today ? 'TODAY' : 'AHEAD',
                      style: TextStyle(
                        color: KColors.textDim,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.3,
                      ),
                    ),
                  ),
                  if (widget.onCollapse != null)
                    IconButton(
                      icon: Icon(
                        today ? Icons.chevron_left : Icons.chevron_right,
                        size: 16,
                        color: KColors.textMuted,
                      ),
                      tooltip: 'Fold this column',
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
                      onPressed: widget.onCollapse,
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 4),
              child: Text(
                today
                    ? 'What the day is for. Drag onto the grid · click to open.'
                    : 'What is coming, and the full open books. Drag or click.',
                style: TextStyle(color: KColors.textMuted, fontSize: 11),
              ),
            ),
            if (today) ..._todaySections(yesterdayIso) else ..._aheadSections(),
          ],
        ),
      ),
    );
  }

  /// The morning ritual in order: what the week planned for this day,
  /// what is due today, what is behind, what yesterday left behind.
  List<Widget> _todaySections(String yesterdayIso) => [
    if (widget.plan != null)
      _PlannedForDay(
        db: db,
        plan: widget.plan!,
        blocks: widget.blocks,
        objectives: widget.objectives,
        weekday: widget.date.weekday - 1,
        dayStart: widget.dayStart,
        dayEnd: widget.dayEnd,
        isToday: _isoDate(widget.date) == _isoDate(DateTime.now()),
      ),
    _horizonSections(part: _HorizonPart.now),
    _carryOverSection(yesterdayIso),
  ];

  /// What you consult rather than use every morning: this project's
  /// headline, the rest of the week and next, rocks not on today,
  /// unowned risks, decisions, then every open book folded.
  List<Widget> _aheadSections() => [
    _thisProjectSection(),
    _horizonSections(part: _HorizonPart.ahead),
    _thisWeekSection(excludeWeekday: widget.date.weekday - 1),
    _riskSection(
      title: 'Risks needing an owner',
      stream: _unownedRisks,
      cap: 5,
    ),
    _decisionSection(cap: 5),
    Padding(
      padding: EdgeInsets.fromLTRB(14, 18, 14, 0),
      child: Text(
        'ALL OPEN ITEMS',
        style: TextStyle(
          color: KColors.textMuted,
          fontSize: 10,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.4,
        ),
      ),
    ),
    ..._browseSections(),
  ];

  /// The project you have open, at the top of the rail: what is behind,
  /// due today and coming this week for THIS project, its top escalated
  /// risk and its next milestone. This is why a project lands on Helm —
  /// the page answers "what do I do about this project today?" and the
  /// day plan grows out of the answer. Quiet on a programme (the
  /// overview does that job) and when nothing is dated.
  Widget _thisProjectSection() {
    final provider = context.watch<ProjectProvider>();
    final current = provider.currentProject;
    if (current == null || provider.isProgramme) return const SizedBox.shrink();
    final pid = current.id;
    final todayIso = isoOf(widget.date);
    return StreamBuilder<PlanningHorizon>(
      stream: _horizon,
      builder: (context, hSnap) => StreamBuilder<List<HelmRiskItem>>(
        stream: _allRisks,
        builder: (context, rSnap) => StreamBuilder<List<HelmActivityItem>>(
          stream: _datedActivities,
          builder: (context, aSnap) {
            final h = hSnap.data;
            final behind =
                h?.overdue.where((i) => i.projectId == pid).toList() ??
                const [];
            final today =
                h?.today.where((i) => i.projectId == pid).toList() ?? const [];
            final week = [
              for (final d in h?.restOfWeek ?? const <PlanningDay>[])
                ...d.items.where((i) => i.projectId == pid),
            ];
            final nextWeekCount =
                h?.nextWeek.where((i) => i.projectId == pid).length ?? 0;

            final topRisk = projectTopRisk(
              rSnap.data ?? const [],
              pid,
              today: widget.date,
            );
            final next = projectNextMilestone(
              aSnap.data ?? const [],
              pid,
              todayIso,
            );

            final total = behind.length + today.length + week.length;
            if (total == 0 && topRisk == null && next == null) {
              return const SizedBox.shrink();
            }
            final key = 'thisproject';
            final expanded = _isExpanded(key) || total <= 8;
            return _RailSection(
              title: 'This project · ${current.name}',
              icon: Icons.flag_outlined,
              count: total == 0 ? null : total,
              expanded: expanded,
              onToggle: total <= 8 ? null : () => _toggleSection(key),
              children: [
                if (topRisk != null)
                  _RailItem(
                    label: topRisk.title?.trim().isNotEmpty == true
                        ? topRisk.title!
                        : topRisk.description,
                    detail:
                        'Top escalated risk · ${ratingSummary(topRisk.likelihood, topRisk.impact)}'
                        '${topRisk.owner != null ? ' · ${topRisk.owner}' : ''}',
                    barColor: KColors.red,
                    payload: _RailDrag(
                      label: 'Risk: ${topRisk.title ?? topRisk.description}',
                      kind: 'admin',
                      projectId: pid,
                      sourceRef: HelmSource(HelmSourceKind.risk, topRisk.id).encode(),
                    ),
                    onTap: widget.onOpenRisk == null
                        ? null
                        : () => widget.onOpenRisk!(topRisk),
                  ),
                if (next != null)
                  _RailItem(
                    label: next.activity.name,
                    detail:
                        'Next ${milestoneKindLabel(next.activity.activityType)}'
                        ' · ${du.formatDate(next.activity.startDate ?? next.activity.endDate)}'
                        '${next.wpCode != null ? ' · ${next.wpCode}' : ''}',
                    barColor: KColors.blue,
                    payload: _RailDrag(
                      label: 'Milestone: ${next.activity.name}',
                      kind: 'admin',
                      projectId: pid,
                      sourceRef: HelmSource(HelmSourceKind.activity, next.activity.id).encode(),
                    ),
                    onTap: () => openHelmSourceOrSay(
                      context,
                      db,
                      HelmSource(HelmSourceKind.activity, next.activity.id),
                    ),
                  ),
                if (behind.isNotEmpty) const _RailDayHeader(label: 'Behind'),
                for (final it in behind) _horizonItem(it, KColors.red),
                if (today.isNotEmpty) const _RailDayHeader(label: 'Today'),
                for (final it in today) _horizonItem(it, KColors.amber),
                if (week.isNotEmpty)
                  const _RailDayHeader(label: 'Rest of this week'),
                for (final it in week) _horizonItem(it, KColors.phosphor),
                if (nextWeekCount > 0)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
                    child: Text(
                      '$nextWeekCount more next week — see the horizon below',
                      style: TextStyle(
                        color: KColors.textMuted,
                        fontSize: 10.5,
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _horizonSections({required _HorizonPart part}) {
    return StreamBuilder<PlanningHorizon>(
      stream: _horizon,
      builder: (context, snap) {
        final h = snap.data;
        if (h == null || h.isEmpty) return const SizedBox.shrink();
        final now = part == _HorizonPart.now;
        return Column(
          children: [
            if (now && h.today.isNotEmpty)
              _RailSection(
                title: 'Due today',
                icon: Icons.today_outlined,
                children: [
                  for (final it in h.today) _horizonItem(it, KColors.amber),
                ],
              ),
            if (now && h.overdue.isNotEmpty)
              _RailSection(
                title: 'Behind',
                icon: Icons.warning_amber_rounded,
                count: h.overdue.length,
                expanded: _isExpanded('behind') || h.overdue.length <= 6,
                onToggle: h.overdue.length <= 6
                    ? null
                    : () => _toggleSection('behind'),
                children: [
                  for (final it in h.overdue) _horizonItem(it, KColors.red),
                ],
              ),
            if (!now && h.restOfWeek.isNotEmpty)
              _RailSection(
                title: 'Rest of this week',
                icon: Icons.view_week_outlined,
                children: [
                  for (final day in h.restOfWeek) ...[
                    _RailDayHeader(label: planningDayLabel(day.date)),
                    for (final it in day.items)
                      _horizonItem(it, KColors.phosphor),
                  ],
                ],
              ),
            if (!now && h.nextWeek.isNotEmpty)
              _RailSection(
                title: 'Next week',
                icon: Icons.next_week_outlined,
                count: h.nextWeek.length,
                expanded: _isExpanded('nextweek'),
                onToggle: () => _toggleSection('nextweek'),
                children: [
                  for (final it in h.nextWeek) _horizonItem(it, KColors.blue),
                ],
              ),
          ],
        );
      },
    );
  }

  /// One dated item: label, then "Project · Date kind · due". Actions
  /// drop as linked focus blocks; everything else drops as an admin
  /// block carrying the item's label, and taps open the item.
  Widget _horizonItem(PlanningItem it, Color bar) =>
      planningItemCard(it, bar, onTap: () => _openHorizonItem(it));

  /// Opens the item behind a horizon row in a pop-up over Helm — the
  /// same full form as its register or Plan — without leaving Helm.
  Future<void> _openHorizonItem(PlanningItem it) =>
      openHelmSourceOrSay(context, db, sourceForPlanningItem(it));

  List<Widget> _browseSections() => [
    _actionSection(
      title: 'Open actions',
      icon: Icons.check_circle_outline,
      stream: _allActions,
      barColor: KColors.phosphor,
      showCount: true,
      collapseKey: 'actions',
    ),
    _riskSection(
      title: 'Open risks',
      stream: _allRisks,
      showCount: true,
      collapseKey: 'risks',
    ),
    _issueSection(),
    _assumptionSection(),
    _dependencySection(),
    _decisionSection(showCount: true, collapseKey: 'decisions'),
  ];

  /// The week's big rocks, draggable straight onto the grid — a dropped
  /// rock becomes a focus block whose done state counts toward the
  /// objective's target.
  Widget _thisWeekSection({int? excludeWeekday}) {
    final mondayIso = _isoDate(mondayOf(widget.date));
    if (_weekMondayIso != mondayIso) {
      _weekMondayIso = mondayIso;
      _weekPlanStream = db.weekPlanDao.watchPlanForWeek(mondayIso);
      _weekObjectivesPlanId = null;
      _weekObjectivesStream = null;
    }
    return StreamBuilder<WeekPlan?>(
      stream: _weekPlanStream,
      builder: (context, planSnap) {
        final plan = planSnap.data;
        if (plan == null) return const SizedBox.shrink();
        if (_weekObjectivesPlanId != plan.id) {
          _weekObjectivesPlanId = plan.id;
          _weekObjectivesStream = db.weekPlanDao.watchObjectivesForPlan(
            plan.id,
          );
        }
        return StreamBuilder<List<WeekPlanObjective>>(
          stream: _weekObjectivesStream,
          builder: (context, objSnap) {
            final open = (objSnap.data ?? const [])
                .where((o) => !o.done)
                // Rocks allocated to the day being planned sit in the
                // Today column's planned panel instead.
                .where(
                  (o) =>
                      excludeWeekday == null ||
                      (parseDayAllocations(
                                o.dayAllocationsJson,
                              )[excludeWeekday] ??
                              0) ==
                          0,
                )
                .toList();
            if (open.isEmpty) return const SizedBox.shrink();
            return _RailSection(
              title: 'This week — other rocks',
              icon: Icons.flag,
              children: [
                for (final o in open)
                  _RailItem(
                    label: o.label,
                    detail: o.targetBlocks != null
                        ? 'target ${o.targetBlocks} block${o.targetBlocks == 1 ? '' : 's'}'
                        : 'weekly objective',
                    barColor: KColors.amber,
                    payload: _RailDrag(
                      label: o.label,
                      kind: 'focus',
                      projectId: o.projectId,
                      linkedActionId: o.linkedActionId,
                      objectiveId: o.id,
                      sourceRef: o.sourceRef,
                    ),
                  ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _carryOverSection(String yesterdayIso) {
    if (_carryDateIso != yesterdayIso) {
      _carryDateIso = yesterdayIso;
      _carryPlanStream = db.dayPlanDao.watchPlanForDate(yesterdayIso);
      _carryPlanId = null;
      _carryBlocksStream = null;
    }
    return StreamBuilder<DayPlan?>(
      stream: _carryPlanStream,
      builder: (context, planSnap) {
        final plan = planSnap.data;
        if (plan == null) return const SizedBox.shrink();
        if (_carryPlanId != plan.id) {
          _carryPlanId = plan.id;
          _carryBlocksStream = db.dayPlanDao.watchBlocksForPlan(plan.id);
        }
        return StreamBuilder<List<DayPlanBlock>>(
          stream: _carryBlocksStream,
          builder: (context, blockSnap) {
            final starts = parseRevisionStarts(plan.revisionStartsJson);
            // Breaks and home blocks are time-bound, not carryable work —
            // yesterday's school pickup doesn't roll into today's backlog.
            final unfinished =
                effectiveSchedule(blockSnap.data ?? const [], starts)
                    .where(
                      (b) => !b.done && b.kind != 'break' && b.kind != 'home',
                    )
                    .toList();
            if (unfinished.isEmpty) return const SizedBox.shrink();
            return _RailSection(
              title: 'Carry-over — yesterday',
              icon: Icons.history,
              children: [
                for (final b in unfinished.take(6))
                  _RailItem(
                    label: b.label,
                    detail:
                        '${formatMinute(b.startMinute)}–${formatMinute(b.endMinute)} yesterday',
                    barColor: blockKindColor(b.kind),
                    payload: _RailDrag(
                      label: b.label,
                      kind: b.kind,
                      projectId: b.projectId,
                      linkedActionId: b.linkedActionId,
                      sourceRef: b.sourceRef,
                    ),
                    onTap: switch (effectiveSource(
                      sourceRef: b.sourceRef,
                      linkedActionId: b.linkedActionId,
                    )) {
                      null => null,
                      final src => () => openHelmSourceOrSay(context, db, src),
                    },
                  ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _actionSection({
    required String title,
    required IconData icon,
    required Stream<List<HelmActionItem>> stream,
    required Color barColor,
    int? cap = 8,
    bool showCount = false,
    String? collapseKey,
  }) {
    return StreamBuilder<List<HelmActionItem>>(
      stream: stream,
      builder: (context, snap) {
        final items = snap.data ?? const [];
        if (items.isEmpty) return const SizedBox.shrink();
        final shown = showCount ? items : items.take(cap ?? items.length);
        return _RailSection(
          title: title,
          icon: icon,
          count: showCount ? items.length : null,
          expanded: collapseKey == null ? null : _isExpanded(collapseKey),
          onToggle: collapseKey == null
              ? null
              : () => _toggleSection(collapseKey),
          children: [
            for (final item in shown)
              _RailItem(
                label: item.action.description,
                detail: item.projectName,
                barColor: barColor,
                payload: _RailDrag(
                  label: item.action.description,
                  kind: 'focus',
                  projectId: item.action.projectId,
                  linkedActionId: item.action.id,
                  sourceRef: HelmSource(HelmSourceKind.action, item.action.id).encode(),
                ),
                onTap: widget.onOpenAction == null
                    ? null
                    : () => widget.onOpenAction!(item.action),
              ),
          ],
        );
      },
    );
  }

  Widget _riskSection({
    required String title,
    required Stream<List<HelmRiskItem>> stream,
    int? cap,
    bool showCount = false,
    String? collapseKey,
  }) {
    return StreamBuilder<List<HelmRiskItem>>(
      stream: stream,
      builder: (context, snap) {
        final items = snap.data ?? const [];
        if (items.isEmpty) return const SizedBox.shrink();
        final shown = cap == null ? items : items.take(cap);
        return _RailSection(
          title: title,
          icon: Icons.shield_outlined,
          count: showCount ? items.length : null,
          expanded: collapseKey == null ? null : _isExpanded(collapseKey),
          onToggle: collapseKey == null
              ? null
              : () => _toggleSection(collapseKey),
          children: [
            for (final item in shown)
              _RailItem(
                label: item.risk.description,
                detail: item.projectName,
                barColor: KColors.amber,
                payload: _RailDrag(
                  label: 'Risk: ${item.risk.description}',
                  kind: 'admin',
                  projectId: item.risk.projectId,
                  sourceRef: HelmSource(HelmSourceKind.risk, item.risk.id).encode(),
                ),
                onTap: widget.onOpenRisk == null
                    ? null
                    : () => widget.onOpenRisk!(item.risk),
              ),
          ],
        );
      },
    );
  }

  Widget _issueSection() {
    return StreamBuilder<List<HelmIssueItem>>(
      stream: _allIssues,
      builder: (context, snap) {
        final items = snap.data ?? const [];
        if (items.isEmpty) return const SizedBox.shrink();
        return _RailSection(
          title: 'Open issues',
          icon: Icons.error_outline,
          count: items.length,
          expanded: _isExpanded('issues'),
          onToggle: () => _toggleSection('issues'),
          children: [
            for (final item in items)
              _RailItem(
                label: item.issue.title?.isNotEmpty == true
                    ? item.issue.title!
                    : item.issue.description,
                detail: item.projectName,
                barColor: KColors.red,
                payload: _RailDrag(
                  label:
                      'Issue: '
                      '${item.issue.title?.isNotEmpty == true ? item.issue.title! : item.issue.description}',
                  kind: 'focus',
                  projectId: item.issue.projectId,
                  sourceRef: HelmSource(HelmSourceKind.issue, item.issue.id).encode(),
                ),
                onTap: widget.onOpenIssue == null
                    ? null
                    : () => widget.onOpenIssue!(item.issue),
              ),
          ],
        );
      },
    );
  }

  Widget _assumptionSection() {
    return StreamBuilder<List<HelmAssumptionItem>>(
      stream: _allAssumptions,
      builder: (context, snap) {
        final items = snap.data ?? const [];
        if (items.isEmpty) return const SizedBox.shrink();
        return _RailSection(
          title: 'Open assumptions',
          icon: Icons.psychology_outlined,
          count: items.length,
          expanded: _isExpanded('assumptions'),
          onToggle: () => _toggleSection('assumptions'),
          children: [
            for (final item in items)
              _RailItem(
                label: item.assumption.description,
                detail: item.projectName,
                barColor: KColors.blue,
                payload: _RailDrag(
                  label: 'Validate: ${item.assumption.description}',
                  kind: 'admin',
                  projectId: item.assumption.projectId,
                  sourceRef: HelmSource(HelmSourceKind.assumption, item.assumption.id).encode(),
                ),
                onTap: widget.onOpenAssumption == null
                    ? null
                    : () => widget.onOpenAssumption!(item.assumption),
              ),
          ],
        );
      },
    );
  }

  Widget _dependencySection() {
    return StreamBuilder<List<HelmDependencyItem>>(
      stream: _allDependencies,
      builder: (context, snap) {
        final items = snap.data ?? const [];
        if (items.isEmpty) return const SizedBox.shrink();
        return _RailSection(
          title: 'Open dependencies',
          icon: Icons.link_outlined,
          count: items.length,
          expanded: _isExpanded('dependencies'),
          onToggle: () => _toggleSection('dependencies'),
          children: [
            for (final item in items)
              _RailItem(
                label: item.dependency.description,
                detail: item.projectName,
                barColor: KColors.violet,
                payload: _RailDrag(
                  label: 'Chase: ${item.dependency.description}',
                  kind: 'admin',
                  projectId: item.dependency.projectId,
                  sourceRef: HelmSource(HelmSourceKind.dependency, item.dependency.id).encode(),
                ),
                onTap: widget.onOpenDependency == null
                    ? null
                    : () => widget.onOpenDependency!(item.dependency),
              ),
          ],
        );
      },
    );
  }

  Widget _decisionSection({
    int? cap,
    bool showCount = false,
    String? collapseKey,
  }) {
    return StreamBuilder<List<HelmDecisionItem>>(
      stream: _pendingDecisions,
      builder: (context, snap) {
        final items = snap.data ?? const [];
        if (items.isEmpty) return const SizedBox.shrink();
        final shown = cap == null ? items : items.take(cap);
        return _RailSection(
          title: 'Pending decisions',
          icon: Icons.gavel_outlined,
          count: showCount ? items.length : null,
          expanded: collapseKey == null ? null : _isExpanded(collapseKey),
          onToggle: collapseKey == null
              ? null
              : () => _toggleSection(collapseKey),
          children: [
            for (final item in shown)
              _RailItem(
                label: item.decision.description,
                detail: item.projectName,
                barColor: KColors.blue,
                payload: _RailDrag(
                  label: 'Decide: ${item.decision.description}',
                  kind: 'admin',
                  projectId: item.decision.projectId,
                  sourceRef: HelmSource(HelmSourceKind.decision, item.decision.id).encode(),
                ),
                onTap: widget.onOpenDecision == null
                    ? null
                    : () => widget.onOpenDecision!(item.decision),
              ),
          ],
        );
      },
    );
  }
}

/// Sub-header inside "Rest of this week": the weekday the items below
/// fall due on.
class _RailDayHeader extends StatelessWidget {
  final String label;
  const _RailDayHeader({required this.label});

  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.fromLTRB(14, 8, 14, 2),
    color: KColors.surface2,
    child: Text(
      label.toUpperCase(),
      style: TextStyle(
        color: KColors.textMuted,
        fontSize: 9,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.4,
      ),
    ),
  );
}

class _RailModeChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _RailModeChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(3),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? KColors.amberDim : KColors.surface2,
          border: Border.all(color: selected ? KColors.amber : KColors.border2),
          borderRadius: BorderRadius.circular(3),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? KColors.amber : KColors.textDim,
            fontSize: 11,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          ),
        ),
      ),
    );
  }
}

class _RailSection extends StatelessWidget {
  final String title;
  final IconData icon;
  final int? count;
  // Non-null [onToggle] makes the section collapsible: the header becomes
  // the toggle and [expanded] decides whether the items render.
  final bool? expanded;
  final VoidCallback? onToggle;
  final List<Widget> children;

  const _RailSection({
    required this.title,
    required this.icon,
    this.count,
    this.expanded,
    this.onToggle,
    required this.children,
  });

  @override
  Widget build(BuildContext context) {
    final collapsible = onToggle != null;
    final showItems = !collapsible || (expanded ?? false);

    final header = Padding(
      padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
      child: Row(
        children: [
          Icon(icon, size: 13, color: KColors.textDim),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              title.toUpperCase(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: KColors.textDim,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.15,
              ),
            ),
          ),
          if (count != null)
            Text(
              '$count',
              style: GoogleFonts.jetBrainsMono(
                color: KColors.textMuted,
                fontSize: 10,
                fontWeight: FontWeight.w600,
              ),
            ),
          if (collapsible) ...[
            const SizedBox(width: 4),
            Icon(
              showItems ? Icons.expand_more : Icons.chevron_right,
              size: 14,
              color: KColors.textMuted,
            ),
          ],
        ],
      ),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        collapsible ? InkWell(onTap: onToggle, child: header) : header,
        if (showItems) ...children,
      ],
    );
  }
}

class _RailItem extends StatelessWidget {
  final String label;
  final String detail;
  final Color barColor;
  final _RailDrag payload;
  final VoidCallback? onTap;

  const _RailItem({
    required this.label,
    required this.detail,
    required this.barColor,
    required this.payload,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final card = Container(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: KColors.border)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 2,
            height: 32,
            color: barColor,
            margin: const EdgeInsets.only(right: 10, top: 2),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: KColors.text, fontSize: 12),
                ),
                const SizedBox(height: 2),
                Text(
                  detail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: KColors.textMuted, fontSize: 10),
                ),
              ],
            ),
          ),
          Icon(Icons.drag_indicator, size: 14, color: KColors.textMuted),
        ],
      ),
    );

    return Draggable<Object>(
      data: payload,
      feedback: Material(
        color: Colors.transparent,
        child: Container(
          width: 260,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: KColors.surface2,
            border: Border.all(color: barColor),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Text(
            label,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: KColors.text, fontSize: 12),
          ),
        ),
      ),
      childWhenDragging: Opacity(opacity: 0.4, child: card),
      // Tap opens the item in its home section (drag still wins when the
      // pointer moves) — same pattern as the left-panel pulse rows.
      child: onTap != null
          ? MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(onTap: onTap, child: card),
            )
          : card,
    );
  }
}
