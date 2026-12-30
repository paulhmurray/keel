import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';
import 'connection.dart';

part 'database.g.dart';
part 'daos/project_dao.dart';
part 'daos/programme_dao.dart';
part 'daos/programme_links_dao.dart';
part 'daos/raid_dao.dart';
part 'daos/decisions_dao.dart';
part 'daos/people_dao.dart';
part 'daos/actions_dao.dart';
part 'daos/inbox_dao.dart';
part 'daos/context_dao.dart';
part 'daos/reports_dao.dart';
part 'daos/journal_dao.dart';
part 'daos/workstreams_dao.dart';
part 'daos/glossary_dao.dart';
part 'daos/action_categories_dao.dart';
part 'daos/playbook_dao.dart';
part 'daos/stakeholder_role_dao.dart';
part 'daos/team_role_dao.dart';
part 'daos/milestones_dao.dart';
part 'daos/workstream_activities_dao.dart';
part 'daos/programme_gantt_dao.dart';
part 'daos/status_snapshot_dao.dart';
part 'daos/project_charter_dao.dart';
part 'daos/programme_overview_state_dao.dart';
part 'daos/action_comments_dao.dart';
part 'daos/journal_series_dao.dart';
part 'daos/canvas_cards_dao.dart';
part 'daos/canvas_templates_dao.dart';
part 'daos/finance_dao.dart';
part 'daos/day_plan_dao.dart';
part 'daos/week_plan_dao.dart';
part 'daos/quarter_plan_dao.dart';
part 'daos/portfolio_pulses_dao.dart';

// ---------------------------------------------------------------------------
// Tables
// ---------------------------------------------------------------------------

class Projects extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get name => text()();
  TextColumn get description => text().nullable()();
  TextColumn get startDate => text().nullable()();
  TextColumn get status => text().withDefault(const Constant('active'))();
  // Distinguishes a regular project from a programme. Programmes have
  // the same surfaces but bespoke UI in places (status reports show
  // project RAGs, charter lists linked projects, etc.) and accept
  // cascaded items from linked child projects.
  //   'project'   — default for existing rows
  //   'programme' — manages a portfolio of linked projects
  //   'portfolio' — the PMO tier: links programmes and receives their
  //                 weekly computed pulse (see core/portfolio/)
  TextColumn get kind =>
      text().withDefault(const Constant('project'))();
  // Set on a project row to indicate which programme it cascades up to.
  // Always null for programme-kind rows. Populated in Phase B when the
  // linking flow lands.
  TextColumn get parentProgrammeId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// One side of a programme ↔ project link. Each side of a link stores
