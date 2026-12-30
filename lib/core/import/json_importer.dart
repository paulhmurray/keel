import 'dart:convert';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show kIsWeb;
import '../charter/charter_migration.dart';
import '../database/database.dart';
import '../raid/risk_rating.dart';
import '_json_importer_io.dart' if (dart.library.html) '_json_importer_web.dart';

class ImportResult {
  final String projectName;
  final int risks,
      assumptions,
      issues,
      dependencies,
      decisions,
      persons,
      actions,
      journalEntries,
      contextEntries;

  const ImportResult({
    required this.projectName,
    required this.risks,
    required this.assumptions,
    required this.issues,
    required this.dependencies,
    required this.decisions,
    required this.persons,
    required this.actions,
    required this.journalEntries,
    required this.contextEntries,
  });
}

class JsonImporter {
  /// Parses a nullable ISO-8601 timestamp from JSON. Returns null for a
  /// missing/blank/non-string value so cascade fields like `escalated_at`
  /// round-trip cleanly (null = not escalated).
  static DateTime? _parseDt(dynamic v) =>
      v is String && v.isNotEmpty ? DateTime.tryParse(v) : null;

  /// Reads a JSON file and imports it. Returns a summary of what was imported.
  /// Not supported on web — use [importFromString] instead.
  static Future<ImportResult> importFromFile(
      String filePath, AppDatabase db) async {
    if (kIsWeb) throw UnsupportedError('importFromFile not supported on web. Use importFromString.');
    final content = await readFileAsString(filePath);
    final data = json.decode(content) as Map<String, dynamic>;
    return _import(data, db);
  }

  static Future<ImportResult> importFromString(
      String jsonStr, AppDatabase db) async {
    final data = json.decode(jsonStr) as Map<String, dynamic>;
    return _import(data, db);
  }

