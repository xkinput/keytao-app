import crypto from "node:crypto"
import fs from "node:fs"

export const SENSEVOICE_SMALL_FORMAT = "sensevoice-small-1"

const GGUF_MAGIC = "GGUF"
const EXPECTED_GGUF_VERSION = 3
const MAX_HEADER_BYTES = 16 * 1024 * 1024
const MAX_STRING_BYTES = 1 * 1024 * 1024
const MAX_KV_COUNT = 10_000
const MAX_TENSOR_COUNT = 100_000
const MAX_TENSOR_DIMS = 8
const MAX_ARRAY_DEPTH = 4
const MAX_DIFFS_REPORTED = 12

export const GGUF_VALUE_TYPES = {
  UINT8: 0,
  INT8: 1,
  UINT16: 2,
  INT16: 3,
  UINT32: 4,
  INT32: 5,
  FLOAT32: 6,
  BOOL: 7,
  STRING: 8,
  ARRAY: 9,
  UINT64: 10,
  INT64: 11,
  FLOAT64: 12,
}

export const GGML_TYPE_NAMES = {
  0: "F32",
  1: "F16",
  2: "Q4_0",
  3: "Q4_1",
  6: "Q5_0",
  7: "Q5_1",
  8: "Q8_0",
  9: "Q8_1",
  10: "Q2_K",
  11: "Q3_K",
  12: "Q4_K",
  13: "Q5_K",
  14: "Q6_K",
  15: "Q8_K",
  30: "BF16",
}

function ggmlTypeName(type) {
  return GGML_TYPE_NAMES[type] ? `${GGML_TYPE_NAMES[type]} (${type})` : `type_${type}`
}

export const SENSEVOICE_SMALL_1_METADATA = {
  architecture: "sensevoice-small",
  inputSize: 560,
  outputSize: 512,
  attentionHeads: 4,
  numBlocks: 50,
  tpBlocks: 20,
  kernelSize: 11,
  vocabSize: 25055,
  blankId: 0,
  queryTokensCount: 4,
}

export function buildExpectedSenseVoiceSmallTensors() {
  const tensors = new Map([
    ["cmvn.shift", { dims: [1], type: 0 }],
    ["cmvn.scale", { dims: [560], type: 0 }],
    ["encoder.after_norm.weight", { dims: [512], type: 0 }],
    ["encoder.after_norm.bias", { dims: [512], type: 0 }],
    ["encoder.tp_norm.weight", { dims: [512], type: 0 }],
    ["encoder.tp_norm.bias", { dims: [512], type: 0 }],
    ["ctc.ctc_lo.weight", { dims: [512, 25055], type: 8 }],
    ["ctc.ctc_lo.bias", { dims: [25055], type: 0 }],
    ["embed.weight", { dims: [560, 16], type: 0 }],
  ])

  const addBlock = (prefix, inDim, qkvType) => {
    tensors.set(`${prefix}.self_attn.linear_out.weight`, { dims: [512, 512], type: 8 })
    tensors.set(`${prefix}.self_attn.linear_out.bias`, { dims: [512], type: 0 })
    tensors.set(`${prefix}.self_attn.linear_q_k_v.weight`, { dims: [inDim, 1536], type: qkvType })
    tensors.set(`${prefix}.self_attn.linear_q_k_v.bias`, { dims: [1536], type: 0 })
    tensors.set(`${prefix}.self_attn.fsmn_block.weight`, { dims: [512, 11], type: 0 })
    tensors.set(`${prefix}.feed_forward.w_1.weight`, { dims: [512, 2048], type: 8 })
    tensors.set(`${prefix}.feed_forward.w_1.bias`, { dims: [2048], type: 0 })
    tensors.set(`${prefix}.feed_forward.w_2.weight`, { dims: [2048, 512], type: 8 })
    tensors.set(`${prefix}.feed_forward.w_2.bias`, { dims: [512], type: 0 })
    tensors.set(`${prefix}.norm1.weight`, { dims: [inDim], type: 0 })
    tensors.set(`${prefix}.norm1.bias`, { dims: [inDim], type: 0 })
    tensors.set(`${prefix}.norm2.weight`, { dims: [512], type: 0 })
    tensors.set(`${prefix}.norm2.bias`, { dims: [512], type: 0 })
  }

  addBlock("encoder.encoders0.0", 560, 0)
  for (let i = 0; i < SENSEVOICE_SMALL_1_METADATA.numBlocks - 1; i++) {
    addBlock(`encoder.encoders.${i}`, 512, 8)
  }
  for (let i = 0; i < SENSEVOICE_SMALL_1_METADATA.tpBlocks; i++) {
    addBlock(`encoder.tp_encoders.${i}`, 512, 8)
  }
  return tensors
}

