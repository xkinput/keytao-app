#!/usr/bin/env node

import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"
import {
  DEFAULT_CDN_BASE_URL,
  MANIFEST_CACHE_CONTROL,
  createAwsCliStorage,
  resolveR2Config,
} from "./lib/r2-storage.mjs"

// Raise this number when preview rendering changes to redraw all items.
export const RENDERER_VERSION = 2

export const DEFAULT_MARKET_API_BASE = "https://keytao.rea.ink"
export const PREVIEW_PREFIX = "market/previews/"
export const INDEX_KEY = `${PREVIEW_PREFIX}index.json`
export const INDEX_CACHE_CONTROL = MANIFEST_CACHE_CONTROL
export const PICTURE_CACHE_CONTROL = "public, max-age=3600, s-maxage=3600"
export const MAX_ITEMS_PER_RUN = 20
export const MAX_PAGES_PER_KIND = 500
export const DEFAULT_PAGE_LIMIT = 24
export const DEFAULT_FETCH_TIMEOUT_MS = 20_000

export const MIN_IMAGE_DIM = 16
export const MAX_IMAGE_DIM = 2000
export const MAX_IMAGE_BYTES = 600 * 1024
export const MAX_RESULT_JSON_BYTES = 2 * 1024 * 1024

export const RETRY_DELAYS_MS = Object.freeze([
  15 * 60 * 1000,
  60 * 60 * 1000,
  6 * 60 * 60 * 1000,
  24 * 60 * 60 * 1000,
])

const WEBP_FOURCCS = new Set([
  "VP8 ",
  "VP8L",
  "VP8X",
  "ALPH",
  "ICCP",
  "EXIF",
  "XMP ",
  "ANIM",
  "ANMF",
])
const WEBP_IMAGE_FOURCCS = new Set(["VP8 ", "VP8L", "ANMF"])

export const ITEM_ID_RE = /^[A-Za-z0-9_-]{8,64}$/
export const HASH_RE = /^[0-9a-f]{64}$/
export const DIR_RE = /^[0-9a-f]{16}-r([1-9][0-9]{0,2})$/
const ISO_TIMESTAMP_RE =
  /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/

export const PREVIEW_KINDS = Object.freeze(["theme", "keyboard"])

export const ALLOWED_NAMES = Object.freeze({
  theme: Object.freeze([
    "card",
    "pc-light",
    "pc-dark",
    "phone-light",
    "phone-dark",
  ]),
  keyboard: Object.freeze([
    "card",
    "letters-light",
    "letters-dark",
    "numbers-light",
    "numbers-dark",
    "symbols-light",
    "symbols-dark",
  ]),
})

function createNullMap() {
  return Object.create(null)
}

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value)
}

function resolveNowMs(now = new Date()) {
  if (now instanceof Date) {
    const ms = now.getTime()
    if (!Number.isFinite(ms)) throw new Error("Invalid now Date")
    return ms
  }
  if (typeof now === "number") {
    if (!Number.isFinite(now)) throw new Error("Invalid now timestamp")
    return now
  }
  if (typeof now === "string") {
    const ms = Date.parse(now)
    if (!Number.isFinite(ms)) throw new Error("Invalid now ISO string")
    return ms
  }
  throw new Error("Invalid now value")
}

function sanitizeLogText(value) {
  return String(value ?? "")
    .replace(/[\u0000-\u001f\u007f-\u009f\u2028\u2029]/g, " ")
    .replace(/:(?=:)/g, ": ")
}

export function isValidItemId(id) {
  return typeof id === "string" && ITEM_ID_RE.test(id)
}

export function isValidHash(hash) {
  return typeof hash === "string" && HASH_RE.test(hash)
}

export function previewDirFor(hash, rendererVersion = RENDERER_VERSION) {
  if (!isValidHash(hash)) {
    throw new Error(`Invalid content hash: ${String(hash)}`)
  }
  if (
    !Number.isInteger(rendererVersion) ||
    rendererVersion < 1 ||
    rendererVersion > 999
  ) {
    throw new Error(`Invalid renderer version: ${String(rendererVersion)}`)
  }
  return `${hash.slice(0, 16)}-r${rendererVersion}`
}

/**
 * Single guard used by every storage operation: only keys strictly below
 * `market/previews/` with safe path segments are allowed.
 */
export function assertPreviewKey(key) {
  if (typeof key !== "string" || key.length === 0) {
    throw new Error("Preview storage key must be a non-empty string")
  }
  if (key !== key.trim()) {
    throw new Error(`Preview storage key has surrounding whitespace: ${key}`)
  }
  if (
    !key.startsWith(PREVIEW_PREFIX) ||
    key === PREVIEW_PREFIX ||
    key.includes("\\") ||
    key.includes("\0") ||
    key.includes("//") ||
    key.endsWith("/")
  ) {
    throw new Error(`Storage key outside ${PREVIEW_PREFIX}: ${key}`)
  }
  for (let i = 0; i < key.length; i++) {
    const code = key.charCodeAt(i)
    if (code < 0x20 || code === 0x7f) {
      throw new Error(`Storage key contains control character: ${key}`)
    }
  }
  const rest = key.slice(PREVIEW_PREFIX.length)
  const segments = rest.split("/")
  for (const seg of segments) {
    if (!seg || seg === "." || seg === "..") {
      throw new Error(`Unsafe segment in preview storage key: ${key}`)
    }
  }
  return key
}

