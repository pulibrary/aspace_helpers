# Production runbook — LCSH subject reconciliation

The sequence that worked end to end on staging on 2026-08-28/29, with the traps that
cost us time along the way. Read the whole thing before starting; several steps are
irreversible and two of them will silently do the wrong thing if taken on trust.

Staging finished at 76.8% of subjects needing no change, stringy headings down from
11,368 to 1,228, zero duplicate groups, and all 108 name-as-subject headings converted
to agents.

---

## Before you start

### 1. VPN

`aspace.princeton.edu` only authenticates on the VPN. **Off VPN the host still answers**
— you get a 403 from the API base, which looks healthy — but login fails with:

```
API client login failed as user [...], check username and password are correct
```

That message is a lie. Check the VPN before touching the passwords. This cost us
twice.

### 2. Set LCSH_ENVIRONMENT — one switch

Every script that talks to ArchivesSpace reads `LCSH_ENVIRONMENT` (`staging` or
`production`); it used to be a constant hardcoded in seven scripts. There is no
default: unset, the scripts stop rather than guess.

```bash
export LCSH_ENVIRONMENT=production
```

`ASpaceConnection` checks the host in both directions: `staging` refuses a host
without "staging" in it, and `production` refuses one with it. So sourcing the wrong
`authenticate-*.sh` stops the run instead of writing to the wrong instance.

### 2a. Running after hours

The slow steps (term updates ~1.5–4 h, agent index ~25 min) run unattended, so:

* **Keep the machine awake** — prefix long steps with `caffeinate -i`, and keep the lid
  open or on power. A sleeping laptop drops the VPN and the run with it.
* **Check the VPN session limit.** If it disconnects after a fixed time, a long apply
  dies mid-run. Each apply step is safe to re-run (merges skip applied groups; re-feed
  failed term rows as described under 5b), but it costs time.
* **Run long steps in the background with a log**, as in 5b, so a closed terminal does
  not kill them.

### 2b. The hold list

`hold_list.csv` (uri, reason, added) names records a person has put on hold. The
planner leaves them out of every plan -- a merge group touching one is dropped whole --
and every write script skips them as a backstop. It carries over between runs: take a
record off only once its decision is made. `plan_merges.rb` reports how many it held.

### 3. Decide what carries over from staging

| file | carry over? | why |
|---|---|---|
| `authority_cache/*.nt.gz`, AAT dump | **yes** | vocabularies, not our data |
| `lcnaf_cache.json` | **yes** | keyed by label |
| `lcnaf_geographic_cache.json` | **yes** | keyed by label |
| `agent_marc_keys.json` | **yes** | keyed by label |
| `segment_decisions.csv` | **yes** | cataloguer decisions about *segments*, instance-independent |
| `authority_index.json` | rebuild | filtered to the target set, which differs |
| `aat_index.json` | rebuild | same |
| `existing_agents.json` | **rebuild** | production has different agents |
| `review_approved.csv` | **DELETE** | contains *staging* subject URIs; applying it against production would edit unrelated records |

```bash
rm -f review_approved.csv                       # staging-specific, must not carry over
rm -f authority_cache/existing_agents.json      # will be rebuilt against production
```

---

## The sequence

Stages 1–4.5 are read-only. Take a snapshot before the first write.

```bash
# Your own account: ~/.bash_profile exports ASPACE_URL, ASPACE_STAGING_URL, ASPACE_USER
# and ASPACE_PASSWORD. Do NOT source authenticate-production.sh -- it overrides
# ASPACE_USER with the alma_admin service account, which the pipeline refuses.
source <(grep '^export ASPACE_' ~/.bash_profile)   # only needed outside a bash login shell
export LCSH_ENVIRONMENT=production
cd data_fixes/subject_remediation/lcsh_reconciliation
```

Work under your own account so every edit is attributable. The 2026-10-09 production
run went out as `alma_admin` because the session sourced authenticate-production.sh;
`ASpaceConnection` now refuses service accounts.

### 1. Export  (~1 min)

```bash
bundle exec ruby get_subjects_full.rb
cp subjects_full.csv "subjects_full_before_$(date +%Y%m%d_%H%M).csv"   # keep this
```

