import 'dart:convert';

/// Content schema for the Stakeholder Map template — a 2×2 grid of
/// Influence × Interest with each box positioned at an (x, y) fraction
/// of the grid.
///
/// A box is one of:
///  * a person — no label, no role, one person;
///  * a role — linked to a Stakeholder or Team role defined in People
///    ([StakeholderDot.roleId]); the role's holder is the box's lead and
///    [StakeholderDot.personIds] holds anyone else in it;
///  * a group — a free [StakeholderDot.label] with any number of people.
///
/// Positions are independent of `StakeholderProfiles.influence/interest`
/// in the People module — this template is a private strategic
/// thinking surface; positions here don't sync back.
class StakeholderMapContent {
  final List<StakeholderDot> stakeholders;

  const StakeholderMapContent({this.stakeholders = const []});

  /// Is this person on the map as a person box of their own?
  bool containsPerson(String personId) =>
      stakeholders.any((d) => d.isPersonBox && d.personIds.first == personId);

  /// The box linked to this role, if one is on the map.
  StakeholderDot? boxForRole(String roleId) {
    for (final d in stakeholders) {
      if (d.roleId == roleId) return d;
    }
    return null;
  }

  StakeholderMapContent copyWith({List<StakeholderDot>? stakeholders}) {
    return StakeholderMapContent(
      stakeholders: stakeholders ?? this.stakeholders,
    );
  }

  Map<String, dynamic> toJson() => {
    'stakeholders': stakeholders.map((d) => d.toJson()).toList(),
  };

  factory StakeholderMapContent.fromJson(Map<String, dynamic> json) {
    final raw = json['stakeholders'];
    if (raw is! List) return const StakeholderMapContent();
    return StakeholderMapContent(
      stakeholders: raw
          .whereType<Map>()
          .map((m) => StakeholderDot.fromJson(Map<String, dynamic>.from(m)))
          .toList(),
    );
  }

  String encode() => jsonEncode(toJson());

  /// Tolerant decoder — never throws.
  factory StakeholderMapContent.decode(String? raw) {
    if (raw == null || raw.isEmpty) return const StakeholderMapContent();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return StakeholderMapContent.fromJson(decoded);
      }
    } catch (_) {
      // Fall through.
    }
    return const StakeholderMapContent();
  }
}

/// Where a linked role is defined in People.
enum StakeholderRoleSource { stakeholder, team }

/// One box placed on the map.
///
/// [positionX] runs left → right; 0 = low interest, 1 = high interest.
/// [positionY] runs top → bottom; 0 = high influence, 1 = low influence.
/// (This matches Stack/Positioned coordinates: y=0 is the top of the
/// grid, where high-influence stakeholders sit.)
class StakeholderDot {
  final String id;

  /// Role or group name. For a linked role this is a snapshot of the
  /// role's name (the live name is shown while the role exists).
  final String? label;

  /// Id of the StakeholderRole / TeamRole this box stands for.
  final String? roleId;
  final StakeholderRoleSource? roleSource;

  /// A group box. Stored, not inferred, so a one-person group whose
  /// name is cleared doesn't turn into that person's own box.
  final bool group;

  /// People in the box. For a linked role these are the people BESIDES
  /// the role's holder (who lives on the role row in People).
  final List<String> personIds;
  final double positionX;
  final double positionY;
  final String? notes;

  const StakeholderDot({
    required this.id,
    this.label,
    this.roleId,
    this.roleSource,
    this.group = false,
    this.personIds = const [],
    this.positionX = 0.5,
    this.positionY = 0.5,
    this.notes,
  });

  /// A box for one person — the original stakeholder dot.
  factory StakeholderDot.person({
    required String id,
    required String personId,
    double positionX = 0.5,
    double positionY = 0.5,
    String? notes,
  }) => StakeholderDot(
    id: id,
    personIds: [personId],
    positionX: positionX,
    positionY: positionY,
    notes: notes,
  );

  bool get isRole => roleId != null;

  bool get isGroup => !isRole && group;

  /// A plain person box: one person, not a role or a group.
  bool get isPersonBox => !isRole && !group && personIds.length == 1;

  StakeholderDot copyWith({
    double? positionX,
    double? positionY,
    Object? notes = _sentinel,
    Object? label = _sentinel,
    List<String>? personIds,
  }) {
    return StakeholderDot(
      id: id,
      label: label == _sentinel ? this.label : label as String?,
      roleId: roleId,
      roleSource: roleSource,
      group: group,
      personIds: personIds ?? this.personIds,
      positionX: positionX == null
          ? this.positionX
          : positionX.clamp(0.0, 1.0).toDouble(),
      positionY: positionY == null
          ? this.positionY
          : positionY.clamp(0.0, 1.0).toDouble(),
      notes: notes == _sentinel ? this.notes : notes as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    // Kept for older Keel builds, which read one person per dot.
    if (personIds.isNotEmpty) 'person_id': personIds.first,
    if (personIds.isNotEmpty) 'person_ids': personIds,
    if (label != null && label!.isNotEmpty) 'label': label,
    if (roleId != null) 'role_id': roleId,
    if (roleSource != null) 'role_source': roleSource!.name,
    if (group) 'kind': 'group',
    'position_x': positionX,
    'position_y': positionY,
    if (notes != null && notes!.isNotEmpty) 'notes': notes,
  };

  factory StakeholderDot.fromJson(Map<String, dynamic> json) {
    double readPos(dynamic v) {
      if (v is num) return v.toDouble().clamp(0.0, 1.0);
      return 0.5;
    }

    final ids = <String>[];
    final rawIds = json['person_ids'];
    if (rawIds is List) {
      for (final v in rawIds) {
        if (v is String && v.isNotEmpty && !ids.contains(v)) ids.add(v);
      }
    } else {
      final single = json['person_id'];
      if (single is String && single.isNotEmpty) ids.add(single);
    }
    final roleId = json['role_id'] as String?;
    final rawSource = json['role_source'];
    final source = roleId == null
        ? null
        : StakeholderRoleSource.values.firstWhere(
            (s) => s.name == rawSource,
            orElse: () => StakeholderRoleSource.stakeholder,
          );

    return StakeholderDot(
      id: (json['id'] as String?) ?? '',
      label: json['label'] as String?,
      roleId: roleId,
      roleSource: source,
      group: roleId == null && json['kind'] == 'group',
      personIds: ids,
      positionX: readPos(json['position_x']),
      positionY: readPos(json['position_y']),
      notes: json['notes'] as String?,
    );
  }
}

const _sentinel = Object();

/// The four named quadrants. Used for the faint background labels on
/// the grid. Tuple-style — given an (x, y) fraction we can look up
/// which quadrant it falls in.
class StakeholderQuadrant {
  static const manageClosely = 'Manage Closely';
  static const keepSatisfied = 'Keep Satisfied';
  static const keepInformed = 'Keep Informed';
  static const monitor = 'Monitor';

  /// Returns the canonical label for the quadrant containing (x, y).
  /// x ∈ [0,1] is interest, y ∈ [0,1] is INFLUENCE (with y=0 = high).
  static String at(double x, double y) {
    final highInfluence = y < 0.5;
    final highInterest = x >= 0.5;
    if (highInfluence && highInterest) return manageClosely;
    if (highInfluence && !highInterest) return keepSatisfied;
    if (!highInfluence && highInterest) return keepInformed;
    return monitor;
  }
}