export function assertPreviewPrefix(prefix) {
  if (typeof prefix !== "string" || !prefix.startsWith(PREVIEW_PREFIX)) {
    throw new Error(`Storage prefix outside ${PREVIEW_PREFIX}: ${String(prefix)}`)
  }
  if (
    prefix !== prefix.trim() ||
    prefix.includes("\\") ||
    prefix.includes("\0") ||
    prefix.includes("//") ||
    !prefix.endsWith("/")
  ) {
    throw new Error(`Unsafe preview storage prefix: ${prefix}`)
  }
  const rest = prefix.slice(PREVIEW_PREFIX.length)
  if (rest.length > 0) {
    const segments = rest.slice(0, -1).split("/")
    for (const seg of segments) {
      if (!seg || seg === "." || seg === "..") {
        throw new Error(`Unsafe segment in preview storage prefix: ${prefix}`)
      }
    }
  }
  return prefix
}

export function previewItemPrefix(itemId) {
  if (!isValidItemId(itemId)) {
    throw new Error(`Invalid item id: ${String(itemId)}`)
  }
  return assertPreviewPrefix(`${PREVIEW_PREFIX}${itemId}/`)
}

export function previewObjectKey(itemId, dir, filename) {
  if (!isValidItemId(itemId)) {
    throw new Error(`Invalid item id: ${String(itemId)}`)
  }
  if (typeof dir !== "string" || !DIR_RE.test(dir)) {
    throw new Error(`Invalid preview dir: ${String(dir)}`)
  }
  if (
    typeof filename !== "string" ||
    !/^[a-z0-9-]+\.webp$/.test(filename)
  ) {
    throw new Error(`Invalid preview filename: ${String(filename)}`)
  }
  return assertPreviewKey(`${PREVIEW_PREFIX}${itemId}/${dir}/${filename}`)
}

export function createScopedPreviewStorage(storage) {
  return {
    async getJson(key) {
      assertPreviewKey(key)
      return storage.getJson(key)
    },
    async putFile(key, localPath, options) {
      assertPreviewKey(key)
      return storage.putFile(key, localPath, options)
    },
    async putJson(key, data, options) {
      assertPreviewKey(key)
      return storage.putJson(key, data, options)
    },
    async listKeys(prefix) {
      assertPreviewPrefix(prefix)
      const keys = await storage.listKeys(prefix)
      for (const k of keys) {
        assertPreviewKey(k)
      }
      return keys
    },
    async deleteObject(key) {
      assertPreviewKey(key)
      return storage.deleteObject(key)
    },
  }
}

/**
 * Parses a WebP container header (VP8, VP8L, or VP8X) and returns
 * `{ width, height, format }` or `null` if the buffer is not a valid WebP.
 */
export function parseWebpHeader(buffer) {
  if (!Buffer.isBuffer(buffer) || buffer.length < 25) return null
  if (
    buffer.toString("ascii", 0, 4) !== "RIFF" ||
    buffer.toString("ascii", 8, 12) !== "WEBP"
  ) {
    return null
  }
  const riffSize = buffer.readUInt32LE(4)
  if (riffSize < 12 || riffSize + 8 !== buffer.length) {
    return null
  }

  let offset = 12
  let firstChunk = null
  let chunkCount = 0
  let hasImageChunk = false

  while (offset < buffer.length) {
    if (offset + 8 > buffer.length) return null
    const fourcc = buffer.toString("ascii", offset, offset + 4)
    if (!WEBP_FOURCCS.has(fourcc)) return null
    const chunkSize = buffer.readUInt32LE(offset + 4)
    const paddedSize = chunkSize + (chunkSize % 2)
    const nextOffset = offset + 8 + paddedSize
    if (nextOffset > buffer.length) return null

    if (chunkCount === 0) {
      firstChunk = { fourcc, chunkSize }
    } else if (fourcc === "VP8X") {
      return null
    }
    if (WEBP_IMAGE_FOURCCS.has(fourcc)) {
      if (
        (fourcc === "VP8 " && chunkSize < 10) ||
        (fourcc === "VP8L" && chunkSize < 5) ||
        (fourcc === "ANMF" && chunkSize < 16)
      ) {
        return null
      }
      hasImageChunk = true
    }
    chunkCount += 1
    offset = nextOffset
  }

  if (offset !== buffer.length || !firstChunk) return null

  if (firstChunk.fourcc === "VP8 ") {
    if (chunkCount !== 1 || firstChunk.chunkSize < 10) return null
    const frameTag = buffer[20] | (buffer[21] << 8) | (buffer[22] << 16)
    if ((frameTag & 1) !== 0) return null // Not a keyframe
    if (buffer[23] !== 0x9d || buffer[24] !== 0x01 || buffer[25] !== 0x2a) {
      return null
    }
    const width = buffer.readUInt16LE(26) & 0x3fff
    const height = buffer.readUInt16LE(28) & 0x3fff
    if (width <= 0 || height <= 0) return null
    return { width, height, format: "VP8" }
  }
  if (firstChunk.fourcc === "VP8L") {
    if (chunkCount !== 1 || firstChunk.chunkSize < 5) return null
    if (buffer[20] !== 0x2f) return null
    const bits = buffer.readUInt32LE(21)
    const width = (bits & 0x3fff) + 1
    const height = ((bits >> 14) & 0x3fff) + 1
    if (width <= 0 || height <= 0) return null
    return { width, height, format: "VP8L" }
  }
  if (firstChunk.fourcc === "VP8X") {
    if (firstChunk.chunkSize !== 10 || !hasImageChunk) return null
    const width = 1 + (buffer[24] | (buffer[25] << 8) | (buffer[26] << 16))
    const height = 1 + (buffer[27] | (buffer[28] << 8) | (buffer[29] << 16))
    if (width <= 0 || height <= 0) return null
    return { width, height, format: "VP8X" }
  }
  return null
}

