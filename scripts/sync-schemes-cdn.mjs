import { execFile } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath, pathToFileURL } from "node:url"
import { promisify } from "node:util"
import {
  DEFAULT_CDN_BASE_URL,
  DEFAULT_DOWNLOAD_IDLE_TIMEOUT_MS,
  DEFAULT_DOWNLOAD_TOTAL_TIMEOUT_MS,
  IMMUTABLE_CACHE_CONTROL,
  MANIFEST_CACHE_CONTROL,
  createAwsCliStorage,
  downloadUrlToFile,
  hashFileSha256,
  inferContentType,
  readZipComment,
  resolveR2Config,
} from "./lib/r2-storage.mjs"
import {
  SENSEVOICE_SMALL_FORMAT,
  verifySenseVoiceGgufFile,
} from "./lib/sensevoice-gguf.mjs"
import {
  PINNED_SCHEME_SOURCES,
  buildBopomofoPackage,
  buildJaroomajiPackage,
  buildKagiroiPackage,
  buildPrebuiltSchemeSpecs,
  prebuiltPackagesNeedingLibrime,
  readPinnedLibrimeVersion,
  runRimeDeploy,
} from "./lib/prebuilt-schemes.mjs"
import {
  TINYASR_COMMIT,
  TINYASR_CREDIT,
  TINYASR_LICENSES,
  TINYASR_MODELS_COMMIT,
  TINYASR_MODELS_DATE,
  TINYASR_PACKS,
  TINYASR_REPO,
  verifyTinyAsrGzipFile,
} from "./lib/tinyasr-packs.mjs"

export const DEFAULT_TINYASR_CONFIG = {
  repo: TINYASR_REPO,
  commit: TINYASR_COMMIT,
  modelsCommit: TINYASR_MODELS_COMMIT,
  modelsDate: TINYASR_MODELS_DATE,
  licenses: TINYASR_LICENSES,
  packs: TINYASR_PACKS,
  credit: TINYASR_CREDIT,
}

const execFileAsync = promisify(execFile)

export const SCHEMES_MANIFEST_KEY = "schemes/manifest.json"
export const WANXIANG_REPACK_REVISION = "app1"

export const SENSEVOICE_MODEL_ID = "sensevoice-small"
export const SENSEVOICE_GGUF_REPO = "FunAudioLLM/SenseVoiceSmall-GGUF"
export const SENSEVOICE_LICENSE_REPO = "FunAudioLLM/SenseVoiceSmall"
export const SENSEVOICE_FILE_NAME = "sensevoice-small-q8.gguf"
export const SENSEVOICE_LICENSE_FILE_NAME = "MODEL_LICENSE.md"
export const SENSEVOICE_CREDIT = "SenseVoiceSmall by FunAudioLLM / FunASR, Alibaba Group"
export const HANDWRITING_KEY_PREFIX = "schemes/packages/models/handwriting-"
export const HANDWRITING_LICENSE_FILE = "LICENSE-APACHE-2.0.txt"
export const HANDWRITING_MODELS_DIR = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "..",
  "crates",
  "keytao-handwriting",
  "models"
)
export const HANDWRITING_MODELS = [
  { id: "handwriting-small", fileName: "ppocrv6-small.onnx" },
  { id: "handwriting-tiny", fileName: "ppocrv6-tiny.onnx" },
]
export const KNOWN_SENSEVOICE_REPOS = [
  "SenseVoiceSmall",
  "SenseVoiceSmall-GGUF",
  "SenseVoiceSmall-GGUF-audiocpp",
]

export const WANXIANG_VARIANTS = [
  "base",
  "pure",
  "lite",
  "flypy",
  "hanxin",
  "moqi",
  "shouyou",
  "shyplus",
  "tiger",
  "wubi",
  "wx",
  "zrm",
]

export const RECOMMENDED_GIT_REPOS = [
  { repoUrl: "https://github.com/rime/rime-wubi", owner: "rime", repo: "rime-wubi", branch: "master" },
  { repoUrl: "https://github.com/lotem/rime-wubi98", owner: "lotem", repo: "rime-wubi98", branch: "master" },
  { repoUrl: "https://github.com/CNMan/rime-data", owner: "CNMan", repo: "rime-data", branch: "master" },
  { repoUrl: "https://github.com/rime/rime-double-pinyin", owner: "rime", repo: "rime-double-pinyin", branch: "master" },
  { repoUrl: "https://github.com/rime/rime-pinyin-simp", owner: "rime", repo: "rime-pinyin-simp", branch: "master" },
]

// Icons that the App shows for built-in schemes before they are installed (package_logos.rs)
const SCHEME_LOGOS = [
  { repo: "xkinput/KeyTao", file: "rime/logo.ico" },
  { repo: "hugh7007/xmjd6-rere", file: "xmjd6.ico" },
  { repo: "wzxmer/rime-txjx", file: "tian.ico" },
  { repo: "pingshunhuangalex/rime-keydo", file: "rime/logo.ico" },
].map(logo => ({
  ...logo,
  upstreamUrl: `https://raw.githubusercontent.com/${logo.repo}/HEAD/${logo.file}`,
}))

export const RERANKER_PINS = {
  "metasequoia-4m": {
    version: "model-v1",
    fileName: "sentence-model.safetensors",
    source:
      "https://github.com/metasequoiaime/chinese-ime-lm/releases/download/model-v1/sentence-model.safetensors",
    downloadUrl:
      "https://github.com/metasequoiaime/chinese-ime-lm/releases/download/model-v1/sentence-model.safetensors",
    expectedSize: 4_486_280,
    expectedSha256: "86ac529510cb3b4968a5e6ade83ec8080f5b34a0a681e75c362accbbd387d1c1",
  },
  "metasequoia-25m": {
    version: "6f0fcec",
    fileName: "sentence-model-25m.safetensors",
    source:
      "https://huggingface.co/msime/pinyin-ime-reranker-25M/resolve/6f0fcec3563ddf0441d5d000bbc2d5bca5111f36/sentence-model.safetensors",
    downloadUrl:
      "https://huggingface.co/msime/pinyin-ime-reranker-25M/resolve/6f0fcec3563ddf0441d5d000bbc2d5bca5111f36/sentence-model.safetensors",
    expectedSize: 25_480_184,
    expectedSha256: "0a6ecba69bf1d39c7eb49549c716477dd6c03fdf05757773e1f50435262fb469",
  },
}

// Newest safetensors release of chinese-ime-lm that was looked at. `rerank-v2-safetensors` needs
// `gelu_tanh` and `self_normalized` in the engine; without them the scores are silently wrong.
export const RERANKER_REVIEWED_RELEASE = "rerank-v2-safetensors"

/**
 * Finds newer reranker files. They are only reported: released Apps accept just the pinned
 * digests, and a new model can need a new engine.
 */
export async function findNewRerankers(fetchImpl, ghHeaders = {}) {
  const found = []
  const releases = await fetchJson(
    fetchImpl,
    "https://api.github.com/repos/metasequoiaime/chinese-ime-lm/releases?per_page=30",
    ghHeaders
  )
  const newest = (Array.isArray(releases) ? releases : []).find(release =>
    (release.assets || []).some(asset => String(asset.name).endsWith(".safetensors"))
  )
  if (newest && newest.tag_name !== RERANKER_REVIEWED_RELEASE) {
    found.push(`chinese-ime-lm published ${newest.tag_name}`)
  }
  const files = await fetchJson(
    fetchImpl,
    "https://huggingface.co/api/models/msime/pinyin-ime-reranker-25M/tree/main"
  )
  const oid = (Array.isArray(files) ? files : []).find(
    file => file.path === "sentence-model.safetensors"
  )?.lfs?.oid
  if (oid && oid !== RERANKER_PINS["metasequoia-25m"].expectedSha256) {
    found.push(`msime/pinyin-ime-reranker-25M has a new model ${oid.slice(0, 12)}`)
  }
  return found
}

export function wanxiangAssetName(variant) {
  const pro = !["base", "pure", "lite"].includes(variant)
  return `rime-wanxiang-${variant}${pro ? "-fuzhu" : ""}.zip`
}

export function hasUserdbComponent(entryPath) {
  return String(entryPath)
    .split(/[/\\]/)
    .some(component => component.toLowerCase().includes(".userdb"))
}

