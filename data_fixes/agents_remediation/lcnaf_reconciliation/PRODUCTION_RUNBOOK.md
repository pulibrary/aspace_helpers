# Production runbook — agent reconciliation

This is the sequence that worked end to end on staging on 2026-10-14. It includes the fixes
for every bug that run surfaced. Read `what_this_does.md` for the reasoning and the traps,
and `PLAN.md` for the decisions behind each rule.

**Time:** one working day. The scripts run for about 4–5 hours, most of it the update pass,
which can run unattended. Steps 1–5 are read-only and can be done the day before.

| | step | time | writes? |
|---|---|---:|---|
| 0 | Archive the staging run; preconditions | 15 min | no |
| 1 | Export production agents (the "before" snapshot) | 2 min | no |
| 2 | Resolve authorities (staging caches carry over) | 5–15 min | no |
| 3 | Classify | 1 min | no |
| 4 | Context check for matches staging didn't cover | 10–30 min | no |
| 5 | Plan merges, build the report | 5 min | no |
| — | **Checkpoint: review the report** | | |
| 6 | Add identifier types | 1 min | enum |
| 7 | Merges | 15 min | **irreversible** |
| 8 | Updates: sample, pilot, full run | 2.5–3 h | yes |
| 9 | Delete unlinked agents | 10 min | **irreversible** |
| 10 | Wait for the indexer, export the "after" snapshot | 10 min | no |
| 11 | Convergence pass | 15–20 min | yes |
| 12 | Verify, build the QA workbook | 10 min | no |

---

## Before the day

1. **Downstream readers.** Confirm that these handle the new values:
   - lib_jobs' aspace2alma MARC export (`$0` from `authority_id`)
   - Pulfalight (`authfilenumber`)
   - ArchivesSpace's EAC-CPF export (Record ID / Entity ID)

   The new values are LC URIs replacing VIAF URIs, the `NjP-<type>-<id>` Record IDs, and
   ISNI/Wikidata Entity IDs.
2. **Spot-check** the staging QA workbook, especially the `context_check` verdicts.
3. **Database backup.** Ask operations for a backup immediately before step 7. Merges and
   deletes cannot be undone, and the export snapshot cannot recreate a deleted agent.
4. **VPN and sleep.** Check the VPN session limit. Keep the machine awake (`caffeinate -i`)
   and on power for step 8.

## 0. Archive the staging run, set up

The QA workbook and `verify_end_state.rb` read every run log in the folder. Staging logs
left in place would end up in the production report. Move them out first:

```bash
cd data_fixes/agents_remediation/lcnaf_reconciliation
mkdir -p run_20261014_staging
mv agents_full*.jsonl agents_full.csv agents_classified*.csv category_counts.csv agent_merge_plan*.csv \
   apply_agent_*_log_*.csv delete_unlinked_agents_log_*.csv repair_entity_ids_log_*.csv entity_id_repair.csv \
   agents_report_staging_*.xlsx agents_remediation_staging_QA_*.xlsx context_evidence.jsonl \
   convergence_uris.txt pending_uris.txt context_review_backup_* *.log *.out run_20261014_staging/ 2>/dev/null
```

**Keep in place:**
- `authority_cache/` (keyed by VIAF id, LCCN or label, so instance-independent)
- `context_review/verdicts_*.csv` (reused when production matches the same LC record)
- `context_review/JUDGING_PROMPT.md`
- `hold_list.csv`, if you create one

Then set up the shell:

```bash
source <(grep '^export ASPACE_' ~/.bash_profile)    # your account; never source authenticate-production.sh
export LCSH_ENVIRONMENT=production                  # the guard refuses a staging host, and alma_admin
```

## 1–5. Read-only stages

```bash
bundle exec ruby get_agents_full.rb                 # snapshot: agents_full_production_<stamp>.jsonl -- keep it
caffeinate -i bundle exec ruby resolve_authorities.rb > resolve.log 2>&1   # only uncached lookups go out
bundle exec ruby classify_agents.rb
bundle exec ruby gather_context.rb                  # gathers only matches without a verdict for the same LC record
```

If `gather_context.rb` reports any matches to gather:

```bash
bundle exec ruby context_batches.rb                 # writes context_review/batch_<stamp>_NN.txt
# Judge each batch with Claude, using context_review/JUDGING_PROMPT.md unchanged
# (one judge per batch, in parallel). The output is context_review/verdicts_<stamp>_NN.csv.
bundle exec ruby attach_lc_uris.rb context_evidence_<stamp>.jsonl context_review/verdicts_<stamp>_*.csv
bundle exec ruby classify_agents.rb                 # again, to pick up the new verdicts
```

