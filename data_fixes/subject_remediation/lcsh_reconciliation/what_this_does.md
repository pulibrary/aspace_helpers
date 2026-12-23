# LCSH subject-heading reconciliation

Splits legacy stringy subject headings into correctly typed ArchivesSpace terms, and
diagnoses the ones that do not validate against the Library of Congress authority
files.

The 2022–2024 rounds in the parent directory attacked specific slices with hardcoded
term lists — 34 genre terms in `fix_subfield_v.rb`, a century regex in
`fix_subfield_y.rb`, a hand-built spreadsheet for "United States". This replaces those
lists with LC's own data, so the rules come from the authority file rather than from
a cataloguer maintaining a regex.

## Four things about LCSH that shape the whole design

These were each confirmed by probing id.loc.gov with real headings from our data.

**1. A 404 does not mean the heading is invalid.**

```
Football players--New Jersey--Princeton   404
Football players                          302  sh85050420
```

`Football players` carries the MADS collection `SubdivideGeographically`, and
`New Jersey--Princeton` is correct indirect geographic subdivision. That heading is
valid LCSH; LC simply never established the combination as its own record. LCSH is a
*synthetic* vocabulary — a main term plus free-floating subdivisions is legitimate
whether or not the whole string exists. **Validity is judged per segment, not per
string.** A checker that asked "does this string resolve?" would condemn thousands of
perfectly good headings.

**2. A 302 does not mean the heading is current.**

`Illegal aliens` still resolves — to `sh2016000739`, whose `authoritativeLabel` is now
*Illegal immigration*. The old form survives as `hasEarlierEstablishedForm`. Existence
and currency are separate questions.

**3. Geographic names are in LCNAF, not LCSH.**

```
                  subjects   names
New Jersey          404       302   n80046086
Princeton (N.J.)    404       302   n79041954
United States       404       302   n78095330
```

Validating geographic subdivisions against LCSH alone fails every time. This is very
likely why an earlier round typed `New Jersey` and `Princeton` as *topical* in records
like `/subjects/16`.

**4. `bflc:marcKey` gives the term type directly.**

The MADS records carry the MARC authority tag, which maps cleanly onto ArchivesSpace
term types — no inference required:

| tag | meaning | subfield | term_type |
|-----|---------|----------|-----------|
| 150 | topical heading | `$a` | topical |
| 151 | geographic heading | `$a` | geographic |
| 155 | genre/form heading (LCGFT) | `$a` | genre_form |
| 180 | general subdivision | `$x` | topical |
| 181 | geographic subdivision | `$z` | geographic |
| 182 | chronological subdivision | `$y` | temporal |
| 185 | form subdivision | `$v` | genre_form |

LC publishes free-floating subdivisions as real records: there are two `Diaries`
records, `sh85037601` (the heading) and `sh99001602` (`185 $vDiaries`, the form
subdivision). Terms like `Sources`, `History`, `Correspondence` and `Photographs` are
established as *both* a heading and a subdivision, so **ambiguity is the norm** and
position is what disambiguates — see `segment_resolver.rb`.

## Structure versus vocabulary

A line runs through the whole pipeline:

* **Structural changes are automated.** Splitting one term into several correctly
  typed ones does not alter what the heading says. Neither does adopting LC's exact
  authorized label on an exact match, which is what fixes the trailing periods
  (61.9% of records) and the shouted forms the AT import left behind
  (`UNITED STATES`, 2,036 uses).
* **Vocabulary changes are not.** Replacing `Illegal aliens` with `Noncitizens` alters
  what the heading says. However unambiguous LC's own mapping is, that is a
  cataloguing decision, so variant and superseded matches go to the tier 3 report and
  are never written by `apply_terms.rb`.

## Running it