const EXPECTED_TENSORS = buildExpectedSenseVoiceSmallTensors()

function computeStructureHash({ version, architecture, svEntries, tensors }) {
  const canonical = {
    version,
    architecture,
    sv: svEntries,
    tensors,
  }
  return crypto.createHash("sha256").update(JSON.stringify(canonical)).digest("hex")
}

const SENSEVOICE_SMALL_1_HASH = computeStructureHash({
  version: EXPECTED_GGUF_VERSION,
  architecture: SENSEVOICE_SMALL_1_METADATA.architecture,
  svEntries: [
    ["sv.attention_heads", SENSEVOICE_SMALL_1_METADATA.attentionHeads],
    ["sv.blank_id", SENSEVOICE_SMALL_1_METADATA.blankId],
    ["sv.input_size", SENSEVOICE_SMALL_1_METADATA.inputSize],
    ["sv.kernel_size", SENSEVOICE_SMALL_1_METADATA.kernelSize],
    ["sv.num_blocks", SENSEVOICE_SMALL_1_METADATA.numBlocks],
    ["sv.output_size", SENSEVOICE_SMALL_1_METADATA.outputSize],
    ["sv.query_tokens", { arrayLength: SENSEVOICE_SMALL_1_METADATA.queryTokensCount }],
    ["sv.tp_blocks", SENSEVOICE_SMALL_1_METADATA.tpBlocks],
    [
      "sv.vocab",
      { arrayLength: SENSEVOICE_SMALL_1_METADATA.vocabSize, elementType: GGUF_VALUE_TYPES.STRING },
    ],
    ["sv.vocab_size", SENSEVOICE_SMALL_1_METADATA.vocabSize],
  ],
  tensors: [...EXPECTED_TENSORS.entries()]
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0))
    .map(([name, info]) => [name, info.dims, info.type]),
})

const KNOWN_FORMAT_HASHES = new Map([[SENSEVOICE_SMALL_1_HASH, SENSEVOICE_SMALL_FORMAT]])

class BufferCursor {
  constructor(buffer) {
    this.buffer = buffer
    this.offset = 0
  }

  ensure(bytes, context) {
    if (bytes < 0 || this.offset + bytes > this.buffer.length) {
      throw new Error(`Truncated GGUF header while reading ${context}`)
    }
  }

  readUInt8(context) {
    this.ensure(1, context)
    const value = this.buffer.readUInt8(this.offset)
    this.offset += 1
    return value
  }

  readInt8(context) {
    this.ensure(1, context)
    const value = this.buffer.readInt8(this.offset)
    this.offset += 1
    return value
  }

  readUInt16LE(context) {
    this.ensure(2, context)
    const value = this.buffer.readUInt16LE(this.offset)
    this.offset += 2
    return value
  }

  readInt16LE(context) {
    this.ensure(2, context)
    const value = this.buffer.readInt16LE(this.offset)
    this.offset += 2
    return value
  }

  readUInt32LE(context) {
    this.ensure(4, context)
    const value = this.buffer.readUInt32LE(this.offset)
    this.offset += 4
    return value
  }

  readInt32LE(context) {
    this.ensure(4, context)
    const value = this.buffer.readInt32LE(this.offset)
    this.offset += 4
    return value
  }

  readFloatLE(context) {
    this.ensure(4, context)
    const value = this.buffer.readFloatLE(this.offset)
    this.offset += 4
    return value
  }

  readDoubleLE(context) {
    this.ensure(8, context)
    const value = this.buffer.readDoubleLE(this.offset)
    this.offset += 8
    return value
  }

  readUInt64LE(context) {
    this.ensure(8, context)
    const value = this.buffer.readBigUInt64LE(this.offset)
    this.offset += 8
    return value
  }

  readInt64LE(context) {
    this.ensure(8, context)
    const value = this.buffer.readBigInt64LE(this.offset)
    this.offset += 8
    return value
  }

  readSafeCount(context, max) {
    const raw = this.readUInt64LE(context)
    if (raw > BigInt(max)) {
      throw new Error(`GGUF ${context} exceeds safe limit (${raw} > ${max})`)
    }
    return Number(raw)
  }

  readString(context) {
    const length = this.readSafeCount(`${context} length`, MAX_STRING_BYTES)
    this.ensure(length, context)
    const text = this.buffer.subarray(this.offset, this.offset + length).toString("utf8")
    this.offset += length
    return text
  }