export function listZipEntries(filePath) {
  const buf = fs.readFileSync(filePath)
  const minOffset = Math.max(0, buf.length - 65557)
  let eocd = -1
  for (let i = buf.length - 22; i >= minOffset; i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) {
      const commentLen = buf.readUInt16LE(i + 20)
      if (i + 22 + commentLen === buf.length) {
        eocd = i
        break
      }
    }
  }
  if (eocd < 0) {
    throw new Error("Invalid ZIP archive: missing end of central directory record")
  }
  const totalEntries = buf.readUInt16LE(eocd + 10)
  const cdSize = buf.readUInt32LE(eocd + 12)
  const cdOffset = buf.readUInt32LE(eocd + 16)
  if (totalEntries === 0xffff || cdSize === 0xffffffff || cdOffset === 0xffffffff) {
    throw new Error("Unsupported ZIP64 archive")
  }
  if (cdOffset + cdSize > buf.length) {
    throw new Error("Invalid ZIP archive: central directory exceeds file bounds")
  }
  const entries = []
  let pos = cdOffset
  const end = cdOffset + cdSize
  while (pos < end) {
    if (pos + 46 > end || buf.readUInt32LE(pos) !== 0x02014b50) {
      throw new Error("Invalid ZIP archive: corrupt central directory header")
    }
    const nameLen = buf.readUInt16LE(pos + 28)
    const extraLen = buf.readUInt16LE(pos + 30)
    const commentLen = buf.readUInt16LE(pos + 32)
    const nameStart = pos + 46
    const nameEnd = nameStart + nameLen
    if (nameEnd > end) {
      throw new Error("Invalid ZIP archive: truncated entry name")
    }
    entries.push(buf.subarray(nameStart, nameEnd).toString("utf8"))
    pos = nameEnd + extraLen + commentLen
  }
  if (entries.length !== totalEntries) {
    throw new Error(
      `Invalid ZIP archive: expected ${totalEntries} entries, read ${entries.length}`
    )
  }
  return entries
}

export async function sanitizeWanxiangArchive(filePath) {
  const entries = listZipEntries(filePath)
  const removedFiles = [...new Set(entries.filter(hasUserdbComponent))].sort()
  if (removedFiles.length > 0) {
    await execFileAsync(
      "zip",
      ["-q", "-d", "-nw", filePath, "--", ...removedFiles],
      { maxBuffer: 4 * 1024 * 1024 }
    )
    const remaining = listZipEntries(filePath).filter(hasUserdbComponent)
    if (remaining.length > 0) {
      throw new Error(
        `Failed to remove .userdb entries from archive: ${remaining.join(", ")}`
      )
    }
  }
  await execFileAsync("unzip", ["-tq", filePath], { maxBuffer: 4 * 1024 * 1024 })
  return removedFiles
}

export function isValidRimeIceVersion(tag) {
  if (typeof tag !== "string" || !/^\d{4}\.\d{2}\.\d{2}$/.test(tag)) return false
  const month = Number(tag.slice(5, 7))
  const day = Number(tag.slice(8, 10))
  return month >= 1 && month <= 12 && day >= 1 && day <= 31
}

function sanitizeSegment(value) {
  return String(value)
    .trim()
    .replace(/[^A-Za-z0-9._-]+/g, "_")
    .replace(/^\.+/, "_")
}

function buildGithubHeaders(githubToken) {
  const headers = {
    Accept: "application/vnd.github+json",
    "User-Agent": "KeyTao-CDN-Sync/1.0",
  }
  if (githubToken) {
    headers.Authorization = `Bearer ${githubToken}`
  }
  return headers
}

export const DEFAULT_FETCH_TIMEOUT_MS = 30_000

export async function fetchJson(
  fetchImpl,
  url,
  headers = {},
  { timeoutMs = DEFAULT_FETCH_TIMEOUT_MS } = {}
) {
  const controller = new AbortController()
  let timer = null
  let response = null
  const timeoutPromise = new Promise((_, reject) => {
    if (timeoutMs > 0 && Number.isFinite(timeoutMs)) {
      timer = setTimeout(() => {
        const error = new Error(`Timed out after ${timeoutMs}ms fetching ${url}`)
        controller.abort(error)
        response?.body?.cancel?.().catch(() => {})
        reject(error)
      }, timeoutMs)
    }
  })
  try {
    return await Promise.race([
      (async () => {
        response = await fetchImpl(url, { headers, signal: controller.signal })
        if (!response.ok) {
          await response.body?.cancel?.().catch(() => {})
          throw new Error(`HTTP ${response.status} fetching ${url}`)
        }
        return await response.json()
      })(),
      timeoutPromise,
    ])
  } finally {
    clearTimeout(timer)
  }
}

function findHuggingFaceTreeFile(tree, filePath) {
  if (!Array.isArray(tree)) return null
  return tree.find(item => item && item.type === "file" && item.path === filePath) || null
}

async function ensureMirroredBlob({
  storage,
  cdnBaseUrl,
  key,
  upstreamUrl,
  previousEntry,
  tempDir,
  downloadImpl,
  expectedSize = null,
  expectedSha256 = null,
  verifyBuffer = null,
  verifyFile = null,
  transformFile = null,
  canReusePrevious = null,
  allowHeadReuse = false,
}) {
  let checkedHeadKey = null
  let checkedHead = null
  const getHead = async targetKey => {
    if (checkedHeadKey === targetKey) return checkedHead
    checkedHeadKey = targetKey
    checkedHead = await storage.headObject(targetKey)
    return checkedHead
  }

  // Reuse already-mirrored immutable object when the exact key already exists in R2
  const reuseKey = canReusePrevious
    ? canReusePrevious(previousEntry)
    : previousEntry?.key === key
      ? key
      : null
  if (
    reuseKey &&
    previousEntry &&
    previousEntry.sha256 &&
    previousEntry.size > 0
  ) {
    const head = await getHead(reuseKey)
    if (
      head &&
      head.size === previousEntry.size &&
      (!expectedSize || head.size === expectedSize) &&
      (!expectedSha256 || previousEntry.sha256 === expectedSha256)
    ) {
      return {
        key: reuseKey,
        url: `${cdnBaseUrl}/${reuseKey}`,
        fallbackUrl: upstreamUrl,
        size: previousEntry.size,
        sha256: previousEntry.sha256,
        reused: true,
      }
    }
  }

  const head = await getHead(key)
  const canReuseHeadOnly =
    (!verifyBuffer && !verifyFile && !transformFile) ||
    (allowHeadReuse && Boolean(expectedSize) && Boolean(expectedSha256))
  if (
    head &&
    head.size > 0 &&
    head.sha256 &&
    canReuseHeadOnly &&
    (!expectedSize || head.size === expectedSize) &&
    (!expectedSha256 || head.sha256 === expectedSha256)
  ) {
    return {
      key,
      url: `${cdnBaseUrl}/${key}`,
      fallbackUrl: upstreamUrl,
      size: head.size,
      sha256: head.sha256,
      reused: true,
    }
  }

  const localFile = path.join(
    tempDir,
    `${Date.now()}-${Math.random().toString(36).slice(2)}-${path.basename(key)}`
  )
  try {
    await downloadImpl(upstreamUrl, localFile)
    let extra = {}
    if (transformFile) {
      extra = (await transformFile(localFile)) || {}
    } else if (verifyBuffer) {
      const buf = fs.readFileSync(localFile)
      extra = (await verifyBuffer(buf)) || {}
    }
    const { sha256, size } = await hashFileSha256(localFile)
    if (size <= 0) {
      throw new Error(`Downloaded empty file from ${upstreamUrl}`)
    }
    if (expectedSize !== null && size !== expectedSize) {
      throw new Error(
        `Size mismatch for ${upstreamUrl}: expected ${expectedSize}, got ${size}`
      )
    }
    if (expectedSha256 !== null && sha256 !== expectedSha256) {
      throw new Error(
        `SHA-256 mismatch for ${upstreamUrl}: expected ${expectedSha256}, got ${sha256}`
      )
    }
    if (verifyFile) {
      extra = { ...extra, ...((await verifyFile(localFile)) || {}) }
    }
    const finalKey = extra.overrideKey || key
    const existing = await storage.headObject(finalKey)
    if (!existing || existing.size !== size || existing.sha256 !== sha256) {
      await storage.putFile(finalKey, localFile, {
        contentType: inferContentType(finalKey),
        cacheControl: IMMUTABLE_CACHE_CONTROL,
        sha256,
      })
    }
    return {
      key: finalKey,
      url: `${cdnBaseUrl}/${finalKey}`,
      fallbackUrl: upstreamUrl,
      size,
      sha256,
      reused: false,
      ...extra,
    }
  } finally {
    fs.rmSync(localFile, { force: true })
  }
}

export function collectManifestKeys(manifest) {
  const keys = new Set([SCHEMES_MANIFEST_KEY])
  if (!manifest || typeof manifest !== "object") return keys

  for (const entry of Object.values(manifest.schemes || {})) {
    if (entry?.key) keys.add(entry.key)
  }
  for (const [addonId, entry] of Object.entries(manifest.addons || {})) {
    if (addonId === "wanxiang") {
      for (const variant of Object.values(entry?.variants || {})) {
        if (variant?.key) keys.add(variant.key)
      }
    } else {
      if (entry?.key) keys.add(entry.key)
      if (entry?.correspondingSource?.key) keys.add(entry.correspondingSource.key)
    }
  }
  for (const entry of Object.values(manifest.models || {})) {
    if (entry?.key) keys.add(entry.key)
    if (entry?.licenseFile?.key) keys.add(entry.licenseFile.key)
    if (entry?.licenseException?.key) keys.add(entry.licenseException.key)
  }
  for (const entry of Object.values(manifest.git || {})) {
    if (entry?.key) keys.add(entry.key)
  }
  for (const entry of Object.values(manifest.mirrors || {})) {
    if (entry?.key) keys.add(entry.key)
  }
  return keys
}

