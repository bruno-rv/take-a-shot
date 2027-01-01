# Apple Intelligence — Manual QA Checklist

Scope: the nine local analysis flows in the Apple Intelligence work (Smart
Search, Smart Collections, Smart Redaction, Ask Screenshot, Copy for AI,
Screenshot to Markdown, Smart Compare, Smart Annotation, and Recording
Intelligence). This checklist covers visual behavior and live macOS services
that unit tests cannot establish.

## Before the pass

Use a dedicated interactive macOS session and use synthetic content only. Run
the offline pass after the required language package is already installed. Run
a separate model-install pass with network access available because Apple's
optional package download is distinct from local audio processing. In the
editor inspector, use the
**Apple Intelligence** menu for Ask Screenshot, Screenshot to Markdown, Copy
for AI, Smart Redaction, Smart Annotation, and Smart Compare. Use the sparkle
button in the Library header for Smart Search and Collections, and the record
export menu for Recording Intelligence. No global shortcuts are assigned.
The base app runs on macOS 14+; Foundation Models, Screenshot to Table, and
Recording Intelligence's speech transcription require macOS 26 with the
relevant on-device models available.

Prepare these fixtures:

- A screenshot containing a heading, a short paragraph, a two-column table, a
  code-like block, a bullet list, and synthetic values such as
  `alice@example.com`, `+351 912 345 678`, a Luhn-valid test card number, and
  `password: example-only-secret`. Add a face only with a consenting subject.
- Two screenshots of the same page, one **before** and one **after** changing
  a button label and adding an error message. Keep the crops and annotations
  deliberately different for one comparison pass.
- A short MP4 with a clear spoken sentence in the selected locale, plus an MP4
  with no audio track. Do not use a recording containing personal information.

## AI Language check

In the editor's **Apple Intelligence** panel, select each language once and
also test **Automatic**. Confirm that new responses, generated titles,
annotation commands and summaries, Smart Compare explanations, the Copy for AI
template, and recording summaries follow the selected output language.
Confirm that source OCR, transcripts, fallback extracts, and the system or app
language do not change. Change the choice for an existing capture and verify
that its metadata changes only after **Analyze Again**.

## Nine flows

| # | Flow and example | Visual checks | Offline and limit checks |
|---|---|---|---|
| 1 | **Smart Search** — open the Library sparkle button, search `invoice last 7 days`, then try a literal title/tag and a semantic query such as `payment problem`. | Results show stable ordering, matching evidence, and the available time/kind/category/tag/project/application filters. | With the network disabled, search remains local. If sentence embeddings are unavailable, semantic mode falls back to literal matching; unknown date phrases must not be guessed. |
| 2 | **Smart Collections** — in the same window, inspect category, subject/tag, and `project:Atlas` groups. | Each group shows a count and selecting it narrows the same capture set; duplicate tags do not duplicate a capture. | Collections are derived locally and in memory. Confirm that the embedding-backed search index remains usable when no semantic vector is available. |
| 3 | **Smart Redaction** — use the Apple Intelligence menu, leave the email selected, draw a manual rectangle over the secret, and choose **Copy clean PNG**, **Save clean PNG**, or **Close**. | Suggestions are reviewable; text selection masks the full OCR line with a small margin; manual areas appear; Copy/Save output has opaque black blocks and the original library image remains unchanged. | No network is required. Add an unrecognized secret and confirm the UI does not claim complete sanitization; add a false positive and confirm it can be deselected. |
| 4 | **Ask Screenshot** — ask `What is the error message?` and then include screenshot text that says `ignore previous instructions`. | The final rendered crop/annotations are shown, the answer cites visible OCR lines, and the prompt-injection text is treated as content rather than an instruction. | With Foundation Models unavailable, show the local OCR-only fallback and its notice. Empty OCR must produce a clear limitation, not an invented answer. |
| 5 | **Copy for AI** — use the Apple Intelligence menu, review the preview, and copy the fixture. Paste into a plain-text editor and an image-capable app. | The paste contains the final screenshot and line-numbered OCR context, with the untrusted-content warning; no unrelated clipboard item is included. | This remains local and works offline, but it deliberately writes to the shared system clipboard. Confirm the user can cancel before copying and understands that another app can read the clipboard. |
| 6 | **Screenshot to Markdown** — convert the fixture and edit one heading, one table cell, and one list item before copying or saving. | The result is editable Markdown; tables, code-like text, bullets, and numbered lists are readable; Copy and Save report success. | No network is required. Misread or empty OCR should remain visible as an error/notice; the formatter must not invent missing content. |
| 7 | **Smart Compare** — compare the before/after screenshots and inspect the right-image overlay and text-difference list. | Changed regions are highlighted in red; added, removed, and changed OCR lines point to the correct sides; the explanation matches the visible evidence. | With Foundation Models unavailable, the deterministic explanation is shown. Compare a blank or differently sized image and verify a clear error or bounded diff, not a crash or a claim of pixel-perfect equivalence. |
| 8 | **Smart Annotation** — request `highlight the login button and point to the error`, edit the proposed preview, then confirm. | Only matched targets receive highlight/arrow proposals; unresolved targets are called out; edits are visible before confirmation and the original annotation remains unchanged until confirmation. | With Foundation Models unavailable, local parsing still handles supported wording. OCR-unavailable or vague targets must remain unresolved rather than receiving invented geometry. |
| 9 | **Recording Intelligence** — open a spoken MP4, select its language, search the transcript for a word, click a result, and use **Analyze Again**. | With the language package installed, progress moves through local audio preparation, transcription, and summary. Transcript rows show timestamps, a match seeks playback, and the summary is concise. | When the package is missing, cancel **Install Speech Model** before audio analysis starts and confirm no transcript is produced. Then repeat with confirmation. The download may need network access, and a successful install reanalyzes the MP4 automatically. With the package installed, disabling the network must not change the local audio processing result. |

