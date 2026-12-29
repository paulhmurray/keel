import 'package:flutter/material.dart';

import '../../../shared/theme/keel_colors.dart';

/// Work package statuses, in menu order. `complete` is for finished work
/// packages: it never makes the programme RAG worse (see
/// StatusCalculator.computeProgrammeRag).
const kWpRagStatuses = ['not_started', 'green', 'amber', 'red', 'complete'];

const kWpRagLabels = {
  'not_started': 'Not Started',
  'green': 'Green – On Track',
  'amber': 'Amber – At Risk',
  'red': 'Red – Off Track',
  'complete': 'Complete ✓',
};

/// A work package's status as a small dot (a blue tick when complete).
class WpStatusDot extends StatelessWidget {
  final String status;
  const WpStatusDot(this.status, {super.key});

  @override
  Widget build(BuildContext context) {
    if (status == 'complete') {
      return Padding(
        padding: const EdgeInsets.only(right: 3),
        child: Tooltip(
          message: 'Complete',
          child: Icon(Icons.check_circle, size: 10, color: KColors.blue),
        ),
      );
    }
    final color = switch (status) {
      'green' => KColors.phosphor,
      'amber' => KColors.amber,
      'red' => KColors.red,
      _ => KColors.textMuted,
    };
    return Container(
      width: 6,
      height: 6,
      margin: const EdgeInsets.only(right: 4),
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}

/// The work package row's status dot, as a menu: change RAG or mark the
/// work package complete without opening the edit dialog.
class WpStatusMenu extends StatelessWidget {
  final String status;
  final ValueChanged<String> onChanged;

  const WpStatusMenu({
    super.key,
    required this.status,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<String>(
      tooltip: 'Status: ${kWpRagLabels[status] ?? 'Not Started'}',
      color: KColors.surface2,
      padding: EdgeInsets.zero,
      onSelected: onChanged,
      itemBuilder: (context) => [
        for (final s in kWpRagStatuses)
          PopupMenuItem<String>(
            value: s,
            height: 32,
            child: Row(
              children: [
                WpStatusDot(s),
                const SizedBox(width: 6),
                Text(
                  kWpRagLabels[s]!,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: s == status ? FontWeight.w700 : null,
                  ),
                ),
              ],
            ),
          ),
      ],
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 6),
          child: WpStatusDot(status),
        ),
      ),
    );
  }
}
