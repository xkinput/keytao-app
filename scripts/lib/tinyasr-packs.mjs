// Pinned TelegramMessenger/TinyASR commit and file hashes for sync-schemes-cdn.mjs.
//
// To refresh this table after updating the TinyASR engine:
//   node scripts/lib/tinyasr-packs.mjs --write [--commit <40-hex>] [--languages <path>]
//
// Streams each file once from huggingface.co through gunzip + SHA-256 (max 4 concurrent,
// nothing large written to disk), checks the packed LFS SHA-256 and the "TZF" header on
// language packs, and rewrites the pinned block below.

import crypto from "node:crypto"
import fs from "node:fs"
import { Readable, Transform, Writable } from "node:stream"
import { pipeline } from "node:stream/promises"
import { fileURLToPath, pathToFileURL } from "node:url"
import zlib from "node:zlib"

export const TINYASR_REPO = "TelegramMessenger/TinyASR"
export const TINYASR_PACK_FORMAT = "tinyasr-pack-1"
export const TINYASR_LID_FORMAT = "tinyasr-lid-1"
export const TINYASR_VAD_FORMAT = "tinyasr-vad-1"
export const TINYASR_CREDIT = "TinyASR by Telegram Messenger"
export const TINYASR_LICENSE_FILE_NAME = "LICENSE"
export const TINYASR_LICENSE_EXCEPTION_FILE_NAME = "LICENSE-EXCEPTION.md"

const PACK_MAGIC = "TZF"
const MAX_CONCURRENCY = 4
const HF_HEADERS = {
  Accept: "application/json",
  "User-Agent": "KeyTao-CDN-Sync/1.0",
}

// BEGIN PINNED TINYASR TABLE
export const TINYASR_COMMIT = "fd84d0d9d53869464859e521b7e783ddae89f056"
export const TINYASR_MODELS_COMMIT = "444b8ff30da9237f4b0e9532bf483d158dde40cb"
export const TINYASR_MODELS_DATE = "2026-12-17"

export const TINYASR_LICENSES = {
  license: {
    fileName: "LICENSE",
    size: 35149,
    sha256: "3972dc9744f6499f0f9b2dbf76696f2ae7ad8af9b23dde66d6af86c9dfb36986",
  },
  licenseException: {
    fileName: "LICENSE-EXCEPTION.md",
    size: 564,
    sha256: "3018cba111b1bd70c66dfa469e304a77dc62b56abc81ec27ad9ef0f64eeb4d19",
  },
}