  static Future<ImportResult> _import(
      Map<String, dynamic> data, AppDatabase db) async {
    // Project
    final projectData = data['project'] as Map<String, dynamic>;
    final projectId = projectData['id'] as String;

    // Clear all synced tables for this project before importing.
    // This ensures deletions made on the source device are reflected here —
    // upsert-only would leave deleted records in place.
    // The Microsoft Project UID map lives on the plan header, which the
    // clear below deletes. A blob from a machine that has never exported,
    // or from a build that predates the field, must not wipe it, or the
    // next export renumbers every task — so remember it across the clear.
    final keptMsProjectState =
        (await db.programmeGanttDao.getHeader(projectId))?.msProjectState;

    await _clearSyncedTables(db, projectId);

    // Preserve programme/project classification across machines. Kind is
    // immutable after creation (no UI can change it), so an existing
    // programme row must NEVER be demoted to 'project' by an import —
    // older exports (pre-1.2.0) omit the key entirely, and a blob pushed
    // by an old build carries 'project' for what is locally a programme.
    // Demotion here cascades: the PROJ badge, the programme navigation,
    // and every kind-gated view all key off this one column.
    final existingProject = await db.projectDao.getProjectById(projectId);
    final incomingKind = projectData['kind'] as String?;
    final resolvedKind =
        (incomingKind == 'programme' || existingProject?.kind == 'programme')
            ? 'programme'
            : (incomingKind ?? 'project');
    await db.projectDao.upsertProject(ProjectsCompanion(
      id: Value(projectId),
      name: Value(projectData['name'] as String),
      description: Value(projectData['description'] as String?),
      startDate: Value(projectData['start_date'] as String?),
      status: Value(projectData['status'] as String? ?? 'active'),
      kind: Value(resolvedKind),
      // Pre-kind blobs also omit this key — keep the local linkage rather
      // than nulling it out.
      parentProgrammeId: projectData.containsKey('parent_programme_id')
          ? Value(projectData['parent_programme_id'] as String?)
          : Value(existingProject?.parentProgrammeId),
    ));

    // Programme overview
    final progData = data['programme'] as Map<String, dynamic>?;
    if (progData != null) {
      final ov = progData['overview'] as Map<String, dynamic>?;
      if (ov != null) {
        await db.programmeDao.upsertOverview(ProgrammeOverviewsCompanion(
          id: Value(ov['id'] as String),
          projectId: Value(projectId),
          vision: Value(ov['vision'] as String?),
          objectives: Value(ov['objectives'] as String?),
          scope: Value(ov['scope'] as String?),
          outOfScope: Value(ov['out_of_scope'] as String?),
          keyMilestones: Value(ov['key_milestones'] as String?),
          budget: Value(ov['budget'] as String?),
          sponsor: Value(ov['sponsor'] as String?),
          programmeManager: Value(ov['programme_manager'] as String?),
        ));
      }
      for (final w in (progData['workstreams'] as List? ?? [])) {
        final wm = w as Map<String, dynamic>;
        await db.programmeDao.upsertWorkstream(WorkstreamsCompanion(
          id: Value(wm['id'] as String),
          projectId: Value(projectId),
          name: Value(wm['name'] as String),
          lane: Value(wm['lane'] as String? ?? 'General'),
          lead: Value(wm['lead'] as String?),
          status: Value(wm['status'] as String? ?? 'not_started'),
          startDate: Value(wm['start_date'] as String?),
          endDate: Value(wm['end_date'] as String?),
          notes: Value(wm['notes'] as String?),
          sortOrder: Value(wm['sort_order'] as int? ?? 0),
        ));
      }
      for (final l in (progData['workstream_links'] as List? ?? [])) {
        final lm = l as Map<String, dynamic>;
        await db.workstreamsDao.upsertLink(WorkstreamLinksCompanion(
          id: Value(lm['id'] as String),
          projectId: Value(projectId),
          fromId: Value(lm['from_id'] as String),
          toId: Value(lm['to_id'] as String),
        ));
      }
      for (final a in (progData['workstream_activities'] as List? ?? [])) {
        final am = a as Map<String, dynamic>;
        await db.workstreamActivitiesDao.upsert(WorkstreamActivitiesCompanion(
          id: Value(am['id'] as String),
          projectId: Value(projectId),
          workstreamId: Value(am['workstream_id'] as String),
          name: Value(am['name'] as String),
          startDate: Value(am['start_date'] as String),
          endDate: Value(am['end_date'] as String),
          ownerId: Value(am['owner_id'] as String?),
          status: Value(am['status'] as String? ?? 'not_started'),
          notes: Value(am['notes'] as String?),
          sortOrder: Value(am['sort_order'] as int? ?? 0),
        ));
      }
      for (final g in (progData['governance'] as List? ?? [])) {
        final gm = g as Map<String, dynamic>;
        await db.programmeDao.upsertGovernance(GovernanceCadencesCompanion(
          id: Value(gm['id'] as String),
          projectId: Value(projectId),
          meetingName: Value(gm['meeting_name'] as String),
          frequency: Value(gm['frequency'] as String?),
          chair: Value(gm['chair'] as String?),
          myRole: Value(gm['my_role'] as String?),
          notes: Value(gm['notes'] as String?),
        ));
      }
    }

    // RAID
    final raidData = data['raid'] as Map<String, dynamic>?;
    int riskCount = 0, assumCount = 0, issueCount = 0, depCount = 0;
    if (raidData != null) {
      for (final r in (raidData['risks'] as List? ?? [])) {
        final rm = r as Map<String, dynamic>;
        await db.raidDao.upsertRisk(RisksCompanion(
          id: Value(rm['id'] as String),
          projectId: Value(projectId),
          ref: Value(rm['ref'] as String?),
          description: Value(rm['description'] as String),
          likelihood: Value(normaliseLikelihood(rm['likelihood'] as String?)),
          impact: Value(normaliseConsequence(rm['impact'] as String?)),
          likelihoodRationale: Value(rm['likelihood_rationale'] as String?),
          impactRationale: Value(rm['impact_rationale'] as String?),
          mitigation: Value(rm['mitigation'] as String?),
          owner: Value(rm['owner'] as String?),
          status: Value(rm['status'] as String? ?? 'open'),
          source: Value(rm['source'] as String? ?? 'manual'),
          sourceNote: Value(rm['source_note'] as String?),
          closedAt: Value(rm['closed_at'] as String?),
          closureNote: Value(rm['closure_note'] as String?),
          title: Value(rm['title'] as String?),
          likelihoodTarget: Value(rm['likelihood_target'] == null
              ? null
              : normaliseLikelihood(rm['likelihood_target'] as String?)),
          impactTarget: Value(rm['impact_target'] == null
              ? null
              : normaliseConsequence(rm['impact_target'] as String?)),
          strategy: Value(rm['strategy'] as String? ?? 'treat'),
          assignee: Value(rm['assignee'] as String?),
          steerco: Value(rm['steerco'] as bool? ?? false),
          enterpriseRiskLink: Value(rm['enterprise_risk_link'] as String?),
          dueDate: Value(rm['due_date'] as String?),
          lastReviewedAt: Value(rm['last_reviewed_at'] as String?),
          nextReviewAt: Value(rm['next_review_at'] as String?),
          statusNote: Value(rm['status_note'] as String?),
          escalatedAt: Value(_parseDt(rm['escalated_at'])),
          sourceProjectId: Value(rm['source_project_id'] as String?),
        ));
        riskCount++;
      }
      for (final a in (raidData['assumptions'] as List? ?? [])) {
        final am = a as Map<String, dynamic>;
        await db.raidDao.upsertAssumption(AssumptionsCompanion(
          id: Value(am['id'] as String),
          projectId: Value(projectId),
          ref: Value(am['ref'] as String?),
          description: Value(am['description'] as String),
          owner: Value(am['owner'] as String?),
          status: Value(am['status'] as String? ?? 'open'),
          validatedBy: Value(am['validated_by'] as String?),
          validatedAt: Value(am['validated_at'] != null
              ? DateTime.tryParse(am['validated_at'] as String)
              : null),
          source: Value(am['source'] as String? ?? 'manual'),
          sourceNote: Value(am['source_note'] as String?),
          closedAt: Value(am['closed_at'] as String?),
          escalatedAt: Value(_parseDt(am['escalated_at'])),
          sourceProjectId: Value(am['source_project_id'] as String?),
        ));
        assumCount++;
      }
      for (final i in (raidData['issues'] as List? ?? [])) {
        final im = i as Map<String, dynamic>;
        await db.raidDao.upsertIssue(IssuesCompanion(
          id: Value(im['id'] as String),
          projectId: Value(projectId),
          ref: Value(im['ref'] as String?),
          title: Value(im['title'] as String?),
          description: Value(im['description'] as String),
          impactStatement: Value(im['impact_statement'] as String?),
          escalationRequired:
              Value(im['escalation_required'] as bool? ?? false),
          owner: Value(im['owner'] as String?),
          dueDate: Value(im['due_date'] as String?),
          priority: Value(im['priority'] as String? ?? 'medium'),
          status: Value(im['status'] as String? ?? 'open'),
          resolution: Value(im['resolution'] as String?),
          source: Value(im['source'] as String? ?? 'manual'),
          sourceNote: Value(im['source_note'] as String?),
          closedAt: Value(im['closed_at'] as String?),
          escalatedAt: Value(_parseDt(im['escalated_at'])),
          sourceProjectId: Value(im['source_project_id'] as String?),
        ));
        issueCount++;
      }
      for (final d in (raidData['dependencies'] as List? ?? [])) {
        final dm = d as Map<String, dynamic>;
        await db.raidDao.upsertDependency(ProgramDependenciesCompanion(
          id: Value(dm['id'] as String),
          projectId: Value(projectId),
          ref: Value(dm['ref'] as String?),
          description: Value(dm['description'] as String),
          dependencyType: Value(dm['dependency_type'] as String? ?? 'inbound'),
          counterparty: Value(dm['counterparty'] as String?),
          rationale: Value(dm['rationale'] as String?),
          impactStatement: Value(dm['impact_statement'] as String?),
          planActivityId: Value(dm['plan_activity_id'] as String?),
          owner: Value(dm['owner'] as String?),
          status: Value(dm['status'] as String? ?? 'open'),
          dueDate: Value(dm['due_date'] as String?),
          source: Value(dm['source'] as String? ?? 'manual'),
          sourceNote: Value(dm['source_note'] as String?),
          closedAt: Value(dm['closed_at'] as String?),
          escalatedAt: Value(_parseDt(dm['escalated_at'])),
          sourceProjectId: Value(dm['source_project_id'] as String?),
        ));
        depCount++;
      }
      for (final l in (raidData['item_links'] as List? ?? [])) {
        final lm = l as Map<String, dynamic>;
        await db.raidDao.insertItemLink(RaidItemLinksCompanion(
          id: Value(lm['id'] as String),
          projectId: Value(projectId),
          fromType: Value(lm['from_type'] as String),
          fromId: Value(lm['from_id'] as String),
          toType: Value(lm['to_type'] as String),
          toId: Value(lm['to_id'] as String),
        ));
      }
    }

    // Decisions
    int decisionCount = 0;
    for (final d in (data['decisions'] as List? ?? [])) {
      final dm = d as Map<String, dynamic>;
      await db.decisionsDao.upsertDecision(DecisionsCompanion(
        id: Value(dm['id'] as String),
        projectId: Value(projectId),
        ref: Value(dm['ref'] as String?),
        description: Value(dm['description'] as String),
        status: Value(dm['status'] as String? ?? 'pending'),
        decisionMaker: Value(dm['decision_maker'] as String?),
        dueDate: Value(dm['due_date'] as String?),
        rationale: Value(dm['rationale'] as String?),
        outcome: Value(dm['outcome'] as String?),
        optionsConsidered: Value(dm['options_considered'] as String?),
        impactStatement: Value(dm['impact_statement'] as String?),
        planActivityId: Value(dm['plan_activity_id'] as String?),
        decidedAt: Value(dm['decided_at'] as String?),
        source: Value(dm['source'] as String? ?? 'manual'),
        sourceNote: Value(dm['source_note'] as String?),
        escalatedAt: Value(_parseDt(dm['escalated_at'])),
        sourceProjectId: Value(dm['source_project_id'] as String?),
      ));
      decisionCount++;
    }

    // People — persons first, then profiles
    int personCount = 0;
    final peopleData = data['people'] as Map<String, dynamic>?;
    if (peopleData != null) {
      for (final p in (peopleData['persons'] as List? ?? [])) {
        final pm = p as Map<String, dynamic>;
        final rawType = pm['person_type'] as String?;
        // Backwards compatibility: imports that pre-date the v26 schema split
        // may carry person_type='stakeholder'. Translate to colleague +
        // is_stakeholder=true so the data lines up with the new model.
        final isLegacyStakeholderType = rawType == 'stakeholder';
        final personType = isLegacyStakeholderType
            ? 'colleague'
            : (rawType ?? 'colleague');
        final isStakeholder = (pm['is_stakeholder'] as bool?) ??
            isLegacyStakeholderType;
        await db.peopleDao.upsertPerson(PersonsCompanion(
          id: Value(pm['id'] as String),
          projectId: Value(projectId),
          name: Value(pm['name'] as String),
          email: Value(pm['email'] as String?),
          role: Value(pm['role'] as String?),
          organisation: Value(pm['organisation'] as String?),
          phone: Value(pm['phone'] as String?),
          teamsHandle: Value(pm['teams_handle'] as String?),
          personType: Value(personType),
          isStakeholder: Value(isStakeholder),
          sourceProjectId: Value(pm['source_project_id'] as String?),
          sourceProjectName: Value(pm['source_project_name'] as String?),
        ));
        personCount++;
      }
      for (final s in (peopleData['stakeholder_profiles'] as List? ?? [])) {
        final sm = s as Map<String, dynamic>;
        await db.peopleDao.upsertStakeholder(StakeholderProfilesCompanion(
          id: Value(sm['id'] as String),
          projectId: Value(projectId),
          personId: Value(sm['person_id'] as String),
          influence: Value(sm['influence'] as String?),
          interest: Value(sm['interest'] as String?),
          stance: Value(sm['stance'] as String?),
          engagementStrategy: Value(sm['engagement_strategy'] as String?),
          notes: Value(sm['notes'] as String?),
        ));
      }
      for (final c in (peopleData['colleague_profiles'] as List? ?? [])) {
        final cm = c as Map<String, dynamic>;
        await db.peopleDao.upsertColleague(ColleagueProfilesCompanion(
          id: Value(cm['id'] as String),
          projectId: Value(projectId),
          personId: Value(cm['person_id'] as String),
          workingStyle: Value(cm['working_style'] as String?),
          preferences: Value(cm['preferences'] as String?),
          notes: Value(cm['notes'] as String?),
          team: Value(cm['team'] as String?),
          directReport: Value(cm['direct_report'] as bool? ?? false),
        ));
      }
      for (final r in (peopleData['stakeholder_roles'] as List? ?? [])) {
        final rm = r as Map<String, dynamic>;
        await db.stakeholderRoleDao.upsert(StakeholderRolesCompanion(
          id: Value(rm['id'] as String),
          projectId: Value(projectId),
          roleName: Value(rm['role_name'] as String),
          roleType: Value(rm['role_type'] as String),
          personId: Value(rm['person_id'] as String?),
          isScaffold: Value(rm['is_scaffold'] as bool? ?? true),
          isApplicable: Value(rm['is_applicable'] as bool? ?? true),
          sortOrder: Value(rm['sort_order'] as int? ?? 0),
          notes: Value(rm['notes'] as String?),
          functionalArea: Value(rm['functional_area'] as String?),
          integrationRelevance: Value(rm['integration_relevance'] as String?),
          priority: Value(rm['priority'] as String?),
          engagementStatus: Value(rm['engagement_status'] as String?),
          gapFlag: Value(rm['gap_flag'] as bool? ?? false),
          gapDescription: Value(rm['gap_description'] as String?),
        ));
      }
      for (final r in (peopleData['team_roles'] as List? ?? [])) {
        final rm = r as Map<String, dynamic>;
        await db.teamRoleDao.upsert(TeamRolesCompanion(
          id: Value(rm['id'] as String),
          projectId: Value(projectId),
          roleName: Value(rm['role_name'] as String),
          teamGroup: Value(rm['team_group'] as String),
          personId: Value(rm['person_id'] as String?),
          isScaffold: Value(rm['is_scaffold'] as bool? ?? true),
          isApplicable: Value(rm['is_applicable'] as bool? ?? true),
          sortOrder: Value(rm['sort_order'] as int? ?? 0),
          notes: Value(rm['notes'] as String?),
        ));
      }
      for (final m in (peopleData['milestones'] as List? ?? [])) {
        final mm = m as Map<String, dynamic>;
        await db.milestonesDao.upsert(MilestonesCompanion(
          id: Value(mm['id'] as String),
          projectId: Value(projectId),
          name: Value(mm['name'] as String),
          date: Value(mm['date'] as String),
          ownerId: Value(mm['owner_id'] as String?),
          status: Value(mm['status'] as String? ?? 'upcoming'),
          isHardDeadline: Value(mm['is_hard_deadline'] as bool? ?? false),
          notes: Value(mm['notes'] as String?),
          workstreamId: Value(mm['workstream_id'] as String?),
        ));
      }
    }

    // Action categories (must come before actions due to categoryId FK)
    for (final c in (data['action_categories'] as List? ?? [])) {
      final cm = c as Map<String, dynamic>;
      await db.actionCategoriesDao.upsert(ActionCategoriesCompanion(
        id: Value(cm['id'] as String),
        projectId: Value(projectId),
        name: Value(cm['name'] as String),
        color: Value(cm['color'] as String),
        isPreset: Value(cm['is_preset'] as bool? ?? false),
        sortOrder: Value(cm['sort_order'] as int? ?? 0),
      ));
    }

    // Actions
    int actionCount = 0;
    for (final a in (data['actions'] as List? ?? [])) {
      final am = a as Map<String, dynamic>;
      await db.actionsDao.upsertAction(ProjectActionsCompanion(
        id: Value(am['id'] as String),
        projectId: Value(projectId),
        ref: Value(am['ref'] as String?),
        description: Value(am['description'] as String),
        owner: Value(am['owner'] as String?),
        dueDate: Value(am['due_date'] as String?),
        status: Value(am['status'] as String? ?? 'open'),
        priority: Value(am['priority'] as String? ?? 'medium'),
        source: Value(am['source'] as String? ?? 'manual'),
        sourceNote: Value(am['source_note'] as String?),
        escalatedAt: Value(_parseDt(am['escalated_at'])),
        sourceProjectId: Value(am['source_project_id'] as String?),
        outcome: Value(am['outcome'] as String?),
        categoryId: Value(am['category_id'] as String?),
        recurrenceGroupId: Value(am['recurrence_group_id'] as String?),
        linkedActionId: Value(am['linked_action_id'] as String?),
        planActivityId: Value(am['plan_activity_id'] as String?),
        parentActionId: Value(am['parent_action_id'] as String?),
        isParent: Value(am['is_parent'] as bool? ?? false),
      ));
      actionCount++;
    }
    // Exports from machines that predate the is_parent flag carry none —
    // backfill it for any action that has children, same as the migration.
    await db.customStatement(
        'UPDATE project_actions SET is_parent = 1 WHERE project_id = ?1 '
        'AND id IN (SELECT DISTINCT parent_action_id FROM project_actions '
        'WHERE project_id = ?1 AND parent_action_id IS NOT NULL)',
        [projectId]);

    // Action comments — gracefully ignored when the source export pre-dates
    // schema_version 22 (the key will be missing).
    for (final c in (data['action_comments'] as List? ?? [])) {
      final cm = c as Map<String, dynamic>;
      final createdAtStr = cm['created_at'] as String?;
      final updatedAtStr = cm['updated_at'] as String?;
      await db.actionCommentsDao.upsertComment(ActionCommentsCompanion(
        id: Value(cm['id'] as String),
        actionId: Value(cm['action_id'] as String),
        content: Value(cm['content'] as String),
        isCompletion: Value(cm['is_completion'] as bool? ?? false),
        authorName: Value(cm['author_name'] as String?),
        createdAt: createdAtStr != null
            ? Value(DateTime.tryParse(createdAtStr) ?? DateTime.now())
            : const Value.absent(),
        updatedAt: updatedAtStr != null
            ? Value(DateTime.tryParse(updatedAtStr) ?? DateTime.now())
            : const Value.absent(),
      ));
    }

    // Context entries
    int contextCount = 0;
    for (final c in (data['context'] as List? ?? [])) {
      final cm = c as Map<String, dynamic>;
      await db.contextDao.upsertEntry(ContextEntriesCompanion(
        id: Value(cm['id'] as String),
        projectId: Value(projectId),
        title: Value(cm['title'] as String),
        content: Value(cm['content'] as String),
        entryType: Value(cm['entry_type'] as String? ?? 'observation'),
        tags: Value(cm['tags'] as String?),
        source: Value(cm['source'] as String? ?? 'manual'),
      ));
      contextCount++;
    }

    // Glossary
    for (final g in (data['glossary'] as List? ?? [])) {
      final gm = g as Map<String, dynamic>;
      await db.glossaryDao.upsert(GlossaryEntriesCompanion(
        id: Value(gm['id'] as String),
        projectId: Value(projectId),
        type: Value(gm['type'] as String? ?? 'term'),
        name: Value(gm['name'] as String),
        acronym: Value(gm['acronym'] as String?),
        description: Value(gm['description'] as String?),
        owner: Value(gm['owner'] as String?),
        environment: Value(gm['environment'] as String?),
        status: Value(gm['status'] as String?),
      ));
    }

    // Documents
    final docList = data['documents'];
    // Support both old format ({metadata: [...]}) and new flat list
    final rawDocs = docList is Map
        ? (docList['metadata'] as List? ?? [])
        : (docList as List? ?? []);
    for (final d in rawDocs) {
      final dm = d as Map<String, dynamic>;
      await db.contextDao.upsertDocument(DocumentsCompanion(
        id: Value(dm['id'] as String),
        projectId: Value(projectId),
        title: Value(dm['title'] as String),
        content: Value(dm['content'] as String?),
        filePath: Value(dm['file_path'] as String?),
        documentType: Value(dm['document_type'] as String?),
        tags: Value(dm['tags'] as String?),
      ));
    }

    // Journal entries + links
    int journalCount = 0;
    final journalData = data['journal'] as Map<String, dynamic>?;
    if (journalData != null) {
      // Series first so entries can reference them via seriesId.
      // Missing key on older exports is fine (loop becomes a no-op).
      for (final s in (journalData['series'] as List? ?? [])) {
        final sm = s as Map<String, dynamic>;
        await db.journalSeriesDao.upsert(JournalSeriesDefsCompanion(
          id: Value(sm['id'] as String),
          projectId: Value(projectId),
          name: Value(sm['name'] as String),
          description: Value(sm['description'] as String?),
          cadenceHint: Value(sm['cadence_hint'] as String?),
          color: Value(sm['color'] as String?),
          sortOrder: Value(sm['sort_order'] as int? ?? 0),
        ));
      }
      for (final e in (journalData['entries'] as List? ?? [])) {
        final em = e as Map<String, dynamic>;
        await db.journalDao.upsertEntry(JournalEntriesCompanion(
          id: Value(em['id'] as String),
          projectId: Value(projectId),
          title: Value(em['title'] as String?),
          body: Value(em['body'] as String),
          entryDate: Value(em['entry_date'] as String),
          meetingContext: Value(em['meeting_context'] as String?),
          parsed: Value(em['parsed'] as bool? ?? false),
          // Older exports lack the snapshot; for parsed entries fall back
          // to the body so they don't re-suggest old text after import.
          lastParsedBody: Value(em['last_parsed_body'] as String? ??
              ((em['parsed'] as bool? ?? false)
                  ? em['body'] as String?
                  : null)),
          isFavourite: Value(em['is_favourite'] as bool? ?? false),
          seriesId: Value(em['series_id'] as String?),
        ));
        journalCount++;
      }
      for (final l in (journalData['links'] as List? ?? [])) {
        final lm = l as Map<String, dynamic>;
        // Use insertOnConflictUpdate via raw insert to avoid duplicates
        try {
          await db.journalDao.insertLink(JournalEntryLinksCompanion(
            id: Value(lm['id'] as String),
            entryId: Value(lm['entry_id'] as String),
            itemType: Value(lm['item_type'] as String),
            itemId: Value(lm['item_id'] as String),
            linkType: Value(lm['link_type'] as String? ?? 'created'),
          ));
        } catch (_) {
          // ignore duplicate links
        }
      }
    }

    // Playbook
    final playbookSection = data['playbook'] as Map<String, dynamic>?;
    if (playbookSection != null) {
      final orgData = playbookSection['organisation'] as Map<String, dynamic>?;
      if (orgData != null) {
        await db.playbookDao.upsertOrganisation(OrganisationsCompanion(
          id: Value(orgData['id'] as String),
          name: Value(orgData['name'] as String),
          shortName: Value(orgData['short_name'] as String?),
          notes: Value(orgData['notes'] as String?),
        ));
      }
      final pbData = playbookSection['playbook'] as Map<String, dynamic>?;
      if (pbData != null) {
        await db.playbookDao.upsertPlaybook(PlaybooksCompanion(
          id: Value(pbData['id'] as String),
          organisationId: Value(pbData['organisation_id'] as String),
          name: Value(pbData['name'] as String),
          description: Value(pbData['description'] as String?),
          version: Value(pbData['version'] as String?),
        ));
      }
      for (final s in (playbookSection['stages'] as List? ?? [])) {
        final sm = s as Map<String, dynamic>;
        await db.playbookDao.upsertStage(PlaybookStagesCompanion(
          id: Value(sm['id'] as String),
          playbookId: Value(sm['playbook_id'] as String),
          name: Value(sm['name'] as String),
          description: Value(sm['description'] as String?),
          sortOrder: Value(sm['sort_order'] as int? ?? 0),
          approverRole: Value(sm['approver_role'] as String?),
          gateCondition: Value(sm['gate_condition'] as String?),
          notes: Value(sm['notes'] as String?),
        ));
      }
      for (final t in (playbookSection['templates'] as List? ?? [])) {
        final tm = t as Map<String, dynamic>;
        await db.playbookDao.upsertTemplate(StageTemplatesCompanion(
          id: Value(tm['id'] as String),
          stageId: Value(tm['stage_id'] as String),
          name: Value(tm['name'] as String),
          filename: Value(tm['filename'] as String),
          filePath: Value(tm['file_path'] as String),
          fileType: Value(tm['file_type'] as String? ?? 'other'),
          fillStrategy: Value(tm['fill_strategy'] as String? ?? 'companion'),
          fieldHints: Value(tm['field_hints'] as String?),
        ));
      }
      final ppData =
          playbookSection['project_playbook'] as Map<String, dynamic>?;
      if (ppData != null) {
        await db.playbookDao.upsertProjectPlaybook(ProjectPlaybooksCompanion(
          id: Value(ppData['id'] as String),
          projectId: Value(ppData['project_id'] as String),
          playbookId: Value(ppData['playbook_id'] as String),
          currentStageId: Value(ppData['current_stage_id'] as String?),
          attachedAt: Value(ppData['attached_at'] != null
              ? DateTime.parse(ppData['attached_at'] as String)
              : DateTime.now()),
        ));
        for (final sp
            in (playbookSection['stage_progresses'] as List? ?? [])) {
          final spm = sp as Map<String, dynamic>;
          await db.playbookDao.upsertProgress(ProjectStageProgressesCompanion(
            id: Value(spm['id'] as String),
            projectPlaybookId: Value(spm['project_playbook_id'] as String),
            stageId: Value(spm['stage_id'] as String),
            status: Value(spm['status'] as String? ?? 'not_started'),
            gateMet: Value(spm['gate_met'] as bool? ?? false),
            approvedBy: Value(spm['approved_by'] as String?),
            approvedAt: Value(spm['approved_at'] != null
                ? DateTime.tryParse(spm['approved_at'] as String)
                : null),
            approvalNotes: Value(spm['approval_notes'] as String?),
            evidenceFilename: Value(spm['evidence_filename'] as String?),
            evidenceFilePath: Value(spm['evidence_file_path'] as String?),
            evidenceUploadedAt: Value(spm['evidence_uploaded_at'] != null
                ? DateTime.tryParse(spm['evidence_uploaded_at'] as String)
                : null),
            checklist: Value(spm['checklist'] as String?),
            generatedDocPath: Value(spm['generated_doc_path'] as String?),
            generatedAt: Value(spm['generated_at'] != null
                ? DateTime.tryParse(spm['generated_at'] as String)
                : null),
            journalEntryId: Value(spm['journal_entry_id'] as String?),
            notes: Value(spm['notes'] as String?),
          ));
        }
      }
    }

    // Status reports
    for (final r in (data['reports'] as List? ?? [])) {
      final rm = r as Map<String, dynamic>;
      await db.reportsDao.upsertReport(StatusReportsCompanion(
        id: Value(rm['id'] as String),
        projectId: Value(projectId),
        title: Value(rm['title'] as String),
        period: Value(rm['period'] as String?),
        overallRag: Value(rm['overall_rag'] as String? ?? 'green'),
        summary: Value(rm['summary'] as String?),
        accomplishments: Value(rm['accomplishments'] as String?),
        nextSteps: Value(rm['next_steps'] as String?),
        risksHighlighted: Value(rm['risks_highlighted'] as String?),
        sourceProjectId: Value(rm['source_project_id'] as String?),
      ));
    }

    // Status snapshots
    for (final s in (data['status_snapshots'] as List? ?? [])) {
      final sm = s as Map<String, dynamic>;
      await db.statusSnapshotDao.insert(StatusSnapshotsCompanion(
        id: Value(sm['id'] as String),
        projectId: Value(projectId),
        weekEnding: Value(DateTime.parse(sm['week_ending'] as String)),
        programmeRag: Value(sm['programme_rag'] as String? ?? 'green'),
        workstreamRag: Value(sm['workstream_rag'] as String? ?? '{}'),
        overdueActionsCount: Value(sm['overdue_actions_count'] as int? ?? 0),
        openActionsCount: Value(sm['open_actions_count'] as int? ?? 0),
        pendingDecisionsCount:
            Value(sm['pending_decisions_count'] as int? ?? 0),
        openRisksCount: Value(sm['open_risks_count'] as int? ?? 0),
      ));
    }

    // Charter
    final charterData = data['charter'] as Map<String, dynamic>?;
    if (charterData != null) {
      await db.projectCharterDao.upsert(ProjectChartersCompanion(
        id: Value(charterData['id'] as String),
        projectId: Value(projectId),
        vision: Value(charterData['vision'] as String?),
        objectives: Value(charterData['objectives'] as String?),
        scopeIn: Value(charterData['scope_in'] as String?),
        scopeOut: Value(charterData['scope_out'] as String?),
        deliveryApproach: Value(charterData['delivery_approach'] as String?),
        successCriteria: Value(charterData['success_criteria'] as String?),
        keyConstraints: Value(charterData['key_constraints'] as String?),
        assumptions: Value(charterData['assumptions'] as String?),
        sourceProjectId: Value(charterData['source_project_id'] as String?),
        sourceProjectName:
            Value(charterData['source_project_name'] as String?),
      ));
    }

    // Programme overview state (cached RAG/narrative)
    final osData = data['overview_state'] as Map<String, dynamic>?;
    if (osData != null) {
      await db.programmeOverviewStateDao.upsert(ProgrammeOverviewStatesCompanion(
        id: Value(osData['id'] as String),
        projectId: Value(projectId),
        cachedRag: Value(osData['cached_rag'] as String?),
        cachedNarrative: Value(osData['cached_narrative'] as String?),
        narrativeGeneratedAt: Value(osData['narrative_generated_at'] != null
            ? DateTime.tryParse(osData['narrative_generated_at'] as String)
            : null),
        narrativeManualOverride:
            Value(osData['narrative_manual_override'] as String?),
        ragManualOverride: Value(osData['rag_manual_override'] as String?),
      ));
    }

    // Timeline / Gantt
    final timelineData = data['timeline'] as Map<String, dynamic>?;
    if (timelineData != null) {
      final headerData = timelineData['header'] as Map<String, dynamic>?;
      if (headerData != null) {
        await db.programmeGanttDao.upsertHeader(ProgrammeHeadersCompanion(
          id: Value(headerData['id'] as String),
          projectId: Value(projectId),
          title: Value(headerData['title'] as String?),
          subtitle: Value(headerData['subtitle'] as String?),
          hardDeadline: Value(headerData['hard_deadline'] as String?),
          hardDeadlineDate: Value(headerData['hard_deadline_date'] as String?),
          inScope: Value(headerData['in_scope'] as String?),
          outOfScope: Value(headerData['out_of_scope'] as String?),
          monthLabels: Value(headerData['month_labels'] as String?),
          month0Date: Value(headerData['month0_date'] as String?),
          // Absent in blobs from builds before v69: keep what is here
          // rather than wiping the stable Project UIDs.
          // A machine that has never exported (or runs a build without
          // the field) sends none: keep ours.
          msProjectState: Value(
              headerData['ms_project_state'] as String? ?? keptMsProjectState),
        ));
      }
      final scopeData = timelineData['scope'] as Map<String, dynamic>?;
      if (scopeData != null) {
        await db.programmeGanttDao.upsertScope(ProjectScopesCompanion(
          id: Value(scopeData['id'] as String),
          projectId: Value(projectId),
          inScopeItems: Value(scopeData['in_scope_items'] as String?),
          outOfScope: Value(scopeData['out_of_scope'] as String?),
        ));
      }
      for (final wp in (timelineData['work_packages'] as List? ?? [])) {
        final wm = wp as Map<String, dynamic>;
        await db.programmeGanttDao.upsertWorkPackage(TimelineWorkPackagesCompanion(
          id: Value(wm['id'] as String),
          projectId: Value(projectId),
          name: Value(wm['name'] as String),
          shortCode: Value(wm['short_code'] as String?),
          description: Value(wm['description'] as String?),
          colourTheme: Value(wm['colour_theme'] as String? ?? 'wp1'),
          sortOrder: Value(wm['sort_order'] as int? ?? 0),
          ragStatus: Value(wm['rag_status'] as String? ?? 'not_started'),
          sourceProjectId: Value(wm['source_project_id'] as String?),
        ));
      }
      for (final a in (timelineData['activities'] as List? ?? [])) {
        final am = a as Map<String, dynamic>;
        await db.programmeGanttDao.upsertActivity(TimelineActivitiesCompanion(
          id: Value(am['id'] as String),
          workPackageId: Value(am['work_package_id'] as String),
          projectId: Value(projectId),
          name: Value(am['name'] as String),
          owner: Value(am['owner'] as String?),
          ownerId: Value(am['owner_id'] as String?),
          activityType:
              Value(am['activity_type'] as String? ?? 'activity'),
          parentActivityId: Value(am['parent_activity_id'] as String?),
          startMonth: Value(am['start_month'] as int?),
          endMonth: Value(am['end_month'] as int?),
          startDate: Value(am['start_date'] as String?),
          endDate: Value(am['end_date'] as String?),
          likelyMonth: Value(am['likely_month'] as int?),
          safeMonth: Value(am['safe_month'] as int?),
          varianceRaidType: Value(am['variance_raid_type'] as String?),
          varianceRaidId: Value(am['variance_raid_id'] as String?),
          varianceRaidLinksJson:
              Value(am['variance_raid_links'] as String?),
          status: Value(am['status'] as String? ?? 'not_started'),
          isCritical: Value(am['is_critical'] as bool? ?? false),
          isBaseline: Value(am['is_baseline'] as bool? ?? false),
          baselineStart: Value(am['baseline_start'] as int?),
          baselineEnd: Value(am['baseline_end'] as int?),
          cellLabel: Value(am['cell_label'] as String?),
          notes: Value(am['notes'] as String?),
          contributors: Value(am['contributors'] as String?),
          contributorIds: Value(am['contributor_ids'] as String?),
          sortOrder: Value(am['sort_order'] as int? ?? 0),
          sourceProjectId: Value(am['source_project_id'] as String?),
        ));
      }
      for (final d in (timelineData['dependencies'] as List? ?? [])) {
        final dm = d as Map<String, dynamic>;
        await db.programmeGanttDao.upsertDependency(TimelineDependenciesCompanion(
          id: Value(dm['id'] as String),
          projectId: Value(projectId),
          fromActivityId: Value(dm['from_activity_id'] as String),
          toActivityId: Value(dm['to_activity_id'] as String),
          dependencyType:
              Value(dm['dependency_type'] as String? ?? 'finish_to_start'),
          externalLabel: Value(dm['external_label'] as String?),
          notes: Value(dm['notes'] as String?),
          sourceProjectId: Value(dm['source_project_id'] as String?),
        ));
      }
      for (final d in (timelineData['integration_domains'] as List? ?? [])) {
        final dm = d as Map<String, dynamic>;
        await db.programmeGanttDao.upsertDomain(IntegrationDomainsCompanion(
          id: Value(dm['id'] as String),
          projectId: Value(projectId),
          priority: Value(dm['priority'] as String?),
          domain: Value(dm['domain'] as String),
          likelySystems: Value(dm['likely_systems'] as String?),
          prioritySignal: Value(dm['priority_signal'] as String?),
          status: Value(dm['status'] as String? ?? 'not_started'),
          sortOrder: Value(dm['sort_order'] as int? ?? 0),
        ));
      }
      for (final s in (timelineData['prioritisation_sources'] as List? ?? [])) {
        final sm = s as Map<String, dynamic>;
        await db.programmeGanttDao.upsertSource(PrioritisationSourcesCompanion(
          id: Value(sm['id'] as String),
          projectId: Value(projectId),
          sourceName: Value(sm['source_name'] as String),
          inputType: Value(sm['input_type'] as String?),
          owner: Value(sm['owner'] as String?),
          mechanism: Value(sm['mechanism'] as String?),
          weight: Value(sm['weight'] as String?),
          sortOrder: Value(sm['sort_order'] as int? ?? 0),
        ));
      }
    }

    // Canvas — cards, template instances, then sequences (FK → cards).
    // Missing key on exports that pre-date canvas sync — silently skipped.
    final canvasData = data['canvas'] as Map<String, dynamic>?;
    if (canvasData != null) {
      for (final c in (canvasData['cards'] as List? ?? [])) {
        final cm = c as Map<String, dynamic>;
        await db.into(db.canvasCards).insertOnConflictUpdate(
              CanvasCardsCompanion(
                id: Value(cm['id'] as String),
                projectId: Value(projectId),
                title: Value(cm['title'] as String? ?? ''),
                body: Value(cm['body'] as String?),
                band: Value(cm['band'] as String? ?? 'this_week'),
                positionX: Value(cm['position_x'] as int? ?? 16),
                positionY: Value(cm['position_y'] as int? ?? 16),
                colour: Value(cm['colour'] as String?),
                size: Value(cm['size'] as String? ?? 'medium'),
                startDate: Value(cm['start_date'] as String?),
                endDate: Value(cm['end_date'] as String?),
                effortDays: Value(cm['effort_days'] as int?),
                tags: Value(cm['tags'] as String?),
                linkedItemType: Value(cm['linked_item_type'] as String?),
                linkedItemId: Value(cm['linked_item_id'] as String?),
                promotedAt: Value(_parseDt(cm['promoted_at'])),
                promotedToType: Value(cm['promoted_to_type'] as String?),
                promotedToId: Value(cm['promoted_to_id'] as String?),
              ),
            );
      }
      for (final t in (canvasData['templates'] as List? ?? [])) {
        final tm = t as Map<String, dynamic>;
        await db.into(db.canvasTemplates).insertOnConflictUpdate(
              CanvasTemplatesCompanion(
                id: Value(tm['id'] as String),
                projectId: Value(projectId),
                templateType: Value(tm['template_type'] as String? ?? ''),
                name: Value(tm['name'] as String? ?? ''),
                content: Value(tm['content'] as String? ?? '{}'),
              ),
            );
      }
      for (final s in (canvasData['sequences'] as List? ?? [])) {
        final sm = s as Map<String, dynamic>;
        await db.into(db.canvasSequences).insertOnConflictUpdate(
              CanvasSequencesCompanion(
                id: Value(sm['id'] as String),
                projectId: Value(projectId),
                fromCardId: Value(sm['from_card_id'] as String),
                toCardId: Value(sm['to_card_id'] as String),
              ),
            );
      }
    }

    // Programme links owned by this entity — restores connections + their
    // encryption secrets so a freshly-synced machine reconnects. Missing
    // key on pre-links exports is fine (skipped). partnerLocalId is kept
    // as-is: project ids are stable across machines, so a same-machine
    // partner that was also pulled resolves correctly; a partner that
    // isn't local is simply a dangling ref (harmless, like a cross-
    // machine link).
    for (final l in (data['programme_links'] as List? ?? [])) {
      final lm = l as Map<String, dynamic>;
      await db.into(db.programmeLinks).insertOnConflictUpdate(
            ProgrammeLinksCompanion(
              id: Value(lm['id'] as String),
              ownerEntityId: Value(lm['owner_entity_id'] as String? ?? projectId),
              ownerKind: Value(lm['owner_kind'] as String? ?? 'project'),
              partnerKind: Value(lm['partner_kind'] as String? ?? 'programme'),
              partnerName: Value(lm['partner_name'] as String?),
              partnerLocalId: Value(lm['partner_local_id'] as String?),
              code: Value(lm['code'] as String? ?? ''),
              linkSecret: Value(lm['link_secret'] as String?),
              status: Value(lm['status'] as String? ?? 'pending_remote'),
              generatedHere: Value(lm['generated_here'] as bool? ?? false),
              shareLevel: Value(lm['share_level'] as String? ?? 'escalated'),
            ),
          );
    }

    // Portfolio pulses — read-only copies received over the cascade.
    // Missing key on non-portfolio / pre-portfolio exports is fine.
    for (final r in (data['portfolio_pulses'] as List? ?? [])) {
      final pm = r as Map<String, dynamic>;
      final captured = pm['captured_at'] as String?;
      await db.portfolioPulsesDao.upsert(PortfolioPulsesCompanion(
        id: Value(pm['id'] as String),
        portfolioId: Value(projectId),
        sourceProgrammeId: Value(pm['source_programme_id'] as String? ?? ''),
        sourceProgrammeName: Value(pm['source_programme_name'] as String?),
        linkCode: Value(pm['link_code'] as String?),
        weekOf: Value(pm['week_of'] as String? ?? ''),
        capturedAt: Value(captured == null
            ? DateTime.fromMillisecondsSinceEpoch(0)
            : DateTime.parse(captured)),
        computedRag: Value(pm['computed_rag'] as String?),
        reportedRag: Value(pm['reported_rag'] as String?),
        completeness: Value(pm['completeness'] as int? ?? 0),
        payload: Value(pm['payload'] as String? ?? '{}'),
      ));
    }

    // Finance — categories → budgets → lines → audit log (FK order).
    // Raw upserts ONLY: the audit trail travels in the payload itself,
    // so importing must never generate fresh audit entries. Missing key
    // on pre-finance exports is fine (skipped).
    final financeData = data['finance'] as Map<String, dynamic>?;
    if (financeData != null) {
      for (final c in (financeData['cost_categories'] as List? ?? [])) {
        final cm = c as Map<String, dynamic>;
        await db.financeDao.upsertCategoryRaw(CostCategoriesCompanion(
          id: Value(cm['id'] as String),
          projectId: Value(projectId),
          name: Value(cm['name'] as String? ?? ''),
          sortOrder: Value(cm['sort_order'] as int? ?? 0),
          sourceProjectId: Value(cm['source_project_id'] as String?),
        ));
      }
      for (final b in (financeData['budgets'] as List? ?? [])) {
        final bm = b as Map<String, dynamic>;
        await db.financeDao.upsertBudgetRaw(ProjectBudgetsCompanion(
          id: Value(bm['id'] as String),
          projectId: Value(projectId),
          name: Value(bm['name'] as String? ?? ''),
          status: Value(bm['status'] as String? ?? 'draft'),
          approvedBy: Value(bm['approved_by'] as String?),
          approvedAt: Value(_parseDt(bm['approved_at'])),
          currency: Value(bm['currency'] as String? ?? 'AUD'),
          fundingSource: Value(bm['funding_source'] as String?),
          notes: Value(bm['notes'] as String?),
          varianceToleranceBp:
              Value(bm['variance_tolerance_bp'] as int? ?? 500),
          sourceProjectId: Value(bm['source_project_id'] as String?),
        ));
      }
      for (final l in (financeData['budget_lines'] as List? ?? [])) {
        final lm = l as Map<String, dynamic>;
        await db.financeDao.upsertLineRaw(BudgetLinesCompanion(
          id: Value(lm['id'] as String),
          projectId: Value(projectId),
          budgetId: Value(lm['budget_id'] as String),
          costCategoryId: Value(lm['cost_category_id'] as String),
          workstreamId: Value(lm['workstream_id'] as String?),
          financialYear: Value(lm['financial_year'] as String? ?? ''),
          amountMinor: Value(lm['amount_minor'] as int? ?? 0),
          notes: Value(lm['notes'] as String?),
          sourceProjectId: Value(lm['source_project_id'] as String?),
        ));
      }
      for (final s in (financeData['forecast_snapshots'] as List? ?? [])) {
        final sm = s as Map<String, dynamic>;
        await db.financeDao.upsertSnapshotRaw(ForecastSnapshotsCompanion(
          id: Value(sm['id'] as String),
          projectId: Value(projectId),
          period: Value(sm['period'] as String? ?? ''),
          status: Value(sm['status'] as String? ?? 'working'),
          submittedAt: Value(_parseDt(sm['submitted_at'])),
          sourceProjectId: Value(sm['source_project_id'] as String?),
        ));
      }
      for (final l in (financeData['forecast_lines'] as List? ?? [])) {
        final lm = l as Map<String, dynamic>;
        await db.financeDao.upsertForecastLineRaw(ForecastLinesCompanion(
          id: Value(lm['id'] as String),
          projectId: Value(projectId),
          snapshotId: Value(lm['snapshot_id'] as String),
          costCategoryId: Value(lm['cost_category_id'] as String),
          workstreamId: Value(lm['workstream_id'] as String?),
          financialYear: Value(lm['financial_year'] as String? ?? ''),
          amountMinor: Value(lm['amount_minor'] as int? ?? 0),
          notes: Value(lm['notes'] as String?),
          sourceProjectId: Value(lm['source_project_id'] as String?),
        ));
      }
      for (final l in (financeData['actual_lines'] as List? ?? [])) {
        final lm = l as Map<String, dynamic>;
        await db.financeDao.upsertActualLineRaw(ActualLinesCompanion(
          id: Value(lm['id'] as String),
          projectId: Value(projectId),
          period: Value(lm['period'] as String? ?? ''),
          costCategoryId: Value(lm['cost_category_id'] as String),
          workstreamId: Value(lm['workstream_id'] as String?),
          amountMinor: Value(lm['amount_minor'] as int? ?? 0),
          source: Value(lm['source'] as String? ?? 'manual'),
          sourceRef: Value(lm['source_ref'] as String?),
          enteredBy: Value(lm['entered_by'] as String?),
          notes: Value(lm['notes'] as String?),
          sourceProjectId: Value(lm['source_project_id'] as String?),
        ));
      }
      for (final m in (financeData['category_merges'] as List? ?? [])) {
        final mm = m as Map<String, dynamic>;
        await db.financeDao.upsertMergeRaw(CategoryMergesCompanion(
          id: Value(mm['id'] as String),
          projectId: Value(projectId),
          sourceCategoryId: Value(mm['source_category_id'] as String? ?? ''),
          targetName: Value(mm['target_name'] as String? ?? ''),
        ));
      }
      for (final f in (financeData['funding_approvals'] as List? ?? [])) {
        final fm = f as Map<String, dynamic>;
        await db.financeDao.upsertFundingRaw(FundingApprovalsCompanion(
          id: Value(fm['id'] as String),
          projectId: Value(projectId),
          name: Value(fm['name'] as String? ?? ''),
          amountMinor: Value(fm['amount_minor'] as int? ?? 0),
          currency: Value(fm['currency'] as String? ?? 'AUD'),
          approvedBy: Value(fm['approved_by'] as String?),
          approvedOn: Value(fm['approved_on'] as String?),
          decisionId: Value(fm['decision_id'] as String?),
          notes: Value(fm['notes'] as String?),
        ));
      }
      for (final m in (financeData['contingency_movements'] as List? ?? [])) {
        final mm = m as Map<String, dynamic>;
        await db.financeDao.upsertMovementRaw(ContingencyMovementsCompanion(
          id: Value(mm['id'] as String),
          projectId: Value(projectId),
          kind: Value(mm['kind'] as String? ?? 'allocate'),
          amountMinor: Value(mm['amount_minor'] as int? ?? 0),
          linkedProjectId: Value(mm['linked_project_id'] as String? ?? ''),
          decisionId: Value(mm['decision_id'] as String?),
          reason: Value(mm['reason'] as String?),
          movedOn: Value(mm['moved_on'] as String? ?? ''),
          enteredBy: Value(mm['entered_by'] as String?),
        ));
      }
      final settings = financeData['settings'] as Map<String, dynamic>?;
      if (settings != null) {
        await db.financeDao.upsertFinanceSettingsRaw(ProgrammeFinanceSettingsCompanion(
          projectId: Value(projectId),
          contingencyWarnBp: Value(settings['contingency_warn_bp'] as int? ?? 2000),
        ));
      }
      for (final r in (financeData['received_allocations'] as List? ?? [])) {
        final rm = r as Map<String, dynamic>;
        await db.financeDao.upsertReceivedAllocationRaw(ReceivedAllocationsCompanion(
          id: Value(rm['id'] as String),
          projectId: Value(projectId),
          programmeId: Value(rm['programme_id'] as String? ?? ''),
          programmeName: Value(rm['programme_name'] as String?),
          amountMinor: Value(rm['amount_minor'] as int? ?? 0),
          currency: Value(rm['currency'] as String? ?? 'AUD'),
          historyJson: Value(rm['history_json'] as String?),
        ));
      }
      for (final a in (financeData['audit_log'] as List? ?? [])) {
        final am = a as Map<String, dynamic>;
        await db.financeDao.upsertAuditRaw(FinancialAuditLogCompanion(
          id: Value(am['id'] as String),
          projectId: Value(projectId),
          entityType: Value(am['entity_type'] as String? ?? ''),
          entityId: Value(am['entity_id'] as String? ?? ''),
          field: Value(am['field'] as String? ?? ''),
          oldValue: Value(am['old_value'] as String?),
          newValue: Value(am['new_value'] as String?),
          changedBy: Value(am['changed_by'] as String?),
          changedAt: Value(
              _parseDt(am['changed_at']) ?? DateTime.now()),
        ));
      }
    }

    // Helm day plans — GLOBAL, so they are NOT cleared per project.
    // Each incoming day replaces the local copy of that date only when
    // strictly newer (matched by plan_date, since two machines create the
    // same date under different ids). Missing key on pre-Helm exports is
    // fine (skipped).
    final dayPlanData = data['day_plans'] as Map<String, dynamic>?;
    if (dayPlanData != null) {
      final blocksByPlan = <String, List<DayPlanBlocksCompanion>>{};
      for (final b in (dayPlanData['blocks'] as List? ?? [])) {
        final bm = b as Map<String, dynamic>;
        blocksByPlan
            .putIfAbsent(bm['day_plan_id'] as String, () => [])
            .add(DayPlanBlocksCompanion(
              id: Value(bm['id'] as String),
              dayPlanId: Value(bm['day_plan_id'] as String),
              revision: Value(bm['revision'] as int? ?? 0),
              startMinute: Value(bm['start_minute'] as int? ?? 0),
              endMinute: Value(bm['end_minute'] as int? ?? 0),
              kind: Value(bm['kind'] as String? ?? 'focus'),
              label: Value(bm['label'] as String? ?? ''),
              projectId: Value(bm['project_id'] as String?),
              linkedActionId: Value(bm['linked_action_id'] as String?),
              objectiveId: Value(bm['objective_id'] as String?),
              sourceRef: Value(bm['source_ref'] as String?),
              done: Value(bm['done'] as bool? ?? false),
              createdAt: Value(_parseDt(bm['created_at']) ?? DateTime.now()),
              updatedAt: Value(_parseDt(bm['updated_at']) ?? DateTime.now()),
            ));
      }
      for (final p in (dayPlanData['plans'] as List? ?? [])) {
        final pm = p as Map<String, dynamic>;
        final planId = pm['id'] as String;
        await db.dayPlanDao.applyImportedPlan(
          plan: DayPlansCompanion(
            id: Value(planId),
            planDate: Value(pm['plan_date'] as String),
            currentRevision: Value(pm['current_revision'] as int? ?? 0),
            revisionStartsJson:
                Value(pm['revision_starts_json'] as String? ?? '[]'),
            createdAt: Value(_parseDt(pm['created_at']) ?? DateTime.now()),
            updatedAt: Value(_parseDt(pm['updated_at']) ?? DateTime.now()),
          ),
          blocks: blocksByPlan[planId] ?? const [],
        );
      }
    }

    // Helm week plans — same GLOBAL guarded-replace rules as day plans:
    // matched by week_start_date, replaced only when strictly newer.
    // Missing key on pre-weekly exports is fine (skipped).
    final weekPlanData = data['week_plans'] as Map<String, dynamic>?;
    if (weekPlanData != null) {
      final objectivesByPlan =
          <String, List<WeekPlanObjectivesCompanion>>{};
      for (final o in (weekPlanData['objectives'] as List? ?? [])) {
        final om = o as Map<String, dynamic>;
        objectivesByPlan
            .putIfAbsent(om['week_plan_id'] as String, () => [])
            .add(WeekPlanObjectivesCompanion(
              id: Value(om['id'] as String),
              weekPlanId: Value(om['week_plan_id'] as String),
              sortOrder: Value(om['sort_order'] as int? ?? 0),
              label: Value(om['label'] as String? ?? ''),
              projectId: Value(om['project_id'] as String?),
              linkedActionId: Value(om['linked_action_id'] as String?),
              goalId: Value(om['goal_id'] as String?),
              targetBlocks: Value(om['target_blocks'] as int?),
              done: Value(om['done'] as bool? ?? false),
              dayAllocationsJson:
                  Value(om['day_allocations_json'] as String? ?? '{}'),
              carriedFromId: Value(om['carried_from_id'] as String?),
              sourceRef: Value(om['source_ref'] as String?),
              createdAt: Value(_parseDt(om['created_at']) ?? DateTime.now()),
              updatedAt: Value(_parseDt(om['updated_at']) ?? DateTime.now()),
            ));
      }
      for (final p in (weekPlanData['plans'] as List? ?? [])) {
        final pm = p as Map<String, dynamic>;
        final planId = pm['id'] as String;
        await db.weekPlanDao.applyImportedPlan(
          plan: WeekPlansCompanion(
            id: Value(planId),
            weekStartDate: Value(pm['week_start_date'] as String),
            dayMissionsJson:
                Value(pm['day_missions_json'] as String? ?? '{}'),
            chartedAt: Value(_parseDt(pm['charted_at'])),
            reviewedAt: Value(_parseDt(pm['reviewed_at'])),
            reviewNote: Value(pm['review_note'] as String?),
            createdAt: Value(_parseDt(pm['created_at']) ?? DateTime.now()),
            updatedAt: Value(_parseDt(pm['updated_at']) ?? DateTime.now()),
          ),
          objectives: objectivesByPlan[planId] ?? const [],
        );
      }
    }

    // Helm quarter plans — same GLOBAL guarded-replace rules, matched by
    // quarter_start_date. Missing key on older exports is fine (skipped).
    final quarterPlanData = data['quarter_plans'] as Map<String, dynamic>?;
    if (quarterPlanData != null) {
      final goalsByPlan = <String, List<QuarterGoalsCompanion>>{};
      for (final g in (quarterPlanData['goals'] as List? ?? [])) {
        final gm = g as Map<String, dynamic>;
        goalsByPlan
            .putIfAbsent(gm['quarter_plan_id'] as String, () => [])
            .add(QuarterGoalsCompanion(
              id: Value(gm['id'] as String),
              quarterPlanId: Value(gm['quarter_plan_id'] as String),
              sortOrder: Value(gm['sort_order'] as int? ?? 0),
              label: Value(gm['label'] as String? ?? ''),
              why: Value(gm['why'] as String?),
              projectId: Value(gm['project_id'] as String?),
              linkedActionId: Value(gm['linked_action_id'] as String?),
              targetObjectives: Value(gm['target_objectives'] as int?),
              done: Value(gm['done'] as bool? ?? false),
              createdAt: Value(_parseDt(gm['created_at']) ?? DateTime.now()),
              updatedAt: Value(_parseDt(gm['updated_at']) ?? DateTime.now()),
            ));
      }
      for (final p in (quarterPlanData['plans'] as List? ?? [])) {
        final pm = p as Map<String, dynamic>;
        final planId = pm['id'] as String;
        await db.quarterPlanDao.applyImportedPlan(
          plan: QuarterPlansCompanion(
            id: Value(planId),
            quarterStartDate: Value(pm['quarter_start_date'] as String),
            monthMissionsJson:
                Value(pm['month_missions_json'] as String? ?? '{}'),
            createdAt: Value(_parseDt(pm['created_at']) ?? DateTime.now()),
            updatedAt: Value(_parseDt(pm['updated_at']) ?? DateTime.now()),
          ),
          goals: goalsByPlan[planId] ?? const [],
        );
      }
    }

    // Re-run charter migration in case the source device had overview data but
    // no charter yet — ensures ProgrammeOverview content is never lost on sync.
    await CharterMigration(db).runIfNeeded();

    return ImportResult(
      projectName: projectData['name'] as String,
      risks: riskCount,
      assumptions: assumCount,
      issues: issueCount,
      dependencies: depCount,
      decisions: decisionCount,
      persons: personCount,
      actions: actionCount,
      journalEntries: journalCount,
      contextEntries: contextCount,
    );
  }