/// its own row pointing at the shared [code]. On a single-machine
/// install (programme + project both local), one logical link is two
/// rows in the same DB — [partnerLocalId] is populated and the link
/// activates as soon as the second side redeems the code. On a
/// multi-machine install, only the local side has a row until the
/// server-side handshake lands (Phase C); the row sits at
/// `status='pending_remote'` until then.
class ProgrammeLinks extends Table {
  TextColumn get id => text()();
  // The local entity (this side of the link) — a project or programme
  // row on this machine.
  TextColumn get ownerEntityId => text().references(Projects, #id)();
  TextColumn get ownerKind => text()(); // 'project' | 'programme'
  // The partner kind is the opposite of [ownerKind]. Stored explicitly
  // so a programme row can quickly enumerate its linked projects (and
  // vice versa) without a JOIN on Projects.
  TextColumn get partnerKind => text()(); // 'project' | 'programme'
  // Cached partner name for display when the partner is remote and we
  // don't have a row to read from.
  TextColumn get partnerName => text().nullable()();
  // Populated when the partner exists on this machine — the project or
  // programme row's id. Null while we're waiting for the other machine
  // to redeem the code.
  TextColumn get partnerLocalId => text().nullable()();
  // Shared identifier — what fly.io routes on. The server sees this.
  TextColumn get code => text()();
  // Per-link 256-bit secret (base64url) used to derive the AES key that
  // encrypts cascade payloads end-to-end. Shared party-to-party alongside
  // the code but NEVER sent to the server, so the server stores only
  // ciphertext. Null on legacy links created before E2E cascade.
  TextColumn get linkSecret => text().nullable()();
  // 'pending_remote' — waiting for the other machine to redeem
  // 'active'         — both sides confirmed (single-machine link or
  //                    successful cross-machine handshake)
  // 'revoked'        — manually broken from either side
  TextColumn get status =>
      text().withDefault(const Constant('pending_remote'))();
  // True when this side generated the code (vs received it). Cosmetic
  // — lets settings show the host/joiner distinction.
  BoolColumn get generatedHere =>
      boolean().withDefault(const Constant(false))();
  // How much of the project the programme sees over this link. Set by
  // the PROJECT side (the data owner) and mirrored onto the partner row
  // when both live on this machine.
  //   'escalated' — only items the PM explicitly escalates (plus WP
  //                 headers, reports, charter, people). The original
  //                 contract; the default for cross-machine links.
  //   'full'      — the whole RAID, every action and decision, and the
  //                 plan down to activities, tasks and arrows. What a
  //                 hands-on programme manager asks for. The default for
  //                 same-machine links, where both sides are one person.
  TextColumn get shareLevel =>
      text().withDefault(const Constant('escalated'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Same-machine cascade channel — a local mirror of the server's
/// `cascaded_items` table. When a project and a programme live in the
/// same install, the link activates locally (partnerLocalId set on both
/// sides) but there's no sync server in the loop. This table is the
/// transport: [LocalCascadeGateway] writes pushed items here keyed by
/// the link [code], and the programme's pull reads them back. Rows are
/// upserted on (code, itemKind, itemId); a tombstone sets [deleted].
class CascadeItems extends Table {
  // The shared link code both sides hold. Push writes under it; pull
  // reads everything under it — exactly how the remote channel keys.
  TextColumn get code => text()();
  // The source project that emitted the item (cascade attribution).
  TextColumn get sourceEntityId => text()();
  TextColumn get itemKind => text()(); // CascadeKinds.* string
  TextColumn get itemId => text()();
  // JSON-encoded payload map — the same shape the remote channel carries.
  TextColumn get payload => text()();
  // Soft-delete tombstone. Pull applies these as removals so an
  // unescalated / deleted item disappears from the programme side.
  BoolColumn get deleted => boolean().withDefault(const Constant(false))();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {code, itemKind, itemId};
}

class ProgrammeOverviews extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get vision => text().nullable()();
  TextColumn get objectives => text().nullable()();
  TextColumn get scope => text().nullable()();
  TextColumn get outOfScope => text().nullable()();
  TextColumn get keyMilestones => text().nullable()();
  TextColumn get budget => text().nullable()();
  TextColumn get sponsor => text().nullable()();
  TextColumn get programmeManager => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class Workstreams extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get name => text()();
  TextColumn get lane => text().withDefault(const Constant('General'))();
  TextColumn get lead => text().nullable()();
  TextColumn get status => text().withDefault(const Constant('not_started'))();
  TextColumn get startDate => text().nullable()();
  TextColumn get endDate => text().nullable()();
  TextColumn get notes => text().nullable()();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class WorkstreamLinks extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get fromId => text()();
  TextColumn get toId => text()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class GovernanceCadences extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get meetingName => text()();
  TextColumn get frequency => text().nullable()();
  TextColumn get chair => text().nullable()();
  TextColumn get myRole => text().nullable()();
  TextColumn get notes => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class Risks extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get ref => text().nullable()();
  // Short scannable headline (Planview "Risk"); [description] holds the
  // full statement. Pre-existing rows have title null.
  TextColumn get title => text().nullable()();
  TextColumn get description => text()();
  // Current rating on the 5-level Planview scale — see
  // core/raid/risk_rating.dart for the vocab, ranks, bands and the
  // legacy low/medium/high mapping (v62 migration rewrote old rows).
  TextColumn get likelihood => text().withDefault(const Constant('possible'))();
  TextColumn get impact => text().withDefault(const Constant('moderate'))();
  // Residual rating expected once the treatment plan has landed. Equal
  // to current => strategy should be tolerate, not treat.
  TextColumn get likelihoodTarget => text().nullable()();
  TextColumn get impactTarget => text().nullable()();
  TextColumn get likelihoodRationale => text().nullable()();
  TextColumn get impactRationale => text().nullable()();
  // Treatment plan (Planview wording); kept as [mitigation] for history.
  TextColumn get mitigation => text().nullable()();
  // treat | tolerate | transfer | terminate
  TextColumn get strategy => text().withDefault(const Constant('treat'))();
  // Owner = accountable, reports on it. Assignee = does the treatment.
  TextColumn get owner => text().nullable()();
  TextColumn get assignee => text().nullable()();
  // Escalated by the PM for attention — the forum (SteerCo, sponsor,
  // programme board) is their call. Column name is historical. Distinct
  // from [escalatedAt],
  // which is the programme cascade).
  BoolColumn get steerco => boolean().withDefault(const Constant(false))();
  // Which enterprise risk category this rolls up to (free text; the
  // form offers the organisation's list).
  TextColumn get enterpriseRiskLink => text().nullable()();
  // When the treatment plan should have taken effect (ISO date).
  TextColumn get dueDate => text().nullable()();
  // Fortnightly review cadence (ISO dates).
  TextColumn get lastReviewedAt => text().nullable()();
  TextColumn get nextReviewAt => text().nullable()();
  // Latest status update, the register's one-liner for reporting.
  TextColumn get statusNote => text().nullable()();
  TextColumn get status => text().withDefault(const Constant('open'))();
  // ISO date the risk entered a terminal state (closed/accepted); null
  // while open. Rows closed before v61 have null and fall back to
  // updatedAt for age-out.
  TextColumn get closedAt => text().nullable()();
  // Why it was closed or accepted — the audit answer to "what happened
  // to R12?".
  TextColumn get closureNote => text().nullable()();
  TextColumn get source => text().withDefault(const Constant('manual'))();
  TextColumn get sourceNote => text().nullable()();
  // Programme-cascade markers (Phase C.2). escalatedAt non-null
  // means the PM has flagged this risk as a candidate to push up to
  // any linked programme. sourceProjectId non-null means this row
  // arrived via cascade on the programme side — read-only.
  DateTimeColumn get escalatedAt => dateTime().nullable()();
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class Assumptions extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get ref => text().nullable()();
  TextColumn get description => text()();
  TextColumn get owner => text().nullable()();
  TextColumn get status => text().withDefault(const Constant('open'))();
  TextColumn get validatedBy => text().nullable()();
  DateTimeColumn get validatedAt => dateTime().nullable()();
  // ISO date it reached validated/invalidated/closed; see Risks.closedAt.
  TextColumn get closedAt => text().nullable()();
  TextColumn get source => text().withDefault(const Constant('manual'))();
  TextColumn get sourceNote => text().nullable()();
  // See Risks for the same markers + semantics.
  DateTimeColumn get escalatedAt => dateTime().nullable()();
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class Issues extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get ref => text().nullable()();
  // Short scannable headline; [description] holds the full statement of
  // what the issue is. Pre-existing rows have title null (fall back to
  // description in the UI).
  TextColumn get title => text().nullable()();
  TextColumn get description => text()();
  // What happens to the project if this isn't resolved — deliberately a
  // separate field from [description] so the register scans cleanly.
  TextColumn get impactStatement => text().nullable()();
  // "Needs something from above my level" — set by the PM, independent
  // of [escalatedAt] (which records an actual cascade push).
  BoolColumn get escalationRequired =>
      boolean().withDefault(const Constant(false))();
  TextColumn get owner => text().nullable()();
  TextColumn get dueDate => text().nullable()();
  TextColumn get priority => text().withDefault(const Constant('medium'))();
  TextColumn get status => text().withDefault(const Constant('open'))();
  TextColumn get resolution => text().nullable()();
  // ISO date it was closed; see Risks.closedAt. 'resolved' is NOT
  // terminal here — it's the nudge to confirm and close.
  TextColumn get closedAt => text().nullable()();
  TextColumn get source => text().withDefault(const Constant('manual'))();
  TextColumn get sourceNote => text().nullable()();
  DateTimeColumn get escalatedAt => dateTime().nullable()();
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Cross-references between RAID items and decisions — "this issue and
/// that dependency are the same problem from different angles". One row
/// per link; both ends resolve it (a link from A→B surfaces on B too).
/// Types use the RaidKind names: risk|assumption|issue|dependency|decision.
class RaidItemLinks extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get fromType => text()();
  TextColumn get fromId => text()();
  TextColumn get toType => text()();
  TextColumn get toId => text()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class ProgramDependencies extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get ref => text().nullable()();
  TextColumn get description => text()();
  TextColumn get dependencyType => text().withDefault(const Constant('inbound'))();
  // Who or what we depend on (or who depends on us for outbound): a
  // team, vendor, programme or system. Separate from [owner], who is
  // the person on OUR side chasing it.
  TextColumn get counterparty => text().nullable()();
  // Why this is a dependency — what we need from them and why the
  // project can't proceed without it.
  TextColumn get rationale => text().nullable()();
  // What happens to the project if it's late or never lands.
  TextColumn get impactStatement => text().nullable()();
  // The plan activity this dependency gates (inbound: the activity
  // can't start until it lands; outbound: the activity produces what
  // the other party needs). Project-local id — never cascaded.
  TextColumn get planActivityId => text().nullable()();
  TextColumn get owner => text().nullable()();
  TextColumn get status => text().withDefault(const Constant('open'))();
  TextColumn get dueDate => text().nullable()();
  // ISO date it was closed; see Risks.closedAt.
  TextColumn get closedAt => text().nullable()();
  TextColumn get source => text().withDefault(const Constant('manual'))();
  TextColumn get sourceNote => text().nullable()();
  DateTimeColumn get escalatedAt => dateTime().nullable()();
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class Decisions extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get ref => text().nullable()();
  TextColumn get description => text()();
  TextColumn get status => text().withDefault(const Constant('pending'))();
  TextColumn get decisionMaker => text().nullable()();
  TextColumn get dueDate => text().nullable()();
  TextColumn get rationale => text().nullable()();
  TextColumn get outcome => text().nullable()();
  // The alternatives that were weighed — what "no" and "later" looked
  // like. Without it a decision record only shows the winner.
  TextColumn get optionsConsidered => text().nullable()();
  // What is blocked, or what it costs, while the decision stays open.
  TextColumn get impactStatement => text().nullable()();
  // The plan activity waiting on this decision (it can't start until
  // the call is made). Project-local id — never cascaded.
  TextColumn get planActivityId => text().nullable()();
  // ISO date the decision was actually made, distinct from [dueDate].
  TextColumn get decidedAt => text().nullable()();
  TextColumn get source => text().withDefault(const Constant('manual'))();
  TextColumn get sourceNote => text().nullable()();
  // Cascade markers (Phase C.6). escalatedAt non-null = PM has
  // flagged for programme visibility; sourceProjectId non-null =
  // arrived via cascade and is read-only on this side.
  DateTimeColumn get escalatedAt => dateTime().nullable()();
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class Persons extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get name => text()();
  TextColumn get email => text().nullable()();
  TextColumn get role => text().nullable()();
  TextColumn get organisation => text().nullable()();
  TextColumn get phone => text().nullable()();
  TextColumn get teamsHandle => text().nullable()();
  // Category of person within this project — colleague | exec | vendor.
  // (Legacy databases may contain 'stakeholder'; the v26 migration converts
  // those to 'colleague' and sets isStakeholder = true.)
  TextColumn get personType =>
      text().withDefault(const Constant('colleague'))();
  // Orthogonal flag: is this person a project stakeholder (someone whose
  // engagement we want to track in influence/interest/stance terms)?
  BoolColumn get isStakeholder =>
      boolean().withDefault(const Constant(false))();
  // Cascade origin marker (Phase C.5). Non-null = this person arrived
  // from a linked project; read-only on this side. The cached source
  // name labels them in lists without a cross-machine join.
  TextColumn get sourceProjectId => text().nullable()();
  TextColumn get sourceProjectName => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class StakeholderProfiles extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get personId => text().references(Persons, #id)();
  TextColumn get influence => text().nullable()();
  TextColumn get interest => text().nullable()();
  TextColumn get stance => text().nullable()();
  TextColumn get engagementStrategy => text().nullable()();
  TextColumn get notes => text().nullable()();
  // Set when this profile arrived via cascade alongside its person
  // (programme side). Read-only; null for native rows.
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class StakeholderRoles extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get roleName => text()();
  // accountable | active | affected
  TextColumn get roleType => text()();
  TextColumn get personId => text().nullable()();
  BoolColumn get isScaffold => boolean().withDefault(const Constant(true))();
  BoolColumn get isApplicable => boolean().withDefault(const Constant(true))();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  TextColumn get notes => text().nullable()();
  // Stakeholder map enhancements
  TextColumn get functionalArea => text().nullable()();
  TextColumn get integrationRelevance => text().nullable()();
  // critical | high | medium | low
  TextColumn get priority => text().nullable()();
  // not_started | engaged | gap_action_required | not_engaged | complete
  TextColumn get engagementStatus => text().nullable()();
  BoolColumn get gapFlag => boolean().withDefault(const Constant(false))();
  TextColumn get gapDescription => text().nullable()();
  // Cascade marker (programme side) — the role slot arrived from a linked
  // project's People overview; read-only. Null for native rows.
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class TeamRoles extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get roleName => text()();
  // programme_leadership | business_analysis | technology | specialist | governance
  TextColumn get teamGroup => text()();
  TextColumn get personId => text().nullable()();
  BoolColumn get isScaffold => boolean().withDefault(const Constant(true))();
  BoolColumn get isApplicable => boolean().withDefault(const Constant(true))();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  TextColumn get notes => text().nullable()();
  // Cascade marker (programme side); null for native rows.
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class Milestones extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get name => text()();
  TextColumn get date => text()(); // ISO date string YYYY-MM-DD
  TextColumn get ownerId => text().nullable()(); // FK → Persons (nullable)
  // upcoming | achieved | at_risk | missed
  TextColumn get status => text().withDefault(const Constant('upcoming'))();
  BoolColumn get isHardDeadline => boolean().withDefault(const Constant(false))();
  TextColumn get notes => text().nullable()();
  TextColumn get workstreamId => text().nullable()(); // FK → Workstreams (nullable)
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class WorkstreamActivities extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get workstreamId => text().references(Workstreams, #id)();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get name => text()();
  TextColumn get startDate => text()(); // ISO date string
  TextColumn get endDate => text()(); // ISO date string
  TextColumn get ownerId => text().nullable()(); // FK → Persons (nullable)
  // not_started | in_progress | complete | blocked
  TextColumn get status => text().withDefault(const Constant('not_started'))();
  TextColumn get notes => text().nullable()();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class ColleagueProfiles extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get personId => text().references(Persons, #id)();
  TextColumn get workingStyle => text().nullable()();
  TextColumn get preferences => text().nullable()();
  TextColumn get notes => text().nullable()();
  TextColumn get team => text().nullable()();
  BoolColumn get directReport =>
      boolean().withDefault(const Constant(false))();
  // Cascade origin marker (programme side). Read-only; null for native.
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class ActionCategories extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get name => text()();
  TextColumn get color => text()(); // hex e.g. '#8B5CF6'
  BoolColumn get isPreset => boolean().withDefault(const Constant(true))();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();

  @override
  Set<Column> get primaryKey => {id};
}

class ProjectActions extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get ref => text().nullable()();
  TextColumn get description => text()();
  TextColumn get owner => text().nullable()();
  TextColumn get dueDate => text().nullable()();
  TextColumn get status => text().withDefault(const Constant('open'))();
  TextColumn get priority => text().withDefault(const Constant('medium'))();
  TextColumn get source => text().withDefault(const Constant('manual'))();
  TextColumn get sourceNote => text().nullable()();
  TextColumn get outcome => text().nullable()();
  TextColumn get categoryId => text().nullable()();
  TextColumn get recurrenceGroupId => text().nullable()();
  TextColumn get linkedActionId => text().nullable()();
  TextColumn get planActivityId => text().nullable()(); // FK → TimelineActivities
  // Self-ref hierarchy, max two levels: parent → task → sub-task.
  TextColumn get parentActionId => text().nullable()();
  // Explicitly designated group parent — only flagged actions appear in
  // the parent picker, keeping the list short and intentional.
  BoolColumn get isParent => boolean().withDefault(const Constant(false))();
  // Cascade markers (Phase C.6). Same semantics as Decisions /
  // RAID — PM-flagged escalations push to linked programmes; the
  // source pointer makes the row read-only on the receiving side.
  DateTimeColumn get escalatedAt => dateTime().nullable()();
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class ActionComments extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get actionId => text().references(ProjectActions, #id)();
  TextColumn get content => text()();
  BoolColumn get isCompletion => boolean().withDefault(const Constant(false))();
  TextColumn get authorName => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class InboxItems extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get content => text()();
  TextColumn get source => text().withDefault(const Constant('manual'))();
  TextColumn get status => text().withDefault(const Constant('unprocessed'))();
  TextColumn get tags => text().nullable()();
  TextColumn get linkedItemId => text().nullable()();
  TextColumn get linkedItemType => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class ContextEntries extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get title => text()();
  TextColumn get content => text()();
  TextColumn get entryType => text().withDefault(const Constant('observation'))();
  TextColumn get tags => text().nullable()();
  TextColumn get source => text().withDefault(const Constant('manual'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class GlossaryEntries extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  // 'system' or 'term'
  TextColumn get type => text().withDefault(const Constant('term'))();
  TextColumn get name => text()();
  TextColumn get acronym => text().nullable()();
  TextColumn get description => text().nullable()();
  // system-only fields
  TextColumn get owner => text().nullable()();
  TextColumn get environment => text().nullable()();
  TextColumn get status => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class Documents extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get title => text()();
  TextColumn get content => text().nullable()();
  TextColumn get filePath => text().nullable()();
  TextColumn get documentType => text().nullable()();
  TextColumn get tags => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class JournalEntries extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get title => text().nullable()();
  TextColumn get body => text()();
  TextColumn get entryDate => text()();
  TextColumn get meetingContext => text().nullable()();
  BoolColumn get parsed => boolean().withDefault(const Constant(false))();
  // Snapshot of [body] as of the last completed parse. Re-parsing a
  // running note only sends text not already covered by this snapshot,
  // so previously-parsed statements don't get re-suggested.
  TextColumn get lastParsedBody => text().nullable()();
  DateTimeColumn get confirmedAt => dateTime().nullable()();
  BoolColumn get isFavourite => boolean().withDefault(const Constant(false))();
  TextColumn get seriesId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Backing table for [JournalSeries] (the data class). Named with the
/// '...Defs' suffix only because Drift's auto-pluraliser mangles "Series"
/// into "Sery" — we name the row class explicitly via [DataClassName].
@DataClassName('JournalSeries')
class JournalSeriesDefs extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get name => text()();
  TextColumn get description => text().nullable()();
  /// Free-text hint like 'daily', 'weekly', 'fortnightly'. Informational
  /// only — we don't schedule anything off it.
  TextColumn get cadenceHint => text().nullable()();
  /// Optional hex colour for series cards (e.g. '#3B82F6').
  TextColumn get color => text().nullable()();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class JournalEntryLinks extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get entryId => text().references(JournalEntries, #id)();
  TextColumn get itemType => text()();
  TextColumn get itemId => text()();
  TextColumn get linkType => text().withDefault(const Constant('created'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

// ---------------------------------------------------------------------------
// Canvas — PM's strategic thinking surface (replaces Schedule)
// ---------------------------------------------------------------------------

/// A single card on the Canvas. Cards are loose by design — most have just
/// a title and a few notes. Some link to formal items (RAID, action,
/// decision, milestone, activity) or carry a colour/size, but none of
/// that is required.
class CanvasCards extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();

  TextColumn get title => text()();
  TextColumn get body => text().nullable()();

  /// this_week | next_30_days | horizon
  TextColumn get band =>
      text().withDefault(const Constant('this_week'))();

  /// Free positioning within band (pixels from band origin).
  IntColumn get positionX => integer().withDefault(const Constant(16))();
  IntColumn get positionY => integer().withDefault(const Constant(16))();

  /// Optional visual grouping. null = default (no colour band).
  /// Allowed values: amber | green | red | blue | purple
  TextColumn get colour => text().nullable()();

  /// small | medium | large
  TextColumn get size =>
      text().withDefault(const Constant('medium'))();

  /// Optional self-dated range. ISO YYYY-MM-DD strings, both nullable.
  /// When [startDate] is set without [endDate], the card is treated as
  /// a single-point card on the calendar. When both are set, the card
  /// renders as a bar across the inclusive range.
  TextColumn get startDate => text().nullable()();
  TextColumn get endDate => text().nullable()();

  /// How long this piece of work is expected to take, in calendar days.
  /// Used when the user drags an undated card onto the calendar to
  /// pre-populate a sensible range. Null = no estimate (the drop UI
  /// falls back to a 7-day default).
  IntColumn get effortDays => integer().nullable()();

  /// Tags derived from `#tagname` patterns in the body, stored as a
  /// JSON-serialised array of lowercased strings. Updated by the editor
  /// save flow; the body remains the source of truth.
  TextColumn get tags => text().nullable()();

  /// Optional link to a formal item.
  /// linkedItemType ∈ risk | assumption | issue | dependency
  ///                 | decision | action | milestone | activity | journal
  TextColumn get linkedItemType => text().nullable()();
  TextColumn get linkedItemId => text().nullable()();

  /// Set when the card has been promoted to a formal programme item.
  /// promotedToType uses the same enum as linkedItemType (no 'journal').
  DateTimeColumn get promotedAt => dateTime().nullable()();
  TextColumn get promotedToType => text().nullable()();
  TextColumn get promotedToId => text().nullable()();

  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// A template instance — a SWOT, pre-mortem, retrospective, etc. — that
/// the user has created for a project. The structure varies per type
/// (stored as JSON in [content]); the registry in
/// `lib/features/canvas/templates/template_registry.dart` defines the
/// schema for each type.
class CanvasTemplates extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();

  /// One of: pre_mortem | swot | retrospective | stakeholder_map |
  /// raci_matrix | user_story_map. See TemplateRegistry.
  TextColumn get templateType => text()();

  /// User-given name (e.g. "Q3 SWOT", "TAC Integration User Story Map").
  TextColumn get name => text()();

  /// Template-specific JSON-serialised content. Each template type
  /// owns its own JSON schema; see TemplateRegistry for shape.
  TextColumn get content => text()();

  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Directional arrows between two Canvas cards (A → B means A precedes B).
class CanvasSequences extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  @ReferenceName('outgoingSequences')
  TextColumn get fromCardId => text().references(CanvasCards, #id)();
  @ReferenceName('incomingSequences')
  TextColumn get toCardId => text().references(CanvasCards, #id)();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class StatusReports extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get title => text()();
  TextColumn get period => text().nullable()();
  TextColumn get overallRag => text().withDefault(const Constant('green'))();
  TextColumn get summary => text().nullable()();
  TextColumn get accomplishments => text().nullable()();
  TextColumn get nextSteps => text().nullable()();
  TextColumn get risksHighlighted => text().nullable()();
  TextColumn get content => text().nullable()();
  DateTimeColumn get reportDate => dateTime().nullable()();
  // Cascade origin marker (Phase C.3). Status reports cascade
  // automatically on save — saving a status report IS the publish
  // moment — so this column is the programme-side flag that says
  // "this report came from a linked project; the canonical version
  // lives on the source PM's machine". Read-only on the programme
  // side; locally-authored programme reports leave it null.
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

// ---------------------------------------------------------------------------
// Timeline v2 — Programme Gantt tables
// ---------------------------------------------------------------------------

class TimelineWorkPackages extends Table {
  TextColumn get id => text()();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get name => text()();
  TextColumn get shortCode => text().nullable()();
  TextColumn get description => text().nullable()();
  // wp1 | wp2 | wp3 | wp4 | mpower | governance | custom
  TextColumn get colourTheme =>
      text().withDefault(const Constant('wp1'))();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  // green | amber | red | not_started
  TextColumn get ragStatus =>
      text().withDefault(const Constant('not_started'))();
  // Populated when this WP cascaded into the row from a linked
  // upstream project (programme-side rows only). Holds the SOURCE
  // project's id — i.e. the project the cascade originated from on
  // the other PM's machine. Null = native WP authored on this
  // install; cascaded rows are rendered read-only and tagged with the
  // upstream project's name in the Plan view.
  TextColumn get sourceProjectId => text().nullable()();
  // Cascaded span (programme-side rows only). Only WP HEADERS cascade —
  // the underlying activities stay private to the source project — so a
  // cascaded WP has no activities to derive a bar from. At push time the
  // source PM's app computes the WP's overall span from its activities
  // and converts it to absolute dates (using that project's month-0
  // anchor); these columns store the result so the programme can draw a
  // swimlane bar mapped onto its own timeline. Null on native rows and
  // on cascaded WPs whose source had no dated activities.
  TextColumn get cascadeStartDate => text().nullable()();
  TextColumn get cascadeEndDate => text().nullable()();
  // Raw month indices of the same span, carried alongside the absolute
  // dates. Used to draw the bar when neither project has set a calendar
  // anchor (month0Date) — the common relative-axis case — where the
  // dates can't be computed but the axes are assumed aligned (M0=M0).
  IntColumn get cascadeStartMonth => integer().nullable()();
  IntColumn get cascadeEndMonth => integer().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class TimelineActivities extends Table {
  TextColumn get id => text()();
  TextColumn get workPackageId =>
      text().references(TimelineWorkPackages, #id)();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get name => text()();
  TextColumn get owner => text().nullable()();
  TextColumn get ownerId => text().nullable()(); // FK → Persons (nullable)
  // activity | milestone | hard_deadline | dependency_marker | ongoing | gate
  TextColumn get activityType =>
      text().withDefault(const Constant('activity'))();
  // WBS: Work Package → Activity → Task. Non-null = this row is a task
  // under that activity (one level deep). Parent activities with tasks
  // roll their span up from the children.
  TextColumn get parentActivityId => text().nullable()();
  IntColumn get startMonth => integer().nullable()();
  IntColumn get endMonth => integer().nullable()();
  TextColumn get startDate => text().nullable()();
  TextColumn get endDate => text().nullable()();
  // Schedule scenarios (reference-class / black-swan planning). The
  // anchor date is startMonth; these two OPTIONAL months are the
  // B-Likely and C-Safe variants. Null = single-date item (most
  // activities, external one-date rows, and hard_deadline types — a
  // hard date is precisely one with no variants). Variance lives where
  // its CAUSE lives; downstream items inherit it via dependencies
  // rather than duplicating dates.
  IntColumn get likelyMonth => integer().nullable()();
  IntColumn get safeMonth => integer().nullable()();
  // Why the date varies — link to the RAID item that drives the spread.
  // varianceRaidType: 'risk' | 'assumption' | 'issue' | 'dependency'.
  // LEGACY single link (pre-v57): kept in sync with the first entry of
  // varianceRaidLinksJson so older readers keep working.
  TextColumn get varianceRaidType => text().nullable()();
  TextColumn get varianceRaidId => text().nullable()();
  // Up to 5 links, JSON array of {"type","id"} — a spread is usually
  // driven by several RAID items at once (R19 + A3 + A6 in practice).
  TextColumn get varianceRaidLinksJson => text().nullable()();
  // not_started | on_track | at_risk | complete | overdue
  TextColumn get status =>
      text().withDefault(const Constant('not_started'))();
  BoolColumn get isCritical =>
      boolean().withDefault(const Constant(false))();
  BoolColumn get isBaseline =>
      boolean().withDefault(const Constant(false))();
  IntColumn get baselineStart => integer().nullable()();
  IntColumn get baselineEnd => integer().nullable()();
  TextColumn get cellLabel => text().nullable()();
  TextColumn get notes => text().nullable()();
  // JSON arrays for secondary contributors e.g. '["Alice","Bob"]'
  TextColumn get contributors => text().nullable()();
  TextColumn get contributorIds => text().nullable()();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  // Programme-side copy of a linked project's activity (full-detail
  // share). Holds the source project's id; null on native rows. Copies
  // are read-only and re-keyed onto the programme's own timeline axis
  // at apply time, so every consumer of startMonth/endMonth works
  // unchanged.
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class TimelineDependencies extends Table {
  TextColumn get id => text()();
  TextColumn get projectId => text().references(Projects, #id)();
  // For internal deps this is the upstream activity id. For external
  // deps (dependencyType == 'external') the upstream activity isn't in
  // the plan, so this column stores an empty string and the human label
  // lives in [externalLabel] instead.
  TextColumn get fromActivityId => text()();
  TextColumn get toActivityId => text()();
  // finish_to_start | start_to_start | finish_to_finish | external
  TextColumn get dependencyType =>
      text().withDefault(const Constant('finish_to_start'))();
  TextColumn get notes => text().nullable()();
  // Free-text label for external dependencies, e.g. "Vendor X delivery"
  // or "Legal sign-off". Non-null implies an external dep; the painter
  // anchors the arrow to the left of the target row rather than to a
  // source row that doesn't exist.
  TextColumn get externalLabel => text().nullable()();
  // Programme-side copy of a linked project's arrow (full-detail share).
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class ProgrammeHeaders extends Table {
  TextColumn get id => text()();
  TextColumn get projectId => text()(); // one per project
  TextColumn get title => text().nullable()();
  TextColumn get subtitle => text().nullable()();
  TextColumn get hardDeadline => text().nullable()();
  // ISO date behind the statement, so the tracker can colour the banner
  // by how close the deadline is instead of always shouting red.
  TextColumn get hardDeadlineDate => text().nullable()();
  TextColumn get inScope => text().nullable()();
  TextColumn get outOfScope => text().nullable()();
  TextColumn get monthLabels => text().nullable()(); // JSON array of strings
  TextColumn get month0Date => text().nullable()(); // ISO date YYYY-MM-DD
  // Microsoft Project export bookkeeping (JSON, see MsProjectState): the
  // Project UID handed to each Keel row — stable across exports, never
  // reused — and a snapshot of the last export for "changes since".
  TextColumn get msProjectState => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class ProjectScopes extends Table {
  TextColumn get id => text()();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get inScopeItems => text().nullable()(); // JSON array
  TextColumn get outOfScope => text().nullable()(); // JSON array of strings
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class IntegrationDomains extends Table {
  TextColumn get id => text()();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get priority => text().nullable()();
  TextColumn get domain => text()();
  TextColumn get likelySystems => text().nullable()();
  TextColumn get prioritySignal => text().nullable()();
  // not_started | in_progress | complete | at_risk
  TextColumn get status =>
      text().withDefault(const Constant('not_started'))();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class PrioritisationSources extends Table {
  TextColumn get id => text()();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get sourceName => text()();
  TextColumn get inputType => text().nullable()();
  TextColumn get owner => text().nullable()();
  TextColumn get mechanism => text().nullable()();
  TextColumn get weight => text().nullable()();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

// ---------------------------------------------------------------------------
// Status snapshots
// ---------------------------------------------------------------------------

class StatusSnapshots extends Table {
  TextColumn get id => text()();
  TextColumn get projectId => text().references(Projects, #id)();
  // Monday of the week this snapshot covers
  DateTimeColumn get weekEnding => dateTime()();
  // green | amber | red
  TextColumn get programmeRag => text()();
  // JSON map: {wp_id: rag_value}
  TextColumn get workstreamRag => text().withDefault(const Constant('{}'))();
  IntColumn get overdueActionsCount =>
      integer().withDefault(const Constant(0))();
  IntColumn get openActionsCount =>
      integer().withDefault(const Constant(0))();
  IntColumn get pendingDecisionsCount =>
      integer().withDefault(const Constant(0))();
  IntColumn get openRisksCount => integer().withDefault(const Constant(0))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  // Rich-snapshot fields — added schema v19. All nullable so old snapshots
  // (and snapshots taken without a configured narrative) round-trip cleanly.
  // Stored as JSON so we don't need a relational schema for snapshot detail.
  TextColumn get narrative => text().nullable()();
  // [{id, name, rag}]
  TextColumn get workstreamHealthJson => text().nullable()();
  // [{id, ref, description, likelihood, impact}]
  TextColumn get topRisksJson => text().nullable()();
  // [{id, name, owner, dueLabel}]
  TextColumn get upcomingMilestonesJson => text().nullable()();
  // [{id, ref, description, dueDate, owner}]
  TextColumn get pendingDecisionsJson => text().nullable()();
  // {stageId, stageName, status}
  TextColumn get playbookStageJson => text().nullable()();

  @override
  Set<Column> get primaryKey => {id};
}

// ---------------------------------------------------------------------------
// Charter
// ---------------------------------------------------------------------------

class ProjectCharters extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get vision => text().nullable()();
  TextColumn get objectives => text().nullable()();
  TextColumn get scopeIn => text().nullable()();
  TextColumn get scopeOut => text().nullable()();
  TextColumn get deliveryApproach => text().nullable()();
  TextColumn get successCriteria => text().nullable()();
  TextColumn get keyConstraints => text().nullable()();
  TextColumn get assumptions => text().nullable()();
  // Cascade origin marker (Phase C.4). Non-null = this row arrived
  // from a linked project; on the programme side it sits alongside
  // the programme's own native charter (which has sourceProjectId
  // NULL). Read-only on this side. Plus a cached source name so the
  // programme-side UI can label the cascaded card without joining
  // back to the Projects table on a different machine.
  TextColumn get sourceProjectId => text().nullable()();
  TextColumn get sourceProjectName => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

// ---------------------------------------------------------------------------
// Programme Overview state (cached RAG + narrative)
// ---------------------------------------------------------------------------

class ProgrammeOverviewStates extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  // green | amber | red — null means use computed value
  TextColumn get cachedRag => text().nullable()();
  TextColumn get cachedNarrative => text().nullable()();
  DateTimeColumn get narrativeGeneratedAt => dateTime().nullable()();
  TextColumn get narrativeManualOverride => text().nullable()();
  // green | amber | red — explicit PM override, null = auto
  TextColumn get ragManualOverride => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

// ---------------------------------------------------------------------------
// Finance — Project Finance v1 (spec/project-finance-v1-spec.md)
// ---------------------------------------------------------------------------

/// Per-project cost categories (People, Vendor, Technology, ...). Seeded
/// with defaults on first open of the Finance view; editable thereafter.
class CostCategories extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get name => text()();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  // Programme-side copy of a linked project's category (full-detail
  // share). Null on native rows. Copies are read-only.
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// A versioned budget for a project. At most one budget is 'approved'
/// at a time — approving a new one marks the previous approved budget
/// 'superseded' in the same transaction. Approved/superseded budgets
/// are read-only; only drafts accept line edits.
class ProjectBudgets extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get name => text()();
  // draft | approved | superseded
  TextColumn get status => text().withDefault(const Constant('draft'))();
  TextColumn get approvedBy => text().nullable()();
  DateTimeColumn get approvedAt => dateTime().nullable()();
  // ISO 4217. Single currency per budget in v1; schema never needs
  // migration for multi-currency later.
  TextColumn get currency => text().withDefault(const Constant('AUD'))();
  TextColumn get fundingSource => text().nullable()();
  TextColumn get notes => text().nullable()();
  // Variance tolerance in basis points (500 = ±5%). Forecast drift past
  // this against the approved budget surfaces as a programme pressure.
  IntColumn get varianceToleranceBp =>
      integer().withDefault(const Constant(500))();
  // Programme-side copy of a linked project's APPROVED budget. Null on
  // native rows. Only the approved budget cascades; drafts stay home.
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// One cell of the budget grid: category × optional workstream × FY.
/// Amounts are integer minor units (cents) — never floats, anywhere in
/// the money path. projectId is denormalised alongside budgetId so sync
/// clear-and-replace and per-project queries stay simple.
class BudgetLines extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get budgetId => text().references(ProjectBudgets, #id)();
  TextColumn get costCategoryId => text().references(CostCategories, #id)();
  // Soft reference to a TimelineWorkPackage (planActivityId convention) —
  // no hard FK, so the line survives WP deletion.
  TextColumn get workstreamId => text().nullable()();
  TextColumn get financialYear => text()(); // e.g. "FY26"
  IntColumn get amountMinor => integer()(); // cents — NEVER floats
  TextColumn get notes => text().nullable()();
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// One month's rolling forecast (Finance v2). The 'working' snapshot is
/// editable; submitting freezes it as that month's record. At most one
/// snapshot per (project, period) — enforced in FinanceDao.
class ForecastSnapshots extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get period => text()(); // 'YYYY-MM'
  // working | submitted
  TextColumn get status => text().withDefault(const Constant('working'))();
  DateTimeColumn get submittedAt => dateTime().nullable()();
  // Programme-side copy of a linked project's SUBMITTED snapshot.
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Forecast grid cells — deliberately the same shape as BudgetLines
/// (category × optional workstream × FY, integer minor units) so
/// budget-vs-forecast comparison is native.
class ForecastLines extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get snapshotId => text().references(ForecastSnapshots, #id)();
  TextColumn get costCategoryId => text().references(CostCategories, #id)();
  TextColumn get workstreamId => text().nullable()();
  TextColumn get financialYear => text()();
  IntColumn get amountMinor => integer()(); // cents — NEVER floats
  TextColumn get notes => text().nullable()();
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Manual actuals (Finance v2 — pulled forward from the original v3
/// plan; CSV import stays gated on PMO discovery). Keyed by calendar
/// period, not FY: actuals land monthly from the finance partner.
class ActualLines extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get period => text()(); // 'YYYY-MM'
  TextColumn get costCategoryId => text().references(CostCategories, #id)();
  TextColumn get workstreamId => text().nullable()();
  IntColumn get amountMinor => integer()(); // cents — NEVER floats
  // manual | csv_import (csv arrives in v3)
  TextColumn get source => text().withDefault(const Constant('manual'))();
  TextColumn get sourceRef => text().nullable()();
  TextColumn get enteredBy => text().nullable()();
  TextColumn get notes => text().nullable()();
  TextColumn get sourceProjectId => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Programme-native: rolls a cascaded cost category up under a name the
/// programme chose. Categories inherit and group by name on their own;
/// a merge exists only where two projects call the same thing by
/// different names ("Licences" vs "Software licences").
class CategoryMerges extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)(); // programme
  // The cascaded category's synthetic id (cascade:cost_category:<src>:<id>).
  TextColumn get sourceCategoryId => text()();
  TextColumn get targetName => text()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

// ---------------------------------------------------------------------------
// Programme finance, phase 2 — the envelope. Programme-native except
// ReceivedAllocations, which is the project-side read-only copy.
// ---------------------------------------------------------------------------

/// Money the programme has been given. Funding, not spend: the sum of
/// approvals is the envelope everything else is allocated from.
class FundingApprovals extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)(); // programme
  TextColumn get name => text()();
  IntColumn get amountMinor => integer()(); // cents — NEVER floats
  TextColumn get currency => text().withDefault(const Constant('AUD'))();
  TextColumn get approvedBy => text().nullable()();
  TextColumn get approvedOn => text().nullable()(); // ISO date
  TextColumn get decisionId => text().nullable()(); // the authorising decision
  TextColumn get notes => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// The contingency LEDGER. Each row moves money between the programme's
/// unallocated funding (the contingency pool) and a linked project.
/// Balances are derived, never stored:
///   allocation(project) = Σ allocate + Σ draw − Σ return
///   contingency balance = Σ funding − Σ allocations
///   kind: 'allocate' (initial envelope) | 'draw' (from contingency) |
///         'return' (project gives money back)
/// A transfer between projects is a return from one and a draw to the
/// other under the same decision. Draws and returns carry the decision
/// that authorised them; the UI insists on it.
class ContingencyMovements extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)(); // programme
  TextColumn get kind => text()();
  IntColumn get amountMinor => integer()(); // always positive; kind gives the sign
  TextColumn get linkedProjectId => text()(); // the project it moves to/from
  TextColumn get decisionId => text().nullable()();
  TextColumn get reason => text().nullable()();
  TextColumn get movedOn => text()(); // ISO date
  TextColumn get enteredBy => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Programme-side finance preferences. One row per programme.
class ProgrammeFinanceSettings extends Table {
  TextColumn get projectId => text().references(Projects, #id)();
  // Contingency balance below this share of total funding raises a
  // pressure and a status line. 2000 = 20%.
  IntColumn get contingencyWarnBp =>
      integer().withDefault(const Constant(2000))();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {projectId};
}

/// PROJECT-side, read-only: what a linked programme has allocated to this
/// project, with the movement history behind it. The first programme →
/// project cascade kind. Keyed by programme so a project inside two
/// programmes sees both.
class ReceivedAllocations extends Table {
  TextColumn get id => text().named('id')(); // cascade:allocation:<programme>:<project>
  TextColumn get projectId => text().references(Projects, #id)(); // the project
  TextColumn get programmeId => text()();
  TextColumn get programmeName => text().nullable()();
  IntColumn get amountMinor => integer()();
  TextColumn get currency => text().withDefault(const Constant('AUD'))();
  // JSON array of {moved_on, kind, amount_minor, decision_ref, reason}.
  TextColumn get historyJson => text().nullable()();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Local facts about THIS database file, never synced. Holds the account
/// that owns the file (`owner_user_id`): a file is bound to one sync
/// account, and sync refuses to run against a file another account owns, so
/// signing in as someone else can never upload this file's data under
/// their name. See core/database/db_profiles.dart.
class LocalMeta extends Table {
  TextColumn get key => text()();
  TextColumn get value => text()();

  @override
  Set<Column> get primaryKey => {key};
}

/// PORTFOLIO-side: one computed pulse per linked programme per ISO week,
/// applied from the `pulse` cascade kind. The payload (JSON, see
/// core/portfolio/programme_pulse.dart) is the portfolio's minimum data
/// standard; the denormalised columns exist so the overview can list and
/// trend without decoding every row. History is kept deliberately — the
/// weekly series is what makes RAG drift and decision latency visible.
class PortfolioPulses extends Table {
  TextColumn get id => text().named('id')(); // pulse:<programme>:<weekMonday>
  TextColumn get portfolioId => text().references(Projects, #id)();
  TextColumn get sourceProgrammeId => text()();
  TextColumn get sourceProgrammeName => text().nullable()();
  // Routing code of the link the pulse arrived over. Cross-machine the
  // link row has no partnerLocalId, so this is what ties pulses to a link
  // when it is revoked.
  TextColumn get linkCode => text().nullable()();
  TextColumn get weekOf => text()(); // ISO Monday
  DateTimeColumn get capturedAt => dateTime()();
  TextColumn get computedRag => text().nullable()();
  TextColumn get reportedRag => text().nullable()();
  IntColumn get completeness => integer().withDefault(const Constant(0))();
  TextColumn get payload => text()();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// Append-only audit trail for every financial mutation. Written by
/// FinanceDao inside the same transaction as the change itself — no
/// write path can skip it. field='created'/'deleted' mark row-level
/// events; otherwise field names the changed column.
class FinancialAuditLog extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get projectId => text().references(Projects, #id)();
  // ProjectBudget | BudgetLine | CostCategory
  TextColumn get entityType => text()();
  TextColumn get entityId => text()();
  TextColumn get field => text()();
  TextColumn get oldValue => text().nullable()();
  TextColumn get newValue => text().nullable()();
  TextColumn get changedBy => text().nullable()();
  DateTimeColumn get changedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

// ---------------------------------------------------------------------------
// Playbook tables
// ---------------------------------------------------------------------------

class Organisations extends Table {
  TextColumn get id => text()();
  TextColumn get name => text()();
  TextColumn get shortName => text().nullable()();
  TextColumn get notes => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class Playbooks extends Table {
  TextColumn get id => text()();
  TextColumn get organisationId => text().references(Organisations, #id)();
  TextColumn get name => text()();
  TextColumn get description => text().nullable()();
  TextColumn get version => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class PlaybookStages extends Table {
  TextColumn get id => text()();
  TextColumn get playbookId => text().references(Playbooks, #id)();
  TextColumn get name => text()();
  TextColumn get description => text().nullable()();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  TextColumn get approverRole => text().nullable()();
  TextColumn get gateCondition => text().nullable()();
  TextColumn get notes => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class StageTemplates extends Table {
  TextColumn get id => text()();
  TextColumn get stageId => text().references(PlaybookStages, #id)();
  TextColumn get name => text()();
  TextColumn get filename => text()();
  TextColumn get filePath => text()();
  // docx | pdf | other
  TextColumn get fileType => text().withDefault(const Constant('other'))();
  // direct | companion
  TextColumn get fillStrategy => text().withDefault(const Constant('companion'))();
  TextColumn get fieldHints => text().nullable()(); // JSON
  DateTimeColumn get uploadedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class ProjectPlaybooks extends Table {
  TextColumn get id => text()();
  TextColumn get projectId => text().references(Projects, #id)();
  TextColumn get playbookId => text().references(Playbooks, #id)();
  TextColumn get currentStageId => text().nullable()();
  DateTimeColumn get attachedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class ProjectStageProgresses extends Table {
  TextColumn get id => text()();
  TextColumn get projectPlaybookId =>
      text().references(ProjectPlaybooks, #id)();
  TextColumn get stageId => text().references(PlaybookStages, #id)();
  // not_started | in_progress | blocked | pending_approval | complete
  TextColumn get status =>
      text().withDefault(const Constant('not_started'))();
  BoolColumn get gateMet => boolean().withDefault(const Constant(false))();
  TextColumn get approvedBy => text().nullable()();
  DateTimeColumn get approvedAt => dateTime().nullable()();
  TextColumn get approvalNotes => text().nullable()();
  TextColumn get evidenceFilename => text().nullable()();
  TextColumn get evidenceFilePath => text().nullable()();
  DateTimeColumn get evidenceUploadedAt => dateTime().nullable()();
  TextColumn get checklist => text().nullable()(); // JSON array
  TextColumn get generatedDocPath => text().nullable()();
  DateTimeColumn get generatedAt => dateTime().nullable()();
  TextColumn get journalEntryId => text().nullable()();
  TextColumn get notes => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

// ---------------------------------------------------------------------------
// Helm — daily time-blocking (Cal Newport-style planner)
// ---------------------------------------------------------------------------

/// One row per calendar date, GLOBAL — a day belongs to the user, not to
/// any one project (the same person can run a programme and projects in
/// it). Because there is no per-user sync channel, day plans ride in
/// EVERY project's sync blob; [updatedAt] must be touched on every block
/// mutation so the import guard can tell whether an incoming copy of a
/// day is newer than the local one (see JsonImporter).
class DayPlans extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get planDate => text().unique()(); // ISO YYYY-MM-DD
  // Cal Newport revisions: when the day breaks, the REMAINDER is redrawn
  // in a new column rather than editing the old one — the old column
  // stays as the honest record. currentRevision is the latest column;
  // revisionStartsJson is a JSON int array where index r-1 holds the
  // minute-of-day at which revision r takes over (revision 0 implicitly
  // governs from the start of the day).
  IntColumn get currentRevision =>
      integer().withDefault(const Constant(0))();
  TextColumn get revisionStartsJson =>
      text().withDefault(const Constant('[]'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class DayPlanBlocks extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get dayPlanId => text().references(DayPlans, #id)();
  IntColumn get revision => integer().withDefault(const Constant(0))();
  // Minutes from midnight. Storage is minute-granular; the Helm grid
  // snaps to 30-minute slots.
  IntColumn get startMinute => integer()();
  IntColumn get endMinute => integer()();
  // 'meeting' | 'focus' | 'admin' | 'break' | 'home'
  // ('home' = life outside work the plan must protect — school pickup,
  // appointments. Excluded from carry-over, ends the workday visually.)
  TextColumn get kind => text().withDefault(const Constant('focus'))();
  TextColumn get label => text()();
  // Optional link back to a project action. The label is denormalised so
  // the block survives its project or action disappearing — the day plan
  // is global and outlives per-project lifecycles.
  TextColumn get projectId => text().nullable()();
  TextColumn get linkedActionId => text().nullable()();
  // Optional link to a weekly objective — how the week's big rocks track
  // themselves: done blocks with this id count toward the objective's
  // target with zero bookkeeping.
  TextColumn get objectiveId => text().nullable()();
  // The register or plan item this came from, as "kind:id" (e.g.
  // "risk:<id>", "activity:<id>"; see core/helm/helm_source.dart), so
  // Helm can open it in place. Null for free-text items (v71).
  TextColumn get sourceRef => text().nullable()();
  BoolColumn get done => boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// The weekly layer above DayPlans — Cal Newport's weekly plan is an
/// ALLOCATION OF INTENT, not a bigger time grid: which big rocks this
/// week, which day gets what. Hours stay the morning ritual's job.
/// GLOBAL like day plans, with the same ride-in-every-blob sync and the
/// same per-week updatedAt import guard (touch updatedAt on EVERY
/// objective/mission mutation).
class WeekPlans extends Table {
  TextColumn get id => text().named('id')();
  // ISO date of the week's MONDAY — the week key.
  TextColumn get weekStartDate => text().unique()();
  // Day missions: JSON object mapping weekday index ("0" = Monday …
  // "6" = Sunday) to a one-line mission for that day.
  TextColumn get dayMissionsJson =>
      text().withDefault(const Constant('{}'))();
  // When the "Chart this week" ritual was completed — the Monday nudge
  // is satisfied by this, not by the plan row existing (v67).
  DateTimeColumn get chartedAt => dateTime().nullable()();
  // The end-of-week review: when it was done and the one-line lesson.
  // Global like the week itself, so it lives here rather than in a
  // project's journal.
  DateTimeColumn get reviewedAt => dateTime().nullable()();
  TextColumn get reviewNote => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class WeekPlanObjectives extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get weekPlanId => text().references(WeekPlans, #id)();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  TextColumn get label => text()();
  // Optional links back to project work; label is denormalised so the
  // objective outlives them (global vs per-project lifecycle).
  TextColumn get projectId => text().nullable()();
  TextColumn get linkedActionId => text().nullable()();
  // Optional link up to a quarterly goal — met objectives count toward
  // the goal's target, completing the block → objective → goal cascade.
  TextColumn get goalId => text().nullable()();
  // Optional target: "worth N focus blocks this week". Progress is
  // computed from done DayPlanBlocks carrying this objective's id.
  IntColumn get targetBlocks => integer().nullable()();
  // Manual completion for objectives without block targets.
  BoolColumn get done => boolean().withDefault(const Constant(false))();
  // Which days the work is allocated to: JSON object mapping weekday
  // index ("0" = Monday … "6" = Sunday) to focus slots (30 min each,
  // the same unit as targetBlocks and done blocks). The morning ritual
  // pre-places these as draft blocks (v67).
  TextColumn get dayAllocationsJson =>
      text().withDefault(const Constant('{}'))();
  // Set when the objective was carried over from last week's plan.
  TextColumn get carriedFromId => text().nullable()();
  // The register or plan item this came from, as "kind:id" (e.g.
  // "risk:<id>", "activity:<id>"; see core/helm/helm_source.dart), so
  // Helm can open it in place. Null for free-text items (v71).
  TextColumn get sourceRef => text().nullable()();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

/// The quarterly layer above WeekPlans — Cal Newport's seasonal plan:
/// a handful of goals with their WHY, and a mission per month. Never a
/// schedule (delivery timelines live in the Plan view; goals LINK to
/// plan items rather than re-declaring dates). GLOBAL, same
/// ride-in-every-blob sync and per-quarter updatedAt guard as the day
/// and week layers. Keyed by start DATE so the user-configurable
/// quarter anchor (calendar vs financial year) never rewrites data.
class QuarterPlans extends Table {
  TextColumn get id => text().named('id')();
  // ISO date of the quarter's first day — the quarter key.
  TextColumn get quarterStartDate => text().unique()();
  // Month missions: JSON object mapping month index within the quarter
  // ("0" | "1" | "2") to a one-line mission for that month.
  TextColumn get monthMissionsJson =>
      text().withDefault(const Constant('{}'))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

class QuarterGoals extends Table {
  TextColumn get id => text().named('id')();
  TextColumn get quarterPlanId => text().references(QuarterPlans, #id)();
  IntColumn get sortOrder => integer().withDefault(const Constant(0))();
  TextColumn get label => text()();
  // The motivation — what makes the mid-quarter review honest.
  TextColumn get why => text().nullable()();
  // Optional links back to project work; label is denormalised so the
  // goal outlives them.
  TextColumn get projectId => text().nullable()();
  TextColumn get linkedActionId => text().nullable()();
  // Optional target: "worth N met weekly objectives this quarter".
  // Progress is computed from met WeekPlanObjectives carrying goalId.
  IntColumn get targetObjectives => integer().nullable()();
  BoolColumn get done => boolean().withDefault(const Constant(false))();
  DateTimeColumn get createdAt => dateTime().withDefault(currentDateAndTime)();
  DateTimeColumn get updatedAt => dateTime().withDefault(currentDateAndTime)();

  @override
  Set<Column> get primaryKey => {id};
}

// ---------------------------------------------------------------------------
// Database
// ---------------------------------------------------------------------------

@DriftDatabase(
  tables: [
    Projects,
    ProgrammeLinks,
    CascadeItems,
    ProgrammeOverviews,
    Workstreams,
    WorkstreamLinks,
    GovernanceCadences,
    Risks,
    Assumptions,
    Issues,
    RaidItemLinks,
    ProgramDependencies,
    Decisions,
    Persons,
    StakeholderProfiles,
    StakeholderRoles,
    TeamRoles,
    Milestones,
    WorkstreamActivities,
    ColleagueProfiles,
    ActionCategories,
    ProjectActions,
    InboxItems,
    ContextEntries,
    GlossaryEntries,
    Documents,
    StatusReports,
    JournalEntries,
    JournalEntryLinks,
    Organisations,
    Playbooks,
    PlaybookStages,
    StageTemplates,
    ProjectPlaybooks,
    ProjectStageProgresses,
    TimelineWorkPackages,
    TimelineActivities,
    TimelineDependencies,
    ProgrammeHeaders,
    ProjectScopes,
    IntegrationDomains,
    PrioritisationSources,
    StatusSnapshots,
    ProjectCharters,
    ProgrammeOverviewStates,
    ActionComments,
    JournalSeriesDefs,
    CanvasCards,
    CanvasSequences,
    CanvasTemplates,
    CostCategories,
    ProjectBudgets,
    BudgetLines,
    ForecastSnapshots,
    ForecastLines,
    ActualLines,
    FinancialAuditLog,
    CategoryMerges,
    FundingApprovals,
    ContingencyMovements,
    ProgrammeFinanceSettings,
    ReceivedAllocations,
    PortfolioPulses,
    DayPlans,
    DayPlanBlocks,
    WeekPlans,
    WeekPlanObjectives,
    QuarterPlans,
    QuarterGoals,
    LocalMeta,
  ],
  daos: [
    ProjectDao,
    ProgrammeDao,
    ProgrammeLinksDao,
    RaidDao,
    DecisionsDao,
    PeopleDao,
    ActionCategoriesDao,
    ActionsDao,
    InboxDao,
    ContextDao,
    GlossaryDao,
    ReportsDao,
    JournalDao,
    WorkstreamsDao,
    PlaybookDao,
    StakeholderRoleDao,
    TeamRoleDao,
    MilestonesDao,
    WorkstreamActivitiesDao,
    ProgrammeGanttDao,
    StatusSnapshotDao,
    PortfolioPulsesDao,
    ProjectCharterDao,
    ProgrammeOverviewStateDao,
    ActionCommentsDao,
    JournalSeriesDao,
    CanvasCardsDao,
    CanvasTemplatesDao,
    FinanceDao,
    DayPlanDao,
    WeekPlanDao,
    QuarterPlanDao,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase() : super(openAppConnection());
  AppDatabase.memory() : super(openMemoryConnection());

  /// Test-only: wrap an arbitrary executor so migration tests can point at
  /// a hand-seeded old-schema database file.
  AppDatabase.forTesting(QueryExecutor executor) : super(executor);

  @override
  int get schemaVersion => 71;

  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) async {
          await m.createAll();
        },
        onUpgrade: (m, from, to) async {
          // Idempotent DDL. `m.createTable`/`m.addColumn` build from the
          // CURRENT schema, so a table created in an early migration step
          // already carries columns that LATER steps then try to add —
          // which throws "duplicate column" and aborts the whole upgrade
          // (and a re-run then hits "table already exists"). Swallowing
          // those specific no-op errors makes upgrades from any old
          // schema — and recovery from a half-applied one — safe.
          Future<void> ensureTable(TableInfo table) async {
            try {
              await m.createTable(table);
            } catch (_) {}
          }
          Future<void> ensureColumn(
              TableInfo table, GeneratedColumn column) async {
            try {
              await m.addColumn(table, column);
            } catch (_) {}
          }

          if (from < 2) {
            await ensureColumn(persons, persons.phone);
            await ensureColumn(persons, persons.teamsHandle);
            await ensureColumn(persons, persons.personType);
            await ensureColumn(colleagueProfiles, colleagueProfiles.team);
            await ensureColumn(
                colleagueProfiles, colleagueProfiles.directReport);
          }
          if (from < 3) {
            await ensureColumn(projects, projects.startDate);
          }
          if (from < 4) {
            await ensureTable(journalEntries);
            await ensureTable(journalEntryLinks);
          }
          if (from < 5) {
            await ensureColumn(workstreams, workstreams.lane);
            await ensureColumn(workstreams, workstreams.startDate);
            await ensureColumn(workstreams, workstreams.endDate);
            await ensureTable(workstreamLinks);
          }
          if (from < 6) {
            await ensureTable(glossaryEntries);
          }
          if (from < 7) {
            await ensureTable(actionCategories);
            await ensureColumn(projectActions, projectActions.categoryId);
            await ensureColumn(projectActions, projectActions.recurrenceGroupId);
            await ensureColumn(projectActions, projectActions.linkedActionId);
          }
          if (from < 8) {
            await ensureColumn(projectActions, projectActions.outcome);
          }
          if (from < 9) {
            await ensureTable(organisations);
            await ensureTable(playbooks);
            await ensureTable(playbookStages);
            await ensureTable(stageTemplates);
            await ensureTable(projectPlaybooks);
            await ensureTable(projectStageProgresses);
          }
          if (from < 10) {
            await ensureTable(stakeholderRoles);
            await ensureTable(teamRoles);
          }
          if (from < 11) {
            await ensureTable(milestones);
            await ensureTable(workstreamActivities);
          }
          if (from < 12) {
            await ensureTable(timelineWorkPackages);
            await ensureTable(timelineActivities);
            await ensureTable(timelineDependencies);
            await ensureTable(programmeHeaders);
            await ensureTable(projectScopes);
            await ensureTable(integrationDomains);
            await ensureTable(prioritisationSources);
          }
          if (from < 13) {
            // Guard: if upgrading from <12, createTable(timelineActivities)
            // already ran with the current schema which includes status.
            try {
              await ensureColumn(timelineActivities, timelineActivities.status);
            } catch (_) {}
          }
          if (from < 14) {
            // Guard: same issue — stakeholderRoles created at v10 with
            // current schema already includes these columns.
            try {
              await ensureColumn(stakeholderRoles, stakeholderRoles.functionalArea);
            } catch (_) {}
            try {
              await ensureColumn(stakeholderRoles, stakeholderRoles.integrationRelevance);
            } catch (_) {}
            try {
              await ensureColumn(stakeholderRoles, stakeholderRoles.priority);
            } catch (_) {}
            try {
              await ensureColumn(stakeholderRoles, stakeholderRoles.engagementStatus);
            } catch (_) {}
            try {
              await ensureColumn(stakeholderRoles, stakeholderRoles.gapFlag);
            } catch (_) {}
            try {
              await ensureColumn(stakeholderRoles, stakeholderRoles.gapDescription);
            } catch (_) {}
          }
          if (from < 15) {
            await ensureTable(statusSnapshots);
          }
          if (from < 16) {
            await ensureTable(projectCharters);
            await ensureTable(programmeOverviewStates);
          }
          if (from < 17) {
            await ensureColumn(timelineActivities, timelineActivities.contributors);
            await ensureColumn(timelineActivities, timelineActivities.contributorIds);
          }
          if (from < 18) {
            await ensureColumn(projectActions, projectActions.planActivityId);
          }
          if (from < 19) {
            // Rich-snapshot fields. All nullable; old snapshots stay valid.
            await ensureColumn(statusSnapshots, statusSnapshots.narrative);
            await ensureColumn(
                statusSnapshots, statusSnapshots.workstreamHealthJson);
            await ensureColumn(statusSnapshots, statusSnapshots.topRisksJson);
            await ensureColumn(
                statusSnapshots, statusSnapshots.upcomingMilestonesJson);
            await ensureColumn(
                statusSnapshots, statusSnapshots.pendingDecisionsJson);
            await ensureColumn(
                statusSnapshots, statusSnapshots.playbookStageJson);
          }
          if (from < 20) {
            await ensureColumn(risks, risks.likelihoodRationale);
            await ensureColumn(risks, risks.impactRationale);
          }
          if (from < 21) {
            await ensureColumn(projectActions, projectActions.parentActionId);
          }
          if (from < 22) {
            await ensureTable(actionComments);
          }
          if (from < 23) {
            await ensureColumn(journalEntries, journalEntries.isFavourite);
          }
          if (from < 24) {
            // Series feature was rolled back briefly. Drop the seriesId
            // column and journal_series_defs table that were introduced in
            // v23. Guarded because a fresh DB at v24 never created either.
            try {
              await customStatement(
                  'ALTER TABLE journal_entries DROP COLUMN series_id');
            } catch (_) {}
            try {
              await customStatement(
                  'DROP TABLE IF EXISTS journal_series_defs');
            } catch (_) {}
          }
          if (from < 25) {
            // Series feature re-instated. Re-add the column + table that
            // v24 dropped. Guarded so a DB that never ran v23/v24 (fresh
            // install at v25) still works via createAll().
            try {
              await ensureColumn(journalEntries, journalEntries.seriesId);
            } catch (_) {}
            try {
              await ensureTable(journalSeriesDefs);
            } catch (_) {}
          }
          if (from < 26) {
            // Split 'stakeholder' out of personType. Existing stakeholder
            // rows become colleague + isStakeholder=true so their data and
            // any StakeholderProfile rows remain valid.
            await ensureColumn(persons, persons.isStakeholder);
            await customStatement(
              "UPDATE persons SET person_type = 'colleague', "
              "is_stakeholder = 1 WHERE person_type = 'stakeholder'",
            );
          }
          if (from < 27) {
            // Canvas tables — replaces the old Schedule view. No data to
            // migrate.
            await ensureTable(canvasCards);
            await ensureTable(canvasSequences);
          }
          if (from < 28) {
            // Native date range on Canvas cards — lets a card sit on the
            // calendar without needing a linked dated item.
            await ensureColumn(canvasCards, canvasCards.startDate);
            await ensureColumn(canvasCards, canvasCards.endDate);
          }
          if (from < 29) {
            // Effort estimate (days) — used when dragging an undated
            // card onto the calendar to pre-populate a sensible range.
            await ensureColumn(canvasCards, canvasCards.effortDays);
          }
          if (from < 30) {
            // Tags column — parsed from `#tag` patterns in card bodies
            // and stored as a JSON array string. Phase 1 of Canvas v2.
            await ensureColumn(canvasCards, canvasCards.tags);
          }
          if (from < 31) {
            // CanvasTemplates — SWOT, pre-mortem, etc. Phase 2 of v2.
            await ensureTable(canvasTemplates);
          }
          if (from < 32) {
            // External dependencies — nullable label on dep rows so the
            // upstream "activity" can live outside the plan (vendor
            // deliveries, regulatory approvals, other teams' milestones).
            await ensureColumn(
                timelineDependencies, timelineDependencies.externalLabel);
          }
          if (from < 33) {
            // Programme-vs-project distinction. Existing rows all
            // become kind='project' by the column's default; Phase B
            // populates parentProgrammeId via the linking flow.
            await ensureColumn(projects, projects.kind);
            await ensureColumn(projects, projects.parentProgrammeId);
          }
          if (from < 34) {
            // Programme ↔ project links. Each side of a link stores
            // its own row keyed by a shared code.
            await ensureTable(programmeLinks);
          }
          if (from < 35) {
            // Cascade origin marker on work packages — populated when
            // a WP arrives via a programme link (read-only on the
            // programme side); null for native rows.
            await ensureColumn(
                timelineWorkPackages, timelineWorkPackages.sourceProjectId);
          }
          if (from < 36) {
            // RAID cascade markers (Phase C.2). escalatedAt = PM has
            // flagged this row for programme visibility; sourceProjectId
            // = row arrived via cascade and is read-only on this side.
            await ensureColumn(risks, risks.escalatedAt);
            await ensureColumn(risks, risks.sourceProjectId);
            await ensureColumn(assumptions, assumptions.escalatedAt);
            await ensureColumn(assumptions, assumptions.sourceProjectId);
            await ensureColumn(issues, issues.escalatedAt);
            await ensureColumn(issues, issues.sourceProjectId);
            await ensureColumn(
                programDependencies, programDependencies.escalatedAt);
            await ensureColumn(programDependencies,
                programDependencies.sourceProjectId);
          }
          if (from < 37) {
            // Status-report cascade marker (Phase C.3). Auto-cascade
            // on save; column flags cascaded rows on the programme
            // side as read-only.
            await ensureColumn(
                statusReports, statusReports.sourceProjectId);
          }
          if (from < 38) {
            // Charter cascade markers (Phase C.4). The cached source
            // name lets the programme-side card render attribution
            // without a cross-machine join.
            await ensureColumn(
                projectCharters, projectCharters.sourceProjectId);
            await ensureColumn(
                projectCharters, projectCharters.sourceProjectName);
          }
          if (from < 39) {
            // Person cascade markers (Phase C.5). Same pattern as
            // charter — cached source name avoids cross-machine joins.
            await ensureColumn(persons, persons.sourceProjectId);
            await ensureColumn(persons, persons.sourceProjectName);
          }
          if (from < 40) {
            // Actions + Decisions cascade markers (Phase C.6).
            await ensureColumn(projectActions, projectActions.escalatedAt);
            await ensureColumn(
                projectActions, projectActions.sourceProjectId);
            await ensureColumn(decisions, decisions.escalatedAt);
            await ensureColumn(decisions, decisions.sourceProjectId);
          }
          if (from < 41) {
            // Same-machine cascade channel. Lets a project and a
            // programme in one install exchange cascaded items without
            // a sync server in the loop (LocalCascadeGateway).
            await ensureTable(cascadeItems);
          }
          if (from < 42) {
            // Cascaded WP span — lets the programme draw a swimlane bar
            // for a cascaded WP whose activities stayed private.
            await ensureColumn(
                timelineWorkPackages, timelineWorkPackages.cascadeStartDate);
            await ensureColumn(
                timelineWorkPackages, timelineWorkPackages.cascadeEndDate);
          }
          if (from < 43) {
            // Raw month-index span — fallback bar placement when no
            // calendar anchor exists to derive absolute dates.
            await ensureColumn(timelineWorkPackages,
                timelineWorkPackages.cascadeStartMonth);
            await ensureColumn(
                timelineWorkPackages, timelineWorkPackages.cascadeEndMonth);
          }
          if (from < 44) {
            // Cascade markers on people profiles so a programme can show
            // stakeholder influence/interest/stance + colleague team
            // across all linked projects.
            await ensureColumn(stakeholderProfiles,
                stakeholderProfiles.sourceProjectId);
            await ensureColumn(
                colleagueProfiles, colleagueProfiles.sourceProjectId);
          }
          if (from < 45) {
            // Cascade markers on the coverage/role matrices so a
            // programme can render each project's full People overview.
            await ensureColumn(
                stakeholderRoles, stakeholderRoles.sourceProjectId);
            await ensureColumn(teamRoles, teamRoles.sourceProjectId);
          }
          if (from < 46) {
            // Per-link secret for E2E-encrypting cascade payloads.
            await ensureColumn(programmeLinks, programmeLinks.linkSecret);
          }
          if (from < 47) {
            // Project Finance v1 — budget establishment. Categories,
            // versioned budgets, integer-minor-unit lines, audit trail.
            await ensureTable(costCategories);
            await ensureTable(projectBudgets);
            await ensureTable(budgetLines);
            await ensureTable(financialAuditLog);
          }
          if (from < 48) {
            // Finance v2 — rolling forecast + manual actuals, and the
            // variance tolerance that drives the programme pressure.
            await ensureTable(forecastSnapshots);
            await ensureTable(forecastLines);
            await ensureTable(actualLines);
            await ensureColumn(
                projectBudgets, projectBudgets.varianceToleranceBp);
          }
          if (from < 49) {
            // Designated group parents. Backfill: any action that already
            // has children was implicitly a parent — keep it one. Same
            // swallow-errors stance as the DDL above: a half-created old
            // schema may not have the table yet.
            await ensureColumn(projectActions, projectActions.isParent);
            try {
              await customStatement(
                  'UPDATE project_actions SET is_parent = 1 WHERE id IN '
                  '(SELECT DISTINCT parent_action_id FROM project_actions '
                  'WHERE parent_action_id IS NOT NULL)');
            } catch (_) {}
          }
          if (from < 50) {
            // Incremental journal parsing. Backfill: treat already-parsed
            // entries' current body as fully parsed so they don't
            // re-suggest their old text on the next edit.
            await ensureColumn(journalEntries, journalEntries.lastParsedBody);
            try {
              await customStatement(
                  'UPDATE journal_entries SET last_parsed_body = body '
                  'WHERE parsed = 1');
            } catch (_) {}
          }
          if (from < 51) {
            // Richer issues: title, impact statement, escalation-required
            // flag; plus cross-references between RAID items/decisions.
            await ensureColumn(issues, issues.title);
            await ensureColumn(issues, issues.impactStatement);
            await ensureColumn(issues, issues.escalationRequired);
            await ensureTable(raidItemLinks);
          }
          if (from < 52) {
            // WBS task layer: activities can nest one level under a
            // parent activity.
            await ensureColumn(
                timelineActivities, timelineActivities.parentActivityId);
          }
          if (from < 53) {
            // Helm — global daily time-blocking planner.
            await ensureTable(dayPlans);
            await ensureTable(dayPlanBlocks);
          }
          if (from < 54) {
            // Helm weekly layer: objectives + day missions, and the
            // block→objective link that makes progress self-tracking.
            await ensureTable(weekPlans);
            await ensureTable(weekPlanObjectives);
            await ensureColumn(dayPlanBlocks, dayPlanBlocks.objectiveId);
          }
          if (from < 55) {
            // Helm quarterly layer: goals + month missions, and the
            // objective→goal link completing the progress cascade.
            await ensureTable(quarterPlans);
            await ensureTable(quarterGoals);
            await ensureColumn(
                weekPlanObjectives, weekPlanObjectives.goalId);
          }
          if (from < 56) {
            // Plan scenario dates (A-Anchor / B-Likely / C-Safe) with a
            // RAID link naming why the date varies.
            await ensureColumn(
                timelineActivities, timelineActivities.likelyMonth);
            await ensureColumn(
                timelineActivities, timelineActivities.safeMonth);
            await ensureColumn(timelineActivities,
                timelineActivities.varianceRaidType);
            await ensureColumn(
                timelineActivities, timelineActivities.varianceRaidId);
          }
          if (from < 57) {
            // Variance links become a list (up to 5). Backfill existing
            // single links into the JSON so nothing is lost; the legacy
            // columns stay populated with the first link.
            await ensureColumn(timelineActivities,
                timelineActivities.varianceRaidLinksJson);
            try {
              await customStatement(
                  "UPDATE timeline_activities SET variance_raid_links_json = "
                  "'[{\"type\":\"' || variance_raid_type || '\",\"id\":\"' || variance_raid_id || '\"}]' "
                  "WHERE variance_raid_id IS NOT NULL "
                  "AND variance_raid_type IS NOT NULL "
                  "AND variance_raid_links_json IS NULL");
            } catch (_) {}
          }
          if (from < 58) {
            // Repair external timeline deps whose labels were stripped
            // by the pre-Sep-2026 sync exporter (external_label was
            // never exported, so every pull nulled it). The placeholder
            // keeps the row valid; the PM can rename it in the form.
            try {
              await customStatement(
                  "UPDATE timeline_dependencies "
                  "SET external_label = '(external — label lost in sync)' "
                  "WHERE dependency_type = 'external' "
                  "AND external_label IS NULL");
            } catch (_) {}
          }
          if (from < 59) {
            // Richer dependency register: why it's a dependency, its
            // impact, the counterparty, and the plan activity it gates.
            await ensureColumn(
                programDependencies, programDependencies.counterparty);
            await ensureColumn(
                programDependencies, programDependencies.rationale);
            await ensureColumn(
                programDependencies, programDependencies.impactStatement);
            await ensureColumn(
                programDependencies, programDependencies.planActivityId);
          }
          if (from < 60) {
            // Richer decision register: options weighed, impact of
            // leaving it open, the plan activity waiting on it, and
            // the date it was actually decided.
            await ensureColumn(decisions, decisions.optionsConsidered);
            await ensureColumn(decisions, decisions.impactStatement);
            await ensureColumn(decisions, decisions.planActivityId);
            await ensureColumn(decisions, decisions.decidedAt);
          }
          if (from < 61) {
            // Closure audit: when a RAID item reached its terminal state
            // (drives the 14-day age-out) and why a risk was closed.
            await ensureColumn(risks, risks.closedAt);
            await ensureColumn(risks, risks.closureNote);
            await ensureColumn(assumptions, assumptions.closedAt);
            await ensureColumn(issues, issues.closedAt);
            await ensureColumn(
                programDependencies, programDependencies.closedAt);
          }
          if (from < 62) {
            // Planview-shaped risk register: title, target rating,
            // strategy, assignee, SteerCo flag, enterprise link, due and
            // review dates, status note — and the 5-level rating scale.
            await ensureColumn(risks, risks.title);
            await ensureColumn(risks, risks.likelihoodTarget);
            await ensureColumn(risks, risks.impactTarget);
            await ensureColumn(risks, risks.strategy);
            await ensureColumn(risks, risks.assignee);
            await ensureColumn(risks, risks.steerco);
            await ensureColumn(risks, risks.enterpriseRiskLink);
            await ensureColumn(risks, risks.dueDate);
            await ensureColumn(risks, risks.lastReviewedAt);
            await ensureColumn(risks, risks.nextReviewAt);
            await ensureColumn(risks, risks.statusNote);
            // Map the old 3-level words onto the 5-level scale. Only
            // legacy values are touched, so re-running is harmless.
            try {
              await customStatement(
                  "UPDATE risks SET likelihood = CASE likelihood "
                  "WHEN 'low' THEN 'unlikely' WHEN 'medium' THEN 'possible' "
                  "WHEN 'high' THEN 'likely' ELSE likelihood END, "
                  "impact = CASE impact "
                  "WHEN 'low' THEN 'minor' WHEN 'medium' THEN 'moderate' "
                  "WHEN 'high' THEN 'major' ELSE impact END");
            } catch (_) {}
          }
          if (from < 63) {
            // Hard-deadline banner gets a real date beside its statement.
            await ensureColumn(
                programmeHeaders, programmeHeaders.hardDeadlineDate);
          }
          if (from < 64) {
            // Full-detail cascade: a per-link share level, and cascade
            // markers on activities + plan arrows so a programme can hold
            // read-only copies of each linked project's WBS.
            await ensureColumn(programmeLinks, programmeLinks.shareLevel);
            await ensureColumn(
                timelineActivities, timelineActivities.sourceProjectId);
            await ensureColumn(
                timelineDependencies, timelineDependencies.sourceProjectId);
            // Same-machine links are one person wearing both hats — no
            // privacy boundary to respect — so they start at full detail.
            // Cross-machine links keep the escalated-only contract until
            // the project PM opts in.
            try {
              await customStatement(
                  "UPDATE programme_links SET share_level = 'full' "
                  "WHERE partner_local_id IS NOT NULL");
            } catch (_) {}
          }
          if (from < 65) {
            // Programme finance roll-up: cascade markers on the six
            // finance tables + the programme's category merges.
            await ensureColumn(costCategories, costCategories.sourceProjectId);
            await ensureColumn(projectBudgets, projectBudgets.sourceProjectId);
            await ensureColumn(budgetLines, budgetLines.sourceProjectId);
            await ensureColumn(
                forecastSnapshots, forecastSnapshots.sourceProjectId);
            await ensureColumn(forecastLines, forecastLines.sourceProjectId);
            await ensureColumn(actualLines, actualLines.sourceProjectId);
            await ensureTable(categoryMerges);
          }
          if (from < 66) {
            // Programme finance phase 2: funding envelope, contingency
            // ledger, settings, and the project-side received allocation.
            await ensureTable(fundingApprovals);
            await ensureTable(contingencyMovements);
            await ensureTable(programmeFinanceSettings);
            await ensureTable(receivedAllocations);
          }
          if (from < 67) {
            // Helm weekly ritual: rocks allocated to days, carry-over
            // lineage, and the charted/reviewed stamps on the week.
            await ensureColumn(
                weekPlanObjectives, weekPlanObjectives.dayAllocationsJson);
            await ensureColumn(
                weekPlanObjectives, weekPlanObjectives.carriedFromId);
            await ensureColumn(weekPlans, weekPlans.chartedAt);
            await ensureColumn(weekPlans, weekPlans.reviewedAt);
            await ensureColumn(weekPlans, weekPlans.reviewNote);
          }
          if (from < 68) {
            // Portfolio tier: weekly programme pulses cascaded up to a
            // portfolio-kind project.
            await ensureTable(portfolioPulses);
          }
          if (from < 69) {
            // Stable Microsoft Project UIDs + last-export snapshot.
            await ensureColumn(programmeHeaders, programmeHeaders.msProjectState);
          }
          if (from < 70) {
            // Which sync account owns this database file. Used by the
            // account-isolation work (web-parity); harmless until then.
            await ensureTable(localMeta);
          }
          if (from < 71) {
            // Helm blocks and rocks remember the item they came from.
            await ensureColumn(dayPlanBlocks, dayPlanBlocks.sourceRef);
            await ensureColumn(weekPlanObjectives, weekPlanObjectives.sourceRef);
          }
        },
      );

  // ── Local meta: facts about this database file ─────────────────────────

  static const kOwnerUserIdKey = 'owner_user_id';

  Future<String?> getLocalMeta(String key) async {
    final row = await (select(localMeta)..where((t) => t.key.equals(key)))
        .getSingleOrNull();
    return row?.value;
  }

  Future<void> setLocalMeta(String key, String value) => into(localMeta)
      .insertOnConflictUpdate(LocalMetaCompanion.insert(key: key, value: value));

  /// The sync account this file belongs to, or null if none has claimed it.
  Future<String?> ownerUserId() => getLocalMeta(kOwnerUserIdKey);

  Future<void> setOwnerUserId(String userId) =>
      setLocalMeta(kOwnerUserIdKey, userId);

  /// Emits once whenever any table in the database is written to.
  Stream<void> watchAnyChange() {
    return tableUpdates().map((_) => null);
  }

  /// Deletes a project and all its associated data across every table.
  Future<void> deleteProjectCascade(String projectId) async {
    await transaction(() async {
      // Canvas — sequences reference cards, so delete sequences first.
      await (delete(canvasSequences)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(canvasCards)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(canvasTemplates)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(statusReports)..where((t) => t.projectId.equals(projectId))).go();
      // Delete journal entry links first (FK reference to journalEntries)
      final journalIds = await (select(journalEntries)
            ..where((t) => t.projectId.equals(projectId)))
          .map((e) => e.id)
          .get();
      if (journalIds.isNotEmpty) {
        await (delete(journalEntryLinks)
              ..where((t) => t.entryId.isIn(journalIds)))
            .go();
      }
      await (delete(journalEntries)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(journalSeriesDefs)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(contextEntries)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(glossaryEntries)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(inboxItems)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(actionCategories)..where((t) => t.projectId.equals(projectId))).go();
      // Action comments reference actions; delete them first.
      await actionCommentsDao.deleteAllForProject(projectId);
      await (delete(projectActions)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(documents)..where((t) => t.projectId.equals(projectId))).go();
      // Profiles reference persons — delete profiles first
      final personIds = await (select(persons)
            ..where((t) => t.projectId.equals(projectId)))
          .map((p) => p.id)
          .get();
      if (personIds.isNotEmpty) {
        await (delete(stakeholderProfiles)
              ..where((t) => t.personId.isIn(personIds)))
            .go();
        await (delete(colleagueProfiles)
              ..where((t) => t.personId.isIn(personIds)))
            .go();
      }
      await (delete(persons)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(stakeholderRoles)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(teamRoles)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(decisions)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(programDependencies)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(issues)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(assumptions)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(risks)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(governanceCadences)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(milestones)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(workstreamActivities)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(workstreams)..where((t) => t.projectId.equals(projectId))).go();
      // Timeline v2
      await (delete(timelineDependencies)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(timelineActivities)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(timelineWorkPackages)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(programmeHeaders)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(projectScopes)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(integrationDomains)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(prioritisationSources)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(statusSnapshots)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(projectCharters)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(programmeOverviewStates)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(programmeOverviews)..where((t) => t.projectId.equals(projectId))).go();
      // Playbook progress — delete stage progress before project_playbooks
      final ppIds = await (select(projectPlaybooks)
            ..where((t) => t.projectId.equals(projectId)))
          .map((p) => p.id)
          .get();
      if (ppIds.isNotEmpty) {
        await (delete(projectStageProgresses)
              ..where((t) => t.projectPlaybookId.isIn(ppIds)))
            .go();
      }
      await (delete(projectPlaybooks)..where((t) => t.projectId.equals(projectId))).go();
      // Finance — lines reference budgets/snapshots + categories;
      // audit log last.
      await (delete(budgetLines)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(projectBudgets)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(forecastLines)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(forecastSnapshots)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(actualLines)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(costCategories)..where((t) => t.projectId.equals(projectId))).go();
      await (delete(financialAuditLog)..where((t) => t.projectId.equals(projectId))).go();
      // Helm blocks/objectives are global — keep them (the denormalised
      // label still reads fine) but drop dangling refs to the dead project.
      await (update(dayPlanBlocks)
            ..where((t) => t.projectId.equals(projectId)))
          .write(const DayPlanBlocksCompanion(
        projectId: Value(null),
        linkedActionId: Value(null),
        sourceRef: Value(null),
      ));
      await (update(weekPlanObjectives)
            ..where((t) => t.projectId.equals(projectId)))
          .write(const WeekPlanObjectivesCompanion(
        projectId: Value(null),
        linkedActionId: Value(null),
        sourceRef: Value(null),
      ));
      await (update(quarterGoals)
            ..where((t) => t.projectId.equals(projectId)))
          .write(const QuarterGoalsCompanion(
        projectId: Value(null),
        linkedActionId: Value(null),
      ));
      await (delete(portfolioPulses)
            ..where((t) => t.portfolioId.equals(projectId)))
          .go();
      await (delete(projects)..where((t) => t.id.equals(projectId))).go();
    });
  }

  /// Copies people-related data from [sourceProjectId] into [targetProjectId].
  /// Copies Persons (all types — stakeholder, colleague, exec, vendor),
  /// StakeholderProfiles, StakeholderRoles, TeamRoles and ColleagueProfiles.
  /// New IDs are generated and FK references are rewritten. Source project
  /// is not modified.
  Future<void> copyPeopleToProject({
    required String sourceProjectId,
    required String targetProjectId,
  }) async {
    const uuid = Uuid();
    await transaction(() async {
      // Persons → build oldId → newId map for FK rewrites.
      final sourcePersons = await (select(persons)
            ..where((t) => t.projectId.equals(sourceProjectId)))
          .get();
      final personIdMap = <String, String>{};
      for (final p in sourcePersons) {
        final newId = uuid.v4();
        personIdMap[p.id] = newId;
        await into(persons).insert(PersonsCompanion.insert(
          id: newId,
          projectId: targetProjectId,
          name: p.name,
          email: Value(p.email),
          role: Value(p.role),
          organisation: Value(p.organisation),
          phone: Value(p.phone),
          teamsHandle: Value(p.teamsHandle),
          personType: Value(p.personType),
          isStakeholder: Value(p.isStakeholder),
        ));
      }

      final sps = await (select(stakeholderProfiles)
            ..where((t) => t.projectId.equals(sourceProjectId)))
          .get();
      for (final sp in sps) {
        final newPersonId = personIdMap[sp.personId];
        if (newPersonId == null) continue;
        await into(stakeholderProfiles)
            .insert(StakeholderProfilesCompanion.insert(
          id: uuid.v4(),
          projectId: targetProjectId,
          personId: newPersonId,
          influence: Value(sp.influence),
          interest: Value(sp.interest),
          stance: Value(sp.stance),
          engagementStrategy: Value(sp.engagementStrategy),
          notes: Value(sp.notes),
        ));
      }

      final srs = await (select(stakeholderRoles)
            ..where((t) => t.projectId.equals(sourceProjectId)))
          .get();
      for (final sr in srs) {
        await into(stakeholderRoles).insert(StakeholderRolesCompanion.insert(
          id: uuid.v4(),
          projectId: targetProjectId,
          roleName: sr.roleName,
          roleType: sr.roleType,
          personId: Value(
              sr.personId == null ? null : personIdMap[sr.personId]),
          isScaffold: Value(sr.isScaffold),
          isApplicable: Value(sr.isApplicable),
          sortOrder: Value(sr.sortOrder),
          notes: Value(sr.notes),
          functionalArea: Value(sr.functionalArea),
          integrationRelevance: Value(sr.integrationRelevance),
          priority: Value(sr.priority),
          engagementStatus: Value(sr.engagementStatus),
          gapFlag: Value(sr.gapFlag),
          gapDescription: Value(sr.gapDescription),
        ));
      }

      final trs = await (select(teamRoles)
            ..where((t) => t.projectId.equals(sourceProjectId)))
          .get();
      for (final tr in trs) {
        await into(teamRoles).insert(TeamRolesCompanion.insert(
          id: uuid.v4(),
          projectId: targetProjectId,
          roleName: tr.roleName,
          teamGroup: tr.teamGroup,
          personId: Value(
              tr.personId == null ? null : personIdMap[tr.personId]),
          isScaffold: Value(tr.isScaffold),
          isApplicable: Value(tr.isApplicable),
          sortOrder: Value(tr.sortOrder),
          notes: Value(tr.notes),
        ));
      }

      final cps = await (select(colleagueProfiles)
            ..where((t) => t.projectId.equals(sourceProjectId)))
          .get();
      for (final cp in cps) {
        final newPersonId = personIdMap[cp.personId];
        if (newPersonId == null) continue;
        await into(colleagueProfiles)
            .insert(ColleagueProfilesCompanion.insert(
          id: uuid.v4(),
          projectId: targetProjectId,
          personId: newPersonId,
          workingStyle: Value(cp.workingStyle),
          preferences: Value(cp.preferences),
          notes: Value(cp.notes),
          team: Value(cp.team),
          directReport: Value(cp.directReport),
        ));
      }
    });
  }
}

// Connection is provided by the platform-conditional connection.dart module.
