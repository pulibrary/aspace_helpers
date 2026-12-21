"""Build the phase 1 agent report workbook from agents_classified.csv and agent_merge_plan.csv.

/usr/bin/python3 build_report.py [staging|production]
"""
import json
import os
import sys
from datetime import date

import pandas as pd
from openpyxl import Workbook
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.utils import get_column_letter

HERE = os.path.dirname(os.path.abspath(__file__))
ENV = sys.argv[1] if len(sys.argv) > 1 else 'staging'
STAFF = {'staging': 'https://aspace-staging.princeton.edu/staff', 'production': 'https://aspace.princeton.edu/staff'}[ENV]
OUT = os.path.join(HERE, f'agents_report_{ENV}_{date.today():%Y%m%d}.xlsx')

rows = pd.read_csv(os.path.join(HERE, 'agents_classified.csv'), dtype=str, encoding='utf-8-sig').fillna('')
merge_path = os.path.join(HERE, 'agent_merge_plan.csv')
merges = pd.read_csv(merge_path, dtype=str, encoding='utf-8-sig').fillna('') if os.path.exists(merge_path) else pd.DataFrame()
cats = rows['categories'].str.split(';')


def has(cat):
    return cats.apply(lambda c: cat in c)


def staff_link(uri):
    if not uri:
        return ''
    kind, num = uri.split('/')[-2:]
    return f'{STAFF}/agents/agent_{ {"people": "person", "corporate_entities": "corporate_entity", "families": "family"}.get(kind, kind)}/{num}'


def parts_text(value):
    if not value:
        return ''
    try:
        return ' | '.join(f'{k}: {v}' for k, v in json.loads(value).items())
    except ValueError:
        return value


rows['staff_link'] = rows['uri'].apply(staff_link)
for col in ('current_parts', 'final_parts', 'lc_parts', 'structural_parts'):
    rows[col + '_text'] = rows[col].apply(parts_text)

BASE = ['uri', 'staff_link', 'type', 'roles', 'source', 'authority_id', 'current_heading', 'current_parts_text']
TABS = [
    ('viaf_to_lcnaf', 'VIAF name switches to its LCNAF form. route viaf_wikidata = by id through Wikidata; '
     'viaf_name = exact LCNAF name match. Review a sample before approving.',
     rows[rows['authority_action'] == 'viaf_to_lcnaf'],
     BASE + ['route', 'lc_label', 'final_parts_text', 'variant_to_keep', 'lc_uri', 'viaf_id']),
    ('context_check', 'Undated personal names matched to LC on the name alone, checked against the linked records\' '
     'notes and LC\'s citations. Only "same" switches automatically; the rest are review.',
     rows[rows['context_verdict'] != ''],
     BASE + ['authority_action', 'context_verdict', 'context_reason', 'lc_label', 'lc_uri', 'route']),
    ('viaf_to_lcnaf_hold', 'VIAF name whose LC match cannot be adopted automatically (hold_reason), or whose LC '
     'name looks like a different entity or has conflicting dates (review_reason).',
     rows[has('viaf_to_lcnaf_hold') | (rows['review_reason'] != '')],
     BASE + ['hold_reason', 'review_reason', 'viaf_id', 'lc_uri', 'lc_label']),
    ('lc_rebuild', 'lcnaf name with an LC id: rebuilt from the LC record (same words, structure fixed).',
     rows[(rows['authority_action'] == 'lc_rebuild') & (rows['name_changes'] == 'true')],
     BASE + ['lc_label', 'final_parts_text']),
    ('lc_form_differs', 'lcnaf name whose words differ from the current LC form. Review.',
     rows[rows['authority_action'] == 'lc_form_differs'], BASE + ['lc_label', 'lc_parts_text', 'lc_uri']),
    ('lc_hold', 'Name with an LC id or exact LC label that cannot be used automatically. lc_type_mismatch_100 on a '
     'corporate agent usually means the agent itself has the wrong type.',
     rows[has('lc_hold')], BASE + ['hold_reason', 'lc_uri', 'lc_label']),
    ('source_lcnaf_confirmed', 'Wrong or missing source; LCNAF has the exact name. Becomes lcnaf with an id.',
     rows[rows['authority_action'] == 'lcnaf_confirmed'], BASE + ['route', 'lc_label', 'lc_uri', 'final_parts_text']),
    ('source_to_local', 'Wrong or missing source; no usable exact LCNAF match. Becomes local.',
     rows[rows['authority_action'] == 'lcnaf_to_local'], BASE + ['hold_reason']),
    ('local_to_lcnaf', 'Local name with an exact LCNAF match (decided 2026-11-09: adopt; undated personal names only on a "same" context verdict).',
     rows[rows['authority_action'] == 'local_to_lcnaf'], BASE + ['authority_mode', 'review_reason', 'lc_label', 'lc_uri']),
    ('viaf_normalize', 'VIAF id stored in a non-canonical form, or source not viaf.',
     rows[rows['authority_action'] == 'viaf_normalize'], BASE + ['final_authority_id']),
    ('malformed_viaf', 'VIAF value that is not an id (e.g. a pasted search URL). Review.',
     rows[has('malformed_viaf') | has('authority_id_unrecognized')], BASE + ['categories']),
    ('structural_auto', 'Punctuation, whitespace and one-comma splits applied automatically (no LC match).',
     rows[(rows['structural_basis'] != '') & ~rows['authority_mode'].eq('auto')],
     BASE + ['structural_basis', 'structural_parts_text']),
    ('structural_review', 'Structural problems left for a person.',
     rows[rows['structural_review'] != ''], BASE + ['structural_review', 'structural_parts_text']),
    ('shared_authority_id', 'Several agents carry the same authority id.',
     rows[has('shared_authority_id')].sort_values('authority_id'), BASE + ['final_authority_id']),
    ('unlinked', 'No links and no related agents: to be deleted after a live check.',
     rows[rows['unlinked'] == 'true'], BASE + ['create_time']),
    ('identifiers', 'Current versus proposed Record ID and Entity ID (every agent).',
     rows, ['uri', 'staff_link', 'type', 'current_heading', 'record_ids_current', 'record_ids_proposed',
            'entity_ids_current', 'entity_ids_proposed', 'final_authority_id']),
]