export const TINYASR_PACKS = [
  {
    id: "tinyasr-en-es-it-pt",
    fileName: "en-es-it-pt.tzf.gz",
    remotePath: "models/en-es-it-pt.tzf.gz",
    format: "tinyasr-pack-1",
    packedSize: 32201841,
    packedSha256: "7f2dcfcf16abd076769291aff538afa48ae08697c1ec69b90c7b9896f28b2e20",
    unpackedSize: 36923569,
    unpackedSha256: "93d31b5893148bc52012611ad0075fd84d1b51eee5b32bac8fca39fa1c8afdf3",
  },
  {
    id: "tinyasr-ja",
    fileName: "ja.tzf.gz",
    remotePath: "models/ja.tzf.gz",
    format: "tinyasr-pack-1",
    packedSize: 38764152,
    packedSha256: "a45ae9ceefd835f445129186d305162ee40a2c7603b2c8bd762e4a51cbb303d7",
    unpackedSize: 43302166,
    unpackedSha256: "a26b9d0a81371d26fd8bb53feff6488051496d9843da86a74f5838dc560b6da8",
  },
  {
    id: "tinyasr-ko",
    fileName: "ko.tzf.gz",
    remotePath: "models/ko.tzf.gz",
    format: "tinyasr-pack-1",
    packedSize: 37771646,
    packedSha256: "90628502ceb88b0d06f7d47a0d01f2a2c5be7ff5df940050c8a58837396a24f0",
    unpackedSize: 42241406,
    unpackedSha256: "e35c44fd5da9f41daed7a7a2f18ef5cf3c00946a828de698258a28dce367dc4b",
  },
  {
    id: "tinyasr-yue",
    fileName: "yue.tzf.gz",
    remotePath: "models/yue.tzf.gz",
    format: "tinyasr-pack-1",
    packedSize: 39728127,
    packedSha256: "8e7cce5aed5c546930259bb7f0eb5073b72194c2a403775b5b30e00c32fec29e",
    unpackedSize: 44359429,
    unpackedSha256: "a1976fee77ded43003a17bfd6c77645b264c79b3d09543e2bb07d26fa648132c",
  },
  {
    id: "tinyasr-zh",
    fileName: "zh.tzf.gz",
    remotePath: "models/zh.tzf.gz",
    format: "tinyasr-pack-1",
    packedSize: 37248428,
    packedSha256: "533cd1ccf30fc6f4e0308dfa81f80f0323bacc51a927c1850a24e7a8e176bb59",
    unpackedSize: 49852403,
    unpackedSha256: "77e634e6b16298862169df056b9f279dc9d4fd13f982eccc4f690c86a35e1bdd",
  },
  {
    id: "tinyasr-lid",
    fileName: "tinylid.bin.gz",
    remotePath: "models/tinylid.bin.gz",
    format: "tinyasr-lid-1",
    packedSize: 3877996,
    packedSha256: "40237963d6012b31ac8a62a3efe887f0a1a1a07ed6dd99bf0b3e48b739029876",
    unpackedSize: 4443098,
    unpackedSha256: "fd4535843d26625a3267b5ca269e145007c62188da718672930bb409653e64bc",
  },
  {
    id: "tinyasr-vad",
    fileName: "silero_vad.onnx.gz",
    remotePath: "models/silero_vad.onnx.gz",
    format: "tinyasr-vad-1",
    packedSize: 1936861,
    packedSha256: "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13",
    unpackedSize: 2204103,
    unpackedSha256: "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31",
  },
]
// END PINNED TINYASR TABLE

export async function inspectTinyAsrGzipStream(readable) {
  const packedHash = crypto.createHash("sha256")
  const unpackedHash = crypto.createHash("sha256")
  let packedSize = 0
  let unpackedSize = 0
  const magicChunks = []
  let magicLen = 0

  const countPacked = new Transform({
    transform(chunk, _encoding, callback) {
      packedSize += chunk.length
      packedHash.update(chunk)
      callback(null, chunk)
    },
  })

  const countUnpacked = new Writable({
    write(chunk, _encoding, callback) {
      if (magicLen < 4) {
        const need = Math.min(chunk.length, 4 - magicLen)
        magicChunks.push(chunk.subarray(0, need))
        magicLen += need
      }
      unpackedSize += chunk.length
      unpackedHash.update(chunk)
      callback()
    },
  })

  await pipeline(readable, countPacked, zlib.createGunzip(), countUnpacked)

  return {
    packedSize,
    packedSha256: packedHash.digest("hex"),
    unpackedSize,
    unpackedSha256: unpackedHash.digest("hex"),
    magic: Buffer.concat(magicChunks).toString("latin1"),
  }
}

export function checkTinyAsrInspection(result, expected) {
  const diffs = []
  if (result.packedSize <= 0) diffs.push("packed stream is empty")
  if (result.unpackedSize <= 0) diffs.push("unpacked stream is empty")
  if (expected.packedSize != null && result.packedSize !== expected.packedSize) {
    diffs.push(`packed size: expected ${expected.packedSize}, got ${result.packedSize}`)
  }
  if (expected.packedSha256 != null && result.packedSha256 !== expected.packedSha256) {
    diffs.push(`packed sha256: expected ${expected.packedSha256}, got ${result.packedSha256}`)
  }
  if (expected.unpackedSize != null && result.unpackedSize !== expected.unpackedSize) {
    diffs.push(`unpacked size: expected ${expected.unpackedSize}, got ${result.unpackedSize}`)
  }
  if (expected.unpackedSha256 != null && result.unpackedSha256 !== expected.unpackedSha256) {
    diffs.push(`unpacked sha256: expected ${expected.unpackedSha256}, got ${result.unpackedSha256}`)
  }
  if (expected.format === TINYASR_PACK_FORMAT && !result.magic.startsWith(PACK_MAGIC)) {
    diffs.push(
      `pack magic: expected ${JSON.stringify(PACK_MAGIC)}, got ${JSON.stringify(result.magic.slice(0, 3))}`
    )
  }
  return { ok: diffs.length === 0, diffs }
}