```bash
# 1. Export every subject from ArchivesSpace  (~68 requests, not ~17k)
bundle exec ruby get_subjects_full.rb

# 2. Fetch the LC bulk files once, then build the local index (~2 min over 26M triples)
cd authority_cache
curl -LO https://id.loc.gov/download/authorities/subjects.madsrdf.nt.gz    # 230 MB
curl -LO https://id.loc.gov/download/authorities/genreForms.madsrdf.nt.gz  #   3 MB
cd ..
bundle exec ruby build_authority_index.rb subjects_full.csv

# 3. Resolve each distinct segment once; --offline skips the LCNAF network calls
bundle exec ruby resolve_segments.rb subjects_full.csv

# 4. Bucket every heading and write the reports
bundle exec ruby classify_headings.rb subjects_full.csv

# 4.5 Plan the merges that normalization exposes (read-only)
bundle exec ruby plan_merges.rb subjects_full.csv

# 5a. Merge the duplicates. Dry run by default; --apply to carry it out.
bundle exec ruby apply_merges.rb
bundle exec ruby apply_merges.rb --apply

# 5b. Apply tier 1. Reads tier1_after_merges.csv when present.
bundle exec ruby apply_terms.rb >> apply_terms.log 2>&1 &
```

Stages 1 through 4.5 are read-only; only 5a and 5b write, and both are capped by a
`LIMIT` and refuse a host that does not match `LCSH_ENVIRONMENT` (`staging` or
`production`, required). Each stage takes an optional export path and defaults to the November 2023
export, so the pipeline runs without ArchivesSpace credentials for development.

## Files

| File | Role |
|---|---|
| `subject_normalizer.rb` | Delimiters, whitespace, trailing periods, match keys |
| `duplicate_detector.rb` | Groups records that collide after normalization; picks the survivor |
| `aspace_connection.rb` | Login plus a guard that refuses a non-staging host when `:staging` |
| `subject_export.rb` | Loads either export format into one shape |
| `authority_index.rb` | Streams the MADS/RDF bulk files into a label lookup |
| `lcnaf_lookup.rb` | Name-authority lookups over the label endpoint, disk-cached |
| `segment_resolver.rb` | Decides what one segment is — where position disambiguates |
| `heading_classifier.rb` | Turns a record into proposed terms plus a tier |
| `build_authority_index.rb` / `resolve_segments.rb` / `classify_headings.rb` / `plan_merges.rb` / `apply_merges.rb` / `apply_terms.rb` | Stage runners |
| `repair_mistyped_names.rb` | One-off repair for the LCNAF mistyping bug; see below |
| `agent_builder.rb` | Componentises an LCNAF heading into an ArchivesSpace agent |
| `build_agent_index.rb` / `plan_agent_conversion.rb` / `apply_agent_conversion.rb` | Subject-to-agent conversion |

Specs are in `spec/data_fixes/subject_remediation/`; the fixtures are real records.

## Results on staging, 2026-08-28 (full run completed)

Run end to end against `aspace-staging.princeton.edu`, including the segment decisions.

**Writes applied:** 511 merge groups deleting 548 duplicate records, 7,920 subjects
re-termed, and 126 records repaired after a bug (below).

| | before the run | after |
|---|---:|---:|
| subjects | 17,358 | 16,801 |
| stringy headings | 4,444 | **991** |
| no change needed | 3,362 (19.4%) | **12,387 (73.7%)** |
| tier 1 outstanding | 5,901 | 649 — almost all case-only, unstorable |
| tier 2 review | 5,201 | **442** |
| tier 3 report | 2,894 | 3,323 |

Against the November 2023 baseline, stringy headings are down from 11,368 to 991, and
review from 5,201 to 442.

### Bugs found during the run, and fixed

* **LCNAF hits were all typed geographic.** The fallback hardcoded 151, but LCNAF also
  holds personal (100), corporate (110), conference (111) and uniform-title (130)
  records, so "Atwood, Margaret, 1939-" was written as a place. The resolver now reads
  the record's own 1XX tag; name tags carry no term_type and route to
  `should_be_agent`, which is why that category went from 3 to 467. **199 records had
  already been written wrongly and were repaired** by `repair_mistyped_names.rb`,
  which restores only the affected term_type from the pre-run snapshot. Verified to
  zero.
* **`SubdivideGeographically` was applied too broadly.** The flag governs whether a
  *topical* heading may take a place subdivision; testing it against a geographic main
  term flagged 213 textbook headings ("China--Foreign relations--Japan") as errors.
  Now scoped to 150 main terms.
