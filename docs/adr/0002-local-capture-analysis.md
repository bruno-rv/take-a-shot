# Local screenshot analysis and retrieval

## Ownership

The library’s JSON index owns capture IDs, file paths, original titles, manual
tags and references to editable annotations. Older records can contain plain
OCR text. They remain searchable while the app builds a separate SQLite index.
Library results combine the two stores in memory. A write to manual tags or
annotations cannot write generated fields back into the JSON index.

The app processes saved still images locally. Vision reads original pixels.
The language model receives a bounded sample of OCR text and has no tools.
Local extraction is available without Apple Intelligence. Clipboard contents,
Text Sniper selections, recordings and table editor sessions are outside the
analysis index. Screenshot to Table uses a rendered snapshot of current edits.

## Index contract

| Storage | Identity | Purpose |
| --- | --- | --- |
| `captures` | `capture_id` | Original file fingerprint, pipeline version, analysis time and typed metadata encoded as JSON. Metadata includes title, category, tags, summary, language and generator. |
| `passages` | `capture_id` + `ordinal` | Ordered source text, SHA-256 digest of UTF-8 text, and recognized lines with confidence and geometry. |

Each line’s bounding rectangle uses fractions of the original image measured
from the top left. Multiply by the original width and height to locate the
evidence. The chunker targets 800 characters and keeps whole lines, even for
longer lines. Repeated text in different locations has distinct ordinals.

## Lifetime and consistency

The library queues missing or stale images at load. Recognition and generation
run outside the library lock. Before committing results, the worker reacquires
the lock and verifies that the same original still exists. Replacing a capture
and its passages is one transaction. Deleting a capture cascades to its
passages. An empty OCR result is a completed analysis. Failed jobs can be
retried explicitly or on the next launch.

SQLite’s `user_version` tracks schema compatibility. A separate pipeline
version invalidates derived data when recognition or chunking changes. The
library can recreate a missing or corrupt index from originals. It leaves
unknown newer schemas intact.

## Future semantic search and RAG

Search currently matches text and metadata locally. No embeddings are computed.
A future embedding table can reference the passage key with cascading deletion,
record the embedding model identifier and revision, and use the text digest
to validate reuse. Match the query and passage model versions before scoring.
Use source passages for evidence and generated fields for discovery. Recheck
the current capture and permissions before presenting a citation. Any future
export of retrieved content must account for cropping and redaction because
the indexed coordinates refer to the unedited original.

## Implementation amendment — 2026-12-31

This amendment records the local analysis decision without rewriting the
historical decision above. The JSON index remains the source of truth for
user-authored capture data, and `intelligence.sqlite` remains rebuildable
derived data.

### Recognition and metadata

`VisionOCRService` reads original still-image pixels with accurate Vision OCR,
automatic language detection, and overlapping native-resolution tiles. It
persists ordered `OCRLine` values, confidence, and top-left normalized geometry
as passages. MP4 and GIF recordings are not part of this screenshot index.

`LocalMetadataGenerator` receives at most 2,400 Unicode scalars of OCR text.
On macOS 26 or later it may call the available on-device Foundation Models
system model when that model supports the detected locale. Its response is
validated into a bounded title, one supported category, up to five tags, and a
short summary. When the model is unavailable, local Natural Language
tokenization, keyword rules, and excerpts produce extractive metadata. The
original title and manual tags are never written back by this process.

### Retrieval and collections

`SmartSearchEngine` now contains literal, semantic, and automatic modes, exact
relative-time parsing, metadata/kind/tag/project filters, and
match evidence from OCR passages. Its semantic path uses local Natural
Language sentence embeddings when a language embedding is available. The
current implementation stores passage vectors in `passage_embeddings` with the
model identifier, revision, dimensions, and source-text digest; reads reject a
stale digest or mismatched model revision. `collections(in:matching:)` derives
category, subject, tag, and project groups (including `project:` and `project/`
tags) in memory. The embedding index is a local SQLite cache and not an
external vector database.

### Separate local tools

The following tools deliberately do not write generated fields into the
analysis index:

- Smart Redaction combines Vision OCR, face rectangles, and local sensitive
  value patterns. A person reviews suggestions and manual areas before an
  opaque black PNG is copied or saved; text suggestions cover the full OCR line
  with a small margin, and closing cancels the review. The library original and
  its analysis index remain searchable after a clean export.
- Ask Screenshot and Screenshot to Markdown operate on a final rendered
  crop/annotation image. They OCR that rendered image, constrain model prompts
  to untrusted quoted OCR, and keep answer and formatting fallbacks local.
- Copy for AI prepares an editable handoff preview with an objective, detected
  error and stack-trace lines, detected code and commands, complete
  line-numbered OCR, and the final rendered screenshot. The user can edit the
  preview before copying its text and PNG to the shared system clipboard.
- Smart Compare compares two already-rendered images with a bounded local
  pixel sample, OCR line matching, and optional on-device Foundation Models
  explanation. Smart Annotation proposes only highlight and arrow items from
  OCR-matched targets and requires an explicit editable confirmation.
- Recording Intelligence handles MP4 files with audio only. It extracts audio
  locally, requires macOS 26 SpeechTranscriber support and an installed model,
  returns timestamped transcript segments, and optionally summarizes them with
  Foundation Models or a local extractive fallback. It is not persisted in the
  screenshot index.

Screenshot to Table remains a rendered-editor operation outside this index. It
uses the macOS 26 document recognizer, keeps cells as strings, and requires a
human to review before copying or exporting. It never executes generated SQL.

### Semantic search decision

Smart Search uses an in-process sentence-embedding path and a persisted local
embedding table. The table records model identity and revision, validates
passage text digests, cascades on passage deletion, and re-checks the current
source before presenting evidence.

All of these paths are local. Model prompts treat OCR or transcript text as
untrusted data. Clean PNG export leaves the original capture and its analysis
index searchable. Copy for AI uses the shared clipboard, and clean PNG or
Markdown exports use a user-selected Save panel location. Review before
sharing.