export async function verifyTinyAsrGzipFile(filePath, expected) {
  try {
    const result = await inspectTinyAsrGzipStream(fs.createReadStream(filePath))
    const check = checkTinyAsrInspection(result, expected)
    return { ...check, ...result }
  } catch (error) {
    return {
      ok: false,
      diffs: [error?.message || String(error)],
    }
  }
}

async function fetchJson(url) {
  const res = await fetch(url, { headers: HF_HEADERS })
  if (!res.ok) throw new Error(`HTTP ${res.status} fetching ${url}`)
  return res.json()
}

async function fetchBytesWithHash(url, expectedSize) {
  const res = await fetch(url, { headers: { "User-Agent": "KeyTao-CDN-Sync/1.0" }, redirect: "follow" })
  if (!res.ok) throw new Error(`HTTP ${res.status} fetching ${url}`)
  const buf = Buffer.from(await res.arrayBuffer())
  if (expectedSize != null && buf.length !== expectedSize) {
    throw new Error(`Size mismatch for ${url}: expected ${expectedSize}, got ${buf.length}`)
  }
  return {
    size: buf.length,
    sha256: crypto.createHash("sha256").update(buf).digest("hex"),
  }
}

async function streamInspectUrl(url, expected) {
  let lastError = null
  for (let attempt = 1; attempt <= 3; attempt++) {
    try {
      const res = await fetch(url, {
        headers: { "User-Agent": "KeyTao-CDN-Sync/1.0" },
        redirect: "follow",
      })
      if (!res.ok || !res.body) {
        await res.body?.cancel?.().catch(() => {})
        throw new Error(`HTTP ${res.status} fetching ${url}`)
      }
      const result = await inspectTinyAsrGzipStream(Readable.fromWeb(res.body))
      const check = checkTinyAsrInspection(result, expected)
      if (!check.ok) {
        throw new Error(`Verification failed for ${url}: ${check.diffs.join("; ")}`)
      }
      return result
    } catch (error) {
      lastError = error
      if (attempt < 3) {
        console.warn(`Retry ${attempt}/2 for ${expected.id}: ${error.message || error}`)
      }
    }
  }
  throw lastError
}

async function mapWithConcurrency(items, limit, fn) {
  const results = new Array(items.length)
  let next = 0
  const workers = Array.from({ length: Math.min(limit, items.length) }, async () => {
    while (true) {
      const idx = next++
      if (idx >= items.length) break
      results[idx] = await fn(items[idx], idx)
    }
  })
  await Promise.all(workers)
  return results
}

function buildEntrySpecs(languagesPath) {
  let packNames
  if (languagesPath) {
    const langs = JSON.parse(fs.readFileSync(languagesPath, "utf8"))
    packNames = [...new Set(langs.map(row => row.pack))].sort()
  } else {
    packNames = TINYASR_PACKS
      .filter(entry => entry.format === TINYASR_PACK_FORMAT)
      .map(entry => entry.id.replace(/^tinyasr-/, ""))
      .sort()
  }
  return [
    ...packNames.map(pack => ({
      id: `tinyasr-${pack}`,
      fileName: `${pack}.tzf.gz`,
      remotePath: `models/${pack}.tzf.gz`,
      format: TINYASR_PACK_FORMAT,
    })),
    {
      id: "tinyasr-lid",
      fileName: "tinylid.bin.gz",
      remotePath: "models/tinylid.bin.gz",
      format: TINYASR_LID_FORMAT,
    },
    {
      id: "tinyasr-vad",
      fileName: "silero_vad.onnx.gz",
      remotePath: "models/silero_vad.onnx.gz",
      format: TINYASR_VAD_FORMAT,
    },
  ]
}

