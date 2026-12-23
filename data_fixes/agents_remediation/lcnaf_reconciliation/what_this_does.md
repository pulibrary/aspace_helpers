# Agent reconciliation

Profiles every ArchivesSpace agent and reports what the agreed cleanup rules would do to
each one (phase 1, read-only). It then applies the automatic part (phase 2, the write
scripts below). The rules and the decisions behind them are in `PLAN.md`. This file covers how the code works and the traps found while
building it.

For a production run, follow `PRODUCTION_RUNBOOK.md`.

The design follows the LCSH subject pipeline in
`../../subject_remediation/lcsh_reconciliation/` and reuses its connection guard, normalizer,
`AgentBuilder` and hold list.

## Running it

```bash
source <(grep '^export ASPACE_' ~/.bash_profile)    # your own account, never alma_admin
export LCSH_ENVIRONMENT=staging                     # or production; no default
cd data_fixes/agents_remediation/lcnaf_reconciliation

bundle exec ruby get_agents_full.rb                 # ~1 min, every agent via /search
caffeinate -i bundle exec ruby resolve_authorities.rb > resolve.log 2>&1 &   # Wikidata + LC, cached
bundle exec ruby classify_agents.rb                 # seconds
bundle exec ruby plan_agent_merges.rb               # counts links for grouped agents (read-only)
/usr/bin/python3 build_report.py staging            # the workbook
```

`resolve_authorities.rb` takes `--offline` (cache only) and `--only=wikidata|lc`. Its caches
in `authority_cache/` are keyed by VIAF id, LCCN or label, not by ArchivesSpace URI, so they
carry over from staging to production unchanged.

## Stages

| script | does | output |
|---|---|---|
| `get_agents_full.rb` | Every agent from `/search` (the indexed `json`, 250 a page), skipping staff-user agents | `agents_full.jsonl` + dated snapshot, `agents_full.csv` |
| `resolve_authorities.rb` | VIAF id → Wikidata → LCCN; LC MADS records; exact LCNAF label lookups | `authority_cache/*.json` |
| `classify_agents.rb` | One row per agent: categories, authority action (`auto`/`review`), structural proposal, final name, proposed identifiers | `agents_classified.csv`, `category_counts.csv` |
| `plan_agent_merges.rb` | Groups duplicates on the post-fix state, picks survivors, counts links | `agent_merge_plan.csv` |
| `build_report.py` | Summary plus one tab per category | `agents_report_<env>_<date>.xlsx` |

## How an agent is matched to LC

In order. The first route that applies is the only one tried.

1. **LC id in `authority_id`** (`lc_id`): fetch that record.
2. **VIAF id** (`viaf_wikidata`): Wikidata maps VIAF (P214) to LCNAF (P244). Exactly one
   LCCN is required; several go on hold.
3. **VIAF id that Wikidata can't map** (`viaf_name`): exact LCNAF authorized-label lookup.
4. **No id** (`label`): exact LCNAF authorized-label lookup.

Whatever the route, the LC record must pass before it is used:

- not undifferentiated
- not a name/title record
- has a 1XX marcKey
- its type matches the agent: 100 for a person, 100 with first indicator 3 for a family,
  110/111 for a corporate body, or 151 for a jurisdiction such as "France"
- not deprecated, unless there is a single `useInstead`, which is followed once

A record that fails becomes a hold, with its reason recorded.

When a corporate agent adopts its LC heading, ArchivesSpace's `conference_meeting` flag is
set for a 111 (meeting) and `jurisdiction` for a 151 (place as a body), decided
2026-11-09. On production that is 26 meetings and 35 jurisdictions. Other agents keep
their flags.

The name is rebuilt from the marcKey by `AgentBuilder`, the same code that created the
subject-conversion agents. Dates go to the name's `dates` field, so the title reads
"Burr, Aaron, 1756-1836", the LC form.

## Context check for undated personal names

