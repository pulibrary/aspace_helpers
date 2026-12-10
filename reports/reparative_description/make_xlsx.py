import csv
import re
import sys
from collections import Counter, defaultdict
from datetime import date

from openpyxl import Workbook, load_workbook
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.utils import get_column_letter

results_csv, previous_xlsx, tracking_xlsx, out_xlsx = sys.argv[1:5]

CID = re.compile(r"(?:aspace_)?((?:C|WC)\d{3,4}_c[\w-]+)")


def norm(cid):
    return (cid or "").removeprefix("aspace_")


previous = set()
for row in load_workbook(previous_xlsx, read_only=True).active.iter_rows(values_only=True):
    if row and row[0]:
        previous.add((row[0], norm(row[2]), row[3]))

tracked = defaultdict(set)
for ws in load_workbook(tracking_xlsx, read_only=True).worksheets:
    for row in ws.iter_rows(values_only=True):
        for cell in row:
            if isinstance(cell, str):
                for m in CID.finditer(cell):
                    tracked[m.group(1)].add(ws.title)

with open(results_csv, newline="", encoding="utf-8") as f:
    rows = list(csv.DictReader(f))

wb = Workbook()
ws = wb.active
ws.title = "Results"
headers = ["EAD ID", "Collection title", "Unit title", "Component ID", "Level", "Digitized?",
           "Matching term", "Field", "Matching text", "In 2025 report?", "Already in tracking sheet"]
ws.append(headers)
for r in rows:
    cid = norm(r["cid"])
    ws.append([r["eadid"], r["collection_title"], r["unittitle"], r["cid"], r["level"], r["dao"],
               r["term"], r["field"], r["matched_text"],
               "yes" if (r["eadid"], cid, r["term"]) in previous else "no",
               "; ".join(sorted(tracked.get(cid, []))) if cid else ""])

widths = [9, 30, 40, 26, 10, 11, 14, 15, 80, 11, 30]
head_fill = PatternFill("solid", fgColor="DDE4EE")
for i, w in enumerate(widths, 1):
    ws.column_dimensions[get_column_letter(i)].width = w
for c in ws[1]:
    c.font = Font(bold=True)
    c.fill = head_fill
    c.alignment = Alignment(wrap_text=True, vertical="top")
for row in ws.iter_rows(min_row=2):
    for c in row:
        c.alignment = Alignment(wrap_text=c.column in (2, 3, 9, 11), vertical="top")
ws.freeze_panes = "A2"
ws.auto_filter.ref = ws.dimensions

by_coll = defaultdict(list)
for r in rows:
    by_coll[(r["eadid"], r["collection_title"])].append(r)
sm = wb.create_sheet("By collection")
sm.append(["EAD ID", "Collection title", "Rows", "Components", "Digitized components", "Terms found"])
for (eadid, title), rs in sorted(by_coll.items()):
    comps = {r["cid"] for r in rs}
    dig = {r["cid"] for r in rs if r["dao"] == "yes" and r["cid"]}
    terms = Counter(r["term"] for r in rs)
    sm.append([eadid, title, len(rs), len(comps), len(dig),
               ", ".join(f"{t} ({n})" for t, n in terms.most_common())])
for i, w in enumerate([9, 50, 8, 12, 12, 90], 1):
    sm.column_dimensions[get_column_letter(i)].width = w
for c in sm[1]:
    c.font = Font(bold=True)
    c.fill = head_fill
sm.freeze_panes = "A2"
sm.auto_filter.ref = sm.dimensions

about = wb.create_sheet("About")
notes = [
    ("Indigenous Collections Lexicon search", ""),
    ("Run date", date.today().isoformat()),
    ("Source", "Current finding aids exported from ArchivesSpace (published content, including digital objects) on the run date."),
    ("Collections searched", f"{len(set(r['eadid'] for r in rows))} of 46 had at least one match; see the 'By collection' tab."),
    ("Terms", "Page one of the Indigenous Collections Lexicon, Altar through Witchcraft (26 terms)."),
    ("Matching", "Case-insensitive. A term matches at the start of a word with any ending, so 'dance' finds dances, dancers and dancing, and 'ceremony' finds ceremonies. It does not match inside another word (e.g. 'altar' does not match Gibraltar, 'rite' does not match writer). Some false positives remain, e.g. Churchill, Chantilly, designated, hospitality, objection."),
    ("Rows", "One row per term per piece of text: a component can appear several times if several terms or fields match."),
    ("Field", "The finding aid element containing the match, e.g. unittitle, scopecontent, bioghist, or subject/geogname/persname for subject headings. Collection-level matches have no component ID."),
    ("Digitized?", "Yes if the component itself has a linked digital object. For collection-level rows this reflects only the collection record, not its components."),
    ("In 2025 report?", "Yes if the same component and term appeared in the November 2025 report."),
    ("Already in tracking sheet", "Tabs of 'Firestone collections - culturally sensitive materials' where this component ID already appears."),
]
for k, v in notes:
    about.append([k, v])
about["A1"].font = Font(bold=True, size=13)
about.column_dimensions["A"].width = 24
about.column_dimensions["B"].width = 110
for row in about.iter_rows(min_row=2):
    row[0].font = Font(bold=True)
    for c in row:
        c.alignment = Alignment(wrap_text=True, vertical="top")

wb.save(out_xlsx)
new = sum(1 for r in ws.iter_rows(min_row=2, values_only=True) if r[9] == "no")
seen = sum(1 for r in ws.iter_rows(min_row=2, values_only=True) if r[10])
print(f"wrote {out_xlsx}: {len(rows)} rows, {new} not in 2025 report, {seen} already in tracking sheet")