function formatPinnedBlock({ commit, modelsCommit, modelsDate, licenses, entries }) {
  const lines = [
    `export const TINYASR_COMMIT = ${JSON.stringify(commit)}`,
    `export const TINYASR_MODELS_COMMIT = ${JSON.stringify(modelsCommit)}`,
    `export const TINYASR_MODELS_DATE = ${JSON.stringify(modelsDate)}`,
    "",
    "export const TINYASR_LICENSES = {",
    "  license: {",
    `    fileName: ${JSON.stringify(licenses.license.fileName)},`,
    `    size: ${licenses.license.size},`,
    `    sha256: ${JSON.stringify(licenses.license.sha256)},`,
    "  },",
    "  licenseException: {",
    `    fileName: ${JSON.stringify(licenses.licenseException.fileName)},`,
    `    size: ${licenses.licenseException.size},`,
    `    sha256: ${JSON.stringify(licenses.licenseException.sha256)},`,
    "  },",
    "}",
    "",
    "export const TINYASR_PACKS = [",
  ]
  for (const e of entries) {
    lines.push("  {")
    lines.push(`    id: ${JSON.stringify(e.id)},`)
    lines.push(`    fileName: ${JSON.stringify(e.fileName)},`)
    lines.push(`    remotePath: ${JSON.stringify(e.remotePath)},`)
    lines.push(`    format: ${JSON.stringify(e.format)},`)
    lines.push(`    packedSize: ${e.packedSize},`)
    lines.push(`    packedSha256: ${JSON.stringify(e.packedSha256)},`)
    lines.push(`    unpackedSize: ${e.unpackedSize},`)
    lines.push(`    unpackedSha256: ${JSON.stringify(e.unpackedSha256)},`)
    lines.push("  },")
  }
  lines.push("]")
  return lines.join("\n")
}