  /// Deletes all rows for [projectId] from every table that the JSON export
  /// covers. Called before re-importing so that records deleted on the source
  /// device are removed here too (upsert-only would leave them in place).
  static Future<void> _clearSyncedTables(
      AppDatabase db, String projectId) async {
    final id = projectId;

    // Programme links owned by this entity (re-imported from the blob).
    await (db.delete(db.programmeLinks)
          ..where((t) => t.ownerEntityId.equals(id)))
        .go();

    // Portfolio pulses held by this entity (re-imported from the blob).
    await (db.delete(db.portfolioPulses)
          ..where((t) => t.portfolioId.equals(id)))
        .go();

    // Canvas — sequences reference cards, so clear sequences first.
    await (db.delete(db.canvasSequences)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.canvasCards)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.canvasTemplates)..where((t) => t.projectId.equals(id)))
        .go();

    // Timeline — activities/dependencies depend on work packages; clear first
    await (db.delete(db.timelineDependencies)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.timelineActivities)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.timelineWorkPackages)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.programmeHeaders)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.projectScopes)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.integrationDomains)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.prioritisationSources)
          ..where((t) => t.projectId.equals(id)))
        .go();

    // Workstream activities depend on workstreams; clear before workstreams
    await (db.delete(db.workstreamActivities)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.workstreamLinks)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.programmeOverviews)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.workstreams)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.governanceCadences)
          ..where((t) => t.projectId.equals(id)))
        .go();

    // RAID
    await (db.delete(db.risks)..where((t) => t.projectId.equals(id))).go();
    await (db.delete(db.assumptions)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.issues)..where((t) => t.projectId.equals(id))).go();
    await (db.delete(db.raidItemLinks)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.programDependencies)
          ..where((t) => t.projectId.equals(id)))
        .go();

    await (db.delete(db.decisions)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.actionCategories)
          ..where((t) => t.projectId.equals(id)))
        .go();
    // Comments depend on actions; clear them first.
    await db.actionCommentsDao.deleteAllForProject(id);
    await (db.delete(db.projectActions)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.contextEntries)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.glossaryEntries)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.documents)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.statusReports)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.statusSnapshots)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.projectCharters)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.programmeOverviewStates)
          ..where((t) => t.projectId.equals(id)))
        .go();

    // Journal links are keyed by entry_id, not project_id — delete them first
    final journalEntryIds = await (db.select(db.journalEntries)
          ..where((t) => t.projectId.equals(id)))
        .map((e) => e.id)
        .get();
    for (final eid in journalEntryIds) {
      await (db.delete(db.journalEntryLinks)
            ..where((t) => t.entryId.equals(eid)))
          .go();
    }
    await (db.delete(db.journalEntries)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.journalSeriesDefs)
          ..where((t) => t.projectId.equals(id)))
        .go();

    // Milestones
    await (db.delete(db.milestones)..where((t) => t.projectId.equals(id)))
        .go();

    // Finance — lines reference budgets/snapshots + categories, so
    // clear lines first; audit log is replaced wholesale (it rides in
    // the blob).
    await (db.delete(db.budgetLines)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.projectBudgets)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.forecastLines)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.forecastSnapshots)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.actualLines)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.costCategories)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.categoryMerges)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.fundingApprovals)..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.contingencyMovements)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.programmeFinanceSettings)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.receivedAllocations)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.financialAuditLog)
          ..where((t) => t.projectId.equals(id)))
        .go();

    // Playbook attachment — progress rows reference the attachment row, so
    // clear them first. Only the per-project rows are cleared: the catalog
    // tables (organisations/playbooks/stages/templates) are shared across
    // projects and stay upsert-only, so a detach on the source device
    // propagates without nuking another project's playbook.
    final projectPlaybookIds = await (db.select(db.projectPlaybooks)
          ..where((t) => t.projectId.equals(id)))
        .map((p) => p.id)
        .get();
    for (final ppid in projectPlaybookIds) {
      await (db.delete(db.projectStageProgresses)
            ..where((t) => t.projectPlaybookId.equals(ppid)))
          .go();
    }
    await (db.delete(db.projectPlaybooks)..where((t) => t.projectId.equals(id)))
        .go();

    // People — profiles/roles first (FK to persons), then persons
    final personIds = await (db.select(db.persons)
          ..where((t) => t.projectId.equals(id)))
        .map((p) => p.id)
        .get();
    for (final pid in personIds) {
      await (db.delete(db.stakeholderProfiles)
            ..where((t) => t.personId.equals(pid)))
          .go();
      await (db.delete(db.colleagueProfiles)
            ..where((t) => t.personId.equals(pid)))
          .go();
    }
    await (db.delete(db.stakeholderRoles)
          ..where((t) => t.projectId.equals(id)))
        .go();
    await (db.delete(db.teamRoles)..where((t) => t.projectId.equals(id))).go();
    await (db.delete(db.persons)..where((t) => t.projectId.equals(id))).go();
  }
}