// App 4.0.0-alpha.4 reads `license` as text and refuses the whole manifest when it is an object.
function moveModelLicenseFiles(models) {
  return Object.fromEntries(
    Object.entries(models).map(([id, entry]) => {
      if (typeof entry?.license !== "object" || entry.license === null) return [id, entry]
      const { license, ...rest } = entry
      return [id, { ...rest, licenseFile: license }]
    })
  )
}

const APP_TEXT_FIELDS = [
  "version", "name", "publishedAt", "body", "assetName", "fileName", "source", "format",
  "license", "licenseNote", "unpackedSha256", "url", "sha256",
]
const APP_NUMBER_FIELDS = ["size", "unpackedSize"]

/** Released Apps drop the whole manifest when one of these fields has another type. */
export function assertAppCanReadManifest(manifest) {
  const problems = []
  const check = (where, entry) => {
    if (typeof entry !== "object" || entry === null || Array.isArray(entry)) {
      problems.push(where)
      return
    }
    for (const field of APP_TEXT_FIELDS) {
      // An unknown release date is null.
      if (field === "publishedAt" && entry[field] === null) continue
      if (entry[field] !== undefined && typeof entry[field] !== "string") problems.push(`${where}.${field}`)
    }
    for (const field of APP_NUMBER_FIELDS) {
      if (entry[field] !== undefined && !(Number.isSafeInteger(entry[field]) && entry[field] >= 0)) {
        problems.push(`${where}.${field}`)
      }
    }
  }
  for (const section of ["schemes", "addons", "models", "git", "mirrors"]) {
    for (const [id, entry] of Object.entries(manifest[section] || {})) {
      check(`${section}.${id}`, entry)
      for (const [name, variant] of Object.entries(entry?.variants || {})) {
        check(`${section}.${id}.variants.${name}`, variant)
      }
    }
  }
  if (problems.length > 0) {
    throw new Error(`Released Apps cannot read this manifest: ${problems.join(", ")}`)
  }
}