The snapshot is the only record of prior term types. `repair_mistyped_names.rb` reads
it, and it is what let us undo a mistyping that had already been written.

### 2. Build the authority indexes  (~2–3 min)

```bash
bundle exec ruby build_authority_index.rb subjects_full.csv
```

Builds LCSH/LCGFT and, if the AAT dump is unpacked, Getty AAT. Downloads, if needed:

```bash
cd authority_cache
curl -LO https://id.loc.gov/download/authorities/subjects.madsrdf.nt.gz     # 230 MB
curl -LO https://id.loc.gov/download/authorities/genreForms.madsrdf.nt.gz   #   3 MB
curl -LO http://aatdownloads.getty.edu/VocabData/explicit.zip               # 134 MB
unzip -o explicit.zip AATOut_1Subjects.nt AATOut_2Terms.nt AATOut_ObsoleteSubjects.nt
cd ..
```

### 3. Resolve segments  (minutes to hours, first time)

```bash
bundle exec ruby resolve_segments.rb subjects_full.csv
```

Hits id.loc.gov for LCNAF lookups and placehood checks on anything new, throttled at
0.25s and cached. With the staging caches carried over most of this is already done.
Add `--offline` to use only what is cached.

### 4. Classify  (seconds)

```bash
bundle exec ruby classify_headings.rb subjects_full.csv
```

Reads `segment_decisions.csv` if present. Writes the four reports plus
`segment_decisions_needed.csv`.

> `resolve_segments.rb` **overwrites** `segment_decisions_needed.csv`. If a cataloguer
> fills it in, save it as `segment_decisions.csv` — that is the file the pipeline reads,
> and the reason for the separate name.

### 4.5 Plan merges  (seconds)

```bash
bundle exec ruby plan_merges.rb subjects_full.csv
```

Normalization exposes latent duplicates: `Demography.` and `Demography` are the same
heading, and ArchivesSpace refuses the update. This plans the merges and writes
`tier1_after_merges.csv` — tier 1 minus records about to be merged away, minus
case-only no-ops, minus anything already in its proposed state.

**Check `still to apply` before proceeding.** On staging the first run was 371 merge
groups deleting 395 records; expect production to be larger.

### 5a. Merge duplicates — **irreversible**

```bash
bundle exec ruby apply_merges.rb              # dry run; read the output
bundle exec ruby apply_merges.rb --apply
```

Merging re-points every linked record at the survivor and deletes the rest. Each group
is re-verified against live data first, so a stale plan cannot delete the wrong record,
and re-running an applied plan safely skips itself.

Survivor choice: source (lcsh/lcnaf → aat → ftamc/gmgpc → anything unlisted → local) → heading
established by LC → a record needing no update → most used → has an `authority_id` →
oldest. Review `merge_plan.csv`, especially groups larger than a pair and the
`candidate_sources` column.

Source is not part of the duplicate key (ArchivesSpace ignores it), but another source
is only folded into an LC record when LC establishes the heading. Otherwise the group
lands in `held_merges.csv` for a cataloguer, and any edit that would complete the
collision is dropped from `tier1_after_merges.csv`. Tier 2/3 records are grouped on
their punctuation-tidied form, so punctuation- and case-only duplicates merge too; a
survivor that needs tidying is queued as a `punctuation_cleanup` row.

### 5b. Apply term updates

```bash
caffeinate -i bundle exec ruby apply_terms.rb >> apply_terms.log 2>&1 &
```

Reads `tier1_after_merges.csv`. Each record is written only if its live terms still
match the export's `current_terms`; anything edited since is logged
`SKIPPED: changed since the export` and left for the convergence pass, so a
cataloguer's edit is never overwritten. Speed varies with server load: 35–40 records/minute on
the first staging run (7,000 records in about three hours), ~98/minute on the
2026-09-24 rerun (9,137 records in 1 h 33 min).

**Watch for a transient failure window.** One staging run hit 417 consecutive
`IndexError: string not matched` before recovering on its own. There is now a retry
ladder, but check the log afterwards. Each run writes its own timestamped log
(`apply_terms_log_YYYYMMDD_HHMMSS.csv`, likewise for merges, agent conversion and
repairs), so earlier passes are never overwritten; this reads the newest:

