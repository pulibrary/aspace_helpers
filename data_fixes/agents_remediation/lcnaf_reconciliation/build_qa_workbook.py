"""Before/after QA workbook for an agent reconciliation run, in the format of the LCSH QA workbooks.

/usr/bin/python3 build_qa_workbook.py <before.jsonl> <after.jsonl> <env> <run date YYYYMMDD> [classified before.csv]
"""
import csv
import glob
import json
import os
import random
import sys

from openpyxl import Workbook
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.worksheet.datavalidation import DataValidation

HERE = os.path.dirname(os.path.abspath(__file__))
BEFORE, AFTER, ENV, RUN = sys.argv[1:5]
OUT = os.path.join(HERE, f'agents_remediation_{ENV}_QA_{RUN}.xlsx')
PARTS = ['primary_name', 'rest_of_name', 'fuller_form', 'title', 'prefix', 'suffix', 'number', 'dates', 'qualifier',
         'subordinate_name_1', 'subordinate_name_2', 'location', 'family_name']


def load(path):
    # bearer:disable python_lang_path_traversal
    with open(path, encoding='utf-8') as f:
        return {a['uri']: a for a in (json.loads(line) for line in f)}


def read(path):
    # bearer:disable python_lang_path_traversal
    with open(path, encoding='utf-8-sig') as f:
        return list(csv.DictReader(f))


LOG_DIR = os.environ.get('LOG_DIR', HERE)


def logs(pattern):
    # bearer:disable python_lang_path_traversal
    return sorted(p for p in glob.glob(os.path.join(LOG_DIR, pattern)) if 'DRYRUN' not in p)


before, after = load(BEFORE), load(AFTER)
CLASSIFIED = sys.argv[5] if len(sys.argv) > 5 else os.path.join(HERE, 'agents_classified.csv')
classified = {r['uri']: r for r in read(CLASSIFIED)}
merge_plan = read(os.path.join(LOG_DIR, 'agent_merge_plan.csv'))

merged_into, merge_skipped = {}, {}
for path in logs('apply_agent_merges_log_*.csv'):
    for r in read(path):
        for victim in r['victims'].split():
            if r['status'] == 'merged':
                merged_into[victim] = r['survivor']
            else:
                merge_skipped[victim] = r['status']
        if r['status'] != 'merged':
            merge_skipped[r['survivor']] = r['status']
update_status = {}
for path in logs('apply_agent_updates_log_*.csv'):
    for r in read(path):
        if r['uri'] not in update_status or r['status'] == 'updated':
            update_status[r['uri']] = r['status']
deleted, delete_status = set(), {}
for path in logs('delete_unlinked_agents_log_*.csv'):
    for r in read(path):
        delete_status[r['uri']] = r['status']
        if r['status'] == 'deleted':
            deleted.add(r['uri'])
converted = {}
for path in logs('apply_subject_style_log_*.csv'):
    for r in read(path):
        if r['status'] == 'agent deleted':
            converted[r['agent']] = r['target']
review_groups = {}
for r in merge_plan:
    if r['mode'] == 'review':
        review_groups.setdefault(r['uri'], f"possible duplicate ({r['reasons']}) with {r['survivor'] if r['action'] != 'keep' else 'group ' + r['group']}")


def name_of(agent):
    names = agent.get('names') or [{}]
    return next((n for n in names if n.get('authorized')), names[0])


def parts(name):
    return {k: name[k] for k in PARTS if name.get(k)}


def parts_text(name):
    return ' | '.join(f'{k}: {v}' for k, v in parts(name).items())


def ids_text(agent):
    return ' | '.join(f"{r.get('source')}:{r.get('record_identifier')}" for r in agent.get('agent_record_identifiers') or [])


def entity_text(agent):
    return ' | '.join(f"{r.get('identifier_type') or '-'}:{r.get('entity_identifier')}" for r in agent.get('agent_identifiers') or [])