async function fetchWithTimeout(
  url,
  { fetchImpl = globalThis.fetch, timeoutMs = DEFAULT_FETCH_TIMEOUT_MS } = {}
) {
  const controller = new AbortController()
  const timer = setTimeout(() => {
    controller.abort(new Error(`Timed out after ${timeoutMs}ms fetching ${url}`))
  }, timeoutMs)
  try {
    return await fetchImpl(url, {
      headers: { "User-Agent": "KeyTao-Market-Previews/1.0" },
      redirect: "error",
      signal: controller.signal,
    })
  } finally {
    clearTimeout(timer)
  }
}

export function normalizePublicItem(raw, expectedKind = null) {
  if (!isPlainObject(raw)) {
    throw new Error("Market item must be a JSON object")
  }
  const { id, kind, contentHash, publishedAt, status } = raw
  if (!isValidItemId(id)) {
    throw new Error(`Invalid market item id in API response`)
  }
  if (!PREVIEW_KINDS.includes(kind)) {
    throw new Error(`Unsupported market item kind for ${id}: ${String(kind)}`)
  }
  if (expectedKind !== null && kind !== expectedKind) {
    throw new Error(`Unexpected market item kind for ${id}: expected ${expectedKind}, got ${kind}`)
  }
  if (typeof contentHash !== "string" || !/^[0-9a-fA-F]{64}$/.test(contentHash)) {
    throw new Error(`Invalid contentHash for ${id}`)
  }
  const hash = contentHash.toLowerCase()
  if (typeof publishedAt !== "string" || publishedAt.trim().length === 0) {
    throw new Error(`Missing publishedAt for ${id}`)
  }
  if (status !== undefined && status !== null && status !== "PUBLISHED" && status !== "HIDDEN") {
    throw new Error(`Unexpected status for ${id}`)
  }
  return {
    id,
    kind,
    hash,
    publishedAt: publishedAt.trim(),
    status: status ?? "PUBLISHED",
  }
}

/**
 * Fetches all public theme and keyboard items from the market API.
 * Throws on any HTTP error, invalid item shape/type, or broken paging.
 */
export async function fetchPublicMarketItems({
  apiBase = DEFAULT_MARKET_API_BASE,
  fetchImpl = globalThis.fetch,
  timeoutMs = DEFAULT_FETCH_TIMEOUT_MS,
  limit = DEFAULT_PAGE_LIMIT,
  maxPages = MAX_PAGES_PER_KIND,
} = {}) {
  const base = apiBase.replace(/\/+$/, "")
  const byId = new Map()

  for (const kind of PREVIEW_KINDS) {
    let cursor = ""
    const seenCursors = new Set()
    let pageCount = 0

    while (true) {
      pageCount += 1
      if (pageCount > maxPages) {
        throw new Error(`Market list paging exceeded ${maxPages} pages for kind=${kind}`)
      }
      const url = `${base}/api/market/items?kind=${encodeURIComponent(kind)}&q=&cursor=${encodeURIComponent(cursor)}&limit=${limit}&sort=newest`
      const response = await fetchWithTimeout(url, { fetchImpl, timeoutMs })
      if (!response.ok) {
        throw new Error(`Market API HTTP ${response.status} for kind=${kind}`)
      }
      let payload
      try {
        payload = await response.json()
      } catch {
        throw new Error(`Market API returned invalid JSON for kind=${kind}`)
      }
      if (!isPlainObject(payload) || !Array.isArray(payload.items)) {
        throw new Error(`Market API returned invalid list shape for kind=${kind}`)
      }
      const nextCursor = payload.nextCursor ?? null
      if (nextCursor !== null && (typeof nextCursor !== "string" || nextCursor.trim().length === 0)) {
        throw new Error(`Market API returned invalid nextCursor for kind=${kind}`)
      }

      for (const raw of payload.items) {
        const item = normalizePublicItem(raw, kind)
        if (item.status !== "PUBLISHED") continue
        const existing = byId.get(item.id)
        if (existing) {
          if (existing.kind !== item.kind) {
            throw new Error(`Conflicting kind across pages for ${item.id}`)
          }
          continue
        }
        byId.set(item.id, item)
      }

      if (nextCursor === null) {
        break
      }
      if (payload.items.length === 0) {
        throw new Error(`Broken paging for kind=${kind}: empty page with nextCursor`)
      }
      if (nextCursor === cursor || seenCursors.has(nextCursor)) {
        throw new Error(`Broken paging for kind=${kind}: repeated nextCursor`)
      }
      seenCursors.add(nextCursor)
      cursor = nextCursor
    }
  }

  return Array.from(byId.values())
}

