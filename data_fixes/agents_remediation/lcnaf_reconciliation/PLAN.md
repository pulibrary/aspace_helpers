# Agent records cleanup — plan

Follows the LCSH subject reconciliation
(`data_fixes/subject_remediation/lcsh_reconciliation/`), which finished on production on
2026-10-09/10. The target now is the ~29,800 agent records. Four problem areas are in
scope: duplicates, LCNAF reconciliation, malformed names and unused agents.

**Phase 1 is report-only.** Nothing is written to ArchivesSpace until the report has been
read and it has been decided what to automate.

## State of production, 2026-10-13

This is a read-only profile of every agent. The data was pulled through `/search`, using
the `json` field at 250 per page, which took **70 seconds**. Per-record `id_set` batches
ran at ~145 records a minute (~3.5 h), so the export should use search. Search results
reflect the index, so any later write must re-read the live record first.

| | |
|---|---:|
| people / corporate / families / software | 25,347 / 4,179 / 241 / 1 |
| staff-user agents (`is_user`, excluded) | 103 |
| created by `admin` in 2021 (the CPF/OpenRefine migration) | 25,469 |
| agents with more than one name form | 5 |

The figures below are heuristic first counts, to size the work. The classifier will
refine them.

### Authority (LCNAF)

Counts are for the authorized name.

- Name sources: viaf 11,439, lcnaf 8,618, local 9,403, nil 197, lcsh 7. `lcsh` is the
  wrong vocabulary for a name.
- **8,430 `lcnaf` names have no authority_id.** In a 40-name live probe only 8 resolved
  as an LCNAF label, so many of these are probably local names mislabelled as `lcnaf`.
- There are 11,443 VIAF ids, of which 262 are malformed: leading or trailing spaces, a
  missing `/viaf/`, a `#fragment`, or a pasted VIAF *search URL*.
- 34 of 40 VIAF-sourced names in the probe resolved in LCNAF, so VIAF names are the main
  route to real LC ids. See "VIAF names become LCNAF names" for how the match is made.
- 29 authority ids are shared by 58 agents. These are certain duplicates.
- `rules` is nil on 11,712 agents.
- Only 6,731 agents have `dates_of_existence`.
- 803 agents have no `maintenance_status`.

### Malformed names

- **Inverted run-ons:** 10,251 persons have the whole inverted name in `primary_name`,
  with `rest_of_name` empty ("Tibbetts, Alice Davis"). This shows up in EAD and MARC name
  parts and in sorting.
- **Trailing punctuation:** 1,479 names end in `.` or `,`. This is an import artefact, as
  it was for subjects.
- **Whitespace:** 150 names have leading, trailing or doubled spaces.
- **Dates inside name parts:** 441 names ("Azzawi, Dia, 1939 "). 59 of these persons have
  no structured date at all.
- **Subordinate run-ons:** 910 corporate names have subordinate bodies run into
  `primary_name` ("Princeton University. Dept. of Astrophysical Sciences.").