An exact name match to LCNAF proves only that the strings agree. Take "Segre, D.": LC's
record is a radiologist in Milan (from *Basic concepts in diagnostic imaging*, 1990).
Our D. Segre spoke on Israeli political society at the Council on Foreign Relations, and
is probably our other agent "Segre, Dan V. (Avni)". The match would have attached the
wrong LC id while leaving the heading text unchanged, the hardest kind of error to spot
later.

So every undated personal name matched on the name alone (`viaf_name` or `label` route)
is checked against context before it can switch:

1. `gather_context.rb` (read-only) collects two sides for each match:
   - our side: up to three linked records per agent, with title, date, role, scope,
     biographical and abstract notes, plus the collection's title and notes
   - LC's side: the source citations that justify the heading (LC's 670s), variants,
     and the dates, occupations and places on the RWO

   Output: `context_evidence.jsonl`.
2. `context_batches.rb` writes the evidence as readable blocks, ~320 per file, into
   `context_review/batch_NN.txt`.
3. Each batch is judged by Claude, `same` / `different` / `unclear`, with a reason of at
   most 20 words. Results go to `context_review/verdicts_NN.csv`. The instructions
   required positive corroboration for `same`, such as a shared field, era, place or
   publication, or our record being one of LC's cited sources.
4. `classify_agents.rb` reads the verdicts. Only `same` keeps the switch automatic. Every
   other match goes to review with `review_reason` set to `context_different`,
   `context_unclear` or `context_not_checked`.

These verdicts are model judgements, so spot-check the `context_check` tab before
relying on them. They are keyed by agent URI, which is the same on staging and
production for agents that existed at the last staging refresh.

## Staging run, 2026-10-14 (report only)

29,657 agents (103 staff-user agents excluded). Workbook: `agents_report_staging_20261014.xlsx`.

| authority action | mode | agents |
|---|---|---:|
| `viaf_to_lcnaf` (7,939 via Wikidata, the rest by exact LCNAF name) | auto | 10,008 |
| `viaf_to_lcnaf`: dissimilar LC name, conflicting dates, or context not "same" | review | 713 |
| `lcnaf_to_local`: wrong or missing source, no usable LCNAF match | auto | 8,174 |
| `lcnaf_confirmed`: wrong or missing source, exact LCNAF match | auto | 301 |
| `lcnaf_confirmed`: context not "same" | review | 248 |
| `lc_match_available`: local name with an exact LCNAF match | review | 803 |
| `viaf_normalize` | auto | 223 |
| `lc_rebuild` (71 already in LC form) | auto | 75 |
| `lc_form_differs` | review | 4 |
| no authority change | | 9,108 |

- **Holds:** 297 undifferentiated LC records, 219 type mismatches, 59 Wikidata items with
  several LC ids, and 38 name/title records. A corporate agent whose LC record is a 100 is
  usually our own mistyped agent.