* **The indirect-geographic inference was unevidenced.** "New Jersey--Princeton" is
  correct LCSH but the bare local place has no authority record, so it could only be
  inferred -- and the rule fired on anything unresolved after a place, which would
  have typed "Election" (35 uses), "Board of Education" and the typo "Adminisitration"
  as places. It is now corroborated by `LcnafLookup.geographic?`, a suggest2 query
  filtered to `rdftype=Geographic`. Confirmed segments reach tier 1; unconfirmed ones
  stay unresolved and are reported. This alone cut `ambiguous_term_type` from 1,248 to
  325.
* **Open-ended chronological subdivisions were corrupted.** "1889-" followed by
  "Sources" joined to "1889---Sources" and the `--+` delimiter ate the hyphen. Fixed
  in `SubjectExport::Subject#segments`; no record was written wrongly.
* **A transient failure window.** 417 consecutive rows failed with
  `IndexError: string not matched`, then recovered. `apply_terms.rb` now has a retry
  ladder and accepts an input path so a failure set can be fed back in.
* **Non-exact LCNAF matches were trusted.** The label endpoint returns the first
  concept sharing a label, so "Chiapas" -- a Mexican state -- came back as the uniform
  title "Creación literaria (Tuxtla Gutiérrez, Mexico)". Those hits produced **185
  spurious `should_be_agent` verdicts** (467 -> 282) and emitted terms with an empty
  term_type. A hit now counts only when LC returns the label we asked for; anything
  else stays unresolved, where the placehood corroboration can still reach it.
* **`stringy?` only looked at single-term records.** 596 subjects had been partly
  split -- several terms, one still a run-on string such as
  `["Archaeological expeditions -- Mexico -- Chiapas.", "20th century"]` -- and were
  reported as tidy. The real population was 1,455 rather than 859, a 40% undercount.
  Now any term carrying a delimiter counts.

### Approved review rows

Tier 2 is a description of the heading, not a work queue. To act on rows a cataloguer
has accepted, copy them into `review_approved.csv` and re-run from stage 4.5 -- they go
through duplicate-collision modelling with tier 1 rather than being applied directly,
which matters because these headings normalize too. Applying the 325
`ambiguous_term_type` rows on 2026-08-28 turned up 2 collisions that needed merging
first.

Every report carries a `pipeline_edit_pending` column, which says only whether the
pipeline has a term rewrite queued -- `current_terms` differs from `proposed_terms`.
It is **not** a measure of whether a human has work to do, and false arises in two
quite different situations:

* an approved review row that has since been applied — genuinely done
* a diagnosis category such as `geographic_subdivision_not_permitted`, where the
  record is already well-formed structurally but the heading itself is questionable.
  `/subjects/11808` holds `Literature--United States--History--20th century--Sources`,
  correctly split and typed, but LCSH does not permit `Literature` to be subdivided by
  place — the established form is `American literature`. The pipeline has nothing to
  propose; a cataloguer still has to decide.

So for the diagnosis categories, every row in the file needs review regardless of this
column.

### What the remaining 1,341 stringy headings are

Not failures -- tiers 2 and 3 are never written by design.

| | |
|---|---|
| 1,249 | tier 3 — unmatchable segments, variant forms, name authorities |
| 92 | tier 2 — residual ambiguity |

`unmatchable_segment` includes valid headings the per-segment method cannot confirm:
`United States--History--Civil War, 1861-1865` is correct LCSH, but
`Civil War, 1861-1865` is established only *under* particular headings.

Note the figure rose from a previously reported 859 because `stringy?` was fixed, not
because anything regressed -- see below.

## Results on the November 2023 export (16,945 subjects)

Segment resolution: **92.6% of the 41,757 segment instances** (81.5% of the 8,890
distinct segments) resolved — 5,794 distinct from LCSH/LCGFT, 1,215 from LCNAF, 264
from the chronological pattern.

| Tier | Records | Share |
|---|---:|---:|
| tier 1 — safe to apply | 6,674 | 39.4% |
| tier 2 — review | 5,064 | 29.9% |
| tier 3 — report only | 2,847 | 16.8% |
| no change needed | 2,360 | 13.9% |