def detail(b, a, row):
    nb, na = name_of(b), name_of(a)
    out = []
    action = (row or {}).get('authority_action', '') if (row or {}).get('authority_mode') == 'auto' else ''
    route = (row or {}).get('route', '')
    if parts(nb) != parts(na):
        if action == 'viaf_to_lcnaf':
            out.append('VIAF name replaced by LCNAF form' + (' (by id via Wikidata)' if route == 'viaf_wikidata' else ' (exact LCNAF name match)'))
        elif action in ('lcnaf_confirmed', 'lc_rebuild'):
            out.append('Name rebuilt from LC record')
        else:
            basis = (row or {}).get('structural_basis', '')
            if 'one_comma_split' in basis:
                out.append('Inverted name split into surname / forename')
            if 'punctuation' in basis:
                out.append('Punctuation / whitespace tidied')
            if not basis:
                out.append('Name changed')
    if (nb.get('source') or '') != (na.get('source') or ''):
        out.append(f"Source {nb.get('source') or '(none)'} → {na.get('source') or '(none)'}")
    if (nb.get('authority_id') or '').strip() != (na.get('authority_id') or ''):
        if not na.get('authority_id'):
            out.append('Authority ID removed')
        elif not nb.get('authority_id'):
            out.append('Authority ID added')
        elif 'id.loc.gov' in na['authority_id'] and 'viaf' in (nb.get('authority_id') or ''):
            out.append('Authority ID VIAF → LCNAF')
        else:
            out.append('Authority ID normalized')
    if nb.get('rules') != na.get('rules'):
        out.append(f"Rules → {na['rules']}" if na.get('rules') else f"Rules cleared (held \"{nb.get('rules')}\", a vocabulary, not rules)")
    for flag, label in (('conference_meeting', 'Conference/meeting'), ('jurisdiction', 'Jurisdiction')):
        if bool(nb.get(flag)) != bool(na.get(flag)):
            out.append(f"{label} flag {'set' if na.get(flag) else 'cleared'}")
    if len(a.get('names') or []) > len(b.get('names') or []):
        out.append('Old form kept as variant name')
    if ids_text(b) != ids_text(a):
        out.append('Record IDs rebuilt')
    if entity_text(b) != entity_text(a):
        out.append('Entity IDs (ISNI/Wikidata) set' if a.get('agent_identifiers') else 'Entity IDs cleared')
    return '; '.join(out)


def left_for_review(uri, row):
    out = []
    if row:
        if row.get('authority_mode') == 'review':
            reason = row.get('review_reason') or ''
            out.append(f"{row['authority_action']}{': ' + reason if reason else ''}")
        if row.get('hold_reason') and row.get('authority_action') != 'lcnaf_to_local':
            out.append(f"LC match held: {row['hold_reason']}")
        if row.get('structural_review'):
            out.append(f"structure: {row['structural_review']}")
    if uri in review_groups:
        out.append(review_groups[uri])
    if uri in merge_skipped:
        out.append('auto-merge skipped: ' + merge_skipped[uri].replace('SKIPPED: ', ''))
    status = update_status.get(uri, '')
    if status.startswith('FAILED'):
        out.append('update failed: ' + status[8:120])
    dstatus = delete_status.get(uri, '')
    if dstatus.startswith('FAILED'):
        out.append('delete refused: represents a repository' if 'repository' in dstatus else 'delete failed')
    return '; '.join(out)


HEAD = ['Agent URI', 'Type', 'Heading before', 'Name parts before', 'Source before', 'Authority ID before',
        'What happened', 'Detail', 'Heading after', 'Name parts after', 'Source after', 'Authority ID after',
        'Record IDs after', 'Entity IDs after', 'Replaced by', 'Evidence', 'Left for review', 'Roles before']
