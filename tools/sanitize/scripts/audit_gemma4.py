#!/usr/bin/env -S uv run --python 3.11 --script
# /// script
# requires-python = ">=3.11,<3.14"
# dependencies = [
#   "mlx-lm>=0.24.0",
# ]
# ///
"""Fail-closed local PII leak auditor using cached mlx-community/gemma-4-31b-it-bf16.

Protocol (stdio JSON, mirroring bloodwork's external stdio importer contract):
  stdin:  {"text": "...", "source_path": "...", "mode": "..."}
  stdout: {"pass": bool, "findings": [{"kind": "...", "quote": "...", "reason": "..."}]}
"""

from __future__ import annotations

import json
import os
import sys

MODEL_ID = os.environ.get("SANITIZE_AUDIT_MODEL", "mlx-community/gemma-4-31b-it-bf16")

SYSTEM_PROMPT = (
    "You are a strict German/English medical privacy auditor. Inspect the sanitized lab report text "
    "for ANY residual personal or identifying information: real person names (ignore synthetic placeholders "
    "'Max Mustermann', 'MUSTERMANN, MAX', 'Dr. med. Erika Muster', 'Musterlabor GmbH', 'Musterstraße 1', "
    "'[HEADER_REDACTED]', '[FOOTER_REDACTED]'), dates of birth (ignore synthetic '01.01.1970' / '1970-01-01'), "
    "real street addresses, phone numbers, emails, IBANs, real patient/insurance/doctor IDs, or non-placeholder "
    "clinic/doctor names. Ignore clinical biomarker names, units, assay methods, reference ranges, vendor names "
    "('SYNLAB', 'Quest Diagnostics', 'LabCorp'), and synthetic numeric results. "
    'Respond ONLY with valid JSON: {"pass": true|false, "findings": [{"kind": "person|dob|address|id|org|other", '
    '"quote": "", "reason": "short PII-free reason"}]}.'
)


def emit(passed: bool, findings: list[dict[str, str]]) -> int:
    sys.stdout.write(json.dumps({"pass": passed, "findings": findings}, ensure_ascii=False) + "\n")
    sys.stdout.flush()
    return 0 if passed else 1


def normalize_findings(raw_findings: object) -> list[dict[str, str]]:
    out: list[dict[str, str]] = []
    if not isinstance(raw_findings, list):
        return out
    for item in raw_findings:
        if isinstance(item, dict):
            kind = str(item.get("kind", "pii")).strip() or "pii"
            quote = str(item.get("quote", "")).strip()
            reason = str(item.get("reason", "potential residual PII")).strip() or "potential residual PII"
            out.append({"kind": kind, "quote": quote, "reason": reason})
        elif str(item).strip():
            out.append({"kind": "pii", "quote": "", "reason": str(item).strip()})
    return out


def main() -> int:
    os.environ["HF_HUB_OFFLINE"] = "1"
    try:
        payload = json.loads(sys.stdin.read() or "{}")
        text = str(payload.get("text", ""))
        if not text.strip():
            return emit(False, [{"kind": "input", "quote": "", "reason": "empty input text"}])
        from mlx_lm import generate, load  # type: ignore

        model, tokenizer = load(MODEL_ID, tokenizer_config={"local_files_only": True})
        messages = [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": f"Audit this sanitized lab report:\n\n{text[:24000]}"},
        ]
        prompt = tokenizer.apply_chat_template(messages, tokenize=False, add_generation_prompt=True)
        raw = generate(model, tokenizer, prompt=prompt, max_tokens=512, verbose=False)
        start, end = raw.find("{"), raw.rfind("}")
        if start < 0 or end <= start:
            return emit(False, [{"kind": "format", "quote": "", "reason": "auditor returned non-JSON response"}])
        parsed = json.loads(raw[start : end + 1])
        passed = bool(parsed.get("pass", False))
        findings = normalize_findings(parsed.get("findings", []))
        if findings:
            passed = False
        return emit(passed, findings)
    except Exception as exc:  # fail-closed on any runtime/import/model error
        return emit(False, [{"kind": "runtime", "quote": "", "reason": f"audit_gemma4 fail-closed: {type(exc).__name__}"}])


if __name__ == "__main__":
    raise SystemExit(main())