  skipString(context) {
    const length = this.readSafeCount(`${context} length`, MAX_STRING_BYTES)
    this.ensure(length, context)
    this.offset += length
  }

  skip(bytes, context) {
    this.ensure(bytes, context)
    this.offset += bytes
  }
}

function readGgufValue(cursor, valueType, { skipElements = false, depth = 0 } = {}) {
  switch (valueType) {
    case GGUF_VALUE_TYPES.UINT8:
      return cursor.readUInt8("uint8 value")
    case GGUF_VALUE_TYPES.INT8:
      return cursor.readInt8("int8 value")
    case GGUF_VALUE_TYPES.UINT16:
      return cursor.readUInt16LE("uint16 value")
    case GGUF_VALUE_TYPES.INT16:
      return cursor.readInt16LE("int16 value")
    case GGUF_VALUE_TYPES.UINT32:
      return cursor.readUInt32LE("uint32 value")
    case GGUF_VALUE_TYPES.INT32:
      return cursor.readInt32LE("int32 value")
    case GGUF_VALUE_TYPES.FLOAT32:
      return cursor.readFloatLE("float32 value")
    case GGUF_VALUE_TYPES.BOOL:
      return cursor.readUInt8("bool value") !== 0
    case GGUF_VALUE_TYPES.STRING:
      if (skipElements) {
        cursor.skipString("string value")
        return null
      }
      return cursor.readString("string value")
    case GGUF_VALUE_TYPES.UINT64: {
      const val = cursor.readUInt64LE("uint64 value")
      return val <= BigInt(Number.MAX_SAFE_INTEGER) ? Number(val) : val.toString()
    }
    case GGUF_VALUE_TYPES.INT64: {
      const val = cursor.readInt64LE("int64 value")
      return val >= BigInt(Number.MIN_SAFE_INTEGER) && val <= BigInt(Number.MAX_SAFE_INTEGER)
        ? Number(val)
        : val.toString()
    }
    case GGUF_VALUE_TYPES.FLOAT64:
      return cursor.readDoubleLE("float64 value")
    case GGUF_VALUE_TYPES.ARRAY: {
      if (depth >= MAX_ARRAY_DEPTH) {
        throw new Error("GGUF nested array exceeds maximum depth")
      }
      const elementType = cursor.readUInt32LE("array element type")
      const length = cursor.readSafeCount("array length", MAX_HEADER_BYTES)
      const retain = !skipElements && length <= 64
      const values = retain ? [] : null
      for (let i = 0; i < length; i++) {
        const element = readGgufValue(cursor, elementType, {
          skipElements: !retain,
          depth: depth + 1,
        })
        if (retain) values.push(element)
      }
      return { kind: "array", elementType, length, ...(retain ? { values } : {}) }
    }
    default:
      throw new Error(`Unknown GGUF metadata value type: ${valueType}`)
  }
}

export function parseGgufHeader(buffer) {
  if (!Buffer.isBuffer(buffer) || buffer.length < 24) {
    throw new Error("Truncated GGUF header: file shorter than 24 bytes")
  }
  const magic = buffer.subarray(0, 4).toString("latin1")
  const version = buffer.readUInt32LE(4)
  if (magic !== GGUF_MAGIC || version !== EXPECTED_GGUF_VERSION) {
    return { magic, version, tensorCount: 0, kvCount: 0, metadata: {}, tensors: [], headerBytes: 8 }
  }

  const cursor = new BufferCursor(buffer)
  cursor.offset = 8
  const tensorCount = cursor.readSafeCount("tensor_count", MAX_TENSOR_COUNT)
  const kvCount = cursor.readSafeCount("metadata_kv_count", MAX_KV_COUNT)

  const metadata = {}
  for (let i = 0; i < kvCount; i++) {
    const key = cursor.readString(`metadata key #${i}`)
    const valueType = cursor.readUInt32LE(`metadata type for ${key}`)
    const value = readGgufValue(cursor, valueType)
    metadata[key] = { type: valueType, value }
  }

  const tensors = []
  for (let i = 0; i < tensorCount; i++) {
    const name = cursor.readString(`tensor name #${i}`)
    const nDims = cursor.readUInt32LE(`tensor n_dims for ${name}`)
    if (nDims > MAX_TENSOR_DIMS) {
      throw new Error(`GGUF tensor ${name} has invalid rank ${nDims}`)
    }
    const dims = []
    for (let d = 0; d < nDims; d++) {
      dims.push(cursor.readSafeCount(`tensor dim ${d} for ${name}`, Number.MAX_SAFE_INTEGER))
    }
    const type = cursor.readUInt32LE(`tensor type for ${name}`)
    const offset = cursor.readUInt64LE(`tensor offset for ${name}`)
    tensors.push({ name, dims, type, offset })
  }

  return {
    magic,
    version,
    tensorCount,
    kvCount,
    metadata,
    tensors,
    headerBytes: cursor.offset,
  }
}

