import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:uuid/uuid.dart';

import '../../../../../core/database/database.dart';
import '../../../../../shared/theme/keel_colors.dart';
import '../../../../../shared/widgets/person_picker_field.dart';
import 'stakeholder_map_add_dialog.dart';
import 'stakeholder_map_model.dart';
import 'stakeholder_map_roles.dart';

/// View for a single Stakeholder Map template.
///
/// A 2×2 Influence × Interest grid of boxes — people, roles defined in
/// People (whose holder stays in sync with the role), and free groups —
/// with a side panel for the selected box.
class StakeholderMapView extends StatefulWidget {
  final CanvasTemplate template;

  const StakeholderMapView({super.key, required this.template});

  @override
  State<StakeholderMapView> createState() => _StakeholderMapViewState();
}

class _StakeholderMapViewState extends State<StakeholderMapView> {
  late StakeholderMapContent _content;

  /// id of the selected box (drives the side panel); null = no panel.
  String? _selectedDotId;

  /// Side-panel text fields, reset when the selection changes.
  TextEditingController? _notesCtrl;
  TextEditingController? _labelCtrl;

  final _gridKey = GlobalKey();

  String get _projectId => widget.template.projectId;

  @override
  void initState() {
    super.initState();
    _content = StakeholderMapContent.decode(widget.template.content);
  }

  @override
  void didUpdateWidget(covariant StakeholderMapView old) {
    super.didUpdateWidget(old);
    if (old.template.id != widget.template.id) {
      _content = StakeholderMapContent.decode(widget.template.content);
      _clearSelection();
    }
  }

  @override
  void dispose() {
    _notesCtrl?.dispose();
    _labelCtrl?.dispose();
    super.dispose();
  }

  // ---- Mutations ----------------------------------------------------------

  Future<void> _save(StakeholderMapContent next) async {
    setState(() => _content = next);
    final db = context.read<AppDatabase>();
    await db.canvasTemplatesDao.patchTemplate(
      widget.template.id,
      CanvasTemplatesCompanion(content: Value(next.encode())),
    );
  }

  Future<void> _replaceDot(StakeholderDot dot) => _save(
    _content.copyWith(
      stakeholders: [
        for (final d in _content.stakeholders) d.id == dot.id ? dot : d,
      ],
    ),
  );

  /// New boxes start at the centre, nudged so they don't stack exactly.
  StakeholderDot _place(StakeholderDot dot) {
    final n = _content.stakeholders.length % 5;
    return dot.copyWith(positionX: 0.5 + n * 0.04, positionY: 0.5 + n * 0.04);
  }

  Future<void> _addDot(StakeholderDot dot) async {
    final placed = _place(dot);
    await _save(
      _content.copyWith(stakeholders: [..._content.stakeholders, placed]),
    );
    if (!mounted) return;
    _selectDot(placed);
  }

  Future<void> _openAdd(List<Person> people, List<MapRole> roles) async {
    final o = await showStakeholderAddDialog(
      context: context,
      people: people,
      roles: roles,
      content: _content,
    );
    if (o == null || !mounted) return;
    if (o.existing != null) {
      _selectDot(o.existing!);
      return;
    }
    final id = const Uuid().v4();
    switch (o.kind) {
      case AddOptionKind.person:
        await _addDot(StakeholderDot.person(id: id, personId: o.person!.id));
      case AddOptionKind.role:
        await _addDot(
          StakeholderDot(
            id: id,
            label: o.role!.name,
            roleId: o.role!.id,
            roleSource: o.role!.source,
          ),
        );
      case AddOptionKind.createRole:
        final roleId = await _createRole(o.text!);
        await _addDot(
          StakeholderDot(
            id: id,
            label: o.text,
            roleId: roleId,
            roleSource: StakeholderRoleSource.stakeholder,
          ),
        );
      case AddOptionKind.createGroup:
        await _addDot(StakeholderDot(id: id, label: o.text, group: true));
    }
  }

  /// A new Stakeholder role in People (Active tier), so the role is
  /// defined once and shows wherever roles do.
  Future<String> _createRole(String name) async {
    final db = context.read<AppDatabase>();
    final existing = await db.stakeholderRoleDao.getForProject(_projectId);
    final order = existing.fold(0, (m, r) => r.sortOrder > m ? r.sortOrder : m);
    final id = const Uuid().v4();
    final now = DateTime.now();
    await db.stakeholderRoleDao.upsert(
      StakeholderRolesCompanion.insert(
        id: id,
        projectId: _projectId,
        roleName: name,
        roleType: 'active',
        isScaffold: const Value(false),
        isApplicable: const Value(true),
        sortOrder: Value(order + 1),
        createdAt: Value(now),
        updatedAt: Value(now),
      ),
    );
    return id;
  }

