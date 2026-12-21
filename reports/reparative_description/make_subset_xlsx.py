import csv
import sys

from openpyxl import Workbook
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.utils import get_column_letter

results_csv, out_xlsx = sys.argv[1:3]

LABELS = {"eadid": "EAD ID", "collection_title": "Collection title", "unittitle": "Unit title",
          "cid": "Component ID", "level": "Level", "dao": "Digitized?", "term": "Matching term",
          "field": "Field", "matched_text": "Matching text"}
WIDTHS = {"eadid": 9, "collection_title": 30, "unittitle": 40, "cid": 26, "level": 9, "dao": 11,
          "term": 13, "field": 14, "matched_text": 70}
WRAP = {"collection_title", "unittitle", "matched_text"}

with open(results_csv, newline="", encoding="utf-8") as f:
    reader = csv.reader(f)
    header = next(reader)
    rows = list(reader)

wb = Workbook()
ws = wb.active
ws.title = "Results"
ws.append([LABELS.get(h, h.replace("heading_", "Heading ")) for h in header])
for r in rows:
    ws.append(r)

fill = PatternFill("solid", fgColor="DDE4EE")
for i, h in enumerate(header, 1):
    ws.column_dimensions[get_column_letter(i)].width = WIDTHS.get(h, 32)
    head = ws.cell(row=1, column=i)
    head.font = Font(bold=True)
    head.fill = fill
for row in ws.iter_rows(min_row=2):
    for c in row:
        c.alignment = Alignment(wrap_text=header[c.column - 1] in WRAP or header[c.column - 1].startswith("heading_"),
                                vertical="top")
ws.freeze_panes = "A2"
ws.auto_filter.ref = ws.dimensions

wb.save(out_xlsx)
print(f"wrote {out_xlsx}: {len(rows)} rows, {len(header) - len(LABELS)} heading columns")
