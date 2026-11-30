import '../../../../../core/database/database.dart';
import 'stakeholder_map_model.dart';

/// A role defined in People (Stakeholder or Team role), as the map sees it.
class MapRole {
  final String id;
  final StakeholderRoleSource source;
  final String name;

  /// The person in the role, if it's filled.
  final String? holderId;

  /// Stakeholder tier (accountable | active | affected) or team group.
  final String tier;

  /// Arrived from a linked project — the map must not write to it.
  final bool readOnly;

  /// False when the role is marked N/A in People.
  final bool applicable;

  const MapRole({
    required this.id,
    required this.source,
    required this.name,
    this.holderId,
    this.tier = 'active',
    this.readOnly = false,
    this.applicable = true,
  });

  factory MapRole.stakeholder(StakeholderRole r) => MapRole(
    id: r.id,
    source: StakeholderRoleSource.stakeholder,
    name: r.roleName,
    holderId: r.personId,
    tier: r.roleType,
    readOnly: r.sourceProjectId != null,
    applicable: r.isApplicable,
  );

  factory MapRole.team(TeamRole r) => MapRole(
    id: r.id,
    source: StakeholderRoleSource.team,
    name: r.roleName,
    holderId: r.personId,
    tier: r.teamGroup,
    readOnly: r.sourceProjectId != null,
    applicable: r.isApplicable,
  );

  String get sourceLabel =>
      source == StakeholderRoleSource.team ? 'Team role' : 'Stakeholder role';
}

/// The result of changing who is in a box: the box to save, and — when
/// the box is a role whose holder changed — the new holder to write to
/// the role in People.
class BoxChange {
  final StakeholderDot box;
  final bool holderChanged;
  final String? holderId;

  const BoxChange(this.box, {this.holderChanged = false, this.holderId});
}

/// Who is in a box, lead first. For a role box the lead is the role's
/// holder in People; the box's own list holds everyone else.
List<String> boxPeople(StakeholderDot box, MapRole? role) {
  final out = <String>[];
  final holder = role?.holderId;
  if (holder != null && holder.isNotEmpty) out.add(holder);
  for (final id in box.personIds) {
    if (!out.contains(id)) out.add(id);
  }
  return out;
}

bool _writable(MapRole? role) => role != null && !role.readOnly;

/// Put [personId] in the box. An empty role is filled first; after that
/// people join the box beside the holder.
BoxChange addPersonToBox(StakeholderDot box, MapRole? role, String personId) {
  if (boxPeople(box, role).contains(personId)) return BoxChange(box);
  if (_writable(role) && (role!.holderId == null || role.holderId!.isEmpty)) {
    return BoxChange(
      box.copyWith(
        personIds: box.personIds.where((id) => id != personId).toList(),
      ),
      holderChanged: true,
      holderId: personId,
    );
  }
  return BoxChange(box.copyWith(personIds: [...box.personIds, personId]));
}

/// Take [personId] out of the box. Removing a role's holder hands the
/// role to the next person in the box, or leaves it vacant.
BoxChange removePersonFromBox(
  StakeholderDot box,
  MapRole? role,
  String personId,
) {
  final isHolder = role?.holderId == personId;
  if (isHolder) {
    if (!_writable(role)) return BoxChange(box);
    final rest = box.personIds.where((id) => id != personId).toList();
    final next = rest.isEmpty ? null : rest.first;
    return BoxChange(
      box.copyWith(personIds: rest.skip(next == null ? 0 : 1).toList()),
      holderChanged: true,
      holderId: next,
    );
  }
  return BoxChange(
    box.copyWith(
      personIds: box.personIds.where((id) => id != personId).toList(),
    ),
  );
}

/// Make [personId] the role's holder; the old holder stays in the box.
BoxChange makeBoxLead(StakeholderDot box, MapRole? role, String personId) {
  if (!_writable(role) || role!.holderId == personId) return BoxChange(box);
  final old = role.holderId;
  final rest = box.personIds.where((id) => id != personId).toList();
  return BoxChange(
    box.copyWith(personIds: [if (old != null && old.isNotEmpty) old, ...rest]),
    holderChanged: true,
    holderId: personId,
  );
}

// ---------------------------------------------------------------------------
// Add search
// ---------------------------------------------------------------------------

enum AddOptionKind { role, person, createRole, createGroup }