export function validateIndex(raw) {
  if (!isPlainObject(raw)) {
    throw new Error("Preview index must be a JSON object")
  }
  if (raw.version !== 1) {
    throw new Error(`Unsupported preview index version: ${String(raw.version)}`)
  }
  if (!isPlainObject(raw.items)) {
    throw new Error("Preview index items must be a JSON object")
  }
  const items = createNullMap()
  for (const [id, entry] of Object.entries(raw.items)) {
    if (!isValidItemId(id)) {
      throw new Error(`Invalid item id in preview index: ${id}`)
    }
    if (!isPlainObject(entry)) {
      throw new Error(`Invalid entry in preview index for ${id}`)
    }
    if (!PREVIEW_KINDS.includes(entry.kind)) {
      throw new Error(`Invalid kind in preview index for ${id}`)
    }
    if (!isValidHash(entry.hash)) {
      throw new Error(`Invalid hash in preview index for ${id}`)
    }
    if (typeof entry.dir !== "string" || !DIR_RE.test(entry.dir)) {
      throw new Error(`Invalid dir in preview index for ${id}`)
    }
    if (!isPlainObject(entry.files)) {
      throw new Error(`Invalid files map in preview index for ${id}`)
    }
    const hasTries = entry.tries !== undefined
    const hasRetryAt = entry.retryAt !== undefined
    if (hasTries !== hasRetryAt) {
      throw new Error(`Preview index entry for ${id} must include both tries and retryAt`)
    }
    const normalized = {
      kind: entry.kind,
      hash: entry.hash,
      dir: entry.dir,
      files: { ...entry.files },
    }
    if (hasTries) {
      if (
        typeof entry.tries !== "number" ||
        !Number.isSafeInteger(entry.tries) ||
        entry.tries < 1
      ) {
        throw new Error(`Invalid tries in preview index for ${id}`)
      }
      if (
        typeof entry.retryAt !== "string" ||
        !ISO_TIMESTAMP_RE.test(entry.retryAt) ||
        !Number.isFinite(Date.parse(entry.retryAt))
      ) {
        throw new Error(`Invalid retryAt in preview index for ${id}`)
      }
      if (Object.keys(normalized.files).length > 0) {
        throw new Error(`Retry entry in preview index must have empty files for ${id}`)
      }
      normalized.tries = entry.tries
      normalized.retryAt = entry.retryAt
    }
    items[id] = normalized
  }
  return { version: 1, items }
}

export async function fetchPreviewIndex({
  cdnBase = DEFAULT_CDN_BASE_URL,
  fetchImpl = globalThis.fetch,
  timeoutMs = DEFAULT_FETCH_TIMEOUT_MS,
} = {}) {
  const base = cdnBase.replace(/\/+$/, "")
  const url = `${base}/${INDEX_KEY}`
  const response = await fetchWithTimeout(url, { fetchImpl, timeoutMs })
  if (response.status === 404) {
    return { version: 1, items: createNullMap() }
  }
  if (!response.ok) {
    throw new Error(`Preview index HTTP ${response.status}`)
  }
  let raw
  try {
    raw = await response.json()
  } catch {
    throw new Error("Preview index is not valid JSON")
  }
  return validateIndex(raw)
}

function comparePublishedOldestFirst(a, b) {
  const ta = Date.parse(a.publishedAt)
  const tb = Date.parse(b.publishedAt)
  const aValid = Number.isFinite(ta)
  const bValid = Number.isFinite(tb)
  if (aValid && bValid && ta !== tb) return ta - tb
  if (a.publishedAt !== b.publishedAt) {
    return a.publishedAt < b.publishedAt ? -1 : 1
  }
  return a.id < b.id ? -1 : a.id > b.id ? 1 : 0
}

/**
 * Pure decision function for `plan`.
 * Returns `{ work: [{ id, kind, hash }], remove: [id, ...] }`.
 */
export function planMarketPreviews({
  publicItems,
  index,
  rendererVersion = RENDERER_VERSION,
  redraw = false,
  maxItems = MAX_ITEMS_PER_RUN,
  now = new Date(),
}) {
  const nowMs = resolveNowMs(now)
  const validatedIndex = validateIndex(index)
  const publicById = new Map()
  const freshOutdated = []
  const dueRetries = []
  const current = []

  for (const item of publicItems) {
    if (!PREVIEW_KINDS.includes(item.kind)) continue
    publicById.set(item.id, item)
    const expectedDir = previewDirFor(item.hash, rendererVersion)
    const existing = Object.hasOwn(validatedIndex.items, item.id)
      ? validatedIndex.items[item.id]
      : undefined
    const sameVersion =
      existing !== undefined &&
      existing.kind === item.kind &&
      existing.hash === item.hash &&
      existing.dir === expectedDir &&
      isPlainObject(existing.files)
    if (!sameVersion) {
      freshOutdated.push(item)
    } else if (existing.retryAt !== undefined) {
      if (nowMs >= Date.parse(existing.retryAt)) {
        dueRetries.push(item)
      } else if (redraw) {
        current.push(item)
      }
    } else if (redraw) {
      current.push(item)
    }
  }

  freshOutdated.sort(comparePublishedOldestFirst)
  dueRetries.sort(comparePublishedOldestFirst)
  current.sort(comparePublishedOldestFirst)

  const selected = [...freshOutdated, ...dueRetries, ...current]
    .slice(0, maxItems)
    .map(item => ({ id: item.id, kind: item.kind, hash: item.hash }))

  const remove = Object.keys(validatedIndex.items)
    .filter(id => !publicById.has(id))
    .sort()

  return { work: selected, remove }
}

/**
 * Fetches a single public item from `/api/market/items/<id>`.
 * Returns `{ status: 'ok', item }`, `{ status: 'not_found' }`, or `{ status: 'error', httpStatus }`.
 */
export async function fetchSinglePublicItem(
  itemId,
  {
    apiBase = DEFAULT_MARKET_API_BASE,
    fetchImpl = globalThis.fetch,
    timeoutMs = DEFAULT_FETCH_TIMEOUT_MS,
  } = {}
) {
  if (!isValidItemId(itemId)) {
    return { status: "error", httpStatus: 0, reason: "invalid_id" }
  }
  const base = apiBase.replace(/\/+$/, "")
  const url = `${base}/api/market/items/${encodeURIComponent(itemId)}`
  let response
  try {
    response = await fetchWithTimeout(url, { fetchImpl, timeoutMs })
  } catch {
    return { status: "error", httpStatus: 0, reason: "network_error" }
  }
  if (response.status === 404) {
    return { status: "not_found", httpStatus: 404 }
  }
  if (!response.ok) {
    return { status: "error", httpStatus: response.status, reason: `http_${response.status}` }
  }
  let payload
  try {
    payload = await response.json()
  } catch {
    return { status: "error", httpStatus: 200, reason: "invalid_json" }
  }
  const rawItem = isPlainObject(payload) && isPlainObject(payload.item) ? payload.item : payload
  try {
    const item = normalizePublicItem(rawItem)
    if (item.id !== itemId || item.status !== "PUBLISHED") {
      return { status: "error", httpStatus: 200, reason: "not_published" }
    }
    return { status: "ok", item }
  } catch {
    return { status: "error", httpStatus: 200, reason: "invalid_item" }
  }
}