export function readGgufHeaderFromFile(filePath) {
  const fd = fs.openSync(filePath, "r")
  try {
    const stat = fs.fstatSync(fd)
    const maxBytes = Math.min(stat.size, MAX_HEADER_BYTES)
    let readSize = Math.min(maxBytes, 512 * 1024)
    while (true) {
      const buf = Buffer.allocUnsafe(readSize)
      let total = 0
      while (total < readSize) {
        const n = fs.readSync(fd, buf, total, readSize - total, total)
        if (n <= 0) break
        total += n
      }
      const slice = total === readSize ? buf : buf.subarray(0, total)
      try {
        return parseGgufHeader(slice)
      } catch (error) {
        if (
          readSize < maxBytes &&
          String(error?.message || "").startsWith("Truncated GGUF header")
        ) {
          readSize = Math.min(maxBytes, readSize * 2)
          continue
        }
        throw error
      }
    }
  } finally {
    fs.closeSync(fd)
  }
}

function summarizeDiffs(diffs) {
  if (diffs.length <= MAX_DIFFS_REPORTED) return diffs
  const remaining = diffs.length - MAX_DIFFS_REPORTED
  return [...diffs.slice(0, MAX_DIFFS_REPORTED), `... and ${remaining} more difference(s)`]
}

function isIntegerValueType(type) {
  return (
    type === GGUF_VALUE_TYPES.UINT8 ||
    type === GGUF_VALUE_TYPES.INT8 ||
    type === GGUF_VALUE_TYPES.UINT16 ||
    type === GGUF_VALUE_TYPES.INT16 ||
    type === GGUF_VALUE_TYPES.UINT32 ||
    type === GGUF_VALUE_TYPES.INT32 ||
    type === GGUF_VALUE_TYPES.UINT64 ||
    type === GGUF_VALUE_TYPES.INT64
  )
}

