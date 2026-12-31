# bloodwork

Local-first bloodwork ingestion, bidirectional US/SI unit conversion, longitudinal personal baseline statistics, derived clinical ratios, native macOS desktop viewer, and token-dense LLM context packing — written in [Blood](https://blood-lang.org/) (`0.0.28`).

- **Zero network capability:** `package.blood` omits `.Net`, statically guaranteeing at compile time that neither `bloodwork` nor any dependency can open a network socket.
- **US Conventional canonical view (with instant SI switching):** Normalizes mixed lab reports (`mg/dL`, `mmol/L`, `g/L`, `µmol/L`, `nmol/L`, `pmol/L`, `%` vs `mmol/mol` HbA1c, `µIU/mL`, `µkat/L`, etc.) into canonical US units (`--units us`, default) or SI (`--units si`).
- **67 built-in biomarkers across 11+1 canonical panels** (Lipids, Metabolic, Inflammation, Renal, Electrolytes, Hepatic, CBC, Nutrients, Thyroid, Hormones, Screening, plus Custom — with inline derived clinical ratios and clean canonical aliases) + automatic `custom.<slug>` preservation for specialty markers, censored comparators (`<0.5`), and nullable qualitative results (`Non-Reactive`).
- **10 pre-computed clinical ratios:** `Non-HDL-C`, `TG/HDL`, `TC/HDL`, `ApoB/ApoA1`, `HOMA-IR`, `Neutrophil/Lymphocyte (NLR)`, `BUN/Creatinine`, `AST/ALT`, `Transferrin Saturation %`, and `Free Testosterone %`.
- **Personal baseline stats & OCR guardrails:** Computes personal mean ± SD, prior-draw **Personal Z-scores**, 3-draw monotonic trend streaks (`RISING_3X` / `FALLING_3X`), and catches dropped-decimal OCR errors against physiological sanity bounds while safely excluding qualitative rows from numeric math.
- **Native macOS desktop UI (`bloodwork ui`):** Built natively in Blood with `pkg/ui`, `pkg/ui.app`, and `pkg/ui.desktop` (still zero `.Net` capability): single-draw Lab Report Viewer (horizontal range bullet bars, tiered Key Signals, draw stepper), calendar-time-proportional Longitudinal History charts (with ref/optimal bands, personal mean ± SD, up to 4 overlays, comparison matrix), and `⌘O` native file import directly into SQLite.
- **Staged PDF/text ingestion with lazy digital-first acquisition:** Cascades lazily through `$BLOODWORK_PDF_CMD` → native **macOS `PDFKit` 2D spatial extraction** (emits `DocumentIr` with normalized `(x, y, w, h)` blocks and tab-preserved rows; falls back per-page to 300-DPI Apple `Vision` OCR only when selectable text is absent) → `pdftotext -layout` → pure-Blood `pkg/pdf` → `darkline` → forced Vision OCR.
- **Data-only JSON Vendor Profiles & Allowlisted External Importers:** Locale settings (`date_order`, `decimal_style`, `ocr_languages`), vendor aliases, and OCR unit rewrites live in data-only JSON profiles (`quest_us`, `synlab_de`, `labcorp_us`, `generic`, plus user `~/.config/bloodwork/profiles/*.json`). External VLM/FHIR/custom-vendor stdio JSON plugins run **only** when explicitly allowlisted in `~/.config/bloodwork/importers.json` and selected via `--importer <name>`.

## Build & Test

```sh
blood check
blood lint
blood test
blood build bloodwork.main --release -o ./bloodwork
```

## Quick Start

```sh
# 1. Inspect 2D spatial DocumentIr JSON or row-aligned text on any PDF without touching SQLite
./bloodwork inspect report.pdf
./bloodwork inspect scanned.pdf --ocr-lang de-DE,en-US --force-ocr
./bloodwork text report.pdf

# 2. Preview normalization or ingest PDF, CSV, TSV, JSON, or text draws into local SQLite
./bloodwork ingest report.pdf --profile synlab_de --dry-run
./bloodwork ingest report.pdf --lab SYNLAB
./bloodwork ingest examples/history.csv

# 3. Manage vendor profiles and allowlisted external importers
./bloodwork profiles list
./bloodwork profiles validate ~/.config/bloodwork/profiles/my_lab.json
./bloodwork importers

# 4. Inspect stored draws and individual biomarker trajectories
./bloodwork draws
./bloodwork stats apob
./bloodwork stats --units si

# 5. Convert individual readings between US Conventional and SI
./bloodwork convert HbA1c 39 mmol/mol
./bloodwork convert "Vitamin D" 112 nmol/L

# 6. Pipe token-optimal longitudinal context directly into a local LLM
./bloodwork pack --last 5 --prompt "Review my cardiovascular, glycemic, and hormone trends and suggest follow-up questions." | ollama run qwen2.5:32b

# 7. Launch the native dark macOS desktop viewer (Report Viewer + Calendar-Time History + ⌘O Import)
./bloodwork ui
./bloodwork ui --units si
```

## Vendor Profiles (`~/.config/bloodwork/profiles/*.json`)

Bundled profiles: `quest_us`, `synlab_de`, `labcorp_us`, `generic`. Add custom data-only profiles (zero layout/regex DSL) under `$BLOODWORK_PROFILES_DIR` or `~/.config/bloodwork/profiles/<id>.json`, or pass `--profile path/to/profile.json`:

```json
{
  "id": "euro_custom",
  "display_name": "Euro Custom Lab",
  "lab_name": "EuroLab",
  "detect_contains": ["eurolab"],
  "detect_exclude": ["quest diagnostics"],
  "date_order": "dmy",
  "decimal_style": "comma",
  "ocr_languages": ["de-DE", "en-US"],
  "date_keywords": ["entnahmedatum", "collection date"],
  "dob_keywords": ["geburtsdatum"],
  "range_connectors": ["bis", "to"],
  "aliases": { "glukose nf": "glucose" },
  "unit_rewrites": { "mlu/l": "miu/l" }
}
```

## Canonical IR JSON Schema (Piped VLM / External Importers)

If you extract complex/scanned PDFs via a local vision/OCR model (`glm-ocr`, `olmOCR-2`, `qwen3-vl`) or an external FHIR converter, emit Canonical IR JSON (or a single `RawDraw` JSON object) and pipe into `bloodwork ingest - --format json` (or wire it via `--importer <name>`):

```json
{
  "extractor": "local-vlm",
  "draws": [
    {
      "date": "2026-03-18",
      "lab": "LabCorp",
      "fasted": true,
      "notes": "Morning fasted draw",
      "measurements": [
        { "name": "hs-CRP", "value": 0.5, "comparator": "<", "unit": "mg/L", "ref_range": "0.0-3.0" },
        { "name": "Hepatitis C Ab", "text_value": "Non-Reactive", "ref_range": "Non-Reactive" },
        { "name": "Lp-PLA2", "value": 165, "unit": "ng/mL", "ref_range": "<200" }
      ]
    }
  ]
}
```

## Allowlisted External Importers (`~/.config/bloodwork/importers.json`)

External binaries never auto-discover from `PATH` or the working directory. Configure an explicit allowlist at `$BLOODWORK_IMPORTERS_CONFIG` or `~/.config/bloodwork/importers.json`, then run `bloodwork ingest <file> --importer <name>`:

```json
{
  "importers": [
    {
      "name": "local-vlm",
      "command": ["python3", "/path/to/vlm_extractor.py"],
      "input_mode": "document_ir",
      "timeout_ms": 30000,
      "description": "Local VLM extractor reading DocumentIr JSON on stdin"
    }
  ]
}
```

Supported `input_mode` values: `"document_ir"` (pipes `DocumentIr` JSON to stdin), `"path"` (passes file path as final argv), and `"stdin"` (pipes raw file bytes to stdin).