- **Structural fixes without an LC match:** 4,518 applied automatically, 2,219 left for
  review. The review rows include 548 person records that name several people ("Nicolas
  Abraham And Maria Torok") and 166 names containing HTML entities (`&amp;`). The
  entities are decoded automatically.
- **Context check:** 1,805 undated personal-name matches. 923 were judged same, 410
  different and 472 unclear.
- **Merges:** 342 groups. 230 are automatic and merge away 235 agents. 13 of those have a
  record linking to more than one member, which needs a role check before merging. 111
  groups are for review, 104 of them differing only in dates.
- **Name changes:** after the automatic fixes, 17,103 agents have a different name.

## Phase 2: writing

All four write scripts are dry runs unless given `--apply`. They also share these
safeguards:

- they refuse the wrong host (`LCSH_ENVIRONMENT`)
- they skip anything on `hold_list.csv`
- they re-read each record live before writing
- they write a timestamped log (`*_log_<stamp>.csv`, with `_DRYRUN` on dry runs)

`--limit=N`, `--threads=N` and `--uris=a,b` narrow a run.

```bash
bundle exec ruby add_identifier_types.rb --apply     # isni, wikidata, orcid on identifier_type
bundle exec ruby apply_agent_merges.rb --apply       # automatic groups only
caffeinate -i bundle exec ruby apply_agent_updates.rb --apply --threads=4 > apply_updates_run.out 2>&1 &
bundle exec ruby delete_unlinked_agents.rb --apply   # last: merges can leave or remove orphans
bundle exec ruby get_agents_full.rb                  # after export -- wait for the indexer first
/usr/bin/python3 build_qa_workbook.py <before.jsonl> <after.jsonl> <env> <YYYYMMDD>
```

- **Merges** skip a group only when one record links two members with the same role *and*
  the links differ in relator, title or terms. Identical links collapse into one,
  losing nothing.
- **Duplicate grouping** also uses identity by id. Agents whose LC record was reached by id
  (an LC id, or VIAF through Wikidata) group together even if one switch went to review
  and their final ids differ. Example: "Trump, Donald J." kept its VIAF id while "Trump,
  Donald, 1946-" took the LC id that Wikidata maps that VIAF id to.
- **Updates** skip an agent whose name or authority id changed since the export. Each
  updated agent gets a maintenance-history entry listing what changed.
- **Deletes** recheck links live and never touch an agent that represents a repository.

### Staging run, 2026-10-14

Before export: `agents_full_staging_20261014_0952.jsonl`. After export:
`agents_full_staging_20261014_1727.jsonl`. QA workbook:
`agents_remediation_staging_QA_20261014.xlsx`.

| | agents |
|---|---:|
| updated | 28,809 |
| merged into a duplicate (225 groups; 5 skipped for same-role links) | 230 |
| deleted as unlinked (34 skipped: merged away or newly linked; 7 repository agents refused) | 604 |
| update refused by ArchivesSpace (duplicates the rules did not merge; review) | 14 |
| second pass the same evening: 5 more merges (Trump, Lacoue-Labarthe, Kitto, Depts. of Geology and Biology) after the two fixes above; Feng held, its links differ in relator | 5 |

**Convergence pass, evening 2026-10-14:** 61 more agents. 41 corporate names matched
LCNAF exactly once `&amp;` was decoded ("Doubleday, Doran & Company"). 15 meetings and
conferences got back the date and place the first pass had dropped. 3 personal names
gained LC's dates, plus small source and id fixes. A re-check afterwards found only the 11
refused duplicates still pending.

**Rules pass, 2026-10-15:** 2,674 agents had a vocabulary name (`lcsh`, `lcnaf`, `viaf`)
in Rules, which was cleared. 2 more were refused: subject-style Princeton agents whose
twin becomes identical. The classifier now carries `final_rules` for every agent, and the
verifier checks it.

Verified after the run: every remaining agent's name parts, source, authority id, record
ids and entity ids equal the planned final state, except the 14 refused updates.

## Production run, 2026-11-09

Everything is archived in `run_20261109_production/`:
- before snapshot `agents_full_production_20261109_0724.jsonl` (29,674 agents)
- after snapshot `agents_full_production_20261109_1212.jsonl` (29,348)
- QA workbook `agents_remediation_production_QA_20261109.xlsx`

| | agents |
|---|---:|
| updated | 29,338 |
| merged into a duplicate (233 groups, Feng by explicit override) | 238 |
| deleted as unlinked (8 repository agents and 30 others skipped) | 88 |
| update refused (subject-style agents and review duplicates) | 10 |

End state:
- every agent has an `NjP-` Record ID
- 10,090 agents have ISNI and/or Wikidata Entity IDs
- 26 meetings and 35 jurisdictions are flagged
- sources: local 17,343, lcnaf 10,593, viaf 1,397
- vocabulary Rules remain only on the refused agents

`verify_end_state.rb` explains every difference from the plan by a refused update.

Changes made on the day:
- VIAF ids in `/en/viaf/` form are now parsed
- the LC and Wikidata caches were refreshed (October copies kept)
- corporate flags added
- tidy is now idempotent (fixed for "Scholz-Hildburghausen, . . .")

## Local names with an exact LCNAF match (production, 2026-11-09)

809 local agents matched an LCNAF heading exactly. 222 adopted it:
- 73 corporate bodies
- 64 persons whose dates matched
- 85 undated persons with a "same" context verdict

The other 587 undated names stay local and are listed for review: 212 judged "different",
375 "unclear". Local-created agents often link to a single record, so there is less
context and many more "unclear" verdicts than for the VIAF names. The action is
`local_to_lcnaf`.

## Afternoon passes (production, 2026-11-09)

- **Rule-based structure (613 agents).**
  - 98 persons split as Surname / Forename, with `suffix` (Jr., III), `title` (Sir, Dr,
    comte) and `dates` set from the run-on name.
  - 515 corporate names split at a parent body that exists as its own agent
    ("Princeton University. Dept. of Religion" → primary + subordinate).
  - Persons whose names look corporate are left alone ("Great Britain. Parliament, 1917").
- **Dated LC headings (52 agents).** `find_dated_lc.rb` searches LCNAF for same-name headings
  with dates that fit our records' years, for matches judged "different". 123 had exactly
  one fitting candidate; 52 were confirmed by context and adopted (route `dated_search`).
  An example is "Roosevelt, Theodore" → Theodore Roosevelt Jr., 1887-1944.
- **Wrong lcnaf source, different person (147).** Set to local, per the wrong-source rule.
- **Bug repaired (217 agents).** The classifier had added the LCCN of an unconfirmed name
  match as a secondary Record ID for wrongly sourced `lcnaf` names. An LCCN is now recorded
  only for an adopted LC record or the agent's own LC id, and the 217 wrong ids were removed.
- **Bug caught before merging.** The comparison heading left out `suffix`, so after the
  suffix split "Rockefeller, John D." and "Rockefeller, John D., Jr." looked identical.
  Fixed before any merge ran.
- **Duplicate pairs (39 merged).** 3 automatic, plus 36 of 57 pairs (one agent with an LC id)
  judged "same" from their records (`gather_pairs.rb`, `approved_pair_merges.csv`).

- **Derrida library agents (670 deleted, evening).** Review agents linked only to RBD1
  and RBD1.1 (repo 6, `/resources/1720` and `/1719`) were deleted by decision, using
  `delete_collection_agents.rb`. It re-checks live that every link is inside the given
  collections, removes the agent's links from those records (855 records), then deletes
  the agent. 483 of them were several-people-in-one names from the book catalogue.

- **Orphaned agents (516 deleted, evening).** The morning export had shown these agents as
  linked, but the index was stale: agents' index entries are not refreshed when a linked
  record is deleted. All were LAE (repo 8) authors created in 2021 whose finding aids had
  been deleted, and all had already been found unlinked on staging in October. Re-saving
  every agent during the update pass refreshed the index. 146 were on the review list;
  a sweep over every agent found 370 more. None are staff-user agents.
- **Lesson.** `linked_agent_roles` in the search index can be stale. The delete scripts
  always re-check links live, and a full sweep is worth running after any pass that
  re-saves agents.

- **Wrong agent types (159 recreated, evening).** These were agents whose LC record is the other type.
  `plan_type_change.rb` builds the new agent: LC's heading if identity rests on an id (or
  a dated heading or a corporate name), or our own name when it rests only on an undated
  name match. `apply_type_change.rb` creates it, moves every link (role, relator and terms
  kept), deletes the old agent, then sets the Record IDs.

  The result was 93 corporate → person, 64 person → corporate, and 2 families (one to each). 348 records
  were re-pointed, all verified live. 5 went to review: single-word or non-personal names
  matched only by name ("Gamma", "France").

  Trap: ArchivesSpace's agent matching crashes when a new agent carries the same authority
  id as an existing agent of another type. Those 10 were created without the id, which was
  added after the old agent was deleted.

  A convergence pass afterwards applied 130 updates: 128 entity ids (ISNI/Wikidata) for the
  new agents, the conference_meeting flag for the Economic Conference of the Allies, and one
  name ("Woman's National Farm and Garden Association. Quarterly").