function isPathInside(parentRealPath, childPath) {
  const rel = path.relative(parentRealPath, childPath)
  return rel !== "" && !rel.startsWith("..") && !path.isAbsolute(rel)
}

function validateDimensionPair(pair) {
  if (!Array.isArray(pair) || pair.length !== 2) return null
  const [w, h] = pair
  if (
    !Number.isInteger(w) ||
    !Number.isInteger(h) ||
    w < MIN_IMAGE_DIM ||
    w > MAX_IMAGE_DIM ||
    h < MIN_IMAGE_DIM ||
    h > MAX_IMAGE_DIM
  ) {
    return null
  }
  return [w, h]
}

export function validateWorkList(raw) {
  if (!Array.isArray(raw)) {
    throw new Error("Work list must be a JSON array")
  }
  const list = []
  const seen = new Set()
  for (const entry of raw) {
    if (!isPlainObject(entry)) {
      throw new Error("Work list entry must be an object")
    }
    if (!isValidItemId(entry.id)) {
      throw new Error("Invalid item id in work list")
    }
    if (!PREVIEW_KINDS.includes(entry.kind)) {
      throw new Error(`Invalid kind in work list for ${entry.id}`)
    }
    if (!isValidHash(entry.hash)) {
      throw new Error(`Invalid hash in work list for ${entry.id}`)
    }
    if (seen.has(entry.id)) {
      throw new Error(`Duplicate item id in work list: ${entry.id}`)
    }
    seen.add(entry.id)
    list.push({ id: entry.id, kind: entry.kind, hash: entry.hash })
  }
  return list
}

function checkRenderedItemFiles({ rootReal, itemId, kind, resultEntry }) {
  const allowed = new Set(ALLOWED_NAMES[kind])
  if (!isPlainObject(resultEntry.files)) {
    return { ok: false, reason: "missing files map" }
  }

  const declaredKeys = Object.keys(resultEntry.files)
  if (!declaredKeys.includes("card")) {
    return { ok: false, reason: "missing card picture" }
  }

  const expectedFiles = new Map()
  for (const name of declaredKeys) {
    if (
      !allowed.has(name) ||
      name.includes("/") ||
      name.includes("\\") ||
      name.includes("..") ||
      path.isAbsolute(name)
    ) {
      return { ok: false, reason: "disallowed picture name" }
    }
    const dims = validateDimensionPair(resultEntry.files[name])
    if (!dims) {
      return { ok: false, reason: `invalid declared dimensions for ${name}` }
    }
    expectedFiles.set(`${name}.webp`, { name, dims })
  }

  const itemDir = path.join(rootReal, itemId)
  let dirStat
  try {
    dirStat = fs.lstatSync(itemDir)
  } catch {
    return { ok: false, reason: "missing item output folder" }
  }
  if (!dirStat.isDirectory() || dirStat.isSymbolicLink()) {
    return { ok: false, reason: "item folder is not a real directory" }
  }
  const itemDirReal = fs.realpathSync(itemDir)
  if (!isPathInside(rootReal, itemDirReal)) {
    return { ok: false, reason: "item folder escapes output root" }
  }

  const diskEntries = fs.readdirSync(itemDirReal)
  if (diskEntries.length !== expectedFiles.size) {
    return { ok: false, reason: "file list mismatch between disk and result.json" }
  }

  const verifiedFiles = {}
  const localPaths = {}
  for (const entryName of diskEntries) {
    if (
      entryName.includes("/") ||
      entryName.includes("\\") ||
      entryName.includes("..") ||
      path.isAbsolute(entryName) ||
      !entryName.endsWith(".webp")
    ) {
      return { ok: false, reason: "unexpected or non-webp file in item folder" }
    }
    const spec = expectedFiles.get(entryName)
    if (!spec) {
      return { ok: false, reason: "undeclared file in item folder" }
    }

    const filePath = path.join(itemDirReal, entryName)
    let fileStat
    try {
      fileStat = fs.lstatSync(filePath)
    } catch {
      return { ok: false, reason: `cannot stat ${spec.name}` }
    }
    if (!fileStat.isFile() || fileStat.isSymbolicLink()) {
      return { ok: false, reason: `${spec.name} is not a regular file` }
    }
    const fileReal = fs.realpathSync(filePath)
    if (!isPathInside(itemDirReal, fileReal)) {
      return { ok: false, reason: `${spec.name} escapes item folder` }
    }
    if (fileStat.size <= 0 || fileStat.size > MAX_IMAGE_BYTES) {
      return { ok: false, reason: `${spec.name} file size out of range (${fileStat.size} bytes)` }
    }

    const buf = fs.readFileSync(fileReal)
    if (buf.length > MAX_IMAGE_BYTES) {
      return { ok: false, reason: `${spec.name} file size out of range` }
    }
    const header = parseWebpHeader(buf)
    if (!header) {
      return { ok: false, reason: `${spec.name} is not a valid WebP file` }
    }
    if (header.width !== spec.dims[0] || header.height !== spec.dims[1]) {
      return {
        ok: false,
        reason: `${spec.name} WebP dimensions ${header.width}x${header.height} do not match result.json ${spec.dims[0]}x${spec.dims[1]}`,
      }
    }
    verifiedFiles[spec.name] = [header.width, header.height]
    localPaths[spec.name] = fileReal
  }

  return { ok: true, files: verifiedFiles, localPaths }
}