export function verifySenseVoiceGgufHeader(header) {
  const diffs = []

  if (header.magic !== GGUF_MAGIC) {
    diffs.push(`GGUF magic: expected ${JSON.stringify(GGUF_MAGIC)}, got ${JSON.stringify(header.magic)}`)
    return { ok: false, format: null, structureHash: null, diffs }
  }
  if (header.version !== EXPECTED_GGUF_VERSION) {
    diffs.push(`GGUF version: expected ${EXPECTED_GGUF_VERSION}, got ${header.version}`)
    return { ok: false, format: null, structureHash: null, diffs }
  }

  const meta = header.metadata || {}
  const arch = meta["general.architecture"]?.value
  if (arch !== SENSEVOICE_SMALL_1_METADATA.architecture) {
    diffs.push(
      `metadata general.architecture: expected ${JSON.stringify(SENSEVOICE_SMALL_1_METADATA.architecture)}, got ${JSON.stringify(arch)}`
    )
  }

  const expectedScalars = [
    ["sv.input_size", SENSEVOICE_SMALL_1_METADATA.inputSize],
    ["sv.output_size", SENSEVOICE_SMALL_1_METADATA.outputSize],
    ["sv.attention_heads", SENSEVOICE_SMALL_1_METADATA.attentionHeads],
    ["sv.num_blocks", SENSEVOICE_SMALL_1_METADATA.numBlocks],
    ["sv.tp_blocks", SENSEVOICE_SMALL_1_METADATA.tpBlocks],
    ["sv.kernel_size", SENSEVOICE_SMALL_1_METADATA.kernelSize],
    ["sv.vocab_size", SENSEVOICE_SMALL_1_METADATA.vocabSize],
    ["sv.blank_id", SENSEVOICE_SMALL_1_METADATA.blankId],
  ]

  for (const [key, expectedVal] of expectedScalars) {
    const entry = meta[key]
    if (!entry) {
      diffs.push(`missing metadata ${key} (expected ${expectedVal})`)
    } else if (!isIntegerValueType(entry.type) || entry.value !== expectedVal) {
      diffs.push(`metadata ${key}: expected ${expectedVal}, got ${JSON.stringify(entry.value)}`)
    }
  }

  const queryTokens = meta["sv.query_tokens"]
  if (!queryTokens) {
    diffs.push(
      `missing metadata sv.query_tokens (expected array of length ${SENSEVOICE_SMALL_1_METADATA.queryTokensCount})`
    )
  } else if (
    queryTokens.type !== GGUF_VALUE_TYPES.ARRAY ||
    !isIntegerValueType(queryTokens.value?.elementType)
  ) {
    diffs.push(`metadata sv.query_tokens: expected integer array`)
  } else if (queryTokens.value.length !== SENSEVOICE_SMALL_1_METADATA.queryTokensCount) {
    diffs.push(
      `metadata sv.query_tokens length: expected ${SENSEVOICE_SMALL_1_METADATA.queryTokensCount}, got ${queryTokens.value.length}`
    )
  }

  const vocab = meta["sv.vocab"]
  if (!vocab) {
    diffs.push(
      `missing metadata sv.vocab (expected string array of length ${SENSEVOICE_SMALL_1_METADATA.vocabSize})`
    )
  } else if (
    vocab.type !== GGUF_VALUE_TYPES.ARRAY ||
    vocab.value?.elementType !== GGUF_VALUE_TYPES.STRING
  ) {
    diffs.push(`metadata sv.vocab: expected string array`)
  } else if (vocab.value.length !== SENSEVOICE_SMALL_1_METADATA.vocabSize) {
    diffs.push(
      `metadata sv.vocab length: expected ${SENSEVOICE_SMALL_1_METADATA.vocabSize}, got ${vocab.value.length}`
    )
  }

  const knownSvKeys = new Set([
    ...expectedScalars.map(([k]) => k),
    "sv.query_tokens",
    "sv.vocab",
  ])
  for (const key of Object.keys(meta).sort()) {
    if (key.startsWith("sv.") && !knownSvKeys.has(key)) {
      diffs.push(`unexpected metadata key ${key}`)
    }
  }

  const actualTensors = new Map()
  for (const tensor of header.tensors || []) {
    if (actualTensors.has(tensor.name)) {
      diffs.push(`duplicate tensor ${tensor.name}`)
      continue
    }
    actualTensors.set(tensor.name, tensor)
  }

  for (const [name, expected] of EXPECTED_TENSORS.entries()) {
    const actual = actualTensors.get(name)
    if (!actual) {
      diffs.push(`missing tensor ${name}`)
      continue
    }
    const shapeMatches =
      actual.dims.length === expected.dims.length &&
      actual.dims.every((dim, idx) => dim === expected.dims[idx])
    if (!shapeMatches) {
      diffs.push(
        `tensor ${name} shape: expected [${expected.dims.join(", ")}], got [${actual.dims.join(", ")}]`
      )
    }
    if (actual.type !== expected.type) {
      diffs.push(
        `tensor ${name} type: expected ${ggmlTypeName(expected.type)}, got ${ggmlTypeName(actual.type)}`
      )
    }
  }

  for (const [name, actual] of actualTensors.entries()) {
    if (!EXPECTED_TENSORS.has(name)) {
      diffs.push(
        `unexpected tensor ${name} ([${actual.dims.join(", ")}], ${ggmlTypeName(actual.type)})`
      )
    }
  }

  const svEntries = Object.keys(meta)
    .filter(k => k.startsWith("sv."))
    .sort()
    .map(k => {
      const entry = meta[k]
      if (k === "sv.query_tokens" && entry?.type === GGUF_VALUE_TYPES.ARRAY) {
        return [k, { arrayLength: entry.value.length }]
      }
      if (k === "sv.vocab" && entry?.type === GGUF_VALUE_TYPES.ARRAY) {
        return [k, { arrayLength: entry.value.length, elementType: entry.value.elementType }]
      }
      return [k, entry?.value ?? null]
    })

  const sortedTensors = [...actualTensors.values()]
    .sort((a, b) => (a.name < b.name ? -1 : a.name > b.name ? 1 : 0))
    .map(t => [t.name, t.dims, t.type])

  const structureHash = computeStructureHash({
    version: header.version,
    architecture: arch ?? null,
    svEntries,
    tensors: sortedTensors,
  })

  const format = KNOWN_FORMAT_HASHES.get(structureHash) || null
  if (diffs.length === 0 && format) {
    return { ok: true, format, structureHash, diffs: [] }
  }
  if (diffs.length === 0) {
    diffs.push(`unrecognized SenseVoice GGUF structure hash ${structureHash.slice(0, 12)}`)
  }
  return { ok: false, format: null, structureHash, diffs: summarizeDiffs(diffs) }
}

export function verifySenseVoiceGgufFile(filePath) {
  try {
    const header = readGgufHeaderFromFile(filePath)
    return verifySenseVoiceGgufHeader(header)
  } catch (error) {
    return {
      ok: false,
      format: null,
      structureHash: null,
      diffs: [error?.message || String(error)],
    }
  }
}