Then:

```bash
bundle exec ruby plan_agent_merges.rb
/usr/bin/python3 build_report.py production
cp agents_classified.csv agents_classified_before_$(date +%Y%m%d).csv   # the QA workbook needs this
```

**Checkpoint.** Compare the report's counts with staging (29,657 agents):

| | staging |
|---|---:|
| `viaf_to_lcnaf` auto | 10,008 |
| `lcnaf_to_local` | 8,174 |
| merge groups auto / review | 230 / 111 |
| unlinked | 645 (production had 126 on 2026-10-13) |

A large difference means stop and look, not proceed.

## 6–9. Writes

Every write script is a dry run without `--apply`. Each re-reads records live and skips
anything changed since the export, and each writes a timestamped log. Read each dry run
before applying it.

```bash
bundle exec ruby add_identifier_types.rb && bundle exec ruby add_identifier_types.rb --apply

bundle exec ruby apply_agent_merges.rb              # dry run: expect ~225 "would merge", a few skipped
bundle exec ruby apply_agent_merges.rb --apply

bundle exec ruby apply_agent_updates.rb --limit=400 --threads=4         # dry run sample
bundle exec ruby apply_agent_updates.rb --limit=20 --apply              # pilot -- check 2-3 of them in the staff UI
caffeinate -i bundle exec ruby apply_agent_updates.rb --apply --threads=4 > apply_updates_run.out 2>&1 &
# ~2.5-3 h. The pilot agents log as "changed since the export" -- that is expected.

bundle exec ruby delete_unlinked_agents.rb          # dry run; repository agents are skipped
bundle exec ruby delete_unlinked_agents.rb --apply
```

A retry for single agents (e.g. after "modified since you fetched it"):
`apply_agent_updates.rb --apply --uris=/agents/people/1,/agents/people/2`.

**Refused updates are expected,** a dozen or so. They are duplicates the rules did not merge,
and ArchivesSpace refuses to give the second agent the same LC id or name. They belong on
the review list, not in a retry.

## 10–12. Converge and verify

Wait for the indexer before exporting. Right after thousands of writes the search index
still shows old values. Wait until the **last** URI in the newest update log shows its new
`system_mtime` in search, then about a minute more. Checking an early agent is not
enough.

```bash
bundle exec ruby get_agents_full.rb                 # the "after" snapshot
caffeinate -i bundle exec ruby resolve_authorities.rb
bundle exec ruby classify_agents.rb
bundle exec ruby pending_changes.rb                 # automatic changes still pending -> pending_uris.txt
```

Expect a few dozen pending agents: names that only match LC after the first pass tidied
them, plus the refused duplicates. Apply them, then repeat this block until only the
refused duplicates remain (staging needed one extra pass):

```bash
bundle exec ruby apply_agent_updates.rb --uris=$(cat pending_uris.txt)          # dry run
bundle exec ruby apply_agent_updates.rb --apply --uris=$(cat pending_uris.txt)
```

Then verify and build the QA workbook:

```bash
bundle exec ruby verify_end_state.rb                # every difference must be explained by a refused update
/usr/bin/python3 build_qa_workbook.py agents_full_production_<before>.jsonl agents_full_production_<after>.jsonl \
                 production <YYYYMMDD> agents_classified_before_<YYYYMMDD>.csv
```

Finally, archive the production run the same way as step 0, into `run_<date>_production/`.

---

## What stays for people afterwards

These are listed in the QA workbook's "Left for review" column:

- **LC matches sent to review.** Context `different` or `unclear`, dissimilar names,
  conflicting dates, and local names with an exact LCNAF match.
- **Held LC matches.** Undifferentiated records, type mismatches, Wikidata items with
  several LC ids.
- **Structural problems.** Names with several commas, several people in one record,
  wrong agent types.
- **Possible duplicates.** Dates differ, conflicting ids, and same-role links whose relator
  or terms differ (e.g. Feng). Also the refused updates.
- **Subject-style agents** ("Princeton University. Sports.", "-- Correspondence"). These
  need the Princeton-style conversion: links move to the real agent, with the subdivisions
  carried as terms.

## What is irreversible

- Merges (step 7) and deletes (step 9). The database backup is the only way back.
- Updates (step 8, 11) are recoverable from the "before" snapshot. It holds every agent's
  full JSON, so the old names, sources and identifiers can be restored.
