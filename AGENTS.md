# AGENTS.md — dsh-localai

Machine-readable summary for AI agents.

## What this is

- **Kind:** DeepSeek Harness (dsh) plugin bundle — Node ESM, no runtime deps.
- **Package:** `dsh-apple-localai` v0.1.0 (repo/name `dsh-localai`) · MIT · engines `dsh >= 0.2.1-rc.5`
- **Does:** registers 5 tools on DSH exposing Apple on-device ML: all 11 Apple
  Vision operations + Foundation Models text / structured JSON / token counting.
- **Privacy:** no network, no API key, no quota; images and text stay local.
- **Vision binary:** bundled `bin/maclens` (11-op, source in `swift/`); the
  `dsh-maclens` peer dependency is now optional (only for the stock 5 tools).

## Tools (what the model can call)

| Tool | Args | Engine |
|---|---|---|
| `localai_vision` | `op` (required, one of 11), `path` (required, abs path); optional `languages` (default `zh-Hans,en-US`), `top` (default 5), `maxLines`, `slice`, `sliceHeight` (4096), `format` (`floats`\|`base64`, op=embed) | maclens CLI |
| `localai_ask` | `prompt` (required), optional `instructions`, `image` (abs path), `model` (`system` default \| `pcc`) | `/usr/bin/fm` |
| `localai_json` | text + `fields` shorthand or full `schema` | `/usr/bin/fm` |
| `localai_tokens` | `text` | `/usr/bin/fm` tokenizer |
| `localai_health` | — | reports fm/pcc status, maclens path, op list, profile |

Vision ops: `ocr, classify, faces, document, describe, embed, barcodes, animals,
pose, aesthetics, saliency`. `describe` = OCR + classification + faces + layout.
All tools return typed output (real output contract) so DSH registration succeeds.

## Binaries & env

- Vision binary resolution: bundled `bin/maclens`, then `MACLENS_BIN`, then an
  installed `dsh-maclens` package (`bin/maclens`), then `PATH`.
- FM CLI: `/usr/bin/fm` (override `FM_BIN`). `DSH_PROFILE` chooses which
  profile's `dsh-maclens` is preferred.
- Platform: macOS on Apple-Intelligence-capable hardware; Foundation Models
  works only in a Terminal/GUI session (not launchd/daemon — `modelNotReady`).

## Install

```sh
dsh plugin --profile desktop add dsh-apple-localai
```

## Layout

```
index.js           plugin: registers the five localai_* tools, spawns CLI per call
cordis.patch.yml   bundle layer: inserts row id "localai" name "dsh-apple-localai"
locale/en.json, locale/zh.json   tool descriptions
icon.svg           bundle icon (already existed)
README.md          install, tools, limits
docs/diagram-engines.svg        big-picture diagram
docs/screenshot-health.png      real `localai health` + `localai ops` capture
EXPLAINER.md       plain-English explainer
```

## Limits (state these, don't overclaim)

- Foundation Models: ~3B params, **4,096-token** context; shortsighted vs cloud LLMs;
  no multi-step reasoning; do not rely on exact detail.
- Vision is a CV toolkit, not a VLM: it transcribes/classifies, never captions.
- `pcc` (Private Cloud Compute) shows unavailable in this context.
- Token/cost saving comes from avoiding cloud input tokens, not from model quality.

## Why it exists

1. Stock `maclens_*` exposed only 5 of 11 Vision ops (embed, barcodes, animals,
   pose, aesthetics, saliency were CLI-only).
2. Nothing exposed Foundation Models' `--schema` structured output or token counting.
3. Upstream `dsh-maclens <= 0.1.2` registered tools without the `output` contract
   DSH requires (plugin reported active with zero tools) — every tool here
   declares a real output schema.
