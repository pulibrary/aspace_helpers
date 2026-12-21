import csv
import sys

from openpyxl import Workbook
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.utils import get_column_letter

source = sys.argv[1] if len(sys.argv) > 1 else "link_triage.csv"
out = sys.argv[2] if len(sys.argv) > 2 else "link_triage.xlsx"
WIDTHS = {"category": 22, "url": 60, "status": 10, "final_url": 45, "record_uri": 38, "linked_object_uri": 38,
          "collection_uri": 30, "ead_id": 12, "record_type": 16, "repo_id": 8, "field": 26, "error": 40}

# bearer:disable python_lang_path_using_user_input
with open(source, newline="", encoding="utf-8") as f:
    reader = csv.reader(f)
    headers = next(reader)
    rows = list(reader)

category = headers.index("category")
sheets = {
    "Links to fix": [row for row in rows if row[category] != "internal_file_path"],
    "Internal file paths": [row for row in rows if row[category] == "internal_file_path"],
}

workbook = Workbook()
workbook.remove(workbook.active)
for title, sheet_rows in sheets.items():
    sheet = workbook.create_sheet(title)
    sheet.append(headers)
    for row in sheet_rows:
        sheet.append(row)
    for cell in sheet[1]:
        cell.font = Font(name="Arial", bold=True, color="FFFFFF")
        cell.fill = PatternFill("solid", fgColor="44546A")
        cell.alignment = Alignment(vertical="center")
    for row in sheet.iter_rows(min_row=2):
        for cell in row:
            cell.font = Font(name="Arial")
    for i, header in enumerate(headers, start=1):
        sheet.column_dimensions[get_column_letter(i)].width = WIDTHS.get(header, 18)
    sheet.freeze_panes = "A2"
    sheet.auto_filter.ref = sheet.dimensions

workbook.save(out)
for title, sheet_rows in sheets.items():
    print(f"{title}: {len(sheet_rows)} rows")
print(f"written to {out}")
