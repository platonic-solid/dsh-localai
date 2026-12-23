// localai — Apple's on-device ML as DeepSeek Harness tools.
//
// Two engines, both local, neither touching the network:
//
//   Vision  (maclens, Apple Vision framework) — deterministic and free.
//           11 operations: ocr classify faces document describe embed
//           barcodes animals pose aesthetics saliency
//   AFM     (/usr/bin/fm, Foundation Models) — ~3B params, 4,096-token
//           context. Short text, structured JSON, token counting.
//
// Why this exists: DSH exposed only 5 of the 11 Vision operations, and nothing
// from Foundation Models' structured-output or token-counting modes. The
// upstream `dsh-maclens` package (<= 0.1.2) also registers its tools without an
// `output` contract, which DSH now rejects, so every registration throws and
// the plugin silently exposes zero tools. Every definition below declares a
// real `output { schema, render }` so the same failure cannot recur.
//
// The win is not "a small model does the work" — it is not sending the input to
// a big model. An image costs a cloud model thousands of tokens; localai_vision
// returns its text for free. Use it to triage before attaching an image.
import { spawn } from 'node:child_process'
import { chmodSync, existsSync, readdirSync, unlinkSync, writeFileSync } from 'node:fs'
import { homedir, tmpdir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'

export const name = 'dsh-localai'
export const inject = ['tools']

const HERE = dirname(fileURLToPath(import.meta.url))
const VISION_OPS = [
  'ocr', 'classify', 'faces', 'document', 'describe', 'embed',
  'barcodes', 'animals', 'pose', 'aesthetics', 'saliency',
]
const MAC_TIMEOUT_MS = 120_000
const FM_TIMEOUT_MS = 240_000

// ---------------------------------------------------------------- resolution

function resolveMaclens() {
  const env = process.env.MACLENS_BIN
  if (env && existsSync(env)) return env

  // The bundled 11-op build. dsh-localai ships its own maclens binary, so it
  // no longer depends on some dsh-maclens install happening to be the extended
  // build (the npm package only has 5 ops).
  const bundled = join(HERE, 'bin', 'maclens')
  if (existsSync(bundled)) {
    try {
      chmodSync(bundled, 0o755)
    } catch {
      // spawn surfaces a real failure if it cannot execute
    }
    return bundled
  }

  // Sibling package in the same node_modules (the usual case).
  const sibling = join(HERE, '..', 'dsh-maclens', 'bin', 'maclens')
  if (existsSync(sibling)) return sibling

  // Any installed profile that ships dsh-maclens; prefer the active one.
  const profilesDir = join(homedir(), '.dsh', 'profiles')
  try {
    const all = readdirSync(profilesDir)
    const active = process.env.DSH_PROFILE
    const order = active && all.includes(active)
      ? [active, ...all.filter((entry) => entry !== active)]
      : all
    for (const profile of order) {
      const candidate = join(profilesDir, profile, 'node_modules', 'dsh-maclens', 'bin', 'maclens')
      if (existsSync(candidate)) {
        try {
          chmodSync(candidate, 0o755)
        } catch {
          // spawn surfaces a real failure if it cannot execute
        }
        return candidate
      }
    }
  } catch {
    // no profiles directory — fall through to PATH
  }

  return 'maclens'
}

function resolveFm() {
  const env = process.env.FM_BIN
  if (env) return env
  return existsSync('/usr/bin/fm') ? '/usr/bin/fm' : 'fm'
}

// ---------------------------------------------------------------- execution

function run(bin, args, signal, timeoutMs) {
  return new Promise((resolve) => {
    let child
    try {
      child = spawn(bin, args, { stdio: ['ignore', 'pipe', 'pipe'], signal })
    } catch (error) {
      resolve({ stdout: '', stderr: '', code: -1, error })
      return
    }

    let stdout = ''
    let stderr = ''
    let timedOut = false
    const timer = setTimeout(() => {
      timedOut = true
      try {
        child.kill('SIGKILL')
      } catch {
        // already gone
      }
    }, timeoutMs)

    // Set the stream encoding once: concatenating raw Buffers decodes each
    // chunk separately and corrupts a multi-byte UTF-8 character at a boundary.
    child.stdout.setEncoding('utf8')
    child.stderr.setEncoding('utf8')
    child.stdout.on('data', (chunk) => { stdout += chunk })
    child.stderr.on('data', (chunk) => { stderr += chunk })
    child.on('error', (error) => {
      clearTimeout(timer)
      resolve({ stdout, stderr, code: -1, error })
    })
    child.on('close', (code) => {
      clearTimeout(timer)
      resolve({ stdout, stderr, code, timedOut })
    })
  })
}

async function runMaclens(op, args, signal, timeoutMs = MAC_TIMEOUT_MS) {
  const bin = resolveMaclens()
  const result = await run(bin, [op, ...args], signal, timeoutMs)
  if (result.error) {
    throw new Error(
      `localai: cannot run the maclens binary (${result.error.message}). ` +
      'Install dsh-maclens in this profile, or set MACLENS_BIN to the binary path.',
    )
  }
  if (result.timedOut) throw new Error(`localai: maclens ${op} timed out after ${timeoutMs / 1000}s`)
  if (result.code !== 0) {
    throw new Error(`localai: maclens ${op} failed (exit ${result.code}): ${(result.stderr || result.stdout).trim().slice(0, 400)}`)
  }
  try {
    return JSON.parse(result.stdout)
  } catch {
    throw new Error(`localai: maclens ${op} produced no JSON: ${result.stdout.trim().slice(0, 300)}`)
  }
}

async function runFm(args, signal) {
  const result = await run(resolveFm(), args, signal, FM_TIMEOUT_MS)
  if (result.error) {
    throw new Error(
      `localai: cannot run fm (${result.error.message}). Apple Foundation Models ` +
      'require a Terminal/GUI session — never a launchd daemon.',
    )
  }
  if (result.timedOut) throw new Error(`localai: fm timed out after ${FM_TIMEOUT_MS / 1000}s`)
  if (result.code !== 0 && !result.stdout.trim()) {
    throw new Error(`localai: fm failed (exit ${result.code}): ${(result.stderr || '').trim().slice(0, 400)}`)
  }
  return result.stdout.trim()
}

// ---------------------------------------------------------------- helpers

function requirePath(args, toolName) {
  if (typeof args?.path !== 'string' || args.path.trim() === '') {
    throw new Error(`${toolName} needs a non-empty string "path" (absolute image path).`)
  }
  if (!existsSync(args.path)) {
    throw new Error(`${toolName}: no such image: ${args.path}`)
  }
  return args.path
}

const TYPE_MAP = {
  string: 'string', str: 'string',
  integer: 'integer', int: 'integer',
  number: 'number', num: 'number', float: 'number',
  boolean: 'boolean', bool: 'boolean',
  array: 'array', arr: 'array', list: 'array',
  object: 'object', obj: 'object',
}

function schemaFromFields(spec) {
  const properties = {}
  const required = []
  for (const raw of String(spec).split(',')) {
    const part = raw.trim()
    if (!part) continue
    const at = part.indexOf(':')
    if (at < 0) throw new Error(`--fields entry "${part}" is not name:type`)
    const field = part.slice(0, at).trim()
    const type = TYPE_MAP[part.slice(at + 1).trim().toLowerCase()]
    if (!type) throw new Error(`unknown field type for "${field}" (use string, integer, number, boolean, array, object)`)
    properties[field] = { type }
    required.push(field)
  }
  if (Object.keys(properties).length === 0) throw new Error('fields produced no properties')
  return { type: 'object', properties, required }
}

function makeTool(def) {
  return {
    name: def.name,
    description: def.description,
    parameters: { type: 'object', properties: def.properties, required: def.required },
    output: {
      schema: def.outputSchema,
      render: (_args, value) => [{
        type: 'text',
        text: typeof value === 'string' ? value : JSON.stringify(value, null, 2),
      }],
    },
    timeoutMs: def.timeoutMs,
    // The Apple engines are single-user, Memory-limited processes on this
    // 8 GB M1: run one local call at a time rather than spawning N fm runs.
    isConcurrencySafe: () => false,
    presentCall: (args) => ({
      card: 'generic',
      title: def.name,
      kind: 'read',
      rawInput: args,
      ...(typeof args?.path === 'string' ? { locations: [{ path: args.path }] } : {}),
    }),
    execute: def.execute,
  }
}

// ---------------------------------------------------------------- tools

export function apply(ctx) {
  // One tool for all 11 Vision operations: the op is data, not a separate
  // registration, so the tool list stays small and every op is reachable.
  ctx.tools.register(makeTool({
    name: 'localai_vision',
    description:
      'Run Apple on-device Vision on a local image — no network, no token cost. ' +
      'ops: ocr (text + boxes), classify (1,300+ labels), faces, document (text + columns), ' +
      'describe (OCR + labels + faces + layout in one call), embed (vectors), barcodes, ' +
      'animals, pose, aesthetics, saliency. ' +
      'Prefer this over attaching an image when you only need its text, its type, or a label: ' +
      'it is deterministic and free, and an image sent to a cloud model costs thousands of tokens. ' +
      'Vision transcribes and classifies but does not caption — it is not a language model.',
    properties: {
      op: { type: 'string', enum: VISION_OPS, description: 'Which Vision operation to run' },
      path: { type: 'string', description: 'Absolute local path of the image' },
      languages: { type: 'string', description: 'Comma-separated recognition languages (default zh-Hans,en-US). ocr/document/describe' },
      top: { type: 'number', description: 'How many top categories to return (default 5). classify/describe' },
      maxLines: { type: 'number', description: 'Cap OCR lines returned (tall screenshots). ocr/document/describe' },
      slice: { type: 'boolean', description: 'Slice tall images into overlapping strips before OCR (better for long screenshots). ocr/document/describe' },
      sliceHeight: { type: 'number', description: 'Strip height in pixels when slicing (default 4096)' },
      format: { type: 'string', enum: ['floats', 'base64'], description: 'Vector encoding for op=embed' },
    },
    required: ['op', 'path'],
    outputSchema: { type: 'object' },
    timeoutMs: MAC_TIMEOUT_MS + 20_000,
    async execute(args, exec) {
      const op = String(args?.op ?? '')
      if (!VISION_OPS.includes(op)) {
        throw new Error(`localai_vision: unknown op "${op}" (one of: ${VISION_OPS.join(', ')})`)
      }
      const image = requirePath(args, 'localai_vision')
      const cliArgs = ['--image', image]
      for (const field of ['top', 'maxLines', 'sliceHeight']) {
        if (args[field] !== undefined) {
          const n = Number(args[field])
          if (!Number.isInteger(n) || n <= 0) {
            throw new Error(`localai_vision: "${field}" must be a positive integer`)
          }
        }
      }

      const wants = (flag) => op === 'describe' || {
        languages: ['ocr', 'document'],
        top: ['classify'],
        maxLines: ['ocr', 'document'],
        slice: ['ocr', 'document'],
        format: ['embed'],
      }[flag]?.includes(op)

      if (args.languages && wants('languages')) cliArgs.push('--languages', String(args.languages))
      if (args.top && wants('top')) cliArgs.push('--top', String(args.top))
      if (args.maxLines && wants('maxLines')) cliArgs.push('--max-lines', String(args.maxLines))
      if (args.slice && wants('slice')) {
        cliArgs.push('--slice')
        if (args.sliceHeight) cliArgs.push('--slice-height', String(args.sliceHeight))
      }
      if (args.format && wants('format')) cliArgs.push('--format', String(args.format))

      return runMaclens(op, cliArgs, exec.signal)
    },
  }))

  ctx.tools.register(makeTool({
    name: 'localai_ask',
    description:
      'Ask Apple\'s on-device Foundation Model (~3B, 4,096-token context) a short question, optionally about an image. ' +
      'No network, no token cost. Good for terse classification, one-line summaries, and short rewrites. ' +
      'Do NOT use for multi-step reasoning, long documents, or anything needing accuracy on detail — it is a small local model.',
    properties: {
      prompt: { type: 'string', description: 'The question or instruction' },
      instructions: { type: 'string', description: 'Optional system-style instructions' },
      image: { type: 'string', description: 'Optional absolute path to an image to include in the prompt' },
      model: { type: 'string', enum: ['system', 'pcc'], description: 'system (default, on-device). pcc is unavailable in this context' },
    },
    required: ['prompt'],
    outputSchema: { type: 'string' },
    timeoutMs: FM_TIMEOUT_MS + 20_000,
    async execute(args, exec) {
      if (typeof args?.prompt !== 'string' || args.prompt.trim() === '') {
        throw new Error('localai_ask needs a non-empty string "prompt".')
      }
      if (args.model && args.model !== 'system') {
        throw new Error('localai_ask: only model=system is available through the Swift helper')
      }
      const cliArgs = []
      if (args.instructions) cliArgs.push('--instructions', String(args.instructions))
      if (args.image) {
        if (!existsSync(args.image)) throw new Error(`localai_ask: no such image: ${args.image}`)
        cliArgs.push('--image', String(args.image))
      }
      // `ask` is the FoundationModels subcommand of the bundled Swift helper:
      // one process for Vision and the language model, no /usr/bin/fm child.
      cliArgs.push('--', String(args.prompt))
      const out = await runMaclens('ask', cliArgs, exec.signal, FM_TIMEOUT_MS)
      return String(out.text ?? '')
    },
  }))

  ctx.tools.register(makeTool({
    name: 'localai_json',
    description:
      'Extract typed JSON from short text with Apple\'s on-device Foundation Model. ' +
      'Pass either "fields" (e.g. "vendor:string,total:number") or a full JSON "schema" object. ' +
      'Runs locally at zero token cost — ideal for turning receipts, log lines, or snippets into ' +
      'structured data without spending a cloud call. Context is limited to 4,096 tokens.',
    properties: {
      prompt: { type: 'string', description: 'The text to extract from, plus what you want' },
      fields: { type: 'string', description: 'Shorthand schema: "name:string,age:integer,ok:boolean"' },
      schema: { type: 'object', description: 'A full JSON Schema object (alternative to fields)' },
      instructions: { type: 'string', description: 'Optional extra instructions' },
      image: { type: 'string', description: 'Optional absolute path to an image to include' },
    },
    required: ['prompt'],
    outputSchema: { type: 'object' },
    timeoutMs: FM_TIMEOUT_MS + 20_000,
    async execute(args, exec) {
      if (typeof args?.prompt !== 'string' || args.prompt.trim() === '') {
        throw new Error('localai_json needs a non-empty string "prompt".')
      }
      if (!args.fields && !args.schema) {
        throw new Error('localai_json needs either "fields" or "schema".')
      }
      const schema = args.fields ? schemaFromFields(args.fields) : args.schema

      const schemaPath = join(tmpdir(), `localai-schema-${process.pid}-${Date.now()}.json`)
      writeFileSync(schemaPath, JSON.stringify(schema), 'utf8')
      try {
        const cliArgs = ['respond', '--no-stream', '--schema', schemaPath]
        cliArgs.push('--instructions', String(args.instructions ??
          'Respond with only a JSON object conforming to the schema. No prose, no markdown fences.'))
        if (args.image) {
          if (!existsSync(args.image)) throw new Error(`localai_json: no such image: ${args.image}`)
          cliArgs.push('--image', String(args.image))
        }
        cliArgs.push(String(args.prompt))

        const raw = await runFm(cliArgs, exec.signal)
        try {
          return JSON.parse(raw)
        } catch {
          throw new Error(`localai_json: model returned non-JSON: ${raw.slice(0, 300)}`)
        }
      } finally {
        try {
          unlinkSync(schemaPath)
        } catch {
          // best effort
        }
      }
    },
  }))

  ctx.tools.register(makeTool({
    name: 'localai_tokens',
    description:
      'Count tokens with Apple\'s on-device tokenizer (no network, no model call). ' +
      'Useful for budgeting a prompt before sending it somewhere expensive.',
    properties: {
      text: { type: 'string', description: 'Text to count' },
      instructions: { type: 'string', description: 'Optional instructions to count alongside the text' },
    },
    required: ['text'],
    outputSchema: { type: 'integer' },
    timeoutMs: 60_000,
    async execute(args, exec) {
      if (typeof args?.text !== 'string') throw new Error('localai_tokens needs a string "text".')
      const cliArgs = ['count-tokens']
      if (args.instructions) cliArgs.push('--instructions', String(args.instructions))
      cliArgs.push(String(args.text))
      const raw = await runFm(cliArgs, exec.signal)
      const value = Number.parseInt(raw.trim(), 10)
      if (!Number.isFinite(value)) {
        throw new Error(`localai_tokens: fm returned a non-integer: ${raw.slice(0, 200)}`)
      }
      return value
    },
  }))

  ctx.tools.register(makeTool({
    name: 'localai_health',
    description:
      'Report which local Apple models are actually usable right now: Foundation Models availability ' +
      '(system vs Private Cloud Compute), the resolved maclens Vision binary, and its operations. ' +
      'Call this before relying on local inference when something looks broken.',
    properties: {},
    required: [],
    outputSchema: { type: 'string' },
    timeoutMs: 70_000,
    async execute(_args, exec) {
      const lines = []

      const fmBin = resolveFm()
      if (existsSync(fmBin) || fmBin === 'fm') {
        const result = await run(fmBin, ['models'], exec.signal, 60_000)
        const body = (result.stdout || result.stderr || '').trim()
        lines.push(body || `fm found at ${fmBin} but produced no output`)
      } else {
        lines.push(`fm missing (looked at ${fmBin})`)
      }

      const maclens = resolveMaclens()
      if (existsSync(maclens)) {
        lines.push(`maclens: ${maclens}`)
      } else {
        lines.push(`maclens: not found (${maclens}) — install dsh-maclens or set MACLENS_BIN`)
      }
      lines.push(`vision ops: ${VISION_OPS.join(' ')}`)
      lines.push('pcc is unavailable in this context; use model=system')

      return lines.join('\n')
    },
  }))
}
