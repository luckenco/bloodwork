# bloodwork

Local-first bloodwork ingestion, bidirectional US/SI unit conversion, longitudinal personal baseline statistics, derived clinical ratios, and token-dense LLM context packing — written in [Blood](https://blood-lang.org/) (`0.0.28`).

- **Zero network capability:** `package.blood` omits `.Net`, statically guaranteeing at compile time that neither `bloodwork` nor any dependency can open a network socket.
- **US Conventional canonical view (with instant SI switching):** Normalizes mixed lab reports (`mg/dL`, `mmol/L`, `g/L`, `µmol/L`, `nmol/L`, `pmol/L`, `%` vs `mmol/mol` HbA1c, `µIU/mL`, etc.) into canonical US units (`--units us`, default) or SI (`--units si`).
- **61 built-in biomarkers across 8 panels** (Lipids, Metabolic, Renal, Hepatic, Inflammation, CBC, Nutrients, Thyroid/Hormones — with both English and German/Synlab aliases) + automatic `custom.<slug>` preservation for specialty markers.
- **10 pre-computed clinical ratios:** `Non-HDL-C`, `TG/HDL`, `TC/HDL`, `ApoB/ApoA1`, `HOMA-IR`, `Neutrophil/Lymphocyte (NLR)`, `BUN/Creatinine`, `AST/ALT`, `Transferrin Saturation %`, and `Free Testosterone %`.
- **Personal baseline stats & OCR guardrails:** Computes personal mean ± SD, prior-draw **Personal Z-scores**, 3-draw monotonic trend streaks (`RISING_3X` / `FALLING_3X`), and catches dropped-decimal OCR errors against physiological sanity bounds.
- **Multi-format + native macOS Vision OCR PDF ingestion:** Supports CSV, TSV, JSON (ideal target schema for local VLM/OCR models like `glm-ocr` or `olmOCR-2`), plain-text lab reports, and PDFs (cascading through `$BLOODWORK_PDF_CMD` → `darkline` → built-in **macOS `PDFKit` + Apple `Vision` Neural Engine OCR** with `(y, x)` table-row reconstruction → `pdftotext -layout` → pure-Blood `pkg/pdf`).

## Build & Test

```sh
blood check
blood test
blood lint
blood build bloodwork.main --release -o ./bloodwork
```

## Quick Start

```sh
# 1. Inspect row-aligned OCR text or preview unit normalization on any PDF without touching SQLite
./bloodwork text private/labs_2026.pdf
./bloodwork ingest private/labs_2026.pdf --lab Synlab --dry-run

# 2. Ingest PDF, CSV, JSON, or text draws into local SQLite
./bloodwork ingest private/labs_2026.pdf --lab Synlab
./bloodwork ingest examples/history.csv

# 3. Inspect stored draws and individual biomarker trajectories
./bloodwork draws
./bloodwork stats apob
./bloodwork stats --units si

# 4. Convert individual readings between US Conventional and SI
./bloodwork convert HbA1c 39 mmol/mol
./bloodwork convert "Vitamin D" 112 nmol/L

# 5. Pipe token-optimal longitudinal context directly into a local LLM
./bloodwork pack --last 5 --prompt "Review my cardiovascular, glycemic, and hormone trends and suggest follow-up questions." | ollama run qwen2.5:32b
```

## Local VLM / OCR JSON Schema

If you extract scanned image PDFs via a local vision/OCR model (`glm-ocr`, `olmOCR-2`, `qwen3-vl`), emit this JSON shape and pipe directly into `bloodwork ingest - --format json`:

```json
{
  "date": "2026-12-30",
  "lab": "Quest",
  "fasted": true,
  "notes": "Morning fasted draw",
  "results": [
    { "name": "ApoB", "value": 74, "unit": "mg/dL", "ref_range": "<90" },
    { "name": "HbA1c", "value": 5.1, "unit": "%", "ref_range": "4.0-5.6" }
  ]
}
```

## TODO

- [ ] **Cross-platform scanned PDF OCR:** Built-in PDF OCR currently uses macOS native frameworks. If we ever need scanned PDF ingestion on Linux/Windows (without installing `darkline`) or run into tricky lab report layouts, add an optional local OCR model pass (e.g., via Ollama).
