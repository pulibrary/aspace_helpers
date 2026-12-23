import csv
import html
import glob
import json
import os
import sys
from datetime import date

from openpyxl import Workbook
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.worksheet.datavalidation import DataValidation

HERE = os.path.dirname(os.path.abspath(__file__))
STAFF = 'https://aspace.princeton.edu/staff'
OUTPUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, f'agents_review_{date.today():%Y%m%d}.xlsx')

TABS = [
    ('Combined names', 'One record holds several people, or a name with extra words ("and others", "former owner", titles).',
     ['several_people_in_one', 'inverted_runon_multi']),
    ('Wrong type', 'Looks like the wrong kind of agent (a body entered as a person, or LC has it as another type).',
     ['looks_corporate', 'family_not_family', 'lc_type_mismatch_100', 'lc_type_mismatch_110', 'lc_type_mismatch_151']),
    ('Extra text in name', 'The name carries a title, date or subdivision that belongs elsewhere.',
     ['dates_in_name', 'subject_subdivision_in_name']),
    ('Corporate hierarchy', 'A corporate name that probably needs splitting into body and sub-body, or reads like a subject.',
     ['subordinate_runon', 'princeton_subject_like']),
    ('LC match unclear', 'LC has a record with exactly this name, but the evidence does not show it is the same person.',
     ['context_unclear', 'context_not_checked']),
    ('LC name differs', 'Linked to an LC record through VIAF/Wikidata, but the names or dates do not agree.',
     ['lc_name_dissimilar', 'lc_dates_conflict']),
    ('Several LC records', 'Wikidata links this agent to more than one LC record.',
     ['wikidata_has_several_lc_ids']),
    ('LC record unusable', 'The matching LC record is a name/title record or was cancelled without a single replacement.',
     ['lc_record_is_name_title', 'lc_record_deprecated_no_single_replacement']),
]

ISSUE_TEXT = {
    'several_people_in_one': 'several people in one record',
    'inverted_runon_multi': 'name has extra parts that could not be split automatically',
    'looks_corporate': 'person record with a corporate-looking name',
    'family_not_family': 'family record that does not look like a family',
    'lc_type_mismatch_100': 'LC has this as a person',
    'lc_type_mismatch_110': 'LC has this as a corporate body',
    'lc_type_mismatch_151': 'LC has this as a place (jurisdiction)',
    'dates_in_name': 'year inside the name',
    'subject_subdivision_in_name': 'subject-style "--" subdivision in the name',
    'subordinate_runon': 'sub-body run into the main name',
    'princeton_subject_like': 'reads like a subject (e.g. Princeton University -- Students)',
    'context_unclear': 'same name as an LC record; evidence inconclusive',
    'context_not_checked': 'same name as an LC record; not yet checked',
    'lc_name_dissimilar': 'LC heading differs from our name',
    'lc_dates_conflict': 'LC dates conflict with ours',
    'wikidata_has_several_lc_ids': 'several LC records via Wikidata',
    'lc_record_is_name_title': 'LC record is a name/title (a work), not the agent',
    'lc_record_deprecated_no_single_replacement': 'LC record cancelled, no single replacement',
}

DECISIONS = ['Use LC heading', 'Keep as is', 'Fix name (see notes)', 'Change type (see notes)',
             'Merge (see notes)', 'Delete', 'Other (see notes)']

COLUMNS = [('Agent', 22), ('Name', 40), ('Type', 11), ('Source', 8), ('Issue', 34), ('Other issues', 26),
           ('LC candidate', 34), ('LC record', 16), ('What LC says', 50), ('Check notes', 44),
           ('Linked records', 9), ('Repositories', 12), ('Collections', 44), ('Example records', 44),
           ('Roles', 14), ('Decision', 22), ('Archivist notes', 40)]


def load_csv(path):
    # bearer:disable python_lang_path_traversal
    with open(path, encoding='utf-8-sig', newline='') as f:
        return list(csv.DictReader(f))


def issues(row):
    found = []
    for field in ('hold_reason', 'review_reason', 'structural_review'):
        for part in (row.get(field) or '').split(';'):
            part = part.strip()
            if part and part not in found:
                found.append(part)
    return found


def staff_link(uri):
    kind, number = uri.split('/')[2], uri.split('/')[3]
    slug = {'people': 'agent_person', 'corporate_entities': 'agent_corporate_entity', 'families': 'agent_family',
            'software': 'agent_software'}[kind]
    return f'{STAFF}/agents/{slug}/{number}'