/**
 * Verifies rendered output delivered by the untrusted render job against the
 * trusted work list and live public market API.
 * Never logs item names or descriptions (foreign text); logs only public ids.
 */
export async function checkRenderedFolder({
  folder,
  workList,
  apiBase = DEFAULT_MARKET_API_BASE,
  fetchImpl = globalThis.fetch,
  timeoutMs = DEFAULT_FETCH_TIMEOUT_MS,
  log = message => console.error(message),
}) {
  const work = validateWorkList(workList)
  const workById = new Map(work.map(item => [item.id, item]))

  let rootStat
  try {
    rootStat = fs.lstatSync(folder)
  } catch {
    throw new Error(`Render folder does not exist: ${folder}`)
  }
  if (!rootStat.isDirectory() || rootStat.isSymbolicLink()) {
    throw new Error(`Render folder is not a real directory: ${folder}`)
  }
  const rootReal = fs.realpathSync(folder)

  const resultPath = path.join(rootReal, "result.json")
  let resultStat
  try {
    resultStat = fs.lstatSync(resultPath)
  } catch {
    throw new Error("Missing result.json in render folder")
  }
  if (!resultStat.isFile() || resultStat.isSymbolicLink()) {
    throw new Error("result.json is not a regular file")
  }
  if (resultStat.size > MAX_RESULT_JSON_BYTES) {
    throw new Error("result.json exceeds maximum allowed size")
  }

  let parsedResult
  try {
    parsedResult = JSON.parse(fs.readFileSync(resultPath, "utf8"))
  } catch {
    throw new Error("result.json is not valid JSON")
  }
  if (!isPlainObject(parsedResult) || !isPlainObject(parsedResult.items)) {
    throw new Error("result.json must contain an items object")
  }

  const accepted = []
  const refused = []
  const later = []
  const retry = []

  for (const key of Object.keys(parsedResult.items)) {
    if (!workById.has(key)) {
      const safeId = isValidItemId(key) ? key : "<invalid-id>"
      log(`Refused ${safeId}: not in work list`)
      refused.push({ id: safeId, reason: "not in work list" })
    }
  }

  for (const workItem of work) {
    const { id, kind, hash } = workItem
    const resultEntry = Object.hasOwn(parsedResult.items, id)
      ? parsedResult.items[id]
      : undefined
    if (!isPlainObject(resultEntry)) {
      log(`Refused ${id}: missing result entry`)
      refused.push({ id, reason: "missing result entry" })
      retry.push({ id, kind, hash })
      continue
    }

    if (resultEntry.status === "later") {
      later.push({ id, kind, hash })
      retry.push({ id, kind, hash })
      continue
    }

    if (resultEntry.status !== "ok" && resultEntry.status !== "invalid") {
      log(`Refused ${id}: invalid status`)
      refused.push({ id, reason: "invalid status" })
      retry.push({ id, kind, hash })
      continue
    }

    const live = await fetchSinglePublicItem(id, { apiBase, fetchImpl, timeoutMs })
    if (live.status !== "ok") {
      log(`Refused ${id}: item no longer public or API check failed`)
      refused.push({ id, reason: "api verification failed" })
      retry.push({ id, kind, hash })
      continue
    }
    if (live.item.kind !== kind || live.item.hash !== hash) {
      log(`Refused ${id}: item kind or hash changed`)
      refused.push({ id, reason: "kind or hash changed" })
      retry.push({ id, kind, hash })
      continue
    }

    if (resultEntry.status === "invalid") {
      accepted.push({
        id,
        kind,
        hash,
        status: "invalid",
        files: {},
        localPaths: {},
      })
      continue
    }

    if (
      (resultEntry.kind !== undefined && resultEntry.kind !== kind) ||
      (resultEntry.hash !== undefined && resultEntry.hash !== hash)
    ) {
      log(`Refused ${id}: result metadata mismatch`)
      refused.push({ id, reason: "result metadata mismatch" })
      retry.push({ id, kind, hash })
      continue
    }

    const fileCheck = checkRenderedItemFiles({
      rootReal,
      itemId: id,
      kind,
      resultEntry,
    })
    if (!fileCheck.ok) {
      log(`Refused ${id}: ${fileCheck.reason}`)
      refused.push({ id, reason: fileCheck.reason })
      retry.push({ id, kind, hash })
      continue
    }

    accepted.push({
      id,
      kind,
      hash,
      status: "ok",
      files: fileCheck.files,
      localPaths: fileCheck.localPaths,
    })
  }

  return { accepted, refused, later, retry }
}

/**
 * Publishes verified preview pictures, deletes 404-confirmed withdrawn items,
 * updates `index.json`, and deletes superseded folders.
 */
