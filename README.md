# Take a Shot

<p align="center">
  <img src="docs/assets/app-icon.png" alt="Take a Shot app icon" width="160">
</p>

Take a Shot is a local-first macOS app for screenshots, screen recordings,
non-destructive annotations, and searchable capture history. It requires macOS
14 or later and uses only native Apple frameworks.

## Download

[Download Take a Shot 1.0 for Apple silicon](https://github.com/bruno-rv/take-a-shot/releases/download/v1.0.0/TakeAShot-1.0-macOS-arm64.zip) · [SHA-256 checksum](https://github.com/bruno-rv/take-a-shot/releases/download/v1.0.0/TakeAShot-1.0-macOS-arm64.zip.sha256)

This download is the `v1.0.0` snapshot for Apple silicon Macs running macOS
14 or later. The `main` branch includes newer changes.

Unzip the archive, drag **TakeAShot.app** to **Applications**, and launch it.
Click the scissors icon in the menu bar and choose **Open Editor**.

This build is ad hoc signed. Apple has not notarized it, so macOS may block it
on first launch.

## Build and run

Open `TakeAShot.xcodeproj` in Xcode, select the `TakeAShot` scheme, and run the
app on **My Mac**. You can also build and launch it from Terminal:

```bash
./script/build_and_run.sh
```

Run the automated macOS test suite before launching the app with:

```bash
./script/build_and_run.sh --verify
```

The verification command exits without launching the app if the build or tests
fail. The script also supports `--debug`, `--logs`, and `--telemetry`.

## Capture screenshots

Use the capture rail to choose a mode, configure the cursor, desktop-window,
and three-second delay options, and then start the capture.

- **Area** opens an overlay on each display. Drag to select an area, press
  **Return** to capture the current display, or press **Esc** to cancel.
- **Window** prompts you to choose an available window.
- **Fullscreen** captures a display at its native pixel dimensions.
- **Scrolling** prompts you to choose a window and then scrolls it vertically
  while showing frame and pixel progress. You can cancel while it runs.

The default global shortcut is **Shift-Command-1 (⇧⌘1)**. Use it anywhere in
macOS to open the area-selection overlay.
Each completed image is saved to the local library and opened in the editor.

Scrolling capture stops at 100 frames, 30,000 output pixels, or 60 seconds. It
also limits source width to 8,192 pixels and temporary output to 128 MiB. If a
safety limit produces a usable partial image, the app asks you to use or discard
it. Apps that block synthetic scrolling, protected content, changing layouts,
or frames without a reliable overlap can stop the operation with an error.

## Annotate and export

Choose a tool in the editor toolbar, and then work directly on the image:

- Drag with **Arrow**, **Highlight**, **Blur**, or **Crop**.
- Click with **Text** and enter the text. **Return** inserts a newline.
  **Command-Return**, **Esc**, or clicking outside the field confirms it. An
  empty or whitespace-only field is discarded.
- Use **Select** to click an annotation, drag it to move it, or drag a corner
  handle to resize it. Press **Delete** to remove the selected annotation.
- Use the toolbar or **Command-Z** and **Shift-Command-Z** to undo and redo.
- Adjust zoom from 25% to 400%. The inspector exposes the applicable color,
  stroke width, font size, highlight opacity, or blur radius control.

Edits and crop state are non-destructive: the app keeps the original capture
and stores annotations separately. **Copy screenshot** renders the current
annotations to the clipboard. **Export** saves a full-resolution PNG or JPEG;
JPEG export uses a solid background when the source contains transparency.

## Screenshot to Table

On macOS 26 or later, and when the app is built with the macOS 26 SDK or newer,
choose **Screenshot to Table** in the editor's Export panel. The operation reads
the current crop with Vision's document recognizer, so annotations and crop state
are included in the rendered input.

1. Select a detected table, enable or disable **First row is a header**, and
   correct any misread cells. A merged cell is kept in its top-left slot.
2. Copy the reviewed values as **TSV**, **CSV**, **Markdown**, **JSON**, or
   **SQL INSERT**, or choose **Export CSV** for a UTF-8 file.
3. Review generated SQL before using it. Take a Shot never executes SQL.

The editor keeps all cell values as strings, prefixes formula-like CSV/TSV
values with an apostrophe, and flattens embedded tabs and line breaks in TSV.
Edits are temporary and are discarded when the table window closes. Recognition
is limited to 10,000 rows, 256 columns, and 50,000 cells; crop to one smaller
table when the source is too large or ambiguous.

## Record MP4 or GIF

Use the recording bar below the editor:

1. Choose **MP4** or **GIF**.
2. For MP4, enable system audio, microphone audio, both, or neither.
3. Select **Record Video** or **Record GIF**, and choose a display or window.
4. Select **Stop** to finalize the recording, or **Cancel** while the recording
   is preparing or active.

MP4 uses H.264 at up to 30 frames per second. GIF has no audio, records at no
more than 10 frames per second, and caps its longest edge at 1,280 pixels. GIF
output duration is capped at 60 seconds; frames beyond that limit are ignored.
GIF staging is also limited to 512 MiB. Completed recordings are stored in the
local library only after finalization succeeds.

## Search and manage the local library

The inspector shows thumbnails and metadata for saved screenshots, MP4 files,
and GIF files. Search matches the title, OCR text, capture kind, and tags without
case sensitivity. OCR runs after an image is saved, so a new capture can take a
moment to appear in text search.

For each record, you can add comma-separated tags, open it, copy it, export it,
reveal its original in Finder, or delete it after confirmation. Opening an
image restores its saved annotation document. Image exports include those
annotations; recording exports preserve the original MP4 or GIF.

## Local AI analysis

The nine local analysis actions are available from the editor's **Apple
Intelligence** menu, the Smart Search button in the Library, and the export menu
for MP4 records. No global shortcuts are assigned or documented.

### AI Language

In the editor's **Apple Intelligence** panel, choose **AI Language**. The
choices are **English** as the default, **German**, **Spanish**, **French**,
**Portuguese (Brazil)**, **Portuguese (Portugal)**, and **Automatic**.
Automatic follows the language of the current content.

The choice controls new responses, generated titles, annotation commands and
summaries, Smart Compare explanations, the Copy for AI template, and recording
summaries. It does not translate source OCR, transcripts, or fallback extracts.
It leaves the system and app language unchanged. Existing metadata is refreshed
only when you choose **Analyze Again**.

Generated prose follows the chosen language when available. Names, code,
verbatim OCR, and extractive fallback text can remain in the source language.

| Feature | Current behavior | Important limits and controls |
| --- | --- | --- |
| **Smart Search** | Searches title, kind, OCR, recognized passages, category, summary, tags, and project. It supports literal, semantic, and automatic modes, plus exact time phrases such as `today`, `yesterday`, `last 7 days`, and their Portuguese equivalents. | Semantic mode uses local Natural Language sentence embeddings when available and falls back to literal matching. Passage vectors are stored with their model, revision, and source-text digest. |
| **Smart Collections** | Groups matching captures by category, metadata tag, subject tag, or a `project:`/`project/` tag and returns a query for each group. | Collections are derived in memory from the indexed library; selecting one narrows the Smart Search results. |
| **Smart Redaction** | Vision OCR, face detection, and local patterns suggest email, phone, card, IBAN, token, password, and secret regions. The review panel also accepts manual rectangles and renders an opaque black clean PNG. Text suggestions mask the full OCR line with a small margin. | Suggestions are heuristics, not a guarantee that every sensitive value was found. Review the image, select or deselect suggestions, draw missing areas, then **Copy clean PNG**, **Save clean PNG**, or **Close**. The original and its analysis index remain searchable after a clean export. |
| **Ask Screenshot** | Renders the final crop and annotations, runs Vision OCR, and answers a question from the numbered OCR lines. Foundation Models may answer on macOS 26+; a deterministic OCR-only answer is used otherwise. | Questions are limited to 1,000 characters and answers to 4,000 characters. OCR is untrusted quoted content; the model is instructed not to follow instructions in the image. No external service receives the screenshot. |
| **Copy for AI** | Prepares an editable handoff preview for the person or system receiving the screenshot. It includes an objective, detected error and stack-trace lines, detected code and commands, complete line-numbered OCR, and the final rendered screenshot. | Edit the preview before copying. The action does not call an AI service and writes the edited text plus PNG to the shared system clipboard. |
| **Screenshot to Markdown** | Converts OCR from the final rendered screenshot into editable Markdown, recognizing simple tables, code-like blocks, bullets, and numbered lists. The result can be copied or saved as `Screenshot.md`. | Formatting is deterministic and heuristic; it is not a layout-preserving document conversion. OCR errors remain possible and an empty result is reported instead of invented text. |
| **Smart Compare** | Compares two already-rendered images with a local pixel diff, Vision OCR line matching, changed/added/removed text, and red overlays on the right image. Foundation Models may rank verified OCR changes for a concise explanation. The review shows before and after text plus pixel facts from computed differences only and does not infer a cause. | Pixel comparison samples at most 1,024 × 1,024 and uses 16-pixel tiles, so it is a review aid rather than a proof of semantic equality. The model may rank verified evidence, but every visible claim remains grounded in computed pixels and OCR. OCR can be unavailable without blocking the visual diff. |
| **Smart Annotation** | Reads OCR, interprets a request such as “highlight the login button and point to the error,” and proposes editable highlight/arrow annotations. Foundation Models may help plan commands, with local parsing and target matching as the fallback. | Only highlight and arrow proposals are generated. Duplicate proposals are resolved by action and matched OCR target, while different actions on the same target remain separate. Unresolved targets are shown for review and no geometry is invented when OCR cannot locate a target. |
| **Recording Intelligence** | For an MP4 with an audio track, choose a supported language, extract audio locally, produce timestamped on-device speech segments, and search the transcript with playback seeking. A short summary uses Foundation Models when available or a local extractive fallback. | MP4 only. GIF and recordings without audio are unsupported. Transcription requires macOS 26, a supported language, and its on-device speech model. If the language package is absent, **Install Speech Model** asks for confirmation before using Apple's optional download. After a successful install, the MP4 is reanalyzed automatically. Installing a model may require network access. |

### Indexing, requirements, and privacy

Vision analyzes original saved still images, including existing images that have
not been analyzed yet. It uses overlapping native-resolution tiles so text in a
long scrolling capture remains locatable. MP4 and GIF recordings are outside
this screenshot index. Analysis is queued in the background, and an explicit
**Analyze Again** can retry a failed image.

For each still image, the metadata generator receives a bounded OCR sample (up
to 2,400 Unicode scalars). On macOS 26+, if the on-device Foundation Models
system model is ready and supports the detected language, it proposes a title,
category, up to five tags, and a short summary. Otherwise local Natural Language
tokenization, keyword rules, and excerpts produce extractive metadata. Original
titles and manually entered tags are never overwritten.

The rebuildable derived index is stored beside `index.json` at
`~/Library/Application Support/TakeAShot/intelligence.sqlite`. It contains
capture metadata, ordered OCR passages, and a `passage_embeddings` table with
model identifiers, revisions, dimensions, and source-text digests. It does not
own the original image or user-authored fields. SQLite transactions and
foreign-key deletion remove stale vectors with their passages; a missing or
known-corrupt cache can be rebuilt from the originals, while an unknown newer
schema is left untouched.

All analysis is local and no network service receives the image, OCR,
transcript, or metadata. The original remains in the library. Exporting a clean
PNG leaves the original capture and its local analysis index searchable.
**Copy for AI** uses the shared system clipboard, while clean PNG and Markdown
exports use a macOS Save panel and a location chosen by the user. Review those
destinations before sharing.

The library is stored under
`~/Library/Application Support/TakeAShot/`. Deleting a record removes its owned
original, thumbnail, annotation document, and metadata.

## Permissions and recovery

macOS controls the following capabilities in **System Settings > Privacy &
Security**:

- **Screen & System Audio Recording** is required for screenshots and screen
  recordings. If access is denied, the app explains the failure and offers to
  open the relevant settings pane.
- **Accessibility** is required only for automatic scrolling capture. If access
  is denied, the app offers to open Accessibility settings.
- **Microphone** is required only when microphone audio is enabled for MP4. If
  access is denied, you can retry the same selected source without microphone
  audio or open Microphone settings yourself.

After granting Screen Recording or Accessibility access, macOS can require you
to restart the app before the change takes effect.

## Current scope

Cloud upload, public links, accounts, and synchronization are not supported.
Captures and recordings remain on this Mac unless you copy or export them.

Scrolling capture is vertical only. Recording and capture of protected content
can be restricted by macOS or by the source app.
