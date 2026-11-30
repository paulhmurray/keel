import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../../core/database/database.dart';
import '../../../../../shared/theme/keel_colors.dart';
import 'stakeholder_map_model.dart';
import 'stakeholder_map_roles.dart';

/// Type-to-search for what to put on the map: a defined role (showing
/// who fills it), a person, or a new role / group named by the text.
/// Returns the picked row, or null on cancel.
Future<AddOption?> showStakeholderAddDialog({
  required BuildContext context,
  required List<Person> people,
  required List<MapRole> roles,
  required StakeholderMapContent content,
}) {
  return showDialog<AddOption>(
    context: context,
    builder: (_) => _AddDialog(people: people, roles: roles, content: content),
  );
}

class _AddDialog extends StatefulWidget {
  final List<Person> people;
  final List<MapRole> roles;
  final StakeholderMapContent content;

  const _AddDialog({
    required this.people,
    required this.roles,
    required this.content,
  });

  @override
  State<_AddDialog> createState() => _AddDialogState();
}

class _AddDialogState extends State<_AddDialog> {
  final _query = TextEditingController();
  final _scroll = ScrollController();
  int _highlight = 0;
  late List<AddOption> _options = _build();

  static const _rowHeight = 44.0;

  List<AddOption> _build() => buildAddOptions(
    query: _query.text,
    people: widget.people,
    roles: widget.roles,
    content: widget.content,
  );

  @override
  void dispose() {
    _query.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onChanged(String _) {
    setState(() {
      _options = _build();
      _highlight = 0;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _move(int by) {
    if (_options.isEmpty) return;
    setState(() {
      _highlight = (_highlight + by).clamp(0, _options.length - 1);
    });
    if (!_scroll.hasClients) return;
    final top = _highlight * _rowHeight;
    final view = _scroll.position.viewportDimension;
    if (top < _scroll.offset) {
      _scroll.jumpTo(top);
    } else if (top + _rowHeight > _scroll.offset + view) {
      _scroll.jumpTo(top + _rowHeight - view);
    }
  }

  void _pick(AddOption o) => Navigator.of(context).pop(o);

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (e.logicalKey == LogicalKeyboardKey.arrowDown) {
      _move(1);
      return KeyEventResult.handled;
    }
    if (e.logicalKey == LogicalKeyboardKey.arrowUp) {
      _move(-1);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: KColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(6),
        side: BorderSide(color: KColors.border),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460, maxHeight: 520),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 4),
              child: Text(
                'ADD TO MAP',
                style: TextStyle(
                  color: KColors.amber,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.4,
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 8),
              child: Focus(
                onKeyEvent: _onKey,
                child: TextField(
                  controller: _query,
                  autofocus: true,
                  onChanged: _onChanged,
                  onSubmitted: (_) {
                    if (_options.isNotEmpty) _pick(_options[_highlight]);
                  },
                  style: TextStyle(color: KColors.text, fontSize: 13),
                  decoration: InputDecoration(
                    hintText: 'Search people and roles, or type a new role…',
                    hintStyle: TextStyle(
                      color: KColors.textMuted,
                      fontSize: 12.5,
                    ),
                    prefixIcon: Icon(
                      Icons.search,
                      size: 16,
                      color: KColors.textDim,
                    ),
                    isDense: true,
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
                  ),
                ),
              ),
            ),
            Flexible(
              child: _options.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(
                        'No people or roles yet — type a name to create a '
                        'role or group.',
                        style: TextStyle(
                          color: KColors.textMuted,
                          fontSize: 12,
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      shrinkWrap: true,
                      itemExtent: _rowHeight,
                      itemCount: _options.length,
                      itemBuilder: (_, i) => _OptionRow(
                        option: _options[i],
                        highlighted: i == _highlight,
                        onTap: () => _pick(_options[i]),
                      ),
                    ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}

class _OptionRow extends StatelessWidget {
  final AddOption option;
  final bool highlighted;
  final VoidCallback onTap;

  const _OptionRow({
    required this.option,
    required this.highlighted,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final o = option;
    final (IconData icon, String title, String sub) = switch (o.kind) {
      AddOptionKind.role => (
        Icons.badge_outlined,
        o.role!.name,
        '${o.role!.sourceLabel} · ${o.holder?.name ?? 'vacant'}',
      ),
      AddOptionKind.person => (
        Icons.person_outline,
        o.person!.name,
        [
          ...o.holds,
          if (o.holds.isEmpty) o.person!.role,
          o.person!.organisation,
        ].where((s) => s != null && s.isNotEmpty).join(' · '),
      ),
      AddOptionKind.createRole => (
        Icons.add,
        'Create role “${o.text}”',
        'Adds it to People roles; fill it now or later',
      ),
      AddOptionKind.createGroup => (
        Icons.group_add_outlined,
        'Add group “${o.text}”',
        'A box on this map for several people',
      ),
    };
    final creating =
        o.kind == AddOptionKind.createRole ||
        o.kind == AddOptionKind.createGroup;
    return InkWell(
      onTap: onTap,
      child: Container(
        color: highlighted ? KColors.amberDim.withValues(alpha: 0.45) : null,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        child: Row(
          children: [
            Icon(
              icon,
              size: 16,
              color: creating ? KColors.amber : KColors.textDim,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: creating ? KColors.amber : KColors.text,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (sub.isNotEmpty)
                    Text(
                      sub,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: KColors.textMuted, fontSize: 11),
                    ),
                ],
              ),
            ),
            if (o.existing != null)
              Padding(
                padding: const EdgeInsets.only(left: 8),
                child: Text(
                  'on map',
                  style: TextStyle(color: KColors.textMuted, fontSize: 10.5),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