export async function syncSchemesCdn({
  storage,
  githubToken = process.env.GITHUB_TOKEN || "",
  includeModels = true,
  pruneOldBlobs = true,
  tinyAsr = DEFAULT_TINYASR_CONFIG,
  handwritingModelsDir = HANDWRITING_MODELS_DIR,
  handwritingModels = HANDWRITING_MODELS,
  prebuiltSchemes = buildPrebuiltSchemeSpecs(),
  deployRimeImpl = runRimeDeploy,
  fetchImpl = globalThis.fetch,
  fetchTimeoutMs = DEFAULT_FETCH_TIMEOUT_MS,
  downloadTimeoutMs = DEFAULT_DOWNLOAD_TOTAL_TIMEOUT_MS,
  downloadIdleTimeoutMs = DEFAULT_DOWNLOAD_IDLE_TIMEOUT_MS,
  downloadImpl = (url, dest) =>
    downloadUrlToFile(
      url,
      dest,
      githubToken && url.includes("github")
        ? { Authorization: `Bearer ${githubToken}` }
        : {},
      {
        totalTimeoutMs: downloadTimeoutMs,
        idleTimeoutMs: downloadIdleTimeoutMs,
      }
    ),
  now = () => new Date().toISOString(),
  logger = console,
}) {
  const fetchJsonWithTimeout = (url, headers = {}) =>
    fetchJson(fetchImpl, url, headers, { timeoutMs: fetchTimeoutMs })
  const cdnBaseUrl = (storage.cdnBaseUrl || DEFAULT_CDN_BASE_URL).replace(/\/+$/, "")
  const ghHeaders = buildGithubHeaders(githubToken)
  const previous = (await storage.getJson(SCHEMES_MANIFEST_KEY)) || {}
  previous.models = moveModelLicenseFiles(previous.models || {})
  const prevSchemes = previous.schemes || {}
  const prevAddons = previous.addons || {}
  const prevModels = previous.models
  const prevGit = previous.git || {}
  const prevMirrors = previous.mirrors || {}

  const nextManifest = {
    schemaVersion: 1,
    generatedAt: now(),
    cdnBaseUrl,
    schemes: { ...prevSchemes },
    addons: { ...prevAddons },
    models: { ...prevModels },
    git: { ...prevGit },
    mirrors: {},
  }

  const standaloneDepUrls = [
    "https://github.com/amzxyz/rime-wanxiang/releases/download/v17.0.0/rime-wanxiang-base.zip",
    "https://codeload.github.com/rime/rime-stroke/zip/refs/heads/master",
    ...SCHEME_LOGOS.map(logo => logo.upstreamUrl),
  ]
  for (const depUrl of standaloneDepUrls) {
    if (prevMirrors[depUrl]) {
      nextManifest.mirrors[depUrl] = prevMirrors[depUrl]
    }
  }

  const registerMirror = (upstreamUrl, entry) => {
    if (!upstreamUrl || !entry?.url) return
    nextManifest.mirrors[upstreamUrl] = {
      key: entry.key,
      url: entry.url,
      fallbackUrl: upstreamUrl,
      size: entry.size,
      sha256: entry.sha256,
      ...(entry.version ? { version: entry.version } : {}),
      ...(entry.removedFiles?.length ? { removedFiles: entry.removedFiles } : {}),
    }
  }

  const runStep = async (label, fn) => {
    try {
      await fn()
    } catch (error) {
      logger.warn?.(`[sync-schemes-cdn] ${label} failed (preserving previous CDN entry): ${error.message || error}`)
    }
  }

  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-schemes-cdn-"))
  try {
    // =========================================================================
    // 1. Built-in KeyTao Family Schemes
    // =========================================================================
    await runStep("scheme:keytao", async () => {
      const rel = await fetchJsonWithTimeout(
        "https://api.github.com/repos/xkinput/KeyTao/releases/latest",
        ghHeaders
      )
      const tag = String(rel.tag_name || "").trim()
      const assetName = `keytao-${tag}.zip`
      const asset = (rel.assets || []).find(a => a.name === assetName)
      if (!tag || !asset?.browser_download_url) {
        throw new Error(`Missing ${assetName} in xkinput/KeyTao latest release`)
      }
      const key = `schemes/packages/schemes/keytao/${sanitizeSegment(tag)}/${assetName}`
      const giteeFallbackUrl = `https://gitee.com/xkinput/KeyTao/releases/download/${encodeURIComponent(tag)}/${encodeURIComponent(assetName)}`
      const blob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key,
        upstreamUrl: asset.browser_download_url,
        previousEntry: prevSchemes.keytao,
        tempDir,
        downloadImpl,
      })
      const entry = {
        version: tag,
        name: rel.name || `KeyTao ${tag}`,
        publishedAt: rel.published_at || rel.created_at || "",
        body: rel.body || "",
        assetName,
        source: rel.html_url || `https://github.com/xkinput/KeyTao/releases/tag/${tag}`,
        key: blob.key,
        url: blob.url,
        fallbackUrl: asset.browser_download_url,
        giteeFallbackUrl,
        size: blob.size,
        sha256: blob.sha256,
      }
      nextManifest.schemes.keytao = entry
      registerMirror(asset.browser_download_url, entry)
      registerMirror(giteeFallbackUrl, entry)
    })

    for (const item of [
      { id: "xmjd", repo: "hugh7007/xmjd6-rere", assetName: "xmjd6.zip" },
      { id: "xmjd-feiding", repo: "hugh7007/xmjd6-rere", assetName: "feiding-xmjd6.zip" },
      { id: "txjx", repo: "wzxmer/rime-txjx", assetName: "txjx.zip" },
      { id: "snow_jiandao", repo: "rimeinn/rime-snow-pinyin", assetName: "snow-pinyin.zip" },
    ]) {
      await runStep(`scheme:${item.id}`, async () => {
        const rel = await fetchJsonWithTimeout(
          `https://api.github.com/repos/${item.repo}/releases/latest`,
          ghHeaders
        )
        const tag = String(rel.tag_name || "").trim()
        const asset = (rel.assets || []).find(a => a.name === item.assetName)
        const upstreamUrl =
          asset?.browser_download_url ||
          `https://github.com/${item.repo}/releases/download/${tag}/${item.assetName}`
        if (!tag) throw new Error(`Missing tag_name for ${item.repo}`)
        const key = `schemes/packages/schemes/${item.id}/${sanitizeSegment(tag)}/${item.assetName}`
        const blob = await ensureMirroredBlob({
          storage,
          cdnBaseUrl,
          key,
          upstreamUrl,
          previousEntry: prevSchemes[item.id],
          tempDir,
          downloadImpl,
        })
        const entry = {
          version: tag,
          name: rel.name || tag,
          publishedAt: rel.published_at || rel.created_at || null,
          assetName: item.assetName,
          source: `https://github.com/${item.repo}/releases/tag/${tag}`,
          key: blob.key,
          url: blob.url,
          fallbackUrl: upstreamUrl,
          size: blob.size,
          sha256: blob.sha256,
        }
        nextManifest.schemes[item.id] = entry
        registerMirror(upstreamUrl, entry)
      })
    }

    await runStep("scheme:keydo", async () => {
      const releases = await fetchJsonWithTimeout(
        "https://api.github.com/repos/pingshunhuangalex/rime-keydo/releases?per_page=10",
        ghHeaders
      )
      const rel = (Array.isArray(releases) ? releases : []).find(
        r => r && r.prerelease === true && r.draft !== true
      )
      if (!rel) throw new Error("No prerelease found for rime-keydo")
      const tag = String(rel.tag_name || "").trim()
      const asset = (rel.assets || []).find(
        a => typeof a.name === "string" && a.name.toLowerCase().endsWith(".zip")
      )
      if (!tag || !asset?.browser_download_url) {
        throw new Error("No .zip asset found in rime-keydo prerelease")
      }
      const key = `schemes/packages/schemes/keydo/${sanitizeSegment(tag)}/${sanitizeSegment(asset.name)}`
      const blob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key,
        upstreamUrl: asset.browser_download_url,
        previousEntry: prevSchemes.keydo,
        tempDir,
        downloadImpl,
      })
      const entry = {
        version: tag,
        name: rel.name || tag,
        publishedAt: rel.published_at || rel.created_at || null,
        assetName: asset.name,
        source: `https://github.com/pingshunhuangalex/rime-keydo/releases/tag/${tag}`,
        key: blob.key,
        url: blob.url,
        fallbackUrl: asset.browser_download_url,
        size: blob.size,
        sha256: blob.sha256,
      }
      nextManifest.schemes.keydo = entry
      registerMirror(asset.browser_download_url, entry)
    })

    for (const { repo, file, upstreamUrl } of SCHEME_LOGOS) {
      await runStep(`logo:${repo}`, async () => {
        const info = await fetchJsonWithTimeout(
          `https://api.github.com/repos/${repo}/contents/${file}`,
          ghHeaders
        )
        const sha = String(info.sha || "").trim().toLowerCase()
        if (!/^[0-9a-f]{40}$/.test(sha)) throw new Error(`Invalid blob SHA for ${repo}/${file}`)
        const version = sha.slice(0, 12)
        const blob = await ensureMirroredBlob({
          storage,
          cdnBaseUrl,
          key: `schemes/packages/logos/${sanitizeSegment(repo)}/${version}/${path.basename(file)}`,
          upstreamUrl,
          previousEntry: prevMirrors[upstreamUrl],
          tempDir,
          downloadImpl,
          expectedSize: Number(info.size) || null,
        })
        registerMirror(upstreamUrl, { ...blob, version })
      })
    }

    // =========================================================================
    // 2. Built-in Addons (Wanxiang 12 variants, Rime Ice, Frost, Mint, LSSP, EasyEn + LSSP deps)
    // =========================================================================
    await runStep("addon:wanxiang", async () => {
      const rel = await fetchJsonWithTimeout(
        "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/latest",
        ghHeaders
      )
      const tag = String(rel.tag_name || "").trim()
      if (!tag) throw new Error("Missing tag_name for amzxyz/rime-wanxiang")
      const prevVariants = prevAddons.wanxiang?.variants || {}
      const variants = {}

      for (const variant of WANXIANG_VARIANTS) {
        const assetName = wanxiangAssetName(variant)
        const ghAsset = (rel.assets || []).find(a => a.name === assetName)
        const upstreamUrl =
          ghAsset?.browser_download_url ||
          `https://github.com/amzxyz/rime-wanxiang/releases/download/${tag}/${assetName}`
        const rawKey = `schemes/packages/addons/wanxiang/${sanitizeSegment(tag)}/${assetName}`
        const repackedKey = `schemes/packages/addons/wanxiang/${sanitizeSegment(tag)}-${WANXIANG_REPACK_REVISION}/${assetName}`
        const prevVariant = prevVariants[variant]
        const blob = await ensureMirroredBlob({
          storage,
          cdnBaseUrl,
          key: rawKey,
          upstreamUrl,
          previousEntry: prevVariant,
          tempDir,
          downloadImpl,
          canReusePrevious: entry => {
            if (!entry || !Array.isArray(entry.removedFiles)) return null
            const expectedKey = entry.removedFiles.length > 0 ? repackedKey : rawKey
            return entry.key === expectedKey ? expectedKey : null
          },
          transformFile: async localFile => {
            const removedFiles = await sanitizeWanxiangArchive(localFile)
            return {
              removedFiles,
              ...(removedFiles.length > 0 ? { overrideKey: repackedKey } : {}),
            }
          },
        })
        const removedFiles = blob.reused ? prevVariant.removedFiles : blob.removedFiles
        variants[variant] = {
          assetName,
          key: blob.key,
          url: blob.url,
          fallbackUrl: upstreamUrl,
          size: blob.size,
          sha256: blob.sha256,
          removedFiles,
        }
      }

      nextManifest.addons.wanxiang = {
        version: tag,
        source: `https://github.com/amzxyz/rime-wanxiang/releases/tag/${tag}`,
        variants,
      }
      for (const variantEntry of Object.values(variants)) {
        registerMirror(variantEntry.fallbackUrl, { ...variantEntry, version: tag })
      }
    })

    await runStep("addon:rime_ice", async () => {
      const releases = await fetchJsonWithTimeout(
        "https://api.github.com/repos/iDvel/rime-ice/releases?per_page=20",
        ghHeaders
      )
      const candidates = (Array.isArray(releases) ? releases : [])
        .filter(
          r =>
            r &&
            r.draft !== true &&
            r.prerelease !== true &&
            isValidRimeIceVersion(r.tag_name) &&
            (r.assets || []).some(a => a.name === "full.zip")
        )
        .sort((a, b) => String(b.tag_name).localeCompare(String(a.tag_name)))
      const best = candidates[0]
      if (!best) throw new Error("No valid YYYY.MM.DD full.zip release for iDvel/rime-ice")
      const version = best.tag_name
      const upstreamUrl = `https://github.com/iDvel/rime-ice/releases/download/${version}/full.zip`
      const key = `schemes/packages/addons/rime_ice/${sanitizeSegment(version)}/full.zip`
      const blob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key,
        upstreamUrl,
        previousEntry: prevAddons.rime_ice,
        tempDir,
        downloadImpl,
      })
      const entry = {
        version,
        assetName: "full.zip",
        source: `https://github.com/iDvel/rime-ice/tree/${version}`,
        key: blob.key,
        url: blob.url,
        fallbackUrl: upstreamUrl,
        size: blob.size,
        sha256: blob.sha256,
      }
      nextManifest.addons.rime_ice = entry
      registerMirror(upstreamUrl, entry)
    })

    await runStep("addon:rime_frost", async () => {
      const rel = await fetchJsonWithTimeout(
        "https://api.github.com/repos/gaboolic/rime-frost/releases/latest",
        ghHeaders
      )
      const tag = String(rel.tag_name || "").trim()
      if (!tag) throw new Error("Missing tag_name for gaboolic/rime-frost")
      const upstreamUrl = `https://github.com/gaboolic/rime-frost/releases/download/${tag}/rime-frost-schemas.zip`
      const key = `schemes/packages/addons/rime_frost/${sanitizeSegment(tag)}/rime-frost-schemas.zip`
      const blob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key,
        upstreamUrl,
        previousEntry: prevAddons.rime_frost,
        tempDir,
        downloadImpl,
      })
      const entry = {
        version: tag,
        assetName: "rime-frost-schemas.zip",
        source: `https://github.com/gaboolic/rime-frost/releases/tag/${tag}`,
        key: blob.key,
        url: blob.url,
        fallbackUrl: upstreamUrl,
        size: blob.size,
        sha256: blob.sha256,
      }
      nextManifest.addons.rime_frost = entry
      registerMirror(upstreamUrl, entry)
    })

    // Mint Pinyin: preserve untouched codeload main zip so ZIP comment === 40-char commit SHA!
    await runStep("addon:rime_mint", async () => {
      const commitInfo = await fetchJsonWithTimeout(
        "https://api.github.com/repos/Mintimate/oh-my-rime/commits/main",
        ghHeaders
      )
      let sha = String(commitInfo.sha || "").trim().toLowerCase()
      let date = String(
        commitInfo.commit?.committer?.date || commitInfo.commit?.author?.date || ""
      ).slice(0, 10)
      if (!/^[0-9a-f]{40}$/.test(sha) || !/^\d{4}-\d{2}-\d{2}$/.test(date)) {
        throw new Error("Invalid commit metadata for Mintimate/oh-my-rime")
      }
      const upstreamUrl = "https://codeload.github.com/Mintimate/oh-my-rime/zip/refs/heads/main"
      const key = `schemes/packages/addons/rime_mint/${sha.slice(0, 12)}/oh-my-rime-main.zip`
      const blob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key,
        upstreamUrl,
        previousEntry:
          prevAddons.rime_mint?.commit === sha ? prevAddons.rime_mint : null,
        tempDir,
        downloadImpl,
        verifyBuffer: async buf => {
          const comment = readZipComment(buf)
          if (!comment || !/^[0-9a-f]{40}$/.test(comment)) {
            throw new Error(
              `Mintimate/oh-my-rime archive missing 40-hex commit ZIP comment (got ${JSON.stringify(comment)})`
            )
          }
          if (comment !== sha) {
            // Upstream main moved during download; adopt the archive's exact embedded commit SHA
            const exactCommit = await fetchJsonWithTimeout(
              `https://api.github.com/repos/Mintimate/oh-my-rime/commits/${comment}`,
              ghHeaders
            )
            sha = comment
            date =
              String(
                exactCommit.commit?.committer?.date ||
                  exactCommit.commit?.author?.date ||
                  date
              ).slice(0, 10) || date
            return {
              overrideKey: `schemes/packages/addons/rime_mint/${sha.slice(0, 12)}/oh-my-rime-main.zip`,
            }
          }
          return {}
        },
      })
      const entry = {
        version: `${sha.slice(0, 12)} (${date})`,
        commit: sha,
        source: `https://github.com/Mintimate/oh-my-rime/commit/${sha}`,
        key: blob.key,
        url: blob.url,
        fallbackUrl: upstreamUrl,
        size: blob.size,
        sha256: blob.sha256,
      }
      nextManifest.addons.rime_mint = entry
      registerMirror(upstreamUrl, entry)
    })

    // LSSP Triple Pinyin: must download refs/heads/main so root prefix is rime-triple-pinyin-lssp-main/
    await runStep("addon:triple_pinyin_lssp", async () => {
      const commitInfo = await fetchJsonWithTimeout(
        "https://api.github.com/repos/arsenali/rime-triple-pinyin-lssp/commits/main",
        ghHeaders
      )
      const sha = String(commitInfo.sha || "").trim().toLowerCase()
      const date = String(
        commitInfo.commit?.committer?.date || commitInfo.commit?.author?.date || ""
      ).slice(0, 10)
      if (!/^[0-9a-f]{40}$/.test(sha) || !/^\d{4}-\d{2}-\d{2}$/.test(date)) {
        throw new Error("Invalid commit metadata for arsenali/rime-triple-pinyin-lssp")
      }
      const upstreamUrl =
        "https://codeload.github.com/arsenali/rime-triple-pinyin-lssp/zip/refs/heads/main"
      const key = `schemes/packages/addons/triple_pinyin_lssp/${sha.slice(0, 12)}/rime-triple-pinyin-lssp-main.zip`
      const blob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key,
        upstreamUrl,
        previousEntry:
          prevAddons.triple_pinyin_lssp?.commit === sha
            ? prevAddons.triple_pinyin_lssp
            : null,
        tempDir,
        downloadImpl,
      })
      const entry = {
        version: `${sha.slice(0, 12)} (${date})`,
        commit: sha,
        source: `https://github.com/arsenali/rime-triple-pinyin-lssp/commit/${sha}`,
        key: blob.key,
        url: blob.url,
        fallbackUrl: upstreamUrl,
        size: blob.size,
        sha256: blob.sha256,
      }
      nextManifest.addons.triple_pinyin_lssp = entry
      registerMirror(upstreamUrl, entry)
    })

    // LSSP extra archives: pinned Wanxiang v17.0.0 base + rime-stroke master
    await runStep("dep:wanxiang-v17.0.0-base", async () => {
      const upstreamUrl =
        "https://github.com/amzxyz/rime-wanxiang/releases/download/v17.0.0/rime-wanxiang-base.zip"
      const key = "schemes/packages/deps/wanxiang-v17.0.0/v17.0.0/rime-wanxiang-base.zip"
      const blob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key,
        upstreamUrl,
        previousEntry: prevMirrors[upstreamUrl],
        tempDir,
        downloadImpl,
      })
      registerMirror(upstreamUrl, { ...blob, version: "v17.0.0" })
    })

    await runStep("dep:rime-stroke", async () => {
      const commitInfo = await fetchJsonWithTimeout(
        "https://api.github.com/repos/rime/rime-stroke/commits/master",
        ghHeaders
      )
      const sha = String(commitInfo.sha || "").trim().toLowerCase()
      if (!/^[0-9a-f]{40}$/.test(sha)) throw new Error("Invalid commit SHA for rime-stroke")
      const upstreamUrl = "https://codeload.github.com/rime/rime-stroke/zip/refs/heads/master"
      const key = `schemes/packages/deps/rime-stroke/${sha.slice(0, 12)}/rime-stroke-master.zip`
      const blob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key,
        upstreamUrl,
        previousEntry: prevMirrors[upstreamUrl],
        tempDir,
        downloadImpl,
      })
      registerMirror(upstreamUrl, { ...blob, version: sha.slice(0, 12) })
    })

    // Easy English addon (BlindingDark/rime-easy-en)
    await runStep("addon:easy_en", async () => {
      const commitInfo = await fetchJsonWithTimeout(
        "https://api.github.com/repos/BlindingDark/rime-easy-en/commits/master",
        ghHeaders
      )
      const sha = String(commitInfo.sha || "").trim().toLowerCase()
      if (!/^[0-9a-f]{40}$/.test(sha)) {
        throw new Error("Invalid commit SHA for BlindingDark/rime-easy-en")
      }
      const upstreamUrl =
        "https://codeload.github.com/BlindingDark/rime-easy-en/zip/refs/heads/master"
      const commitZipUrl = `https://codeload.github.com/BlindingDark/rime-easy-en/zip/${sha}`
      const key = `schemes/packages/addons/easy_en/${sha.slice(0, 12)}/rime-easy-en-master.zip`
      const blob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key,
        upstreamUrl,
        previousEntry: prevAddons.easy_en?.commit === sha ? prevAddons.easy_en : null,
        tempDir,
        downloadImpl,
      })
      const entry = {
        version: sha.slice(0, 12),
        commit: sha,
        source: `https://github.com/BlindingDark/rime-easy-en/commit/${sha}`,
        key: blob.key,
        url: blob.url,
        fallbackUrl: upstreamUrl,
        size: blob.size,
        sha256: blob.sha256,
      }
      nextManifest.addons.easy_en = entry
      registerMirror(upstreamUrl, entry)
      registerMirror(commitZipUrl, entry)
    })

    const uploadImmutableIfAbsent = async (key, localPath) => {
      const { sha256, size } = await hashFileSha256(localPath)
      if (size <= 0) {
        throw new Error(`Built empty file for ${key}`)
      }
      const existing = await storage.headObject(key)
      if (existing) {
        if (existing.size === size && existing.sha256 === sha256) {
          return { key, url: `${cdnBaseUrl}/${key}`, size, sha256 }
        }
        throw new Error(`Refusing to overwrite existing immutable object: ${key}`)
      }
      await storage.putFile(key, localPath, {
        contentType: inferContentType(key),
        cacheControl: IMMUTABLE_CACHE_CONTROL,
        sha256,
      })
      return { key, url: `${cdnBaseUrl}/${key}`, size, sha256 }
    }

    // =========================================================================
    // 2b. Pinned Japanese (kagiroi, jaroomaji) & Bopomofo packages
    // =========================================================================
    if (prebuiltSchemes) {
      const resolveReusableBlob = async (key, prevBlob) => {
        const head = await storage.headObject(key)
        if (!head) return null
        if (prevBlob?.key === key && prevBlob.sha256 && prevBlob.size > 0 && head.size === prevBlob.size) {
          return {
            key,
            url: `${cdnBaseUrl}/${key}`,
            size: prevBlob.size,
            sha256: prevBlob.sha256,
          }
        }
        if (head.size > 0 && head.sha256) {
          return {
            key,
            url: `${cdnBaseUrl}/${key}`,
            size: head.size,
            sha256: head.sha256,
          }
        }
        throw new Error(
          `Refusing to overwrite existing immutable object without matching metadata: ${key}`
        )
      }

      const syncPinnedRepackedAddon = async (spec, buildFn) => {
        const entryId = spec.manifestId || spec.id
        await runStep(`addon:${entryId}`, async () => {
          const prevEntry = prevAddons[entryId]
          let blob = await resolveReusableBlob(spec.key, prevEntry)
          let sourceBlob = spec.sourceKey
            ? await resolveReusableBlob(spec.sourceKey, prevEntry?.correspondingSource)
            : null

          if (!blob || (spec.sourceKey && !sourceBlob)) {
            const stamp = `${Date.now()}-${Math.random().toString(36).slice(2)}`
            const localZip = path.join(tempDir, `${stamp}-${spec.assetName}`)
            const localSourceZip = spec.sourceKey
              ? path.join(tempDir, `${stamp}-${spec.sourceAssetName || `${spec.id}-source.zip`}`)
              : null
            try {
              await buildFn(localZip, localSourceZip)
              if (!blob) {
                blob = await uploadImmutableIfAbsent(spec.key, localZip)
              }
              if (spec.sourceKey && !sourceBlob && localSourceZip) {
                sourceBlob = await uploadImmutableIfAbsent(spec.sourceKey, localSourceZip)
              }
            } finally {
              fs.rmSync(localZip, { force: true })
              if (localSourceZip) fs.rmSync(localSourceZip, { force: true })
            }
          }

          const commits =
            spec.id === "kagiroi"
              ? { main: spec.commit, flick: spec.flickCommit }
              : spec.id === "bopomofo"
                ? { bopomofo: spec.commit, terraPinyin: spec.terraCommit }
                : { master: spec.commit }

          const entry = {
            version: spec.version,
            commit: spec.commit,
            commits,
            ...(spec.packagingHash ? { packagingHash: spec.packagingHash } : {}),
            ...(spec.librimeVersion ? { librimeVersion: spec.librimeVersion } : {}),
            assetName: spec.assetName,
            source: spec.source,
            ...(spec.flickSource ? { flickSource: spec.flickSource } : {}),
            ...(spec.terraSource ? { terraSource: spec.terraSource } : {}),
            license: spec.license,
            licenseNote: spec.licenseNote,
            key: blob.key,
            url: blob.url,
            fallbackUrl: spec.upstreamUrl,
            size: blob.size,
            sha256: blob.sha256,
            ...(sourceBlob ? { correspondingSource: sourceBlob } : {}),
          }
          nextManifest.addons[entryId] = entry
          registerMirror(spec.upstreamUrl, entry)
        })
      }

      if (prebuiltSchemes.kagiroi) {
        await syncPinnedRepackedAddon(prebuiltSchemes.kagiroi, (localZip, localSourceZip) =>
          buildKagiroiPackage({
            spec: prebuiltSchemes.kagiroi,
            outputZipPath: localZip,
            outputSourceZipPath: localSourceZip,
            cdnBaseUrl,
            downloadImpl,
            deployImpl: deployRimeImpl,
          })
        )
      }
      if (prebuiltSchemes.jaroomaji) {
        await syncPinnedRepackedAddon(prebuiltSchemes.jaroomaji, (localZip, localSourceZip) =>
          buildJaroomajiPackage({
            spec: prebuiltSchemes.jaroomaji,
            outputZipPath: localZip,
            outputSourceZipPath: localSourceZip,
            cdnBaseUrl,
            downloadImpl,
            deployImpl: deployRimeImpl,
          })
        )
      }
      if (prebuiltSchemes.bopomofo) {
        await syncPinnedRepackedAddon(prebuiltSchemes.bopomofo, (localZip, localSourceZip) =>
          buildBopomofoPackage({
            spec: prebuiltSchemes.bopomofo,
            outputZipPath: localZip,
            outputSourceZipPath: localSourceZip,
            cdnBaseUrl,
            downloadImpl,
          })
        )
      }
    }

    // =========================================================================
    // 3. Grammar (.gram) & Metasequoia Neural Reranker (.safetensors) Models
    // =========================================================================
    if (includeModels) {
      await runStep("models:wanxiang-lts", async () => {
        const rel = await fetchJsonWithTimeout(
          "https://api.github.com/repos/amzxyz/rime-wanxiang-data/releases/tags/LTS",
          ghHeaders
        )
        for (const spec of [
          { id: "wanxiang-lts-zh-hans", fileName: "wanxiang-lts-zh-hans.gram" },
          { id: "wanxiang-lts-zh-hant", fileName: "wanxiang-lts-zh-hant.gram" },
        ]) {
          await runStep(`model:${spec.id}`, async () => {
            const asset = (rel.assets || []).find(a => a.name === spec.fileName)
            if (!asset) throw new Error(`Missing ${spec.fileName} in rime-wanxiang-data LTS`)
            const updatedAt = String(asset.updated_at || "unknown")
            const version = `LTS@${updatedAt}`
            const upstreamUrl = `https://github.com/amzxyz/rime-wanxiang-data/releases/download/LTS/${spec.fileName}`
            const key = `schemes/packages/models/${spec.id}/${sanitizeSegment(version)}/${spec.fileName}`
            const blob = await ensureMirroredBlob({
              storage,
              cdnBaseUrl,
              key,
              upstreamUrl,
              previousEntry: prevModels[spec.id],
              tempDir,
              downloadImpl,
              expectedSize: Number(asset.size) || null,
            })
            const entry = {
              version,
              fileName: spec.fileName,
              source: "https://api.github.com/repos/amzxyz/rime-wanxiang-data/releases/tags/LTS",
              key: blob.key,
              url: blob.url,
              fallbackUrl: upstreamUrl,
              size: blob.size,
              sha256: blob.sha256,
            }
            nextManifest.models[spec.id] = entry
            registerMirror(upstreamUrl, entry)
          })
        }
      })

      for (const spec of [
        {
          id: "zh-hans-t-essay-bgw",
          branch: "hans",
          fileName: "zh-hans-t-essay-bgw.gram",
        },
        {
          id: "zh-hant-t-essay-bgw",
          branch: "hant",
          fileName: "zh-hant-t-essay-bgw.gram",
        },
      ]) {
        await runStep(`model:${spec.id}`, async () => {
          const commitInfo = await fetchJsonWithTimeout(
            `https://api.github.com/repos/lotem/rime-octagram-data/commits/${spec.branch}`,
            ghHeaders
          )
          const sha = String(commitInfo.sha || "").trim().toLowerCase()
          if (!/^[0-9a-f]{40}$/.test(sha)) {
            throw new Error(`Invalid commit SHA for rime-octagram-data/${spec.branch}`)
          }
          const upstreamUrl = `https://raw.githubusercontent.com/lotem/rime-octagram-data/${spec.branch}/${spec.fileName}`
          const key = `schemes/packages/models/${spec.id}/${spec.branch}-${sha.slice(0, 12)}/${spec.fileName}`
          const blob = await ensureMirroredBlob({
            storage,
            cdnBaseUrl,
            key,
            upstreamUrl,
            previousEntry: prevModels[spec.id],
            tempDir,
            downloadImpl,
          })
          const entry = {
            version: spec.branch,
            commit: sha,
            fileName: spec.fileName,
            source: upstreamUrl,
            key: blob.key,
            url: blob.url,
            fallbackUrl: upstreamUrl,
            size: blob.size,
            sha256: blob.sha256,
          }
          nextManifest.models[spec.id] = entry
          registerMirror(upstreamUrl, entry)
        })
      }

      for (const [id, pin] of Object.entries(RERANKER_PINS)) {
        await runStep(`model:${id}`, async () => {
          const key = `schemes/packages/models/${id}/${sanitizeSegment(pin.version)}/${pin.fileName}`
          const blob = await ensureMirroredBlob({
            storage,
            cdnBaseUrl,
            key,
            upstreamUrl: pin.downloadUrl,
            previousEntry: prevModels[id],
            tempDir,
            downloadImpl,
            expectedSize: pin.expectedSize,
            expectedSha256: pin.expectedSha256,
          })
          const entry = {
            version: pin.version,
            fileName: pin.fileName,
            source: pin.source,
            key: blob.key,
            url: blob.url,
            fallbackUrl: pin.downloadUrl,
            size: blob.size,
            sha256: blob.sha256,
          }
          nextManifest.models[id] = entry
          registerMirror(pin.downloadUrl, entry)
        })
      }

      try {
        for (const message of await findNewRerankers(fetchImpl, ghHeaders)) {
          logger.warn?.(
            `[sync-schemes-cdn] ${message}; review the engine before changing RERANKER_PINS`
          )
        }
      } catch {
        // Discovery failure alone changes nothing.
      }
    }

    // =========================================================================
    // 3b. Speech Recognition Model (SenseVoiceSmall GGUF, checked on every run)
    // =========================================================================
    const hfHeaders = {
      Accept: "application/json",
      "User-Agent": "KeyTao-CDN-Sync/1.0",
    }
    await runStep(`model:${SENSEVOICE_MODEL_ID}`, async () => {
      const ggufTree = await fetchJsonWithTimeout(
        `https://huggingface.co/api/models/${SENSEVOICE_GGUF_REPO}/tree/main?expand=true`,
        hfHeaders
      )
      const modelFile = findHuggingFaceTreeFile(ggufTree, SENSEVOICE_FILE_NAME)
      if (!modelFile) {
        throw new Error(`Missing ${SENSEVOICE_FILE_NAME} in ${SENSEVOICE_GGUF_REPO}`)
      }
      const sha256 = String(modelFile.lfs?.oid || "").trim().toLowerCase()
      const size = Number(modelFile.lfs?.size ?? modelFile.size)
      const commit = String(modelFile.lastCommit?.id || "").trim().toLowerCase()
      const date = String(modelFile.lastCommit?.date || "").slice(0, 10)
      if (!/^[0-9a-f]{64}$/.test(sha256)) {
        throw new Error(`Invalid LFS SHA-256 for ${SENSEVOICE_GGUF_REPO}/${SENSEVOICE_FILE_NAME}`)
      }
      if (!Number.isSafeInteger(size) || size <= 0) {
        throw new Error(`Invalid file size for ${SENSEVOICE_GGUF_REPO}/${SENSEVOICE_FILE_NAME}`)
      }
      if (!/^[0-9a-f]{40}$/.test(commit) || !/^\d{4}-\d{2}-\d{2}$/.test(date)) {
        throw new Error(
          `Invalid commit metadata for ${SENSEVOICE_GGUF_REPO}/${SENSEVOICE_FILE_NAME}`
        )
      }

      let licenseRepo = SENSEVOICE_GGUF_REPO
      let licenseFile = findHuggingFaceTreeFile(ggufTree, SENSEVOICE_LICENSE_FILE_NAME)
      if (!licenseFile) {
        licenseRepo = SENSEVOICE_LICENSE_REPO
        const licenseTree = await fetchJsonWithTimeout(
          `https://huggingface.co/api/models/${SENSEVOICE_LICENSE_REPO}/tree/main?expand=true`,
          hfHeaders
        )
        licenseFile = findHuggingFaceTreeFile(licenseTree, SENSEVOICE_LICENSE_FILE_NAME)
      }
      if (!licenseFile) {
        throw new Error(`Missing ${SENSEVOICE_LICENSE_FILE_NAME} in ${licenseRepo}`)
      }
      const licenseLfsSha256 = String(licenseFile.lfs?.oid || "").trim().toLowerCase()
      const licenseContentId =
        licenseLfsSha256 || String(licenseFile.oid || "").trim().toLowerCase()
      const licenseSize = Number(licenseFile.lfs?.size ?? licenseFile.size)
      const licenseCommit = String(licenseFile.lastCommit?.id || "").trim().toLowerCase()
      if (!/^[0-9a-f]{40,64}$/.test(licenseContentId)) {
        throw new Error(`Invalid object ID for ${licenseRepo}/${SENSEVOICE_LICENSE_FILE_NAME}`)
      }
      if (!Number.isSafeInteger(licenseSize) || licenseSize <= 0) {
        throw new Error(`Invalid file size for ${licenseRepo}/${SENSEVOICE_LICENSE_FILE_NAME}`)
      }
      if (!/^[0-9a-f]{40}$/.test(licenseCommit)) {
        throw new Error(
          `Invalid commit metadata for ${licenseRepo}/${SENSEVOICE_LICENSE_FILE_NAME}`
        )
      }

      const hashPrefix12 = sha256.slice(0, 12)
      const upstreamUrl = `https://huggingface.co/${SENSEVOICE_GGUF_REPO}/resolve/${commit}/${SENSEVOICE_FILE_NAME}`
      const key = `schemes/packages/models/${SENSEVOICE_MODEL_ID}/${hashPrefix12}/${SENSEVOICE_FILE_NAME}`
      const prevEntry = prevModels[SENSEVOICE_MODEL_ID]
      const blob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key,
        upstreamUrl,
        previousEntry: prevEntry,
        tempDir,
        downloadImpl,
        expectedSize: size,
        expectedSha256: sha256,
        canReusePrevious: entry =>
          entry?.key === key &&
          entry.sha256 === sha256 &&
          entry.format === SENSEVOICE_SMALL_FORMAT
            ? key
            : null,
        verifyFile: async localFile => {
          const check = verifySenseVoiceGgufFile(localFile)
          if (!check.ok) {
            throw new Error(
              `GGUF format gate rejected ${SENSEVOICE_FILE_NAME}: ${check.diffs.join("; ")}`
            )
          }
          return { format: check.format }
        },
      })

      const licenseUpstreamUrl = `https://huggingface.co/${licenseRepo}/resolve/${licenseCommit}/${SENSEVOICE_LICENSE_FILE_NAME}`
      const licenseKey = `schemes/packages/models/${SENSEVOICE_MODEL_ID}/${hashPrefix12}/${licenseContentId.slice(0, 12)}/${SENSEVOICE_LICENSE_FILE_NAME}`
      const licenseBlob = await ensureMirroredBlob({
        storage,
        cdnBaseUrl,
        key: licenseKey,
        upstreamUrl: licenseUpstreamUrl,
        previousEntry: prevEntry?.licenseFile,
        tempDir,
        downloadImpl,
        expectedSize: licenseSize,
        expectedSha256: /^[0-9a-f]{64}$/.test(licenseLfsSha256) ? licenseLfsSha256 : null,
      })

      const entry = {
        version: `${date}-${sha256.slice(0, 8)}`,
        fileName: SENSEVOICE_FILE_NAME,
        source: upstreamUrl,
        key: blob.key,
        url: blob.url,
        fallbackUrl: upstreamUrl,
        size: blob.size,
        sha256: blob.sha256,
        format: blob.reused ? prevEntry.format : blob.format,
        licenseFile: {
          key: licenseBlob.key,
          url: licenseBlob.url,
          size: licenseBlob.size,
          sha256: licenseBlob.sha256,
          source: licenseUpstreamUrl,
        },
        credit: SENSEVOICE_CREDIT,
      }
      nextManifest.models[SENSEVOICE_MODEL_ID] = entry
      registerMirror(upstreamUrl, entry)
    })

    // Warn if FunAudioLLM publishes another SenseVoice repository; failure changes nothing.
    try {
      const repos = await fetchJsonWithTimeout(
        "https://huggingface.co/api/models?author=FunAudioLLM&search=SenseVoice",
        hfHeaders
      )
      const known = new Set(KNOWN_SENSEVOICE_REPOS)
      for (const item of Array.isArray(repos) ? repos : []) {
        const rawId = String(item?.id || item?.modelId || "").trim()
        if (!rawId) continue
        const repoName = rawId.includes("/") ? rawId.slice(rawId.indexOf("/") + 1) : rawId
        if (!known.has(repoName)) {
          logger.warn?.(
            `[sync-schemes-cdn] new FunAudioLLM SenseVoice repository on Hugging Face: ${rawId}`
          )
        }
      }
    } catch {
      // Discovery failure alone changes nothing.
    }

    // =========================================================================
    // 3c. Speech Recognition Models (TinyASR pinned packs, lid & vad, every run)
    // =========================================================================
    if (tinyAsr && Array.isArray(tinyAsr.packs) && tinyAsr.packs.length > 0) {
      let tinyAsrLicense = null
      let tinyAsrLicenseException = null
      const prevTinyAsrEntry = tinyAsr.packs
        .map(pack => prevModels[pack.id])
        .find(entry => entry?.licenseFile?.key && entry?.licenseException?.key)

      await runStep("model:tinyasr:licenses", async () => {
        const mirrorLicense = async (spec, previousLicense) => {
          const upstreamUrl = `https://huggingface.co/${tinyAsr.repo}/resolve/${tinyAsr.commit}/${spec.fileName}`
          const key = `schemes/packages/models/tinyasr/licenses/${spec.sha256.slice(0, 12)}/${spec.fileName}`
          const blob = await ensureMirroredBlob({
            storage,
            cdnBaseUrl,
            key,
            upstreamUrl,
            previousEntry: previousLicense,
            tempDir,
            downloadImpl,
            expectedSize: spec.size,
            expectedSha256: spec.sha256,
          })
          return {
            key: blob.key,
            url: blob.url,
            size: blob.size,
            sha256: blob.sha256,
            source: upstreamUrl,
          }
        }
        tinyAsrLicense = await mirrorLicense(
          tinyAsr.licenses.license,
          prevTinyAsrEntry?.licenseFile
        )
        tinyAsrLicenseException = await mirrorLicense(
          tinyAsr.licenses.licenseException,
          prevTinyAsrEntry?.licenseException
        )
      })

      if (tinyAsrLicense && tinyAsrLicenseException) {
        const credit = tinyAsr.credit || TINYASR_CREDIT
        for (const pack of tinyAsr.packs) {
          await runStep(`model:${pack.id}`, async () => {
            const hashPrefix12 = pack.packedSha256.slice(0, 12)
            const upstreamUrl = `https://huggingface.co/${tinyAsr.repo}/resolve/${tinyAsr.commit}/${pack.remotePath}`
            const key = `schemes/packages/models/${pack.id}/${hashPrefix12}/${pack.fileName}`
            const prevEntry = prevModels[pack.id]
            const blob = await ensureMirroredBlob({
              storage,
              cdnBaseUrl,
              key,
              upstreamUrl,
              previousEntry: prevEntry,
              tempDir,
              downloadImpl,
              expectedSize: pack.packedSize,
              expectedSha256: pack.packedSha256,
              allowHeadReuse: true,
              canReusePrevious: entry =>
                entry?.key === key &&
                entry.size === pack.packedSize &&
                entry.sha256 === pack.packedSha256 &&
                entry.format === pack.format &&
                entry.unpackedSize === pack.unpackedSize &&
                entry.unpackedSha256 === pack.unpackedSha256
                  ? key
                  : null,
              verifyFile: async localFile => {
                const check = await verifyTinyAsrGzipFile(localFile, pack)
                if (!check.ok) {
                  throw new Error(
                    `TinyASR check rejected ${pack.fileName}: ${check.diffs.join("; ")}`
                  )
                }
                return {}
              },
            })

            const entry = {
              version: `${tinyAsr.modelsDate}-${pack.packedSha256.slice(0, 8)}`,
              fileName: pack.fileName,
              source: upstreamUrl,
              key: blob.key,
              url: blob.url,
              fallbackUrl: upstreamUrl,
              size: blob.size,
              sha256: blob.sha256,
              format: pack.format,
              unpackedSize: pack.unpackedSize,
              unpackedSha256: pack.unpackedSha256,
              licenseFile: { ...tinyAsrLicense },
              licenseException: { ...tinyAsrLicenseException },
              credit,
            }
            nextManifest.models[pack.id] = entry
            registerMirror(upstreamUrl, entry)
          })
        }
      }

      // Warn if upstream models/ has a newer commit than the pinned one; never auto-update.
      try {
        const tinyAsrRoot = await fetchJsonWithTimeout(
          `https://huggingface.co/api/models/${tinyAsr.repo}/tree/main?expand=true`,
          hfHeaders
        )
        const modelsDir = Array.isArray(tinyAsrRoot)
          ? tinyAsrRoot.find(
              item => item && item.type === "directory" && item.path === "models"
            )
          : null
        const latestModelsCommit = String(modelsDir?.lastCommit?.id || "")
          .trim()
          .toLowerCase()
        if (
          /^[0-9a-f]{40}$/.test(latestModelsCommit) &&
          latestModelsCommit !== tinyAsr.modelsCommit &&
          latestModelsCommit !== tinyAsr.commit
        ) {
          const latestModelsDate = String(modelsDir?.lastCommit?.date || "").slice(0, 10)
          logger.warn?.(
            `[sync-schemes-cdn] ${tinyAsr.repo} models/ has a newer commit ${latestModelsCommit.slice(0, 12)}${latestModelsDate ? ` (${latestModelsDate})` : ""} than pinned ${tinyAsr.modelsCommit.slice(0, 12)}; review engine compatibility before updating scripts/lib/tinyasr-packs.mjs`
          )
        }
      } catch {
        // Discovery failure alone changes nothing.
      }
    }

    // =========================================================================
    // 3b. Handwriting Models (committed in repo, uploaded immutable, NEVER in manifest.json)
    // =========================================================================
    if (includeModels && handwritingModelsDir && Array.isArray(handwritingModels)) {
      const licenseLocalPath = path.join(handwritingModelsDir, HANDWRITING_LICENSE_FILE)
      if (!fs.existsSync(licenseLocalPath)) {
        throw new Error(`Missing handwriting model license: ${licenseLocalPath}`)
      }
      for (const spec of handwritingModels) {
        await runStep(`model:${spec.id}`, async () => {
          const modelLocalPath = path.join(handwritingModelsDir, spec.fileName)
          if (!fs.existsSync(modelLocalPath)) {
            throw new Error(`Missing committed handwriting model: ${modelLocalPath}`)
          }
          const { sha256 } = await hashFileSha256(modelLocalPath)
          const hashPrefix12 = sha256.slice(0, 12)
          const modelKey = `schemes/packages/models/${spec.id}/${hashPrefix12}/${spec.fileName}`
          await uploadImmutableIfAbsent(modelKey, modelLocalPath)
          const licKey = `schemes/packages/models/${spec.id}/${hashPrefix12}/${HANDWRITING_LICENSE_FILE}`
          await uploadImmutableIfAbsent(licKey, licenseLocalPath)
        })
      }
    }

    // =========================================================================
    // 4. Recommended Git-Import Templates + Lookup Dependency
    // =========================================================================
    for (const item of RECOMMENDED_GIT_REPOS) {
      await runStep(`git:${item.owner}/${item.repo}`, async () => {
        const commitInfo = await fetchJsonWithTimeout(
          `https://api.github.com/repos/${item.owner}/${item.repo}/commits/${item.branch}`,
          ghHeaders
        )
        const sha = String(commitInfo.sha || "").trim().toLowerCase()
        if (!/^[0-9a-f]{40}$/.test(sha)) {
          throw new Error(`Invalid commit SHA for ${item.owner}/${item.repo}`)
        }
        const upstreamUrl = `https://codeload.github.com/${item.owner}/${item.repo}/zip/refs/heads/${item.branch}`
        const slug = `${sanitizeSegment(item.owner)}__${sanitizeSegment(item.repo)}`
        const key = `schemes/packages/git/${slug}/${sha.slice(0, 12)}/${item.repo}-${item.branch}.zip`
        const blob = await ensureMirroredBlob({
          storage,
          cdnBaseUrl,
          key,
          upstreamUrl,
          previousEntry: prevGit[item.repoUrl],
          tempDir,
          downloadImpl,
        })
        const entry = {
          repoUrl: item.repoUrl,
          branch: item.branch,
          commit: sha,
          version: sha.slice(0, 12),
          key: blob.key,
          url: blob.url,
          fallbackUrl: upstreamUrl,
          size: blob.size,
          sha256: blob.sha256,
        }
        nextManifest.git[item.repoUrl] = entry
        registerMirror(upstreamUrl, entry)
      })
    }
  } finally {
    fs.rmSync(tempDir, { recursive: true, force: true })
  }

  // Rebuild canonical mirrors index from all active entries (including any preserved fallback entries)
  for (const entry of Object.values(nextManifest.schemes)) {
    if (entry?.fallbackUrl) registerMirror(entry.fallbackUrl, entry)
    if (entry?.giteeFallbackUrl) registerMirror(entry.giteeFallbackUrl, entry)
  }
  for (const [addonId, entry] of Object.entries(nextManifest.addons)) {
    if (addonId === "wanxiang") {
      for (const variant of Object.values(entry?.variants || {})) {
        if (variant?.fallbackUrl) {
          registerMirror(variant.fallbackUrl, { ...variant, version: entry.version })
        }
      }
    } else if (entry?.fallbackUrl) {
      registerMirror(entry.fallbackUrl, entry)
      if (addonId === "easy_en" && entry.commit) {
        registerMirror(
          `https://codeload.github.com/BlindingDark/rime-easy-en/zip/${entry.commit}`,
          entry
        )
      }
    }
  }
  for (const entry of Object.values(nextManifest.models)) {
    if (entry?.fallbackUrl) registerMirror(entry.fallbackUrl, entry)
  }
  for (const entry of Object.values(nextManifest.git)) {
    if (entry?.fallbackUrl) registerMirror(entry.fallbackUrl, entry)
  }

  assertAppCanReadManifest(nextManifest)

  // Write updated manifest.json FIRST so clients switch to new immutable keys before old blobs are deleted
  await storage.putJson(SCHEMES_MANIFEST_KEY, nextManifest, {
    cacheControl: MANIFEST_CACHE_CONTROL,
  })

  if (pruneOldBlobs && typeof storage.deleteObject === "function") {
    // Clients and edges cache the previous manifest for some minutes, and there is no other
    // source, so its files stay until the next run.
    const activeKeys = new Set([
      ...collectManifestKeys(nextManifest),
      ...collectManifestKeys(previous),
    ])
    for (const key of await storage.listKeys("schemes/packages/")) {
      // Handwriting models are addressed directly by pinned sha256 in the App (not listed
      // in manifest.json), and older versions must stay available for older Apps.
      if (key.startsWith(HANDWRITING_KEY_PREFIX)) continue
      if (!activeKeys.has(key)) await storage.deleteObject(key)
    }
  }

  return nextManifest
}