/// One row in the Add search.
class AddOption {
  final AddOptionKind kind;
  final MapRole? role;
  final Person? person;

  /// Typed text, for the create rows.
  final String? text;

  /// The role's holder, for role rows.
  final Person? holder;

  /// Defined roles the person holds, for person rows.
  final List<String> holds;

  /// The box already on the map for this role or person.
  final StakeholderDot? existing;

  const AddOption({
    required this.kind,
    this.role,
    this.person,
    this.text,
    this.holder,
    this.holds = const [],
    this.existing,
  });
}

String _norm(String s) => s.toLowerCase().trim();

/// 0 exact, 1 prefix, 2 word prefix, 3 substring; null = no match.
int? _score(String haystack, String q) {
  final h = _norm(haystack);
  if (h.isEmpty) return null;
  if (h == q) return 0;
  if (h.startsWith(q)) return 1;
  if (RegExp(r'[\s\-/(\[]' + RegExp.escape(q)).hasMatch(h)) return 2;
  if (h.contains(q)) return 3;
  return null;
}

int? _best(Iterable<int?> scores) {
  int? best;
  for (final s in scores) {
    if (s != null && (best == null || s < best)) best = s;
  }
  return best;
}

/// The rows for the Add search: defined roles (with who fills them),
/// people (with the roles they hold), then — for text that isn't
/// already a role — create a role or a group with that name.
///
/// Name matches rank above matches on role, organisation or holder;
/// roles come before people on equal rank.
List<AddOption> buildAddOptions({
  required String query,
  required List<Person> people,
  required List<MapRole> roles,
  required StakeholderMapContent content,
}) {
  final q = _norm(query);
  final byId = {for (final p in people) p.id: p};
  final holds = <String, List<String>>{};
  for (final r in roles) {
    if (r.applicable && r.holderId != null) {
      (holds[r.holderId!] ??= []).add(r.name);
    }
  }

  final scored = <(int, int, String, AddOption)>[];
  for (final r in roles) {
    if (!r.applicable) continue;
    final holder = r.holderId == null ? null : byId[r.holderId!];
    final s = q.isEmpty
        ? 0
        : _best([
            _score(r.name, q),
            if (holder != null) _bump(_score(holder.name, q)),
          ]);
    if (s == null) continue;
    scored.add((
      s,
      0,
      _norm(r.name),
      AddOption(
        kind: AddOptionKind.role,
        role: r,
        holder: holder,
        existing: content.boxForRole(r.id),
      ),
    ));
  }
  for (final p in people) {
    final s = q.isEmpty
        ? 0
        : _best([
            _score(p.name, q),
            _bump(_score(p.role ?? '', q)),
            _bump(_score(p.organisation ?? '', q)),
            for (final h in holds[p.id] ?? const <String>[])
              _bump(_score(h, q)),
          ]);
    if (s == null) continue;
    final box = content.stakeholders
        .where((d) => d.isPersonBox && d.personIds.first == p.id)
        .firstOrNull;
    scored.add((
      s,
      1,
      _norm(p.name),
      AddOption(
        kind: AddOptionKind.person,
        person: p,
        holds: holds[p.id] ?? const [],
        existing: box,
      ),
    ));
  }
  scored.sort((a, b) {
    final c = a.$1.compareTo(b.$1);
    if (c != 0) return c;
    final k = a.$2.compareTo(b.$2);
    if (k != 0) return k;
    return a.$3.compareTo(b.$3);
  });
  final out = [for (final s in scored) s.$4];

  final typed = query.trim();
  if (typed.isNotEmpty) {
    // A role marked N/A still blocks a same-named new role (restore it in
    // People instead), but the text can still name a group.
    final roleExists = roles.any((r) => _norm(r.name) == q);
    final liveRoleExists = roles.any((r) => r.applicable && _norm(r.name) == q);
    final personExists = people.any((p) => _norm(p.name) == q);
    if (!roleExists) {
      out.add(AddOption(kind: AddOptionKind.createRole, text: typed));
    }
    if (!liveRoleExists && !personExists) {
      out.add(AddOption(kind: AddOptionKind.createGroup, text: typed));
    }
  }
  return out;
}

/// Secondary-field matches rank below any name match.
int? _bump(int? s) => s == null ? null : s + 4;