```bash
ruby -rcsv -e 'h=Hash.new(0); CSV.parse(File.read(Dir["apply_terms_log_*.csv"].max, encoding:"bom|utf-8"), headers:true).each{|r| h[r["status"].to_s.split(":").first]+=1}; h.each{|k,v| puts "#{v}\t#{k}"}'
```

Any failures can be re-fed: build a CSV of the failed rows and pass it as an argument —
`apply_terms.rb <file.csv>`.

### 6. Converge

Re-run 1 → 4.5. Applying tier 1 changes what resolves, so a second pass usually finds
more. Repeat until `still to apply: 0`. Staging took three passes.

---

## Agent conversion

Separate workflow for `should_be_agent` headings — a name used as a subject becomes a
real agent. Run it after the main pipeline has converged.

```bash
bundle exec ruby build_agent_index.rb          # ~20 min, enumerates every agent
bundle exec ruby plan_agent_conversion.rb      # read-only
bundle exec ruby apply_agent_conversion.rb                      # dry run
bundle exec ruby apply_agent_conversion.rb --apply              # create + re-point
bundle exec ruby apply_agent_conversion.rb --apply --delete     # delete subjects
```

Review `agent_conversion_plan.csv` before applying — in particular the `CREATE` rows,
since those become permanent authority records.

**Do not skip `build_agent_index.rb`, and do not replace it with a search.** The search
index holds agents but will not match them by title; every positive control missed,
including titles copied straight out of the index. A search-based check reports
"nothing exists" and licenses a duplicate agent for every name. On staging, 48 of 108
already existed.

The delete step is gated separately on purpose. Run it once you are satisfied the links
moved — it verifies against the records themselves, not the search index.

---

## Traps, all of which bit us

| trap | symptom | what to do |
|---|---|---|
| VPN down | "check username and password are correct" | check VPN, not credentials |
| Search index lag | subjects look "still linked" right after re-pointing | verify against records; the index reindexes asynchronously |
| `subjects:` / `filter_term` search | 0 hits, or every record | the field is `subject_uris` |
| Agent search by title | 0 hits for agents that exist | enumerate agents, never search |
| `source: 'naf'` | `Invalid value 'naf'` | the enum is `local, nad, ulan, viaf, lcnaf, lcsh, snac` |
| Same name in several subjects | `Agent must be unique` | handled — reuses within a run, adopts `conflicting_record` |
| `.to_json` on a POST payload | `undefined method 'keys' for #<String>` | pass the hash; the client serializes |
| Case-only edits | reports success, changes nothing | ArchivesSpace matches Term rows case-insensitively; unfixable here |
| Stale `review_approved.csv` | blank `proposed_terms_json`, run aborts | regenerate it from the current report, or delete it |

---

## What is irreversible

- **Merges** (5a) delete the non-surviving subjects
- **Subject deletion** in the agent conversion
- **Term updates** are recoverable only via the pre-run snapshot, and only for the
  term_type — the original string is not recorded once changed

Everything else can be re-run safely; the pipeline is idempotent by design.

---

## What the pipeline will not do

By design, these need a cataloguer:

- **tier 2 — ambiguity.** Fill in `segment_decisions_needed.csv`. Highest leverage
  work available: on staging, 283 decisions released ~4,900 records.
- **tier 2 — geographic subdivision not permitted.** Every row needs review; the
  `pipeline_edit_pending` column only says whether a term rewrite is also queued.
- **tier 3 — variant and superseded forms.** Vocabulary changes, including the
  reparative-description cases. The pipeline reports these and never rewrites them.
- **tier 3 — unmatchable segments.** Includes valid headings the per-segment method
  cannot confirm, such as `United States--History--Civil War, 1861-1865`, where the
  period subdivision is established only under particular headings.

---

## Final verification

```bash
bundle exec ruby get_subjects_full.rb
bundle exec ruby classify_headings.rb subjects_full.csv
bundle exec ruby plan_merges.rb subjects_full.csv     # expect: still to apply: 0
```

Then confirm no name is still typed geographic — the check that caught 199 records we
had mistyped on staging:

```bash
bundle exec ruby repair_mistyped_names.rb             # dry run; expect 0 to repair
# (towns after a place, e.g. Kansas--Lawrence, are no longer flagged; see the script)
```
