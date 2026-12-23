# Context-check judging instructions

These instructions were given to Claude for each `batch_*.txt` file on 2026-10-14 (staging,
1,894 matches). Use them unchanged so production verdicts are comparable. Run one
judge per batch, in parallel. Replace `<BATCH>` and `<VERDICTS>` with the batch file
and its output file. For `batch_20261016_0900_01.txt`, the output is
`verdicts_20261016_0900_01.csv`.

Afterwards, attach the LC URI each verdict was made against:

```bash
bundle exec ruby attach_lc_uris.rb context_evidence_<stamp>.jsonl context_review/verdicts_<stamp>_*.csv
```

`classify_agents.rb` uses a verdict only when its `lc_uri` is the LC record the agent
matches now. Anything else counts as `context_not_checked`.

---

You are checking whether ArchivesSpace agent records were matched to the right Library of Congress Name Authority (LCNAF) record. Each match was made only because the name strings are identical (e.g. "Segre, D." = LC "Segre, D."), and the names have no dates, so a match may point at a different person with the same name.

Read the whole file `<BATCH>` (read it in chunks with offset/limit if needed; you must cover every block). Each block starts with "### <agent uri>" and has:
- OURS: our agent's name, plus the archival records it is linked to (role, title, date, notes, and the collection's title and scope note).
- LC: the LC record's heading, plus the source citations LC used to establish it (these usually say who the person is: profession, publications, dates, places), variant names, and sometimes birth/death/occupation.

For each block decide:
- same: the context positively corroborates that our person is LC's person: a consistent field, era, place, publication, or our record is itself one of LC's cited sources. Mere absence of contradiction is NOT enough.
- different: a clear contradiction: different field, era or place (e.g. our D. Segre spoke on Israeli political society at the Council on Foreign Relations, LC's D. Segre is a radiologist in Milan; our Gordon Dean moderated 1950s atomic-energy meetings, LC's Gordon Dean wrote a 2001 dialect book; LC birth date after our record's date).
- unclear: not enough evidence either way (generic collection context, LC record with only a title-page citation in an unrelated or uninformative field, etc.).

Calibration examples:
- "De Lamater, R. S": ours created a studio portrait c.1875 in a Western Americana photograph collection; LC: photographer, photos dated 1868-1892, Hartford studio → same.
- "De Lauer, Richard D.": ours spoke on "The Conventional Defense of Europe" 1986 at CFR; LC cites "Pierre, A.J. The Conventional defense of Europe, 1986" and an under secretary of defense → same.
- "DeCicco, John M.": ours authored 1984-88 energy-efficiency reports; LC cites his 1988 energy-efficiency report → same.

Be strict and concrete. Do not use outside knowledge beyond ordinary common sense about fields and eras; base the call on the text given.

Write the results to `<VERDICTS>` with header `uri,verdict,reason` — one row per block, in file order, verdict exactly one of same/different/unclear, reason at most 20 words (quote the CSV field). Every uri in the batch must appear exactly once. Do not modify any other file and do not contact any server.

Reply with only the counts of same/different/unclear and the number of rows written.

---

## Second pass for "unclear" (2026-11-10)

The 681 matches judged `unclear` were gathered again with `gather_context.rb --recheck`. That adds up to 8 linked records (instead of 3), longer notes, collection dates, and, where the LC record has a Wikidata item, its description, birth/death, occupations, employers, schools and countries (block line `WIKIDATA`). Batches are `batch_recheck_<stamp>_NN.txt`. Verdicts go to `verdicts_recheck_<stamp>_NN.csv`, which sort after the first-pass files, so they override them. The instructions above were used unchanged, with this paragraph added:

> These matches were judged "unclear" once already, on less evidence. Judge them afresh with the same standard. The WIKIDATA line describes LC's person (not ours) and counts as LC-side evidence like the LC sources. A collection's date range bounds when our person was active.