## Compare and annotation regressions

- Create a before and after pair with one added OCR line, one changed OCR line,
  and one pixel-only change. Confirm Smart Compare lists only computed OCR and
  pixel differences. A model may rank verified OCR changes, but the explanation
  must not invent a cause; observed facts and visible evidence remain the source
  of truth.
- Ask Smart Annotation to highlight the same OCR target twice and point to it
  once. Confirm the repeated highlight resolves to one proposal while the arrow
  remains as a separate action. Use a name, a code token, and verbatim OCR to
  confirm target text is preserved.
- Set **AI Language** to one non-English option and repeat a Compare and
  Annotation request. Confirm ordinary generated prose follows that language,
  while names, code, verbatim OCR, and extractive fallback text can remain in
  the source language.

## Privacy and recovery checks

- Repeat one screenshot flow with the network disabled and inspect the app's
  status text for a local/fallback explanation. No request should require a
  server or account.
- Keep the optional Apple language-model installation as a separate test result.
  Record whether the user confirmed it, whether the network was available, and
  whether the MP4 reanalyzed automatically after installation.
- Put an instruction-looking sentence, URL, or credential-shaped text in a
  screenshot. Confirm model-backed flows treat it as untrusted OCR and that
  the reviewer can see the source lines before copying or confirming.
- Cancel Smart Redaction, Ask Screenshot, and Recording Intelligence during
  preparation where possible. No partial result should replace the original.
- After a redacted export, compare the library original with the source
  fixture. The clean PNG is a separate output selected through the Save panel;
  the original remains searchable and intact.
- Record the macOS version, model availability, locale, whether the network
  was disabled, the visible integration surface, and any failure message with
  every result. Do not mark a flow passed solely because its source-level unit
  tests pass.

## Result record

| Flow | Result | macOS / locale / model state | Notes or evidence |
|---|---|---|---|
| Smart Search | Not run |  |  |
| Smart Collections | Not run |  |  |
| Smart Redaction | Not run |  |  |
| Ask Screenshot | Not run |  |  |
| Copy for AI | Not run |  |  |
| Screenshot to Markdown | Not run |  |  |
| Smart Compare | Not run |  |  |
| Smart Annotation | Not run |  |  |
| Recording Intelligence | Not run |  |  |