  Future<void> _writeHolder(MapRole role, String? personId) async {
    final db = context.read<AppDatabase>();
    final now = DateTime.now();
    if (role.source == StakeholderRoleSource.team) {
      await db.teamRoleDao.updateRole(
        TeamRolesCompanion(
          id: Value(role.id),
          personId: Value(personId),
          updatedAt: Value(now),
        ),
      );
    } else {
      await db.stakeholderRoleDao.updateRole(
        StakeholderRolesCompanion(
          id: Value(role.id),
          personId: Value(personId),
          updatedAt: Value(now),
        ),
      );
    }
  }

  Future<void> _setTier(MapRole role, String tier) async {
    final db = context.read<AppDatabase>();
    await db.stakeholderRoleDao.updateRole(
      StakeholderRolesCompanion(
        id: Value(role.id),
        roleType: Value(tier),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  Future<void> _apply(BoxChange change, MapRole? role) async {
    await _replaceDot(change.box);
    if (change.holderChanged && role != null) {
      await _writeHolder(role, change.holderId);
    }
  }

  Future<void> _pickPersonFor(
    StakeholderDot dot,
    MapRole? role,
    List<Person> people,
  ) async {
    final inBox = boxPeople(dot, role).toSet();
    final db = context.read<AppDatabase>();
    final person = await showPersonPicker(
      context: context,
      db: db,
      projectId: _projectId,
      persons: people.where((p) => !inBox.contains(p.id)).toList(),
      title: role != null ? 'Add to ${role.name}' : 'Add person',
    );
    if (person == null || !mounted) return;
    await _apply(addPersonToBox(dot, role, person.id), role);
  }

  void _moveDot(String id, double newX, double newY) {
    final dot = _content.stakeholders.firstWhere((d) => d.id == id);
    _replaceDot(dot.copyWith(positionX: newX, positionY: newY));
  }

  void _updateNotes(StakeholderDot dot, String v) =>
      _replaceDot(dot.copyWith(notes: v.isEmpty ? null : v));

  void _updateLabel(StakeholderDot dot, String v) =>
      _replaceDot(dot.copyWith(label: v.trim().isEmpty ? null : v.trim()));

  void _removeDot(String id) {
    if (_selectedDotId == id) _clearSelection();
    _save(
      _content.copyWith(
        stakeholders: _content.stakeholders.where((d) => d.id != id).toList(),
      ),
    );
  }

  void _selectDot(StakeholderDot dot) {
    setState(() {
      _selectedDotId = dot.id;
      _notesCtrl?.dispose();
      _labelCtrl?.dispose();
      _notesCtrl = TextEditingController(text: dot.notes ?? '');
      _labelCtrl = TextEditingController(text: dot.label ?? '');
    });
  }

  void _clearSelection() {
    _selectedDotId = null;
    _notesCtrl?.dispose();
    _labelCtrl?.dispose();
    _notesCtrl = null;
    _labelCtrl = null;
  }

  void _closeSidePanel() => setState(_clearSelection);

  // ---- UI -----------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final db = context.read<AppDatabase>();
    return StreamBuilder<List<Person>>(
      stream: db.peopleDao.watchPersonsForProject(_projectId),
      builder: (context, pSnap) => StreamBuilder<List<StakeholderRole>>(
        stream: db.stakeholderRoleDao.watchForProject(_projectId),
        builder: (context, sSnap) => StreamBuilder<List<TeamRole>>(
          stream: db.teamRoleDao.watchForProject(_projectId),
          builder: (context, tSnap) {
            final people = pSnap.data ?? const <Person>[];
            final roles = [
              for (final r in sSnap.data ?? const <StakeholderRole>[])
                MapRole.stakeholder(r),
              for (final r in tSnap.data ?? const <TeamRole>[]) MapRole.team(r),
            ];
            return _buildBody(people, roles);
          },
        ),
      ),
    );
  }

  Widget _buildBody(List<Person> people, List<MapRole> roles) {
    final personById = {for (final p in people) p.id: p};
    final roleById = {for (final r in roles) r.id: r};
    final selected = _selectedDotId == null
        ? null
        : _content.stakeholders
              .where((d) => d.id == _selectedDotId)
              .firstOrNull;
    final selectedRole = selected?.roleId == null
        ? null
        : roleById[selected!.roleId!];
    return Row(
      children: [
        Expanded(
          child: _GridArea(
            content: _content,
            personById: personById,
            roleById: roleById,
            gridKey: _gridKey,
            selectedDotId: _selectedDotId,
            onAdd: () => _openAdd(people, roles),
            onSelectDot: _selectDot,
            onMoveDot: _moveDot,
          ),
        ),
        if (selected != null && _notesCtrl != null)
          _DetailsSidePanel(
            key: ValueKey(selected.id),
            dot: selected,
            role: selectedRole,
            personById: personById,
            notesCtrl: _notesCtrl!,
            labelCtrl: _labelCtrl!,
            onNotesChanged: (v) => _updateNotes(selected, v),
            onLabelChanged: (v) => _updateLabel(selected, v),
            onAddPerson: () => _pickPersonFor(selected, selectedRole, people),
            onRemovePerson: (id) => _apply(
              removePersonFromBox(selected, selectedRole, id),
              selectedRole,
            ),
            onMakeLead: (id) =>
                _apply(makeBoxLead(selected, selectedRole, id), selectedRole),
            onSetTier:
                selectedRole == null ||
                    selectedRole.readOnly ||
                    selectedRole.source != StakeholderRoleSource.stakeholder
                ? null
                : (t) => _setTier(selectedRole, t),
            onRemove: () => _removeDot(selected.id),
            onClose: _closeSidePanel,
          ),
      ],
    );
  }
}

/// What a box shows: its title, kind and the people in it (lead first).
class _BoxView {
  final String title;
  final _BoxKind kind;
  final List<Person?> people;

  /// A role whose box was linked but which is gone from People.
  final bool roleMissing;

  /// The first person is the role's holder (false for a vacant role,
  /// even if others are in the box).
  final bool hasLead;

  const _BoxView(
    this.title,
    this.kind,
    this.people, {
    this.roleMissing = false,
    this.hasLead = false,
  });

  factory _BoxView.of(
    StakeholderDot dot,
    MapRole? role,
    Map<String, Person> personById,
  ) {
    final people = [for (final id in boxPeople(dot, role)) personById[id]];
    if (dot.isRole) {
      return _BoxView(
        role?.name ?? dot.label ?? '(role)',
        _BoxKind.role,
        people,
        roleMissing: role == null,
        hasLead: role?.holderId?.isNotEmpty ?? false,
      );
    }
    if (dot.isPersonBox) {
      return _BoxView(
        people.first?.name ?? '(missing person)',
        _BoxKind.person,
        people,
      );
    }
    final names = people.whereType<Person>().map((p) => p.name).join(' / ');
    return _BoxView(
      (dot.label?.isNotEmpty ?? false)
          ? dot.label!
          : (names.isEmpty ? '(group)' : names),
      _BoxKind.group,
      people,
    );
  }
}

enum _BoxKind { person, role, group }

const _axisStyle = TextStyle(
  fontSize: 10,
  fontWeight: FontWeight.w700,
  letterSpacing: 1.4,
);

class _GridArea extends StatelessWidget {
  final StakeholderMapContent content;
  final Map<String, Person> personById;
  final Map<String, MapRole> roleById;
  final GlobalKey gridKey;
  final String? selectedDotId;
  final VoidCallback onAdd;
  final ValueChanged<StakeholderDot> onSelectDot;
  final void Function(String id, double x, double y) onMoveDot;

  const _GridArea({
    required this.content,
    required this.personById,
    required this.roleById,
    required this.gridKey,
    required this.selectedDotId,
    required this.onAdd,
    required this.onSelectDot,
    required this.onMoveDot,
  });

  @override
  Widget build(BuildContext context) {
    final axis = _axisStyle.copyWith(color: KColors.textMuted);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 12, 16),
      child: Column(
        children: [
          Row(
            children: [
              Text(
                'STAKEHOLDER MAP',
                style: TextStyle(
                  color: KColors.amber,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.4,
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${content.stakeholders.length} placed',
                style: TextStyle(color: KColors.textMuted, fontSize: 11),
              ),
              const Spacer(),
              _AddButton(onPressed: onAdd),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: 28,
                  child: Column(
                    children: [
                      Expanded(
                        child: Center(
                          child: RotatedBox(
                            quarterTurns: 3,
                            // Reads bottom-to-top after the rotation, so
                            // HIGH lands at the top (Mendelow layout).
                            child: Text(
                              'LOW INFLUENCE          HIGH INFLUENCE',
                              style: axis,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 22),
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Column(
                    children: [
                      Expanded(
                        child: _MapGrid(
                          gridKey: gridKey,
                          content: content,
                          personById: personById,
                          roleById: roleById,
                          selectedDotId: selectedDotId,
                          onSelectDot: onSelectDot,
                          onMoveDot: onMoveDot,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Text('LOW INTEREST', style: axis),
                          const Spacer(),
                          Text('HIGH INTEREST', style: axis),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _AddButton extends StatelessWidget {
  final VoidCallback onPressed;

  const _AddButton({required this.onPressed});

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Add a person, a role or a group',
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(4),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: KColors.amberDim.withValues(alpha: 0.6),
            border: Border.all(
              color: KColors.amber.withValues(alpha: 0.7),
              width: 0.5,
            ),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.add, size: 14, color: KColors.amber),
              const SizedBox(width: 4),
              Text(
                'Add stakeholder',
                style: TextStyle(
                  color: KColors.amber,
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MapGrid extends StatelessWidget {
  final GlobalKey gridKey;
  final StakeholderMapContent content;
  final Map<String, Person> personById;
  final Map<String, MapRole> roleById;
  final String? selectedDotId;
  final ValueChanged<StakeholderDot> onSelectDot;
  final void Function(String id, double x, double y) onMoveDot;

  const _MapGrid({
    required this.gridKey,
    required this.content,
    required this.personById,
    required this.roleById,
    required this.selectedDotId,
    required this.onSelectDot,
    required this.onMoveDot,
  });

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        return Container(
          key: gridKey,
          decoration: BoxDecoration(
            color: KColors.surface,
            border: Border.all(color: KColors.border),
            borderRadius: BorderRadius.circular(4),
          ),
          child: Stack(
            children: [
              const Positioned.fill(child: _QuadrantLabels()),
              Positioned(
                left: 0,
                right: 0,
                top: h / 2 - 0.5,
                height: 1,
                child: Container(color: KColors.border.withValues(alpha: 0.7)),
              ),
              Positioned(
                top: 0,
                bottom: 0,
                left: w / 2 - 0.5,
                width: 1,
                child: Container(color: KColors.border.withValues(alpha: 0.7)),
              ),
              for (final dot in content.stakeholders)
                _DraggableBox(
                  key: ValueKey(dot.id),
                  dot: dot,
                  view: _BoxView.of(
                    dot,
                    dot.roleId == null ? null : roleById[dot.roleId!],
                    personById,
                  ),
                  gridWidth: w,
                  gridHeight: h,
                  isSelected: selectedDotId == dot.id,
                  onTap: () => onSelectDot(dot),
                  onMove: (x, y) => onMoveDot(dot.id, x, y),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _QuadrantLabels extends StatelessWidget {
  const _QuadrantLabels();

  @override
  Widget build(BuildContext context) {
    Widget cell(String label, Alignment a) {
      return Align(
        alignment: a,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Text(
            label.toUpperCase(),
            style: TextStyle(
              color: KColors.textMuted.withValues(alpha: 0.65),
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 1.6,
            ),
          ),
        ),
      );
    }

    // Top half = HIGH INFLUENCE; left = LOW INTEREST, right = HIGH.
    return IgnorePointer(
      child: Stack(
        children: [
          cell(StakeholderQuadrant.keepSatisfied, Alignment.topLeft),
          cell(StakeholderQuadrant.manageClosely, Alignment.topRight),
          cell(StakeholderQuadrant.monitor, Alignment.bottomLeft),
          cell(StakeholderQuadrant.keepInformed, Alignment.bottomRight),
        ],
      ),
    );
  }
}

String _initials(String name) {
  final parts = name.trim().split(RegExp(r'\s+'));
  if (parts.isEmpty || parts.first.isEmpty) return '?';
  if (parts.length == 1) return parts.first[0].toUpperCase();
  return (parts.first[0] + parts.last[0]).toUpperCase();
}

class _Initials extends StatelessWidget {
  final String name;
  final double size;
  final bool lead;

  const _Initials(this.name, {this.size = 22, this.lead = false});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: KColors.amber.withValues(alpha: lead ? 1.0 : 0.7),
        shape: BoxShape.circle,
      ),
      alignment: Alignment.center,
      child: Text(
        _initials(name),
        style: TextStyle(
          color: KColors.bg,
          fontSize: size * 0.4,
          fontWeight: FontWeight.w800,
        ),
      ),
    );
  }
}

class _DraggableBox extends StatefulWidget {
  final StakeholderDot dot;
  final _BoxView view;
  final double gridWidth;
  final double gridHeight;
  final bool isSelected;
  final VoidCallback onTap;
  final void Function(double x, double y) onMove;

  const _DraggableBox({
    super.key,
    required this.dot,
    required this.view,
    required this.gridWidth,
    required this.gridHeight,
    required this.isSelected,
    required this.onTap,
    required this.onMove,
  });

  @override
  State<_DraggableBox> createState() => _DraggableBoxState();
}

class _DraggableBoxState extends State<_DraggableBox> {
  // Preview position during a drag; null when not dragging.
  double? _previewX;
  double? _previewY;

  double get _x => _previewX ?? widget.dot.positionX;
  double get _y => _previewY ?? widget.dot.positionY;

  static const _maxChips = 6;

  final _boxKey = GlobalKey();

  void _onPanUpdate(DragUpdateDetails details) {
    final w = widget.gridWidth;
    final h = widget.gridHeight;
    // The box moves across the space it doesn't cover.
    final size = _boxKey.currentContext?.size ?? Size.zero;
    final freeW = w - size.width;
    final freeH = h - size.height;
    if (freeW <= 0 || freeH <= 0) return;
    setState(() {
      _previewX = (_x + details.delta.dx / freeW).clamp(0.0, 1.0);
      _previewY = (_y + details.delta.dy / freeH).clamp(0.0, 1.0);
    });
  }

  void _onPanEnd(DragEndDetails _) {
    final x = _previewX;
    final y = _previewY;
    setState(() {
      _previewX = null;
      _previewY = null;
    });
    if (x != null && y != null) widget.onMove(x, y);
  }

  String get _tooltip {
    final v = widget.view;
    final names = v.people.map((p) => p?.name ?? '(missing person)').toList();
    if (v.kind == _BoxKind.person) {
      final role = v.people.first?.role;
      return role == null || role.isEmpty ? v.title : '${v.title} — $role';
    }
    if (names.isEmpty) {
      return v.kind == _BoxKind.role ? '${v.title} — vacant' : v.title;
    }
    return '${v.title}\n${names.join('\n')}';
  }

  @override
  Widget build(BuildContext context) {
    final v = widget.view;
    final sel = widget.isSelected;
    final border = sel
        ? KColors.text
        : KColors.amber.withValues(alpha: v.kind == _BoxKind.person ? 0.7 : 1);

    final Widget body;
    if (v.kind == _BoxKind.person) {
      body = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _Initials(v.title, lead: true),
          const SizedBox(width: 6),
          Flexible(child: _title(v.title)),
        ],
      );
    } else {
      final shown = v.people.take(_maxChips).toList();
      final extra = v.people.length - shown.length;
      body = Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                v.kind == _BoxKind.role
                    ? Icons.badge_outlined
                    : Icons.groups_outlined,
                size: 12,
                color: KColors.amber,
              ),
              const SizedBox(width: 4),
              Flexible(child: _title(v.title)),
            ],
          ),
          const SizedBox(height: 4),
          if (shown.isEmpty)
            Text(
              v.kind == _BoxKind.role ? 'vacant' : 'no one yet',
              style: TextStyle(
                color: KColors.textMuted,
                fontSize: 10,
                fontStyle: FontStyle.italic,
              ),
            )
          else
            Wrap(
              spacing: 3,
              runSpacing: 3,
              children: [
                for (var i = 0; i < shown.length; i++)
                  _Initials(
                    shown[i]?.name ?? '?',
                    size: 20,
                    lead: v.hasLead && i == 0,
                  ),
                if (extra > 0)
                  Container(
                    height: 20,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    alignment: Alignment.center,
                    child: Text(
                      '+$extra',
                      style: TextStyle(
                        color: KColors.textDim,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
              ],
            ),
        ],
      );
    }

    // FractionalOffset keeps the whole box inside the grid: at x = 1 its
    // right edge meets the grid's right edge.
    return Positioned.fill(
      child: Align(
        alignment: FractionalOffset(_x, _y),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          onPanUpdate: _onPanUpdate,
          onPanEnd: _onPanEnd,
          child: MouseRegion(
            cursor: SystemMouseCursors.move,
            child: Tooltip(
              message: _tooltip,
              waitDuration: const Duration(milliseconds: 600),
              child: ConstrainedBox(
                key: _boxKey,
                constraints: const BoxConstraints(maxWidth: 170),
                child: Container(
                  padding: EdgeInsets.fromLTRB(
                    v.kind == _BoxKind.person ? 3 : 7,
                    v.kind == _BoxKind.person ? 3 : 5,
                    8,
                    v.kind == _BoxKind.person ? 3 : 6,
                  ),
                  decoration: BoxDecoration(
                    color: KColors.surface2.withValues(alpha: 0.95),
                    borderRadius: BorderRadius.circular(
                      v.kind == _BoxKind.person ? 14 : 5,
                    ),
                    border: Border.all(color: border, width: sel ? 2 : 1),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.25),
                        blurRadius: 3,
                        offset: const Offset(0, 1),
                      ),
                    ],
                  ),
                  child: body,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _title(String t) => Text(
    t,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: TextStyle(
      color: KColors.text,
      fontSize: 10.5,
      fontWeight: FontWeight.w700,
    ),
  );
}

class _DetailsSidePanel extends StatelessWidget {
  final StakeholderDot dot;
  final MapRole? role;
  final Map<String, Person> personById;
  final TextEditingController notesCtrl;
  final TextEditingController labelCtrl;
  final ValueChanged<String> onNotesChanged;
  final ValueChanged<String> onLabelChanged;
  final VoidCallback onAddPerson;
  final ValueChanged<String> onRemovePerson;
  final ValueChanged<String> onMakeLead;
  final ValueChanged<String>? onSetTier;
  final VoidCallback onRemove;
  final VoidCallback onClose;

  const _DetailsSidePanel({
    super.key,
    required this.dot,
    required this.role,
    required this.personById,
    required this.notesCtrl,
    required this.labelCtrl,
    required this.onNotesChanged,
    required this.onLabelChanged,
    required this.onAddPerson,
    required this.onRemovePerson,
    required this.onMakeLead,
    required this.onSetTier,
    required this.onRemove,
    required this.onClose,
  });

  static const _tiers = [
    ('accountable', 'Accountable'),
    ('active', 'Active'),
    ('affected', 'Affected'),
  ];

  InputDecoration _field(String hint) => InputDecoration(
    hintText: hint,
    hintStyle: TextStyle(color: KColors.textMuted, fontSize: 12),
    isDense: true,
    contentPadding: const EdgeInsets.all(8),
    border: OutlineInputBorder(
      borderRadius: BorderRadius.circular(4),
      borderSide: BorderSide(color: KColors.border),
    ),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(4),
      borderSide: BorderSide(color: KColors.border),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(4),
      borderSide: BorderSide(color: KColors.amber),
    ),
  );

  Widget _section(String t) => Padding(
    padding: const EdgeInsets.only(top: 16, bottom: 6),
    child: Text(
      t,
      style: TextStyle(
        color: KColors.textMuted,
        fontSize: 10.5,
        fontWeight: FontWeight.w700,
        letterSpacing: 1.4,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final view = _BoxView.of(dot, role, personById);
    final ids = boxPeople(dot, role);
    final header = switch (view.kind) {
      _BoxKind.person => 'STAKEHOLDER',
      _BoxKind.role => 'ROLE',
      _BoxKind.group => 'GROUP',
    };
    final person = view.kind == _BoxKind.person ? view.people.first : null;

    return Container(
      width: 280,
      decoration: BoxDecoration(
        color: KColors.surface,
        border: Border(left: BorderSide(color: KColors.border, width: 1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: KColors.border, width: 0.5),
              ),
            ),
            child: Row(
              children: [
                Text(
                  header,
                  style: TextStyle(
                    color: KColors.textDim,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 1.4,
                  ),
                ),
                const Spacer(),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: onClose,
                  icon: Icon(Icons.close, size: 16, color: KColors.textDim),
                  tooltip: 'Close',
                ),
              ],
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (view.kind == _BoxKind.group)
                    TextField(
                      controller: labelCtrl,
                      onChanged: onLabelChanged,
                      style: TextStyle(
                        color: KColors.text,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                      decoration: _field('Group name'),
                    )
                  else
                    Text(
                      view.title,
                      style: TextStyle(
                        color: KColors.text,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  const SizedBox(height: 2),
                  if (person?.role != null && person!.role!.isNotEmpty)
                    Text(
                      person.role!,
                      style: TextStyle(color: KColors.textDim, fontSize: 12),
                    ),
                  if (person?.organisation != null &&
                      person!.organisation!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        person.organisation!,
                        style: TextStyle(
                          color: KColors.textMuted,
                          fontSize: 11.5,
                        ),
                      ),
                    ),
                  if (view.kind == _BoxKind.role) _roleMeta(),
                  const SizedBox(height: 14),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: KColors.surface2,
                      borderRadius: BorderRadius.circular(3),
                    ),
                    child: Text(
                      'Quadrant · ${StakeholderQuadrant.at(dot.positionX, dot.positionY)}',
                      style: TextStyle(
                        color: KColors.amber,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ),
                  if (view.kind != _BoxKind.person) ...[
                    _section('PEOPLE'),
                    for (final id in ids) _personRow(id),
                    if (ids.isEmpty)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: Text(
                          view.kind == _BoxKind.role
                              ? 'No one in this role yet.'
                              : 'No one in this group yet.',
                          style: TextStyle(
                            color: KColors.textMuted,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: onAddPerson,
                        icon: const Icon(Icons.person_add_alt, size: 14),
                        label: const Text('Add person'),
                        style: TextButton.styleFrom(
                          foregroundColor: KColors.amber,
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                    ),
                  ],
                  _section('NOTES'),
                  TextField(
                    controller: notesCtrl,
                    maxLines: 5,
                    minLines: 3,
                    style: TextStyle(
                      color: KColors.text,
                      fontSize: 12.5,
                      height: 1.4,
                    ),
                    decoration: _field(
                      'Engagement strategy, last conversation, blockers…',
                    ),
                    onChanged: onNotesChanged,
                  ),
                  const SizedBox(height: 20),
                  OutlinedButton.icon(
                    onPressed: onRemove,
                    icon: const Icon(Icons.close, size: 14),
                    label: const Text('Remove from map'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: KColors.red,
                      side: BorderSide(color: KColors.red),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _roleMeta() {
    final r = role;
    final muted = TextStyle(color: KColors.textMuted, fontSize: 11.5);
    if (r == null) {
      return Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Text('This role is no longer in People.', style: muted),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Row(
        children: [
          Flexible(
            child: Text(
              r.readOnly
                  ? '${r.sourceLabel} · from a linked project'
                  : '${r.sourceLabel} in People',
              style: muted,
            ),
          ),
          if (onSetTier != null) ...[
            const SizedBox(width: 8),
            DropdownButton<String>(
              value: _tiers.any((t) => t.$1 == r.tier) ? r.tier : null,
              isDense: true,
              underline: const SizedBox.shrink(),
              style: TextStyle(color: KColors.textDim, fontSize: 11.5),
              dropdownColor: KColors.surface2,
              items: [
                for (final (v, l) in _tiers)
                  DropdownMenuItem(value: v, child: Text(l)),
              ],
              onChanged: (v) {
                if (v != null) onSetTier!(v);
              },
            ),
          ],
        ],
      ),
    );
  }

  Widget _personRow(String id) {
    final p = personById[id];
    final isLead = role != null && role!.holderId == id;
    final canEditLead = role != null && !role!.readOnly;
    final sub = [
      if (isLead) 'In the role',
      p?.role,
      p?.organisation,
    ].where((s) => s != null && s.isNotEmpty).join(' · ');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          _Initials(p?.name ?? '?', size: 24, lead: isLead || role == null),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  p?.name ?? '(missing person)',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: KColors.text, fontSize: 12.5),
                ),
                if (sub.isNotEmpty)
                  Text(
                    sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: KColors.textMuted, fontSize: 10.5),
                  ),
              ],
            ),
          ),
          if (canEditLead && !isLead)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: 'Put in the role',
              onPressed: () => onMakeLead(id),
              icon: Icon(Icons.star_border, size: 15, color: KColors.textDim),
            ),
          if (!(isLead && !canEditLead))
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: isLead ? 'Take out of the role' : 'Remove',
              onPressed: () => onRemovePerson(id),
              icon: Icon(Icons.close, size: 15, color: KColors.textDim),
            ),
        ],
      ),
    );
  }
}