rows = []
for uri, b in before.items():
    row = classified.get(uri)
    nb = name_of(b)
    common = [uri, b['jsonmodel_type'].replace('agent_', ''), b.get('title'), parts_text(nb), nb.get('source') or '',
              (nb.get('authority_id') or '').strip()]
    if uri in merged_into:
        s = after.get(merged_into[uri], {})
        ns = name_of(s) if s else {}
        rows.append(common + ['Merged into duplicate', 'Links moved to the surviving agent; this agent deleted',
                              s.get('title', ''), parts_text(ns), ns.get('source', ''), ns.get('authority_id', ''),
                              ids_text(s), entity_text(s), merged_into[uri], 'apply_agent_merges log', left_for_review(uri, row),
                              ';'.join(b.get('linked_agent_roles') or [])])
    elif uri in converted:
        t = after.get(converted[uri], {})
        rows.append(common + ['Converted to links on the real agent', 'Subject-style agent: its links moved to the real agent with the subdivision as terms; this agent deleted',
                              t.get('title', ''), '', '', '', '', '', converted[uri], 'apply_subject_style log', '', ''])
    elif uri in deleted:
        rows.append(common + ['Deleted (unlinked)', 'No linked records or related agents, checked live before deleting',
                              '', '', '', '', '', '', '', 'delete_unlinked_agents log', '', ''])
    elif uri in after:
        a = after[uri]
        na = name_of(a)
        text = detail(b, a, row)
        status = update_status.get(uri, '')
        what = 'Updated' if text else ('Update failed' if status.startswith('FAILED') else 'Unchanged')
        rows.append(common + [what, text or (status if what == 'Update failed' else ''), a.get('title'), parts_text(na),
                              na.get('source') or '', na.get('authority_id') or '', ids_text(a), entity_text(a), '',
                              'Snapshot comparison', left_for_review(uri, row), ';'.join(b.get('linked_agent_roles') or [])])
    else:
        rows.append(common + ['Missing after run', 'Not in the after export and not in any log', '', '', '', '', '', '',
                              '', 'Snapshot comparison', left_for_review(uri, row), ''])

wb = Workbook()
about = wb.active
about.title = 'About'
bold, title_font = Font(bold=True), Font(bold=True, size=13)
n = len(rows) + 1
outcomes = [
    ('Updated', 'Same agent, changed. Detail lists what changed: LCNAF form adopted, name split or tidied, source or authority ID corrected, rules set to rda, record and entity IDs rebuilt to the new scheme.'),
    ('Unchanged', 'Record identical before and after in name, source, authority ID, rules and identifiers.'),
    ('Merged into duplicate', 'Same entity as another agent. Its links were moved to the surviving agent (Replaced by) and this agent was deleted.'),
    ('Converted to links on the real agent', 'A subject heading stored as an agent ("Princeton University. Students."): its links now point to the real agent, with the subdivision as terms on the link, and the old agent was deleted.'),
    ('Deleted (unlinked)', 'Linked to nothing (no records, no related agents), confirmed live, then deleted.'),
    ('Update failed', 'ArchivesSpace refused the update; the reason is in Left for review. Almost all are duplicates the automatic rules did not merge.'),
    ('Missing after run', 'Should be 0.'),
]
about.append([f'Agent remediation – {ENV} before/after for QA'])
about['A1'].font = title_font
about.append([])
instance = 'Staging only (aspace-staging.princeton.edu). Production has not been run.' if ENV == 'staging' else 'Production (aspace.princeton.edu).'
for k, v in [('Instance', f'{instance} Run {RUN[:4]}-{RUN[4:6]}-{RUN[6:]}.'),
             ('Before', f'Export taken before the first write ({os.path.basename(BEFORE)}).'),
             ('After', f'Export taken after all writes ({os.path.basename(AFTER)}).'),
             ('One row per', 'Agent that existed before the run, excluding staff-user agents. None were created by the run.')]:
    about.append([k, v])
about.append([])
about.append(['What happened', 'Agents', 'Meaning'])
for c in about[about.max_row]:
    c.font = bold
first = about.max_row + 1
for label, meaning in outcomes:
    about.append([label, f'=COUNTIF(\'All agents\'!$G$2:$G${n},"{label}")', meaning])