wb = Workbook()
summary = wb.active
summary.title = 'summary'
bold = Font(bold=True)
summary.append([f'Agent records report ({ENV}), {date.today():%Y-%m-%d}. Read-only: nothing has been written.'])
summary['A1'].font = Font(bold=True, size=13)
summary.append([f'{len(rows)} agents (staff-user agents excluded)'])
summary.append([])
summary.append(['tab', 'rows', 'what it is'])
for c in summary[4]:
    c.font = bold

if not merges.empty:
    groups = merges.drop_duplicates('group')
    merge_tab = ('merges', 'Duplicate groups. mode auto = merged automatically; review = for a person. '
                 'shared_records_in_group > 0: a record links to several members (check roles first).', merges, None)
    TABS.insert(0, merge_tab)

for name, description, frame, cols in TABS:
    summary.append([name, len(frame) if name != 'merges' else f'{len(frame)} agents in {frame["group"].nunique()} groups',
                    description])

summary.append([])
summary.append(['authority action', 'mode', 'agents'])
for c in summary[summary.max_row]:
    c.font = bold
for (action, mode), n in rows.groupby(['authority_action', 'authority_mode']).size().sort_values(ascending=False).items():
    summary.append([action, mode, int(n)])
if not merges.empty:
    summary.append([])
    summary.append(['merge groups', 'mode', 'reasons', 'groups'])
    for c in summary[summary.max_row]:
        c.font = bold
    for (mode, reasons), n in groups.groupby(['mode', 'reasons']).size().sort_values(ascending=False).items():
        summary.append(['', mode, reasons or '-', int(n)])
summary.append([])
summary.append(['category', 'agents'])
for c in summary[summary.max_row]:
    c.font = bold
for cat, n in cats.explode().value_counts().items():
    if cat:
        summary.append([cat, int(n)])
summary.column_dimensions['A'].width = 34
summary.column_dimensions['C'].width = 110

fill = PatternFill('solid', fgColor='DDE6F0')
for name, description, frame, cols in TABS:
    ws = wb.create_sheet(name[:31])
    ws.append([description])
    ws['A1'].font = Font(italic=True)
    cols = cols or list(frame.columns)
    ws.append(cols)
    for c in ws[2]:
        c.font = bold
        c.fill = fill
    for record in frame[cols].itertuples(index=False):
        ws.append(list(record))
    for i, col in enumerate(cols, 1):
        width = min(60, max(12, int(frame[col].astype(str).str.len().quantile(0.9)) + 2 if len(frame) else 12))
        ws.column_dimensions[get_column_letter(i)].width = width
    ws.freeze_panes = 'B3'
    if len(frame):
        ws.auto_filter.ref = f'A2:{get_column_letter(len(cols))}{len(frame) + 2}'
    for row in ws.iter_rows(min_row=3, max_row=min(ws.max_row, 3)):
        for c in row:
            c.alignment = Alignment(vertical='top')

wb.save(OUT)
print(f'wrote {OUT}')