function parseCliArgs(argv) {
  const options = { includeModels: true, checkPrebuiltNeeded: false }
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (arg === "--skip-models") options.includeModels = false
    else if (arg === "--check-prebuilt-needed") options.checkPrebuiltNeeded = true
    else throw new Error(`Unknown argument: ${arg}`)
  }
  return options
}

async function main() {
  const args = parseCliArgs(process.argv.slice(2))
  const config = resolveR2Config(process.env)
  if (!config.configured) {
    throw new Error(
      "R2 credentials are not configured (set R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY)"
    )
  }

  const storage = createAwsCliStorage(config)
  if (args.checkPrebuiltNeeded) {
    const previous = (await storage.getJson(SCHEMES_MANIFEST_KEY)) || {}
    const missing = await prebuiltPackagesNeedingLibrime({
      storage,
      previousManifest: previous,
    })
    console.log(`needed=${missing.length > 0 ? "true" : "false"}`)
    if (missing.length > 0) {
      console.error(`Prebuilt schemes needing librime compilation: ${missing.join(", ")}`)
    }
    return
  }

  const manifest = await syncSchemesCdn({
    storage,
    includeModels: args.includeModels,
    logger: { warn: message => console.log(`::warning::${message}`) },
  })
  console.log(
    `Synced ${Object.keys(manifest.schemes).length} schemes, ${Object.keys(manifest.addons).length} addons, ${Object.keys(manifest.models).length} models, ${Object.keys(manifest.git).length} git repos to ${config.cdnBaseUrl}/${SCHEMES_MANIFEST_KEY}`
  )
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(error => {
    console.error(error.message || error)
    process.exitCode = 1
  })
}