export async function publishMarketPreviews({
  storage,
  checkedItems = [],
  retryItems = [],
  removeIds = [],
  rendererVersion = RENDERER_VERSION,
  now = new Date(),
  apiBase = DEFAULT_MARKET_API_BASE,
  fetchImpl = globalThis.fetch,
  timeoutMs = DEFAULT_FETCH_TIMEOUT_MS,
  log = message => console.error(message),
}) {
  const nowMs = resolveNowMs(now)
  const scoped = createScopedPreviewStorage(storage)
  const rawIndex = await scoped.getJson(INDEX_KEY)
  const currentIndex =
    rawIndex === null ? { version: 1, items: createNullMap() } : validateIndex(rawIndex)
  const nextItems = Object.assign(createNullMap(), currentIndex.items)

  const cleanupTargets = []
  const uploadedKeys = []
  const deletedKeys = []
  const confirmedWithdrawals = []
  const deleteFailures = []
  let indexChanged = false

  async function deletePictures(id, keepDir) {
    const prefix = previewItemPrefix(id)
    for (const key of await scoped.listKeys(prefix)) {
      if (keepDir && key.startsWith(`${prefix}${keepDir}/`)) continue
      await scoped.deleteObject(key)
      deletedKeys.push(key)
    }
  }

  function recordRetry(item) {
    if (!isValidItemId(item.id) || !PREVIEW_KINDS.includes(item.kind) || !isValidHash(item.hash)) {
      log(`Skipped ${isValidItemId(item.id) ? item.id : "<invalid-id>"}: invalid retry item`)
      return
    }
    const dir = previewDirFor(item.hash, rendererVersion)
    const prev = Object.hasOwn(currentIndex.items, item.id)
      ? currentIndex.items[item.id]
      : undefined
    const sameVersion =
      prev !== undefined &&
      prev.kind === item.kind &&
      prev.hash === item.hash &&
      prev.dir === dir
    // A failed redraw keeps pictures that are still right.
    if (sameVersion && Object.keys(prev.files).length > 0) return
    const tries =
      sameVersion && Number.isInteger(prev.tries) && prev.tries >= 1 ? prev.tries + 1 : 1
    const delayMs = RETRY_DELAYS_MS[Math.min(tries - 1, RETRY_DELAYS_MS.length - 1)]
    const retryAt = new Date(nowMs + delayMs).toISOString()

    if (prev && prev.dir !== dir) {
      cleanupTargets.push({ id: item.id, keepDir: null })
    }
    nextItems[item.id] = {
      kind: item.kind,
      hash: item.hash,
      dir,
      files: {},
      tries,
      retryAt,
    }
    indexChanged = true
  }

  // 1. Upload pictures first so index.json never references missing objects.
  for (const item of checkedItems) {
    if (!isValidItemId(item.id) || !PREVIEW_KINDS.includes(item.kind) || !isValidHash(item.hash)) {
      log(`Skipped ${isValidItemId(item.id) ? item.id : "<invalid-id>"}: invalid checked item`)
      continue
    }
    const dir = previewDirFor(item.hash, rendererVersion)
    const prev = Object.hasOwn(currentIndex.items, item.id)
      ? currentIndex.items[item.id]
      : undefined

    if (item.status === "invalid") {
      if (prev && prev.dir && (prev.dir !== dir || Object.keys(prev.files).length > 0)) {
        cleanupTargets.push({ id: item.id, keepDir: null })
      }
      nextItems[item.id] = {
        kind: item.kind,
        hash: item.hash,
        dir,
        files: {},
      }
      indexChanged = true
      continue
    }

    if (item.status === "later" || item.status === "retry") {
      recordRetry(item)
      continue
    }

    if (item.status !== "ok") {
      continue
    }

    const allowed = new Set(ALLOWED_NAMES[item.kind])
    const filesObj = {}
    if (!isPlainObject(item.files) || !Object.hasOwn(item.files, "card")) {
      log(`Skipped ${item.id}: missing card picture`)
      continue
    }
    const entries = Object.entries(item.files)

    for (const [name, dims] of entries) {
      if (!allowed.has(name)) {
        throw new Error(`Disallowed picture name during publish for ${item.id}: ${name}`)
      }
      const validDims = validateDimensionPair(dims)
      if (!validDims) {
        throw new Error(`Invalid dimensions during publish for ${item.id}/${name}`)
      }
      const localPath = item.localPaths?.[name]
      if (typeof localPath !== "string" || localPath.length === 0) {
        throw new Error(`Missing localPath during publish for ${item.id}/${name}`)
      }
      const key = previewObjectKey(item.id, dir, `${name}.webp`)
      await scoped.putFile(key, localPath, {
        contentType: "image/webp",
        cacheControl: PICTURE_CACHE_CONTROL,
      })
      uploadedKeys.push(key)
      filesObj[name] = validDims
    }

    if (prev && prev.dir && prev.dir !== dir) {
      cleanupTargets.push({ id: item.id, keepDir: dir })
    }
    nextItems[item.id] = {
      kind: item.kind,
      hash: item.hash,
      dir,
      files: filesObj,
    }
    indexChanged = true
  }

  for (const item of retryItems) {
    recordRetry(item)
  }

  // 2. Confirm withdrawn items ONLY when GET /api/market/items/<id> answers 404.
  for (const id of removeIds) {
    if (!isValidItemId(id)) continue
    if (!Object.hasOwn(nextItems, id)) continue
    const check = await fetchSinglePublicItem(id, { apiBase, fetchImpl, timeoutMs })
    if (check.status === "not_found") {
      try {
        // Pictures go first: while the entry exists, a failed delete is tried again next time.
        await deletePictures(id, null)
        delete nextItems[id]
        confirmedWithdrawals.push(id)
        indexChanged = true
      } catch (error) {
        const message = sanitizeLogText(error?.message || String(error))
        log(`Failed to delete withdrawn pictures for ${id}: ${message}`)
        deleteFailures.push({ id, stage: "withdrawn", error: message })
      }
    } else {
      log(`Kept ${id}: API did not return 404 (status=${check.httpStatus})`)
    }
  }

  // 3. Publish index.json before removing old folders.
  const sortedItems = createNullMap()
  for (const id of Object.keys(nextItems).sort()) {
    sortedItems[id] = nextItems[id]
  }
  const nextIndex = { version: 1, items: sortedItems }
  if (indexChanged) {
    await scoped.putJson(INDEX_KEY, nextIndex, {
      cacheControl: INDEX_CACHE_CONTROL,
    })
  }

  // 4. Delete superseded folders of updated items.
  for (const target of cleanupTargets) {
    try {
      await deletePictures(target.id, target.keepDir)
    } catch (error) {
      const message = sanitizeLogText(error?.message || String(error))
      log(`Failed to delete superseded pictures for ${target.id}: ${message}`)
      deleteFailures.push({ id: target.id, stage: "superseded", error: message })
    }
  }

  const outcome = {
    index: nextIndex,
    uploadedKeys,
    deletedKeys,
    confirmedWithdrawals,
    deleteFailures,
    indexWritten: indexChanged,
  }
  if (deleteFailures.length > 0) {
    const details = deleteFailures.map(f => `${f.id} (${f.error})`).join("; ")
    const err = new Error(
      `Failed to delete pictures for ${deleteFailures.length} item(s): ${details}`
    )
    err.outcome = outcome
    throw err
  }
  return outcome
}