Of the 11,368 stringy headings, 48.0% are already tier 1.

**Tier 2 is dominated by segment-level ambiguity, and that is the cheapest thing to
improve.** 4,808 of the 5,064 review records are blocked by just **273 distinct
segments** — `Sources.` alone accounts for 1,470 of them. Filling in
`segment_decisions_needed.csv` is therefore by far the highest-leverage work
available: a trial with four rows decided (`Sources`, `Correspondence`,
`Photographs`, `Congresses` → genre_form) moved tier 1 from 6,674 to **8,627 (50.9%)**
and cut review from 5,064 to 2,730. Deciding all 273 should push tier 1 well past
60%.

Also worth noting: **1,386 records carry a `source` value contradicted by where the
heading actually resolved** — the mis-sourced AAT/LCNAF strings the scope decision
anticipated. They are flagged in the `source_mismatch` column of every report.

## Output

| File | Meaning |
|---|---|
| `segment_dictionary.csv` | Every distinct segment, its type, and how it was resolved. The reusable asset — read this first |
| `headings_tier1_apply.csv` | Structural splits safe to automate; input to stage 5 |
| `headings_tier2_review.csv` | Resolved, but a human should choose |
| `headings_tier3_report.csv` | The invalid-heading report, diagnosed by category |
| `headings_no_change.csv` | Already correct; listed so the totals reconcile |
| `segment_decisions_needed.csv` | Every segment ambiguous in any position it occurs in (`ambiguous_as`: main heading and/or subdivision, with use counts for each). `existing_decision` shows what `segment_decisions.csv` already says. Fill in `term_type` for the blank ones, merge into `segment_decisions.csv`, re-run stage 4 |
| `review_approved.csv` | Tier 2 rows a cataloguer has signed off. Filter the rows you accept out of `headings_tier2_review.csv` into this file; `plan_merges.rb` then treats them exactly like tier 1, collision checks included |
| `merge_plan.csv` | Duplicate groups, with the chosen survivor and what would be deleted |
| `tier1_after_merges.csv` | Tier 1 minus merged-away records and case-only no-ops; what stage 5b applies |

Tier 3 categories: `superseded_form`, `variant_form`, `unmatchable_segment`,
`should_be_agent` (route to `../agents_remediation/subjects2existing_agent.rb`).
Tier 2: `ambiguous_term_type`, `geographic_subdivision_not_permitted`.

## Merging the duplicates normalization exposes

Normalization surfaces duplicates that have coexisted for years. "Demography." and
"Demography" are the same heading; strip the import-artifact period from the first and
ArchivesSpace refuses the write:

```
{"error":{"terms":["Subject must be unique"],"conflicting_record":["/subjects/3605"]}}
```

Some are worse than pairs -- four separate records for the same heading, differing only
in delimiter style:

```
Poets, American--20th century--Manuscripts.      /subjects/12435
Poets, American -- 20th century -- Manuscripts.  /subjects/12746
Poets, American–20th century–Manuscripts.        /subjects/16411
Poets, American --20th century --Manuscripts.    /subjects/17772
```

`plan_merges.rb` models the post-normalization state of every subject and groups by
ArchivesSpace's own uniqueness key. `apply_merges.rb` then POSTs to
`/merge_requests/subject`, which re-points every linked record at the survivor and
deletes the rest.

Survivor selection, in priority order: the preferred source (lcsh/lcnaf, then aat,
then ftamc/gmgpc, then anything unlisted, then local), then a heading LC establishes, then a record
that needs no update (already in the target form), then the most used, then one
carrying an `authority_id`, then the oldest.

Source is a cataloguing decision made on 2026-09-24, after the first staging run had
merged 25 LCSH records *into* AAT ones. It ranks survivors but is not part of the
duplicate key, because ArchivesSpace ignores source when it enforces uniqueness. One
guard: another source is only merged into an LC record when LC establishes the heading
(`established_heading` or `validly_constructed`). A group failing that is written to
`held_merges.csv`; its same-source records still merge, and edits that would complete
the collision are dropped rather than left to fail.