Final state: 28,103 agents. About 2,310 have something for a person., listed by category in the
production QA workbook.

## Subject-style agents (`plan_subject_style.rb`, `apply_subject_style.rb`)

Some agents are really subject headings ("Princeton University. Students.", "Levi-Strauss,
Claude -- Correspondence."). The pass handles them the way the subject pipeline's
Princeton conversion did:

1. **Plan (read-only).** For each subject-style agent:
   - **target:** the real agent named by the heading's first part
   - **terms:** the subdivisions, typed from `segment_decisions.csv` and the segment
     dictionary, using LC's labels
   - **review:** no single target agent, a subdivision that isn't established, or a
     non-subject link (terms don't apply there)

   Output: `subject_style_plan.csv`.
2. **Apply.** Re-point each subject link to the target, with the terms. The relator and
   any existing link terms are kept, and twins on one record collapse into a single link.
3. **`--delete`.** Delete the old agent, after the records themselves show no links left.

On production on 2026-11-09:
- 20 agents converted: 43 links re-pointed, 20 agents deleted.
- 23 left for a person. 13 are really subjects or works with no agent to point to; 5 are
  linked as creator; 3 are sub-bodies rather than subdivisions ("Princeton University --
  LGBT Center"); 1 has no agent for its main name.

The plan and logs are in `run_20261109_production/`.

## Traps

- **VIAF caps API use at 1,003 requests a day** (`x-ratelimit-limit-day`). Exceeding it
  returns 429 with a Retry-After of about ten hours. `justlinks.json` is gone, the cluster
  JSON needs `Accept: application/json`, and the data dumps answer 403. Wikidata's SPARQL
  endpoint replaced all of it, and it needs a User-Agent or it answers 403.
- **LC records list variant marcKeys too.** Taking the first one gave "type mismatch 400"
  on 102 agents; the code now prefers the 1XX.
- **The LC label endpoint matches variants.** It redirects to the authorized record, so a
  hit counts only when `X-PrefLabel` is exactly the form we asked for. This is the same
  lesson as the subject run's Chiapas bug.
- **Dates live in two places.** Agents created from the 2021 CPF migration keep dates in
  `dates_of_existence`, which ArchivesSpace appends as "(1865-1946)". Name `dates`
  produce ", 1865-1946". Label lookups use the LC form built from either, and never fall
  back to an undated form when the agent has dates.
- **Search beats `id_set` for the export.** It takes 70 seconds against about 3.5 hours,
  because agent records with CPF subrecords are slow to fetch in batches.
- **Search paging drifts while the index changes.** One export repeated two agents and
  dropped two others, and another missed 36 corporate bodies. `get_agents_full.rb` now
  de-duplicates, reconciles against `all_ids`, and fetches anything missing directly.
  Staff-user agents come from `/users`.
- **Wait for the indexer before an after-export.** An export three minutes after 1,000
  writes still showed the old values. Check a few records live against the index first.
- **Repository agents can't be deleted.** They have no links, but each repository's
  `agent_representation` points at one, and the database refuses the delete.
- **Entity ids only from an adopted LC record.** The first staging pass also took ISNI and
  Wikidata ids from LC matches that had gone to review, which gave 1,105 agents someone
  else's ISNI (e.g. Dean, Gordon). Fixed in the classifier, and repaired on staging by
  `repair_entity_ids.rb` (1,001 repaired; the rest had been deleted or merged).
- **Keep the VIAF record id when re-classifying.** Once an agent has switched, its VIAF id
  lives only in the secondary Record ID. A re-run would have dropped it if the classifier
  read the VIAF id from the authority id alone. The classifier now keeps an existing
  secondary VIAF id.
- **Meeting headings carry qualifiers in `$n $d $c`.** `AgentBuilder` (shared with the
  subject pipeline) ignores them, so the first staging pass rebuilt "Centennial Exhibition
  (1876 : Philadelphia, Pa.)" as plain "Centennial Exhibition" (15 meetings). `lc_parts` now
  maps them to `number`, `dates` and `location`, and the comparison heading includes them.
  ArchivesSpace displays the result as "Centennial Exhibition (1876) (Philadelphia, Pa.)".
- **Compare words regardless of order, and let LC add words.** "Jr." comes before the
  fuller form in our rebuilt heading and after it in LC's. An agent that already holds its
  LC id is rebuilt when LC's heading only adds words (dates, qualifiers). A different word,
  even a diacritic (Israel vs Israël), stays on review.
- **Look up Wikidata by the stored VIAF id too.** After a switch the VIAF id lives only in
  the secondary Record ID. Without this, a re-run would have removed valid ISNI and
  Wikidata ids from 636 agents (caught in the dry run).
- **Wait for the last agent written, not a sample.** After the Rules pass, an export taken
  once one early agent showed up in the index still had stale values for the last few
  hundred. Wait until the last URI in the update log is indexed with its new
  `system_mtime`, then a little longer.
- **Staging is not production.** On 2026-10-14 staging had 645 agents with no links,
  against production's 126. They are genuinely unlinked on staging (checked live), so
  test deletes there won't predict production.

## Production, 2026-11-10: before the hand-off

The review list started the day at 2,221 agents.

- **Taken off the list, no data change.** 497 agents whose context check said "different": they
  keep their own form (category `lc_checked_different`). 276 whose only LC match is an
  undifferentiated record: they stay local (`lc_undifferentiated_kept`). And dates in corporate
  names are no longer flagged ("Princeton University. Class of 1902" is normal).
- **Sort names (41).** Agents with the automatic sort name switched off now have it on again.
  `AgentUpdate` turns it on for every agent it updates.
- **Qualifiers (13).** "Miller, John Roberts, Class of 1863" and "Seligman, James B. '1912"
  become surname, forename and qualifier "Class of 1863"/"Class of 1912". A descriptive
  parenthetical with a year ("(Native American photographer, born 1946)") also moves to the
  qualifier. The name-plus-title-plus-year strings from LAE ("Bonino, María. Mujeres viejas,
  mujeres nuevas. 1988") are left for the archivists.
- **Name checks (47 adopted).** For VIAF→LC matches whose names differ, Claude judged each pair
  (`context_review/name_checks_20261110.csv`): 47 same, 12 different, 5 unclear. Only "same"
  adopts LC; the old form is kept as a variant. Pseudonym records (Blixen for Dinesen, Marcel
  Moore for Suzanne Malherbe) were not adopted.
- **Second context pass (52 adopted).** The 681 "unclear" matches were gathered again with
  `gather_context.rb --recheck` (8 linked records, collection dates, and Wikidata for the LC
  record) and judged again: 59 same, 22 different, 600 unclear. Seven "same" calls that rested only
  on era or genre were downgraded to unclear. Two wrong-source agents judged different became local.
- **Several LC ids from Wikidata.** The classifier now picks the one usable LC record whose name
  matches. Not run: id.loc.gov returned 502 all morning, and by user decision we stopped retrying rather than risk its bot wall. The 46 agents (and 16 unchecked contexts) stay on the review list; the rule applies on any future run of `resolve_authorities.rb` + `classify_agents.rb`.

The review list is 986 after these changes.