about.append(['Total', f'=SUM(B{first}:B{about.max_row})', f'Should equal the number of agents before the run ({len(rows):,}).'])
about.append([])
about.append(['Columns and caveats'])
about[f'A{about.max_row}'].font = bold
for k, v in [
    ('Left for review', 'What the run deliberately did NOT do and a person should decide: LC matches sent to review (dissimilar names, conflicting dates, context checks that were not "same", local names with an LCNAF match), held LC matches, structural problems (names with several commas, several people in one record, subject subdivisions in names), possible duplicates (dates differ, conflicting IDs) and failed updates.'),
    ('VIAF to LCNAF', 'A VIAF agent took its LCNAF form when Wikidata links its VIAF id to exactly one LC record, or, failing that, when LCNAF has exactly its name. Undated personal names matched on the name alone switched only when the context check (linked records\' notes vs LC\'s source citations, judged by Claude) said "same".'),
    ('Wrong lcnaf source', 'Agents marked lcnaf without an id became lcnaf with an id when LCNAF has exactly that name, otherwise local.'),
    ('Identifiers', 'Record ID is now NjP-<type>-<id> (local, primary), plus lcnaf and viaf ids as secondary Record IDs. Entity IDs now hold ISNI and Wikidata ids only. Authority ID holds the LCNAF URI, else the VIAF URI.'),
    ('Merges', 'Automatic only for agents sharing an authority id or an identical name with no conflicting ids. Survivor: LC id, then VIAF id, then most linked, then oldest. Groups where one record links two members with the same role were skipped.'),
    ('Repository agents', 'Agents that represent a repository (e.g. Rare Book Collection) have no links but cannot be deleted; they are reported, not deleted.'),
    ('Maintenance history', 'Every updated agent carries a maintenance-history entry naming the changes, and last_modified_by is the person who ran it.'),
    ('Evidence', '"Snapshot comparison" = read from the two exports. Merges and deletions come from the run logs.'),
]:
    about.append([k, v])
about.column_dimensions['A'].width = 24
about.column_dimensions['B'].width = 14
about.column_dimensions['C'].width = 120
for r in about.iter_rows(min_row=3):
    for c in r:
        c.alignment = Alignment(wrap_text=True, vertical='top')

ws = wb.create_sheet('All agents')
ws.append(HEAD)
for c in ws[1]:
    c.font = bold
for r in rows:
    ws.append(r)
widths = [26, 10, 40, 45, 9, 38, 20, 55, 40, 45, 9, 42, 45, 32, 26, 20, 60, 16]
for i, w in enumerate(widths):
    ws.column_dimensions[chr(65 + i)].width = w
ws.freeze_panes = 'B2'
ws.auto_filter.ref = f'A1:R{n}'

random.seed(14)
strata = {}
for r in rows:
    key = r[6] if r[6] != 'Updated' else 'Updated: ' + (r[7].split(';')[0] if r[7] else '')
    strata.setdefault(key, []).append(r)
sample = []
for key, items in sorted(strata.items()):
    take = min(len(items), max(3, round(110 * len(items) / len(rows))))
    take = min(take, 15)
    # bearer:disable python_lang_weak_random
    sample.extend(random.sample(items, take))
spot = wb.create_sheet('Spot-check sample')
spot.append(['Optional: fill in the yellow columns -- QA result (Pass / Fail / Query, from the drop-down) and QA notes. '
             'Rows are a fixed random sample across every outcome.'])
spot['A1'].font = Font(italic=True)
spot.append(HEAD + ['QA result', 'QA notes'])
for c in spot[2]:
    c.font = bold
yellow = PatternFill('solid', fgColor='FFF2CC')
for r in sample:
    spot.append(r + ['', ''])
last = spot.max_row
for row in spot.iter_rows(min_row=3, max_row=last, min_col=19, max_col=20):
    for c in row:
        c.fill = yellow
dv = DataValidation(type='list', formula1='"Pass,Fail,Query"', allow_blank=True)
spot.add_data_validation(dv)
dv.add(f'S3:S{last}')
for i, w in enumerate(widths + [12, 40]):
    spot.column_dimensions[chr(65 + i)].width = w
spot.freeze_panes = 'B3'

wb.save(OUT)
counts = {}
for r in rows:
    counts[r[6]] = counts.get(r[6], 0) + 1
print(counts, f'sample {len(sample)}', f'left for review {sum(1 for r in rows if r[16])}')
print(f'wrote {OUT}')