- **Subject subdivisions in the name:** at least 22 ("Levi-Strauss, Claude --
  Correspondence.", "Princeton University--Athletics."). Another 66 Princeton University
  agents look subject-derived (Students, Faculty, Athletics…).
- **Wrong type:**
  - About 58 persons look corporate (American Defense Society).
  - Some families are typed as persons, the same case `../person2new_family_agent.rb`
    fixed in 2023.
  - 5 families are not families ("Thomas Houseworth & Co.").
  - 2 names exist as both a person and a corporate body (Coop Himmelblau).

### Duplicates

- **Exact duplicates:** 223 groups (458 agents) collide on title once case, punctuation
  and diacritics are folded. 221 of these groups are the same type. 448 of the 458 agents
  are linked to records, so these are merges, not deletes.
- **Differ only in dates:** 51 more groups, such as "Wallach, John." beside "Wallach, John
  (1943-2002)". A person has to judge these, because some really are different people
  (James W. Alexander, 1804–1859 and 1839–1915).
- **Princeton University:** 126 of the groups are Princeton University sub-bodies and
  class years. There are 792 Princeton University agents in all.

### Unused

- Only 126 agents have no links (86 people, 40 corporate), and none of them has related
  agents.
- 8,993 agents are linked only to unpublished records. That is useful to know but not a
  cleanup target.

### Identifiers

Record ID and Entity ID were filled in 2023 by `../../populate_CPF/populate_CPF.rb`. It
upper-cases the title, strips everything that is not a letter, and appends the digits of
the authority_id. "Smith, Logan Pearsall (1865-1946)" with VIAF 54167307 becomes
`SMITHLOGANPEARSALL54167307`.

- **Record ID** (`agent_record_identifiers`): 28,863 agents have exactly one, marked
  primary. `identifier_type` is never set.
  - Source: viaf 11,423, local 9,155, lcnaf 8,281, lcsh 6. The source is copied from the
    name source, not from where the identifier came from.
  - **148 values are shared by 510 agents.** "WATTSJOHN" and "ANDERSONROBERT" collide
    between different people, and "VERHEULKEES164434840" twice is a real duplicate.
  - Lengths run up to 186 characters. Non-Latin letters survive, so ID shapes are mixed.
  - **800 agents have no Record ID.** 796 of them were created after 2021, because the
    2023 script was a one-off and nothing fills the field for new agents.
- **Entity ID** (`agent_identifiers`): identical to the Record ID on 28,840 agents, so it
  adds nothing. 804 agents have none. `identifier_type` is never set.
- **Authority ID** (`names[].authority_id`): VIAF ids are stored as URIs, mostly
  canonical (11,181 of 11,443). LC ids are almost never present: 64 id.loc.gov URIs and 2
  bare LCCNs.

Because the Record ID is built from the name, every name this cleanup corrects would
leave a stale Record ID behind, or force a new one. That is a change to an identifier,
which is exactly what an identifier shouldn't do.

Enumerations on production: Record ID source uses `name_source` (local, nad, ulan, viaf,
lcnaf, lcsh, snac). Entity ID `identifier_type` is `loc, lac, local, other_unmapped`.
That enumeration is editable.

## VIAF names become LCNAF names

When a VIAF-sourced name resolves to an LCNAF record, use the LCNAF name.

- **How the match is made.** VIAF allows only 1,003 API requests a day per client (found
  2026-10-14, `x-ratelimit-limit-day: 1003`), so asking VIAF for 11,400 clusters is not
  practical. Decided 2026-10-14:
  1. **By id, through Wikidata.** Wikidata's VIAF id (P214) and LCNAF id (P244) map one
     to the other. One SPARQL query per 150 ids covers all VIAF ids in about two minutes.
     On staging, 8,033 of 11,395 VIAF ids map to exactly one LC id.
  2. **Otherwise, by an exact LCNAF name match**, applied automatically. Only LC's
     authorized label counts, never a variant, and the same holds as below still apply.
     Dates are part of the label, so a dated name never matches an undated LC record.
- **What the agent gets:**
  - The authorized name is rebuilt from the LC record's `bflc:marcKey`, using
    `AgentBuilder`'s subfield mapping (`$a $b $q $d`, plus `$c` titles). Building it from
    the subfields also fixes the inverted run-on and dates-in-name problems for those
    agents.
  - `source: lcnaf`, `rules: rda`, and `authority_id` set to the LC URI.
  - The VIAF id is kept as a secondary Record ID (see below), so nothing is lost.
  - The old VIAF form is kept as an unauthorized name form, so searches on it still find
    the agent.
- **Hold for review rather than adopt when:**
  - the Wikidata item links to more than one LC id
  - the LC record is undifferentiated (one record for several people)
  - the LC record is deprecated and has no single replacement
  - the LC record's type disagrees with the agent's type (a VIAF person whose LC record
    is a 110)
- **Sizing.** The 2026-10-13 probe resolved 34 of 40 VIAF names in LCNAF. Expect most of
  the 11,439 VIAF-sourced agents to change, so this is the largest single change in the
  project. Phase 1 reports it as before/after pairs, and the volume is a reason to look at
  a sample before deciding.
- **Unchanged:** MARC export still codes these as LC headings with no `$2`, now
  truthfully.

## Identifier scheme

Agreed 2026-10-14. Give each field one job:

| field | holds | example |
|---|---|---|
| **Authority ID** (`names[].authority_id`) | The URI of the authority record that controls *this name form*: LCNAF if there is one, otherwise VIAF, otherwise empty | `http://id.loc.gov/authorities/names/n79021164` |
| **Record ID**, primary (`agent_record_identifiers`, `primary_identifier: true`, source `local`) | Our own identifier for *this description*. Stable, unique and opaque, derived from the ArchivesSpace record, never from the name | `NjP-person-11639` |
| **Record ID**, secondary (`primary_identifier: false`) | Every external *record* describing the same entity, one row each, source set to the vocabulary, value the bare id | lcnaf `n79021164`, viaf `54167307` |
| **Entity ID** (`agent_identifiers`) | Identifiers for the *entity itself* rather than for anyone's record about it: ISNI, Wikidata, ORCID. Left empty when unknown | wikidata `Q123456`, isni `0000 0001 2138 9876` |

Why this scheme:

- **Record ID primary.** This is EAC-CPF `recordId`: the maintaining agency's identifier
  for its own description.
  - Derived from type and database id, it never collides and never has to change when
    the name is corrected.
  - It can be generated for the 800 agents that lack one, and by a periodic job for every
    new agent. Today new agents get nothing.
  - It is still human-readable, in the sense that matters: it tells you which record to
    open. The name is better read from the name.
  - A merge keeps the survivor's Record ID, and the absorbed records' ids disappear with
    them. They are not kept as secondary Record IDs (decided 2026-10-14). This may be
    revisited for ongoing data hygiene.
- **Record ID secondary.** This is EAC-CPF `otherRecordId`. It is the one place that can
  list *all* the matched authority records. `authority_id` can hold only one, so when a
  VIAF name becomes an LCNAF name the VIAF id moves here instead of being dropped.
- **Entity ID.** This is EAC-CPF `entityId`. Persistent identifiers for the person or body
  belong here.
  - ISNI and Wikidata come from the same Wikidata query by VIAF id, and from the LC
    record itself (`identifiesRWO` ISNI, `hasCloseExternalAuthority` Wikidata), so filling
    them costs no extra lookups.
  - It needs `isni`, `wikidata` and `orcid` added to the `identifier_type` enumeration.
  - The current copies of the Record ID are cleared rather than migrated.
- **Authority ID** stays the single "controlled by" link, and its source matches the name
  source.
  - Use the canonical URI form for both vocabularies, since VIAF is already stored that
    way, so every value can be followed with a click.
  - LC's canonical form is `http://`. VIAF's is `https://viaf.org/viaf/<n>`.
  - The 262 malformed VIAF values are normalized, and a pasted search URL is dropped and
    reported.

To check before phase 2 writes anything:

- what reads these fields downstream: lib_jobs' aspace2alma MARC export (`$0`),
  Pulfalight indexing of `authfilenumber`, and ArchivesSpace's EAC-CPF and EAD exporters
- whether any of them rely on the old name-based Record ID

## Phase 2 rules (decided 2026-10-14)

Phase 1 still writes nothing. These rules decide what the report labels as automatic and
what it labels as review.

### Wrong or missing name source

This covers the 8,430 `lcnaf` names with no id, the 7 `lcsh` names and the 197 with no
source. Check each in order:

1. **Exact LCNAF label match:** it really is lcnaf. Fill `authority_id` with the LC URI
   and add the secondary Record ID.
2. **Otherwise:** set source `local`, with no `authority_id`.

The VIAF name search planned here was dropped on 2026-10-14 because of VIAF's daily
cap. It can come back later as ongoing hygiene.

### Rules

Decided 2026-10-15. Rules (the name's descriptive conventions) is set to `rda` when an
agent adopts its LCNAF form. Where Rules holds a vocabulary name instead of a cataloguing
standard (`lcsh`, `lcnaf`, `viaf`), it is cleared: we don't know which conventions those
names follow. It is "cleared for now", and may be revisited, e.g. to set `dacs` or `local`.
On staging this was 2,679 agents.

### Local names with an exact LCNAF match

Decided 2026-11-09: local is the default for new agents, not a choice, so a local name
with an exact LCNAF match adopts the LC heading, under the same rules as VIAF names:
- corporate bodies and dated personal names adopt automatically
- undated personal names adopt only on a "same" context verdict

### Corporate flags

Decided 2026-11-09. A corporate agent that adopts its LC heading gets `conference_meeting`
for a 111 heading and `jurisdiction` for a 151 heading.

### Merges

Survivor, authority first: LC id → VIAF id → most linked → oldest.

| group | treatment |
|---|---|
| Shared authority id (29 ids, 58 agents) | **auto**, unless the names clearly disagree, which usually means a mistyped id; those go to review |
| Same name (exact match key), same type, no conflicting authority ids | **auto** |
| Same name but *different* LC/VIAF ids | review: probably different people |
| Names differ only in dates (51 groups) | review |
| Different agent types (Coop Himmelblau) | review |
| Subject-derived Princeton University agents ("--Athletics") | not a merge. Re-point to `/agents/corporate_entities/1942` with the subdivisions as terms, as in the 6th subject pass |

Before any merge, flag groups where one record links to two members with the same role.
ArchivesSpace collapses those links and drops the terms on the lost one.

### Structural fixes

| fix | treatment |
|---|---|
| Trailing punctuation and whitespace (1,479 / 150) | **auto**. Keep `Jr.`, `Sr.`, initials and other abbreviations |
| Rebuild from the LC record wherever an agent matches LC: name parts, dates, subordinate bodies, from the marcKey subfields | **auto** |
| Inverted run-on with exactly one comma ("Tibbetts, Alice Davis" → primary "Tibbetts", rest "Alice Davis") | **auto** |
| Inverted run-on with more than one comma ("Flavelle, Joseph Wesley, Sir, bart.") | review |
| Corporate subordinate run-on with no LC match (fragile on "Dept.", "U.S.") | review |
| Dates in name, no LC match | review |
| Wrong agent type, subject subdivisions in names, manual sort names | review |

### Unused agents (126)

Delete them.

- Re-read each one live first, because the index lags.
- Confirm there are no links of any kind: records, events, rights statements, related
  agents and users. The index's `linked_agent_roles` showed only creator/subject/source,
  so event links may not be counted there.
- Run deletion last, behind a separate `--delete` flag. Merges can leave new orphans, so
  re-plan first.

### Order of operations

Fixes and rebuilds change names and expose more duplicates, as normalization did for
subjects. The order is:

1. resolve
2. rebuild names and fix sources
3. plan merges on the post-fix state
4. merge
5. apply fixes and identifiers
6. converge
7. delete orphans

## Approach

Mirror the subject pipeline's stage scripts, and reuse its parts instead of copying them:

| reuse | from `../../subject_remediation/lcsh_reconciliation/` |
|---|---|
| `ASpaceConnection`: personal-account and host guards, `LCSH_ENVIRONMENT` | `aspace_connection.rb` |
| `SubjectNormalizer.match_key` / `tidy_term` for duplicate keys and punctuation | `subject_normalizer.rb` |
| `LcnafLookup`: exact-label hits only, disk cache, 0.25 s throttle | `lcnaf_lookup.rb` |
| Componentising LC names from the MARC key (`$a $b $q $d`) | `agent_builder.rb` |
| Survivor ranking pattern | `duplicate_detector.rb` |
| Hold list | `hold_list.rb` |

Load these with `require_relative`. Keep `LCSH_ENVIRONMENT` as the switch for now, so the
guard behaves the same in both pipelines.

### Stage scripts (all read-only)

1. **`get_agents_full.rb`**
   - Exports through `/search` to `agents_full.jsonl`, which is the raw snapshot, plus a
     flattened `agents_full.csv`.
   - Keeps a dated copy of each export.
   - Excludes `is_user` agents and software.
2. **`resolve_authorities.rb`** resolves each agent to an LC record. Results are cached,
   and `--offline` uses the cache only.
   - **VIAF id:** Wikidata gives the LC id by id (P214 → P244), plus ISNI and the
     Wikidata item for the Entity ID. If there's no LC id, an exact LCNAF label lookup
     follows.
   - **LC id or URI present:** fetch the MADS record and read `authoritativeLabel` and
     `bflc:marcKey`. Note whether the form is current, or deprecated
     (`hasEarlierEstablishedForm`).
   - **No id:** exact LCNAF label lookup on an LC-formatted heading ("Smith, Logan
     Pearsall, 1865-1946"). Only exact hits count. This is the lesson from the subject
     run's Chiapas bug.
   - Writes `authority_dictionary.csv`.
   - There is no LCNAF bulk download, because the names file is very large. The cached
     lookups should cover 30k names in about 2 h on the first run.
3. **`classify_agents.rb`** writes one row per agent, with a list of categories and the
   evidence for each.
   - **structural:** `inverted_runon`, `trailing_punct`, `whitespace`, `dates_in_name`,
     `subordinate_runon`, `subject_subdivision_in_name`, `sort_name_manual`
   - **type:** `looks_corporate`, `looks_family`, `family_not_family`
   - **authority:** `malformed_viaf`, `lcnaf_confirmed`, `lcnaf_to_viaf`, `lcnaf_to_local`
     (also used for `lcsh` and empty sources), `lc_match_available`, `lc_form_differs`,
     `shared_authority_id`.
     `lc_form_differs` covers variant and superseded forms. Those are vocabulary changes
     and are never automated.
   - **VIAF to LCNAF:** `viaf_to_lcnaf` (adopt the LC form), `viaf_to_lcnaf_hold` (one of
     the hold conditions above, with the reason)
   - **identifiers:** `record_id_missing`, `record_id_collision`, `record_id_name_based`,
     `entity_id_copy`, `authority_id_noncanonical`, `authority_source_mismatch`. Each row
     also carries the proposed Authority ID, Record IDs and Entity IDs under the scheme
     above.
   - **usage:** `unlinked`
   - For each structural problem it also proposes the corrected form, from the LC marcKey
     when there is a match. The report then shows what a fix would look like.
   - Every proposed change is marked `auto` or `review`, using the phase 2 rules above.
4. **`plan_agent_merges.rb`** groups agents in three ways:
   - (a) a shared authority id
   - (b) an exact match key
   - (c) a match key with dates removed. These groups are for review only.

   It plans on the post-fix names, picks survivors by the authority-first rule, marks each
   group `auto` or `review` per the phase 2 rules, and flags groups whose links would
   collapse. Output: `agent_merge_plan.csv`.
5. **`build_report.rb`** produces an xlsx workbook.
   - A summary tab gives counts per category.
   - Each category then has its own tab: URI, current name parts, proposed form, LC/VIAF
     ids, link counts and roles, and a staff-UI link for spot checks.
   - A `viaf_to_lcnaf` tab shows the current VIAF form beside the LC form. A sample of it
     is what the adopt decision should be based on.
   - An `identifiers` tab shows current versus proposed values for the three fields.

`what_this_does.md` records the design and the findings as the work goes, in the same
format as the subject pipeline. A `PRODUCTION_RUNBOOK.md` comes with phase 2.

## Out of scope for phase 1

No POST, merge or delete. Still open after the report:

- confirming the VIAF to LCNAF switch after seeing a sample of the `viaf_to_lcnaf` tab
- working through the review rows

## Things to settle while building

- **Merges collapse links.** An agent merge (`/merge_requests/agent`) collapses multiple
  links from one record to the same agent and role. This was learned on 2026-10-09. The
  merge plan should flag any record that links to two members of the same group.
- **Subject-derived Princeton University agents** ("Princeton University--Athletics")
  probably follow the pattern from the 6th subject pass: re-point to
  `/agents/corporate_entities/1942` and carry the subdivisions as terms.
- **VIAF headings in MARC export.** MARC export codes VIAF headings as LC on purpose, to
  avoid OCLC validation errors. A change from VIAF to LC must not break that.

## Verification

- **Specs** go in `spec/data_fixes/agents_remediation/`, with real records as fixtures,
  following the pattern of `agent_builder_spec.rb`. They cover the classifier categories,
  the LC-form builder, duplicate-key grouping, the VIAF id normaliser, the VIAF-to-LC hold
  rules and the identifier builder.
- **Totals reconcile:** every non-user agent appears exactly once in the classifier
  output, and each category count lands near the 2026-10-13 figures above.
- **Spot checks:** about 20 rows per category, checked against the live staff UI, before
  the report is called done.
- **Read-only:** `system_mtime` is unchanged on a sample of production agents.
