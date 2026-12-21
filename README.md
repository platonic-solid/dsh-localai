# Local AI (Apple) — `dsh-apple-localai`

> **New here?** Read the [plain-English explainer](EXPLAINER.md) — the big picture, diagrams and screenshots — or the [agent notes](AGENTS.md).

Runs this Mac's on-device Apple models as DeepSeek Harness tools. No network, no API key,
no quota — images and short text never leave the machine.

## Install

```sh
dsh plugin --profile desktop add dsh-apple-localai
dsh plugin --profile desktop add dsh-maclens   # supplies the `maclens` binary used by localai_vision
```

Restart the DSH host if the bundle does not hot-reload. `localai_health` reports whether the
Foundation Models CLI and the `maclens` binary resolved, and lists the Vision operations.

It covers both engines behind one bundle:

| Engine | What it is | Good for |
|---|---|---|
| **Vision** (`maclens`, Apple Vision) | Deterministic computer vision on the Neural Engine | OCR, image classification, faces, document layout, barcodes, embeddings, saliency, aesthetics, animals, pose |
| **Foundation Models** (`/usr/bin/fm`, AFM 3 Core) | ~3B-parameter on-device LLM, 4,096-token context | Short classification, one-line summaries, typed JSON extraction, token counting |

## Tools

| Tool | Purpose |
|---|---|
| `localai_vision` | All 11 Vision operations, selected by an `op` argument |
| `localai_ask` | Short prompt to the on-device model, optionally with an image |
| `localai_json` | Typed JSON extraction via `fields` shorthand or a full JSON Schema |
| `localai_tokens` | Token count from the on-device tokenizer |
| `localai_health` | What is actually live: `system` vs `pcc`, resolved `maclens` path, op list |

```
localai_vision { op: "ocr", path: "/abs/shot.png" }
localai_vision { op: "classify", path: "/abs/photo.jpg", top: 5 }
localai_ask    { prompt: "One word: fruit?", instructions: "Be terse." }
localai_json   { prompt: "Extract: ACME CORP, $1,284.50, due 2026-12-01",
                 fields: "vendor:string,total:number,due:string" }
localai_tokens { text: "hello world" }
```

## Why it exists

Two gaps in the stock setup, both fixed here:

1. The bundled `maclens_*` tools expose only 5 of the 11 Vision operations. The other six
   (`embed`, `barcodes`, `animals`, `pose`, `aesthetics`, `saliency`) were reachable only
   from a shell.
2. Nothing exposed Foundation Models' structured-output (`--schema`) or token-counting
   modes at all.

Separately, upstream `dsh-maclens` ≤ 0.1.2 registers its tools without the `output`
contract DSH now requires. DSH throws on each registration and the plugin swallows the
error, so the bundle reports `active` while exposing **zero** tools. Every tool here
declares a real `output { schema, render }`, so that failure cannot recur.

## Why you would reach for it

The saving is not "a small model does the work". It is **not sending the input at all**:
an image handed to a cloud model costs thousands of tokens, while `localai_vision` returns
its text, labels, and layout for free. Triage locally first, then send only what matters
upstream.

## Limits

- **Context**: Foundation Models is 4,096 tokens total. Chunk long inputs.
- **Quality**: 3B class. Fine for classification and extraction; it will not reason
  through multi-step problems or guarantee accuracy on detail.
- **`pcc`** (Private Cloud Compute) is unavailable in this context — `localai_health`
  reports it. Use the default `system` model.
- **Not a captioner**: Vision transcribes and classifies but does not describe scenes.
- **Terminal/GUI only**: Apple Foundation Models refuse to run from a launchd daemon or
  background service (`modelNotReady`). Inside DSH this is fine.
- `maclens` is resolved from an installed `dsh-maclens` package, `MACLENS_BIN`, or `PATH`.

## Requirements

macOS with Apple Intelligence-capable hardware, `/usr/bin/fm`, and `dsh-maclens` installed
in some DSH profile (which supplies the `maclens` binary). `localai_health` tells you
exactly what resolved.

Environment overrides: `MACLENS_BIN` pins the Vision binary, `FM_BIN` pins the Foundation
Models CLI, `DSH_PROFILE` chooses which profile's `dsh-maclens` install is preferred.

## License

MIT — see [LICENSE](./LICENSE).
