# What is this? — dsh-localai (`dsh-apple-localai`)

**In one sentence:** it puts the Mac's own built-in AI — the "eyes" that read
images and the "small brain" that answers short questions — into DeepSeek
Harness's toolbox, so the assistant can look at a picture or sort text **without
anything leaving your Mac and without paying per token**.

## The idea, in everyday terms

Your Mac already ships with two little AI helpers on its chip:

| Helper | What it is | Good for |
| --- | --- | --- |
| **Apple Vision** (`maclens`) | a very fast, deterministic image-recognition toolkit — the same tech that powers Live Text and photo search | reading text in a screenshot, naming what a photo shows, finding faces, spotting barcodes, page layout, colour/aesthetic scores |
| **Foundation Models** (`/usr/bin/fm`) | a small ~3-billion-parameter language model with a 4,096-token memory | short classification, one-line summaries, pulling fields out of a sentence as typed JSON, counting tokens |

Before this plugin, DeepSeek Harness could only reach a slice of them: five
Vision operations, no structured output from the language model. This bundle
exposes the full set as five callable tools.

![Two on-device engines, one bundle of tools](docs/diagram-engines.svg)

## The five tools

| Tool | You give it | You get back |
| --- | --- | --- |
| `localai_vision` | `op` (which operation) + an image path | JSON: OCR lines with confidence + boxes, labels, face boxes, document columns, embeddings, barcodes, animals, pose, aesthetics or saliency |
| `localai_ask` | a short `prompt` (optionally an image and instructions) | the on-device model's text answer |
| `localai_json` | text + either `fields: "vendor:string,total:number"` or a full JSON Schema | that exact structure, filled in |
| `localai_tokens` | any text | the token count from the on-device tokenizer |
| `localai_health` | — | what is actually available: `fm`, `pcc`, the resolved `maclens` path and the op list |

The 11 Vision operations, in one line: `ocr`, `classify`, `faces`, `document`,
`describe`, `embed`, `barcodes`, `animals`, `pose`, `aesthetics`, `saliency`.
`describe` is the "give me everything at once" call (OCR + labels + faces + layout).

## What it looks like when it runs

![localai health and localai ops output](docs/screenshot-health.png)

*(A real terminal capture of `localai health` and `localai ops` on the laptop —
the CLI is the shell-facing twin of the same tools.)*

## Why you'd reach for it

The saving is not "a small model does the work". It is **not sending the input
at all**: a screenshot handed to a cloud model costs thousands of tokens;
`localai_vision` returns its text, labels and layout for free. Triage locally,
send only what matters upstream.

## Install

```sh
dsh plugin --profile desktop add dsh-apple-localai
```

The bundle carries its own 11-op `bin/maclens` (source in `swift/`), so no
second plugin is needed.

Restart the DSH host if it doesn't hot-reload. `localai_health` then tells you
what resolved.

## Limits, honestly

- **4,096-token context** on the language model — chunk long inputs.
- **3B-class quality**: fine for classification and extraction; not for
  multi-step reasoning or detail-critical answers.
- **Not a captioner**: Vision transcribes and classifies but does not describe
  scenes in words.
- **`pcc`** (Private Cloud Compute) is reported as unavailable in this context;
  use the default `system` model.
- **Terminal/GUI session only**: Apple Foundation Models refuse to run from a
  launchd daemon or background service (`modelNotReady`).
- `maclens` is found bundled in the package, then from `MACLENS_BIN`, an
  installed `dsh-maclens`, or `PATH`.
- Needs macOS on Apple-Intelligence-capable hardware with `/usr/bin/fm`.