function parseCliArgs(argv) {
  const positional = []
  const flags = {}
  for (let i = 0; i < argv.length; i++) {
    const token = argv[i]
    if (token.startsWith("--")) {
      const name = token.slice(2)
      const next = argv[i + 1]
      if (next === undefined || next.startsWith("--")) {
        flags[name] = true
      } else {
        flags[name] = next
        i += 1
      }
    } else {
      positional.push(token)
    }
  }
  return { positional, flags }
}

async function main() {
  const { positional, flags } = parseCliArgs(process.argv.slice(2))
  const command = positional[0]
  const apiBase =
    (typeof flags["api-base"] === "string" && flags["api-base"]) ||
    process.env.MARKET_API_BASE ||
    DEFAULT_MARKET_API_BASE
  const cdnBase =
    (typeof flags["cdn-base"] === "string" && flags["cdn-base"]) ||
    process.env.CDN_PUBLIC_BASE_URL ||
    DEFAULT_CDN_BASE_URL

  if (command === "plan") {
    const outDir = typeof flags.out === "string" ? flags.out : "."
    const redraw = flags.redraw === true || flags.redraw === "true"
    const maxItems =
      typeof flags.max === "string" ? Number.parseInt(flags.max, 10) : MAX_ITEMS_PER_RUN
    if (!Number.isInteger(maxItems) || maxItems < 1) {
      throw new Error("Invalid --max value")
    }

    const [publicItems, index] = await Promise.all([
      fetchPublicMarketItems({ apiBase }),
      fetchPreviewIndex({ cdnBase }),
    ])
    const plan = planMarketPreviews({
      publicItems,
      index,
      rendererVersion: RENDERER_VERSION,
      redraw,
      maxItems,
    })

    fs.mkdirSync(outDir, { recursive: true })
    fs.writeFileSync(
      path.join(outDir, "work.json"),
      `${JSON.stringify(plan.work, null, 2)}\n`,
      "utf8"
    )
    fs.writeFileSync(
      path.join(outDir, "remove.json"),
      `${JSON.stringify(plan.remove, null, 2)}\n`,
      "utf8"
    )
    process.stdout.write(`work=${plan.work.length > 0}\n`)
    process.stdout.write(`remove=${plan.remove.length > 0}\n`)
    return
  }

  if (command === "check") {
    const folder = positional[1]
    const workPath = typeof flags.work === "string" ? flags.work : null
    if (!folder || !workPath) {
      throw new Error("Usage: market-previews.mjs check <folder> --work <work.json> [--out <checked.json>]")
    }
    const workList = JSON.parse(fs.readFileSync(workPath, "utf8"))
    const result = await checkRenderedFolder({
      folder,
      workList,
      apiBase,
    })
    if (typeof flags.out === "string") {
      fs.mkdirSync(path.dirname(path.resolve(flags.out)), { recursive: true })
      fs.writeFileSync(flags.out, `${JSON.stringify(result, null, 2)}\n`, "utf8")
    }
    console.error(
      `Checked rendered previews: accepted=${result.accepted.length}, refused=${result.refused.length}, later=${result.later.length}, retry=${result.retry.length}`
    )
    return
  }

  if (command === "publish") {
    const checkedPath = typeof flags.checked === "string" ? flags.checked : null
    const removePath = typeof flags.remove === "string" ? flags.remove : null
    const checkedData = checkedPath
      ? JSON.parse(fs.readFileSync(checkedPath, "utf8"))
      : { accepted: [], retry: [] }
    const checkedItems = Array.isArray(checkedData.accepted) ? checkedData.accepted : []
    const retryItems = Array.isArray(checkedData.retry) ? checkedData.retry : []
    const removeIds = removePath
      ? JSON.parse(fs.readFileSync(removePath, "utf8"))
      : []
    if (!Array.isArray(removeIds)) {
      throw new Error("remove.json must be a JSON array")
    }

    const r2Config = resolveR2Config(process.env)
    const storage = createAwsCliStorage(r2Config)
    const outcome = await publishMarketPreviews({
      storage,
      checkedItems,
      retryItems,
      removeIds,
      rendererVersion: RENDERER_VERSION,
      apiBase,
    })
    console.error(
      `Published previews: uploaded=${outcome.uploadedKeys.length}, withdrawn=${outcome.confirmedWithdrawals.length}, deleted=${outcome.deletedKeys.length}, indexWritten=${outcome.indexWritten}`
    )
    return
  }

  throw new Error(
    "Usage: market-previews.mjs <plan|check|publish> [options]"
  )
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch(error => {
    console.error(sanitizeLogText(error?.message || String(error)))
    process.exit(1)
  })
}