async function generateAndWrite(argv) {
  let write = false
  let commit = null
  let languagesPath = null
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (arg === "--write") write = true
    else if (arg === "--commit" && argv[i + 1]) commit = argv[++i].trim().toLowerCase()
    else if (arg === "--languages" && argv[i + 1]) languagesPath = argv[++i]
    else throw new Error(`Unknown argument: ${arg}`)
  }
  if (!write) {
    throw new Error("Usage: node scripts/lib/tinyasr-packs.mjs --write [--commit <40-hex>] [--languages <path>]")
  }

  const startedAt = Date.now()
  if (!commit) {
    const commits = await fetchJson(
      `https://huggingface.co/api/models/${TINYASR_REPO}/commits/main?limit=1`
    )
    commit = String(commits?.[0]?.id || "").trim().toLowerCase()
  }
  if (!/^[0-9a-f]{40}$/.test(commit)) {
    throw new Error(`Invalid TinyASR commit: ${JSON.stringify(commit)}`)
  }

  const rootTree = await fetchJson(
    `https://huggingface.co/api/models/${TINYASR_REPO}/tree/${commit}?expand=true`
  )
  const modelsDir = rootTree.find(item => item?.type === "directory" && item.path === "models")
  const modelsCommit = String(modelsDir?.lastCommit?.id || "").trim().toLowerCase()
  const modelsDate = String(modelsDir?.lastCommit?.date || "").slice(0, 10)
  if (!/^[0-9a-f]{40}$/.test(modelsCommit) || !/^\d{4}-\d{2}-\d{2}$/.test(modelsDate)) {
    throw new Error(`Invalid models/ lastCommit metadata at ${commit}`)
  }

  const licenseEntry = rootTree.find(item => item?.type === "file" && item.path === TINYASR_LICENSE_FILE_NAME)
  const exceptionEntry = rootTree.find(
    item => item?.type === "file" && item.path === TINYASR_LICENSE_EXCEPTION_FILE_NAME
  )
  if (!licenseEntry || !exceptionEntry) {
    throw new Error(`Missing LICENSE or LICENSE-EXCEPTION.md at ${commit}`)
  }

  const [licenseInfo, exceptionInfo] = await Promise.all([
    fetchBytesWithHash(
      `https://huggingface.co/${TINYASR_REPO}/resolve/${commit}/${TINYASR_LICENSE_FILE_NAME}`,
      Number(licenseEntry.size)
    ),
    fetchBytesWithHash(
      `https://huggingface.co/${TINYASR_REPO}/resolve/${commit}/${TINYASR_LICENSE_EXCEPTION_FILE_NAME}`,
      Number(exceptionEntry.size)
    ),
  ])

  const modelsTree = await fetchJson(
    `https://huggingface.co/api/models/${TINYASR_REPO}/tree/${commit}/models?expand=true`
  )
  const byPath = new Map(modelsTree.filter(item => item?.type === "file").map(item => [item.path, item]))

  const specs = buildEntrySpecs(languagesPath)
  let done = 0
  const entries = await mapWithConcurrency(specs, MAX_CONCURRENCY, async spec => {
    const file = byPath.get(spec.remotePath)
    if (!file) throw new Error(`Missing ${spec.remotePath} in ${TINYASR_REPO}@${commit}`)
    const packedSize = Number(file.lfs?.size ?? file.size)
    const packedSha256 = String(file.lfs?.oid || "").trim().toLowerCase()
    if (!Number.isSafeInteger(packedSize) || packedSize <= 0 || !/^[0-9a-f]{64}$/.test(packedSha256)) {
      throw new Error(`Invalid LFS metadata for ${spec.remotePath}`)
    }
    const url = `https://huggingface.co/${TINYASR_REPO}/resolve/${commit}/${spec.remotePath}`
    const inspected = await streamInspectUrl(url, {
      id: spec.id,
      format: spec.format,
      packedSize,
      packedSha256,
    })
    done += 1
    console.log(
      `[${done}/${specs.length}] ${spec.id} packed=${inspected.packedSize} unpacked=${inspected.unpackedSize}`
    )
    return {
      ...spec,
      packedSize: inspected.packedSize,
      packedSha256: inspected.packedSha256,
      unpackedSize: inspected.unpackedSize,
      unpackedSha256: inspected.unpackedSha256,
    }
  })

  const selfPath = fileURLToPath(import.meta.url)
  const source = fs.readFileSync(selfPath, "utf8")
  const startMarker = "// BEGIN PINNED TINYASR TABLE\n"
  const endMarker = "\n// END PINNED TINYASR TABLE"
  const startIdx = source.indexOf(startMarker)
  const endIdx = source.indexOf(endMarker, startIdx + startMarker.length)
  if (startIdx < 0 || endIdx < 0) {
    throw new Error("Could not find pinned table markers in tinyasr-packs.mjs")
  }
  const block = formatPinnedBlock({
    commit,
    modelsCommit,
    modelsDate,
    licenses: {
      license: { fileName: TINYASR_LICENSE_FILE_NAME, ...licenseInfo },
      licenseException: { fileName: TINYASR_LICENSE_EXCEPTION_FILE_NAME, ...exceptionInfo },
    },
    entries,
  })
  const updated = `${source.slice(0, startIdx + startMarker.length)}${block}${source.slice(endIdx)}`
  fs.writeFileSync(selfPath, updated, "utf8")
  const elapsedSec = ((Date.now() - startedAt) / 1000).toFixed(1)
  console.log(`Wrote ${entries.length} TinyASR entries for ${commit} in ${elapsedSec}s`)
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  generateAndWrite(process.argv.slice(2)).catch(error => {
    console.error(error?.message || error)
    process.exitCode = 1
  })
}