Records outside tier 1 are grouped on a punctuation-tidied form
(`SubjectNormalizer.tidy_term`: delimiters, whitespace, trailing periods except
abbreviations -- never wording or splitting). The first run left 33 groups such as
`Letters..` beside `Letters` because tier 3 was never normalized. A survivor that needs
tidying is queued for `apply_terms.rb` as a `punctuation_cleanup` row.

Because a merge is irreversible, `apply_merges.rb` is dry-run by default, is capped by
`LIMIT`, refuses to run against a non-staging host, and re-verifies every group against
live data before acting -- a plan built from an export goes stale, and merging on a
stale plan would delete the wrong record. Re-running a plan that has already been
applied safely skips itself.

## Converting should_be_agent subjects into agents

`plan_agent_conversion.rb` then `apply_agent_conversion.rb` turn a name-as-subject into
a real agent: create it (or adopt an existing one), re-point every linked record with
`role: subject`, carry the heading's subdivisions onto the link as `terms`, and finally
delete the subject. Phase 3 is gated separately behind `--delete`.

Names are componentised from the record's MARC key rather than by splitting the display
string, because the subfields already say what each part is -- `$a` primary, `$b`
subordinate body, `$d` dates, `$q` fuller form. `United States. Army. Infantry Division,
4th` becomes primary/subordinate_1/subordinate_2 correctly, and `Republican Party (U.S.
: 1854- )` is not mangled by a full-stop split.

Three things that are easy to get wrong here:

* **Check for existing agents by enumerating, not searching.** The search index holds
  agents but will not match them by title -- every positive control missed, including
  titles copied straight out of the index. A search-based check reports "nothing
  exists" and licences a duplicate for every name. `build_agent_index.rb` enumerates
  all ~29,500 agent names instead. On the 2026-08-29 run, 48 of 108 already existed.
* **One agent per NAME, not per subject.** Several subjects share a name ("Jesuits"
  appears three times), so the applier reuses an agent within a run and, across runs,
  adopts the `conflicting_record` ArchivesSpace names in its uniqueness error.
* **Confirm deletion against the records, not the index.** ArchivesSpace reindexes
  asynchronously; immediately after re-pointing, the index still named 61 subjects as
  linked when the records were already clear. The guard reads the records and uses the
  index only to widen the set it verifies.

`source` on the created name must be `lcnaf` -- the enum is
`local, nad, ulan, viaf, lcnaf, lcsh, snac` and `naf` is rejected.

## A limit worth knowing: case-only edits cannot be stored

ArchivesSpace looks up Term rows under a case-insensitive MySQL collation, so a term
that differs only in capitalisation matches an existing row and is reused. Updating
`/subjects/10114` from "Tohono O'Odham Indians" to LC's "Tohono O'odham Indians"
returned success but left the record pointing at the original `/terms/9401` -- and left
the derived `title` disagreeing with the term it came from.

So case-only corrections are silently discarded. `plan_merges.rb` drops them from the
apply list and `apply_terms.rb` skips them as a backstop. Fixing them would need a
change at the Term level rather than the Subject level. On the staging data this
affects a few dozen records; the shouted forms the AT import left behind
("UNITED STATES") are in this category.

## Before running stage 5

`add_maintenance_history` is called by all four of the older subject write scripts in
the parent directory but is defined nowhere in the repo — only
`add_agent_maintenance_history` exists. Those scripts would raise `NoMethodError`
today. The ArchivesSpace `subject` JSONModel has no `maintenance_histories` property,
so there is no drop-in replacement; `apply_terms.rb` therefore records no provenance
in the record itself and relies on ArchivesSpace's `last_modified_by` plus the run's
status CSV. Confirm that is acceptable before writing to production.

## Known issue nearby

`tools/as_marcao/marc_ao_mapper.rb` has `when 'topical' || 'temporal'` in its tag
`case`, which Ruby evaluates as `when 'topical'` — so `temporal` falls through to a
nil tag on MARC export. `tools/as_marcao/get_marc_ao.rb:369` has the correct separate
branch; the two files have diverged. Out of scope here, but it is the inverse of this
pipeline's mapping and worth fixing.