def main():
    rows = load_csv(os.path.join(HERE, 'agents_classified.csv'))
    context = {}
    with open(os.path.join(HERE, 'review_context.jsonl'), encoding='utf-8') as f:
        for line in f:
            item = json.loads(line)
            context[item['uri']] = item
    with open(os.path.join(HERE, 'authority_cache', 'lc_evidence.json'), encoding='utf-8') as f:
        evidence = json.load(f)
    with open(os.path.join(HERE, 'authority_cache', 'wikidata_by_viaf.json'), encoding='utf-8') as f:
        wikidata = json.load(f)
    name_checks = {}
    for path in sorted(glob.glob(os.path.join(HERE, 'context_review', 'name_checks_*.csv'))):
        for r in load_csv(path):
            name_checks[r['uri']] = r

    tabbed = {name: [] for name, _, _ in TABS}
    for row in rows:
        if row['uri'] not in context:
            continue
        found = issues(row)
        for name, _, keys in TABS:
            primary = next((i for i in found if i in keys), None)
            if primary:
                tabbed[name].append((row, primary, [i for i in found if i != primary]))
                break

    wb = Workbook()
    readme = wb.active
    readme.title = 'Read me'
    sheets = []
    for name, blurb, _ in TABS:
        ws = wb.create_sheet(name)
        sheets.append((ws, name, blurb))
        ws.append([c for c, _ in COLUMNS])
        for i, (_, width) in enumerate(COLUMNS, start=1):
            ws.column_dimensions[ws.cell(1, i).column_letter].width = width
            ws.cell(1, i).font = Font(bold=True, color='FFFFFF')
            ws.cell(1, i).fill = PatternFill('solid', fgColor='4F5B66')
        ws.freeze_panes = 'C2'
        dv = DataValidation(type='list', formula1='"' + ','.join(DECISIONS) + '"', allow_blank=True)
        ws.add_data_validation(dv)
        for row, primary, others in sorted(tabbed[name], key=lambda t: (t[1], t[0]['title'].lower())):
            ctx = context[row['uri']]
            lccn = (row.get('lc_uri') or '').rstrip('/').split('/')[-1] if row.get('lc_uri') else ''
            lc_label = row.get('lc_label') or ''
            says = '; '.join((evidence.get(lccn) or {}).get('sources', [])[:2]) if lccn else ''
            if primary == 'wikidata_has_several_lc_ids':
                ids = (wikidata.get(row.get('viaf_id') or '') or {}).get('lc', [])
                lc_label = ' | '.join(ids)
                says = 'Open each: ' + ' '.join(f'https://id.loc.gov/authorities/names/{i}' for i in ids)
            note = row.get('context_reason') or ''
            if row['uri'] in name_checks:
                check = name_checks[row['uri']]
                note = f"Name check: {check['verdict']}. {check['reason']}"
            collections = html.unescape('; '.join(f"{c['id']} {c['title']}" for c in ctx['collections']))
            ws.append([row['uri'], row['title'], row['type'].replace('agent_', ''), row['source'],
                       ISSUE_TEXT.get(primary, primary), '; '.join(ISSUE_TEXT.get(o, o) for o in others),
                       lc_label, lccn, says, note, ctx['linked_total'], ', '.join(ctx['repositories']),
                       collections, html.unescape(' | '.join(t or '' for t in ctx['titles'])), row['roles'], None, None])
            r = ws.max_row
            ws.cell(r, 1).hyperlink = staff_link(row['uri'])
            ws.cell(r, 1).style = 'Hyperlink'
            if lccn:
                ws.cell(r, 8).hyperlink = row['lc_uri']
                ws.cell(r, 8).style = 'Hyperlink'
            for c in range(1, len(COLUMNS) + 1):
                ws.cell(r, c).alignment = Alignment(vertical='top', wrap_text=c in (2, 5, 6, 7, 9, 10, 13, 14, 17))
            dv.add(f'P{r}')
        ws.auto_filter.ref = ws.dimensions

    total = sum(len(v) for v in tabbed.values())
    lines = [
        ('Agent records for review', True),
        (f'ArchivesSpace production, {date.today():%B %-d, %Y}. {total} agents.', False),
        ('', False),
        ('The agent cleanup has already been applied automatically where the evidence was clear:', False),
        ('LC headings adopted, VIAF/LCNAF sources and identifiers fixed, duplicates merged, unused agents deleted,', False),
        ('punctuation and name parts tidied. What is left here needs a person to decide.', False),
        ('', False),
        ('How to use', True),
        ('Each agent appears on one tab only, under its main issue; "Other issues" lists anything else.', False),
        ('"Agent" links to the record in the staff interface; "LC record" links to id.loc.gov.', False),
        ('"What LC says" quotes LC\'s source citations; "Check notes" is the automated check\'s reasoning.', False),
        ('"Collections" and "Example records" show where the agent is used. A blank "Collections" means', False),
        ('the agent is linked only to accessions (about 200 agents, mostly University Archives).', False),
        ('Pick a "Decision" from the list and add notes. Edits can be made directly in ArchivesSpace,', False),
        ('or returned here and applied in bulk.', False),
        ('', False),
        ('Tabs', True),
    ]
    for ws, name, blurb in sheets:
        lines.append((f'{name} ({ws.max_row - 1}): {blurb}', False))
    lines += [
        ('', False),
        ('Not on this list', True),
        ('Agents that LC records showed to be someone else, or whose only LC match is an undifferentiated', False),
        ('name record, were kept as local names. Two agents are on hold: /agents/corporate_entities/1773', False),
        ('(Title IX) and /5553 (House Committee on Un-American Activities).', False),
    ]
    for text, bold in lines:
        readme.append([text])
        readme.cell(readme.max_row, 1).font = Font(bold=bold, size=14 if readme.max_row == 1 else 11)
    readme.column_dimensions['A'].width = 110
    wb.save(OUTPUT)
    print(f'{total} agents -> {OUTPUT}')
    for ws, name, _ in sheets:
        print(f'  {name}: {ws.max_row - 1}')


main()
