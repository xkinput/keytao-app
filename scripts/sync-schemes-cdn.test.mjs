import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import crypto from "node:crypto"
import fs from "node:fs"
import http from "node:http"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import zlib from "node:zlib"
import {
  DEFAULT_DOWNLOAD_IDLE_TIMEOUT_MS,
  DEFAULT_DOWNLOAD_TOTAL_TIMEOUT_MS,
  buildPutFileArgs,
  downloadUrlToFile,
  hashFileSha256,
  inferContentType,
  readZipComment,
} from "./lib/r2-storage.mjs"
import {
  GGUF_VALUE_TYPES,
  SENSEVOICE_SMALL_1_METADATA,
  SENSEVOICE_SMALL_FORMAT,
  buildExpectedSenseVoiceSmallTensors,
  parseGgufHeader,
  verifySenseVoiceGgufFile,
  verifySenseVoiceGgufHeader,
} from "./lib/sensevoice-gguf.mjs"
import {
  TINYASR_COMMIT,
  TINYASR_CREDIT,
  TINYASR_LICENSES,
  TINYASR_LID_FORMAT,
  TINYASR_MODELS_COMMIT,
  TINYASR_MODELS_DATE,
  TINYASR_PACKS,
  TINYASR_PACK_FORMAT,
  TINYASR_REPO,
  TINYASR_VAD_FORMAT,
  verifyTinyAsrGzipFile,
} from "./lib/tinyasr-packs.mjs"
import {
  BUILD_SCRIPT_FILES,
  FIXED_KAGIROI_FLICK_DICT,
  KAGIROI_PATCH_PATH,
  FORBIDDEN_SHARED_FILES,
  KEYTAO_MODIFICATION_DATE,
  PINNED_SCHEME_SOURCES,
  buildBopomofoPackage,
  buildJaroomajiPackage,
  buildKagiroiPackage,
  buildPrebuiltSchemeSpecs,
  computePackagingHash,
  createZipFromDir,
  extractGitHubZipSafely,
  librimeMajorMinor,
  prebuiltPackagesNeedingLibrime,
  readPinnedLibrimeVersion,
} from "./lib/prebuilt-schemes.mjs"
import {
  DEFAULT_FETCH_TIMEOUT_MS,
  DEFAULT_TINYASR_CONFIG,
  RERANKER_PINS,
  RERANKER_REVIEWED_RELEASE,
  findNewRerankers,
  SCHEMES_MANIFEST_KEY,
  SENSEVOICE_CREDIT,
  SENSEVOICE_FILE_NAME,
  SENSEVOICE_GGUF_REPO,
  SENSEVOICE_LICENSE_FILE_NAME,
  SENSEVOICE_LICENSE_REPO,
  SENSEVOICE_MODEL_ID,
  WANXIANG_VARIANTS,
  assertAppCanReadManifest,
  collectManifestKeys,
  fetchJson,
  isValidRimeIceVersion,
  syncSchemesCdn,
  wanxiangAssetName,
} from "./sync-schemes-cdn.mjs"

function ggufString(text) {
  const bytes = Buffer.from(text, "utf8")
  const len = Buffer.alloc(8)
  len.writeBigUInt64LE(BigInt(bytes.length), 0)
  return Buffer.concat([len, bytes])
}

function ggufU32(value) {
  const b = Buffer.alloc(4)
  b.writeUInt32LE(value, 0)
  return b
}

function ggufI32(value) {
  const b = Buffer.alloc(4)
  b.writeInt32LE(value, 0)
  return b
}

function ggufU64(value) {
  const b = Buffer.alloc(8)
  b.writeBigUInt64LE(BigInt(value), 0)
  return b
}

const ZERO_CHUNK_1MB = Buffer.alloc(1024 * 1024)

function testGgmlPad(value, alignment) {
  const a = BigInt(alignment)
  const rem = value % a
  return rem === 0n ? value : value + (a - rem)
}

function testTensorByteSize(dims, type) {
  const traits = {
    0: { blockSize: 1n, typeSize: 4n },
    1: { blockSize: 1n, typeSize: 2n },
    2: { blockSize: 32n, typeSize: 18n },
    8: { blockSize: 32n, typeSize: 34n },
  }[type]
  if (!traits) throw new Error(`Unsupported test ggml type ${type}`)
  const ne0 = BigInt(dims[0])
  let rows = 1n
  for (let i = 1; i < dims.length; i++) rows *= BigInt(dims[i])
  return (ne0 / traits.blockSize) * traits.typeSize * rows
}

function hashSparseLayout(headerBuf, totalSize, marker = null, markerOffset = 0) {
  const hash = crypto.createHash("sha256")
  const writeZeros = count => {
    let left = count
    while (left > 0) {
      const n = Math.min(left, ZERO_CHUNK_1MB.length)
      hash.update(n === ZERO_CHUNK_1MB.length ? ZERO_CHUNK_1MB : ZERO_CHUNK_1MB.subarray(0, n))
      left -= n
    }
  }
  hash.update(headerBuf)
  let pos = headerBuf.length
  if (marker && marker.length > 0) {
    if (markerOffset < pos || markerOffset + marker.length > totalSize) {
      throw new Error("Invalid marker placement in sparse fixture")
    }
    writeZeros(markerOffset - pos)
    hash.update(marker)
    pos = markerOffset + marker.length
  }
  if (totalSize > pos) {
    writeZeros(totalSize - pos)
  }
  return hash.digest("hex")
}

function buildSenseVoiceGgufFixture({
  magic = "GGUF",
  version = 3,
  alignment = 32,
  includeAlignmentMeta = false,
  alignmentMetaType = GGUF_VALUE_TYPES.UINT32,
  metadataOverrides = {},
  extraMetadataEntries = [],
  tensorMutator = null,
  offsetMutator = null,
  marker = null,
  sizeOverride = null,
  usePaddedEnd = false,
} = {}) {
  const metaEntries = [
    [
      "general.architecture",
      { type: GGUF_VALUE_TYPES.STRING, value: SENSEVOICE_SMALL_1_METADATA.architecture },
    ],
    ["sv.input_size", { type: GGUF_VALUE_TYPES.UINT32, value: SENSEVOICE_SMALL_1_METADATA.inputSize }],
    ["sv.output_size", { type: GGUF_VALUE_TYPES.UINT32, value: SENSEVOICE_SMALL_1_METADATA.outputSize }],
    [
      "sv.attention_heads",
      { type: GGUF_VALUE_TYPES.UINT32, value: SENSEVOICE_SMALL_1_METADATA.attentionHeads },
    ],
    ["sv.num_blocks", { type: GGUF_VALUE_TYPES.UINT32, value: SENSEVOICE_SMALL_1_METADATA.numBlocks }],
    ["sv.tp_blocks", { type: GGUF_VALUE_TYPES.UINT32, value: SENSEVOICE_SMALL_1_METADATA.tpBlocks }],
    ["sv.kernel_size", { type: GGUF_VALUE_TYPES.UINT32, value: SENSEVOICE_SMALL_1_METADATA.kernelSize }],
    ["sv.vocab_size", { type: GGUF_VALUE_TYPES.UINT32, value: SENSEVOICE_SMALL_1_METADATA.vocabSize }],
    ["sv.blank_id", { type: GGUF_VALUE_TYPES.UINT32, value: SENSEVOICE_SMALL_1_METADATA.blankId }],
    [
      "sv.query_tokens",
      { type: GGUF_VALUE_TYPES.ARRAY, elementType: GGUF_VALUE_TYPES.INT32, values: [0, 1, 2, 14] },
    ],
    [
      "sv.vocab",
      {
        type: GGUF_VALUE_TYPES.ARRAY,
        elementType: GGUF_VALUE_TYPES.STRING,
        emptyStringCount: SENSEVOICE_SMALL_1_METADATA.vocabSize,
      },
    ],
  ]
  if (includeAlignmentMeta) {
    metaEntries.push(["general.alignment", { type: alignmentMetaType, value: alignment }])
  }

  const metaMap = new Map(metaEntries)
  for (const [key, spec] of Object.entries(metadataOverrides)) {
    if (spec === null) metaMap.delete(key)
    else metaMap.set(key, spec)
  }
  const allMeta = [...metaMap.entries(), ...extraMetadataEntries]

  const tensors = [...buildExpectedSenseVoiceSmallTensors().entries()].map(([name, info]) => ({
    name,
    dims: [...info.dims],
    type: info.type,
  }))
  if (tensorMutator) tensorMutator(tensors)

  const layoutAlign =
    Number.isInteger(alignment) && alignment > 0 && (alignment & (alignment - 1)) === 0
      ? alignment
      : 32
  let cursorOffset = 0n
  let unpaddedDataBytes = 0n
  for (const tensor of tensors) {
    tensor.offset = cursorOffset
    const nbytes = testTensorByteSize(tensor.dims, tensor.type)
    unpaddedDataBytes = cursorOffset + nbytes
    cursorOffset = testGgmlPad(unpaddedDataBytes, layoutAlign)
  }
  const paddedDataBytes = cursorOffset
  if (offsetMutator) offsetMutator(tensors)

  const parts = [
    Buffer.from(magic, "latin1").subarray(0, 4),
    ggufU32(version),
    ggufU64(tensors.length),
    ggufU64(allMeta.length),
  ]

  for (const [key, spec] of allMeta) {
    parts.push(ggufString(key), ggufU32(spec.type))
    if (spec.type === GGUF_VALUE_TYPES.STRING) {
      parts.push(ggufString(spec.value))
    } else if (spec.type === GGUF_VALUE_TYPES.UINT32) {
      parts.push(ggufU32(spec.value))
    } else if (spec.type === GGUF_VALUE_TYPES.INT32) {
      parts.push(ggufI32(spec.value))
    } else if (spec.type === GGUF_VALUE_TYPES.UINT8) {
      parts.push(Buffer.from([spec.value & 0xff]))
    } else if (spec.type === GGUF_VALUE_TYPES.ARRAY) {
      if (spec.rawBody) {
        parts.push(spec.rawBody)
      } else if (spec.emptyStringCount !== undefined) {
        parts.push(ggufU32(spec.elementType), ggufU64(spec.emptyStringCount))
        parts.push(Buffer.alloc(spec.emptyStringCount * 8))
      } else {
        parts.push(ggufU32(spec.elementType), ggufU64(spec.values.length))
        for (const v of spec.values) {
          if (spec.elementType === GGUF_VALUE_TYPES.INT32) parts.push(ggufI32(v))
          else if (spec.elementType === GGUF_VALUE_TYPES.UINT32) parts.push(ggufU32(v))
          else if (spec.elementType === GGUF_VALUE_TYPES.STRING) parts.push(ggufString(v))
        }
      }
    }
  }

  for (const tensor of tensors) {
    parts.push(ggufString(tensor.name), ggufU32(tensor.dims.length))
    for (const dim of tensor.dims) parts.push(ggufU64(dim))
    parts.push(ggufU32(tensor.type), ggufU64(tensor.offset))
  }

  const headerBuf = Buffer.concat(parts)
  const dataOffset = Number(testGgmlPad(BigInt(headerBuf.length), layoutAlign))
  const minFileSize = dataOffset + Number(unpaddedDataBytes)
  const paddedFileSize = dataOffset + Number(paddedDataBytes)
  const totalSize = sizeOverride ?? (usePaddedEnd ? paddedFileSize : minFileSize)
  const markerBuf = marker ? (Buffer.isBuffer(marker) ? marker : Buffer.from(marker)) : null
  let cachedSha256 = null

  return {
    headerBuf,
    headerBytes: headerBuf.length,
    dataOffset,
    minFileSize,
    paddedFileSize,
    totalSize,
    get sha256() {
      if (!cachedSha256) {
        cachedSha256 =
          totalSize >= headerBuf.length
            ? hashSparseLayout(headerBuf, totalSize, markerBuf, dataOffset)
            : crypto.createHash("sha256").update(headerBuf.subarray(0, totalSize)).digest("hex")
      }
      return cachedSha256
    },
    writeToFile(filePath) {
      const fd = fs.openSync(filePath, "w")
      try {
        if (totalSize < headerBuf.length) {
          fs.writeSync(fd, headerBuf.subarray(0, totalSize), 0, totalSize, 0)
        } else {
          fs.writeSync(fd, headerBuf, 0, headerBuf.length, 0)
          if (markerBuf && markerBuf.length > 0) {
            fs.writeSync(fd, markerBuf, 0, markerBuf.length, dataOffset)
          }
          fs.ftruncateSync(fd, totalSize)
        }
      } finally {
        fs.closeSync(fd)
      }
    },
  }
}

function makeEmptyZipWithComment(comment) {
  const commentBuf = Buffer.from(comment, "utf8")
  const eocd = Buffer.alloc(22)
  eocd.writeUInt32LE(0x06054b50, 0)
  eocd.writeUInt16LE(commentBuf.length, 20)
  return Buffer.concat([eocd, commentBuf])
}

function makeZipBuffer(entries) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-test-zip-"))
  try {
    const src = path.join(dir, "src")
    fs.mkdirSync(src, { recursive: true })
    for (const [relPath, content] of Object.entries(entries)) {
      const fullPath = path.join(src, relPath)
      fs.mkdirSync(path.dirname(fullPath), { recursive: true })
      fs.writeFileSync(fullPath, content)
    }
    const zipPath = path.join(dir, "out.zip")
    execFileSync("zip", ["-rq", zipPath, "."], { cwd: src })
    return fs.readFileSync(zipPath)
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}

function listZipEntriesWithUnzip(buffer) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-test-unzip-"))
  try {
    const zipPath = path.join(dir, "check.zip")
    fs.writeFileSync(zipPath, buffer)
    execFileSync("unzip", ["-tq", zipPath])
    return execFileSync("unzip", ["-Z1", zipPath], { encoding: "utf8" })
      .split(/\r?\n/)
      .filter(Boolean)
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}

function createMemoryStorage(cdnBaseUrl = "https://dl.keytao.rea.ink") {
  const objects = new Map()
  let putFileCalls = 0
  let headObjectCalls = 0
  return {
    cdnBaseUrl,
    objects,
    get putFileCalls() {
      return putFileCalls
    },
    get headObjectCalls() {
      return headObjectCalls
    },
    async headObject(key) {
      headObjectCalls += 1
      const obj = objects.get(key)
      if (!obj) return null
      return { size: obj.size ?? obj.buffer.length, sha256: obj.sha256 }
    },
    async getJson(key) {
      const obj = objects.get(key)
      if (!obj) return null
      return JSON.parse(obj.buffer.toString("utf8"))
    },
    async putFile(key, localPath, options = {}) {
      putFileCalls += 1
      const stat = fs.statSync(localPath)
      if (stat.size <= 2 * 1024 * 1024) {
        const buffer = fs.readFileSync(localPath)
        objects.set(key, {
          buffer,
          size: buffer.length,
          contentType: options.contentType || null,
          contentEncoding: options.contentEncoding,
          sha256: options.sha256 || crypto.createHash("sha256").update(buffer).digest("hex"),
        })
      } else {
        const sha256 = options.sha256 || (await hashFileSha256(localPath)).sha256
        objects.set(key, {
          size: stat.size,
          contentType: options.contentType || null,
          contentEncoding: options.contentEncoding,
          sha256,
        })
      }
    },
    async putJson(key, data) {
      const buffer = Buffer.from(`${JSON.stringify(data, null, 2)}\n`, "utf8")
      objects.set(key, {
        buffer,
        sha256: crypto.createHash("sha256").update(buffer).digest("hex"),
      })
    },
    async listKeys(prefix) {
      return [...objects.keys()].filter(key => key.startsWith(prefix))
    },
    async deleteObject(key) {
      objects.delete(key)
    },
  }
}

function sha256Buf(buf) {
  return crypto.createHash("sha256").update(buf).digest("hex")
}

function buildTinyAsrFixtureSet({
  commit = "1".repeat(40),
  modelsCommit = "2".repeat(40),
  modelsDate = "2026-12-17",
  tag = "v1",
  packsList = TINYASR_PACKS,
} = {}) {
  const filesByUrl = new Map()
  const licenseBuf = Buffer.from(`GNU GPL v3 (${tag})\n`, "utf8")
  const exceptionBuf = Buffer.from(`TinyASR License Exception (${tag})\n`, "utf8")
  const licenses = {
    license: {
      fileName: "LICENSE",
      size: licenseBuf.length,
      sha256: sha256Buf(licenseBuf),
    },
    licenseException: {
      fileName: "LICENSE-EXCEPTION.md",
      size: exceptionBuf.length,
      sha256: sha256Buf(exceptionBuf),
    },
  }
  filesByUrl.set(
    `https://huggingface.co/${TINYASR_REPO}/resolve/${commit}/LICENSE`,
    licenseBuf
  )
  filesByUrl.set(
    `https://huggingface.co/${TINYASR_REPO}/resolve/${commit}/LICENSE-EXCEPTION.md`,
    exceptionBuf
  )

  const packs = packsList.map(spec => {
    const prefix = spec.format === TINYASR_PACK_FORMAT ? "TZF\x01" : "BIN\x01"
    const unpacked = Buffer.from(`${prefix}${spec.id}:${tag}:payload`, "utf8")
    const packed = zlib.gzipSync(unpacked)
    const entry = {
      id: spec.id,
      fileName: spec.fileName,
      remotePath: spec.remotePath,
      format: spec.format,
      packedSize: packed.length,
      packedSha256: sha256Buf(packed),
      unpackedSize: unpacked.length,
      unpackedSha256: sha256Buf(unpacked),
    }
    filesByUrl.set(
      `https://huggingface.co/${TINYASR_REPO}/resolve/${commit}/${spec.remotePath}`,
      packed
    )
    return entry
  })

  return {
    config: {
      repo: TINYASR_REPO,
      commit,
      modelsCommit,
      modelsDate,
      licenses,
      packs,
      credit: TINYASR_CREDIT,
    },
    filesByUrl,
    licenseBuf,
    exceptionBuf,
  }
}

test("readZipComment extracts 40-char commit SHA from GitHub codeload EOCD record", () => {
  const sha = "a1b2c3d4e5f60718293a4b5c6d7e8f9012345678"
  const zip = makeEmptyZipWithComment(sha)
  assert.equal(readZipComment(zip), sha)
  assert.equal(readZipComment(Buffer.from("not-a-zip")), null)
})

test("wanxiangAssetName and isValidRimeIceVersion match Rust client invariants", () => {
  assert.equal(wanxiangAssetName("base"), "rime-wanxiang-base.zip")
  assert.equal(wanxiangAssetName("pure"), "rime-wanxiang-pure.zip")
  assert.equal(wanxiangAssetName("lite"), "rime-wanxiang-lite.zip")
  assert.equal(wanxiangAssetName("flypy"), "rime-wanxiang-flypy-fuzhu.zip")
  assert.equal(WANXIANG_VARIANTS.length, 12)

  assert.equal(isValidRimeIceVersion("2026.12.25"), true)
  assert.equal(isValidRimeIceVersion("2026.13.01"), false)
  assert.equal(isValidRimeIceVersion("v1.0.0"), false)
})

test("syncs schemes, addons (verifying Mint ZIP comment), git templates, and skips unchanged blobs on second run", async () => {
  const mintSha = "11223344556677889900aabbccddeeff00112233"
  const otherSha = "ffeeddccbbaa99887766554433221100ffeeddcc"
  const svGguf = buildSenseVoiceGgufFixture({ marker: "sv-test-1" })
  const svSha = svGguf.sha256
  const svLicense = Buffer.from("# SenseVoiceSmall model license\n", "utf8")
  const svLicenseOid = "d04eff8b8e47ce45412c72a6f8a1e34dd5be780d"
  const tinyAsrFixture = buildTinyAsrFixtureSet({
    commit: TINYASR_COMMIT,
    modelsCommit: TINYASR_MODELS_COMMIT,
    modelsDate: TINYASR_MODELS_DATE,
    tag: "test-run",
  })

  const apiResponses = {
    "https://api.github.com/repos/xkinput/KeyTao/releases/latest": {
      tag_name: "v1.4.2",
      name: "KeyTao v1.4.2",
      published_at: "2026-12-20T08:00:00Z",
      body: "Release notes",
      html_url: "https://github.com/xkinput/KeyTao/releases/tag/v1.4.2",
      assets: [
        {
          name: "keytao-v1.4.2.zip",
          browser_download_url:
            "https://github.com/xkinput/KeyTao/releases/download/v1.4.2/keytao-v1.4.2.zip",
        },
      ],
    },
    "https://api.github.com/repos/hugh7007/xmjd6-rere/releases/latest": {
      tag_name: "v6.1.0",
      assets: [],
    },
    "https://api.github.com/repos/wzxmer/rime-txjx/releases/latest": {
      tag_name: "v2.0.1",
      assets: [],
    },
    "https://api.github.com/repos/rimeinn/rime-snow-pinyin/releases/latest": {
      tag_name: "v0.9.3",
      assets: [],
    },
    "https://api.github.com/repos/pingshunhuangalex/rime-keydo/releases?per_page=10": [
      {
        tag_name: "v0.3.0-beta.1",
        prerelease: true,
        draft: false,
        assets: [
          {
            name: "keydo-v0.3.0-beta.1.zip",
            browser_download_url:
              "https://github.com/pingshunhuangalex/rime-keydo/releases/download/v0.3.0-beta.1/keydo-v0.3.0-beta.1.zip",
          },
        ],
      },
    ],
    "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/latest": {
      tag_name: "v18.1.0",
      assets: [],
    },
    "https://api.github.com/repos/iDvel/rime-ice/releases?per_page=20": [
      {
        tag_name: "2026.12.01",
        draft: false,
        prerelease: false,
        assets: [{ name: "full.zip" }],
      },
    ],
    "https://api.github.com/repos/gaboolic/rime-frost/releases/latest": {
      tag_name: "0.4.0",
      assets: [],
    },
    "https://api.github.com/repos/Mintimate/oh-my-rime/commits/main": {
      sha: mintSha,
      commit: { committer: { date: "2026-12-22T10:00:00Z" } },
    },
    "https://api.github.com/repos/arsenali/rime-triple-pinyin-lssp/commits/main": {
      sha: otherSha,
      commit: { committer: { date: "2026-12-19T10:00:00Z" } },
    },
    "https://api.github.com/repos/rime/rime-stroke/commits/master": { sha: otherSha },
    "https://api.github.com/repos/BlindingDark/rime-easy-en/commits/master": { sha: otherSha },
    "https://api.github.com/repos/rime/rime-wubi/commits/master": { sha: otherSha },
    "https://api.github.com/repos/lotem/rime-wubi98/commits/master": { sha: otherSha },
    "https://api.github.com/repos/CNMan/rime-data/commits/master": { sha: otherSha },
    "https://api.github.com/repos/rime/rime-double-pinyin/commits/master": { sha: otherSha },
    "https://api.github.com/repos/rime/rime-pinyin-simp/commits/master": { sha: otherSha },
    "https://api.github.com/repos/xkinput/KeyTao/contents/rime/logo.ico": { sha: otherSha },
    "https://api.github.com/repos/hugh7007/xmjd6-rere/contents/xmjd6.ico": { sha: otherSha },
    "https://api.github.com/repos/wzxmer/rime-txjx/contents/tian.ico": { sha: otherSha },
    "https://api.github.com/repos/pingshunhuangalex/rime-keydo/contents/rime/logo.ico": { sha: otherSha },
    [`https://huggingface.co/api/models/${SENSEVOICE_GGUF_REPO}/tree/main?expand=true`]: [
      {
        type: "file",
        path: SENSEVOICE_FILE_NAME,
        size: svGguf.totalSize,
        lfs: { oid: svSha, size: svGguf.totalSize },
        lastCommit: { id: otherSha, date: "2026-06-21T17:14:05.000Z" },
      },
    ],
    [`https://huggingface.co/api/models/${SENSEVOICE_LICENSE_REPO}/tree/main?expand=true`]: [
      {
        type: "file",
        path: SENSEVOICE_LICENSE_FILE_NAME,
        size: svLicense.length,
        oid: svLicenseOid,
        lastCommit: { id: mintSha, date: "2026-12-24T17:03:30.000Z" },
      },
    ],
    "https://huggingface.co/api/models?author=FunAudioLLM&search=SenseVoice": [
      { id: "FunAudioLLM/SenseVoiceSmall" },
      { id: "FunAudioLLM/SenseVoiceSmall-GGUF" },
      { id: "FunAudioLLM/SenseVoiceSmall-GGUF-audiocpp" },
    ],
    [`https://huggingface.co/api/models/${TINYASR_REPO}/tree/main?expand=true`]: [
      {
        type: "directory",
        path: "models",
        lastCommit: { id: TINYASR_MODELS_COMMIT, date: `${TINYASR_MODELS_DATE}T14:54:31.000Z` },
      },
    ],
  }

  const mockFetch = async url => {
    const payload = apiResponses[url]
    if (!payload) return new Response("not found", { status: 404 })
    return new Response(JSON.stringify(payload), { status: 200 })
  }

  const cleanWanxiangZip = makeZipBuffer({
    "wanxiang.schema.yaml": "schema:\n  schema_id: wanxiang\n",
  })

  let downloads = 0
  const mockDownload = async (url, dest) => {
    downloads += 1
    if (tinyAsrFixture.filesByUrl.has(url)) {
      fs.writeFileSync(dest, tinyAsrFixture.filesByUrl.get(url))
    } else if (url.includes("Mintimate/oh-my-rime")) {
      fs.writeFileSync(dest, makeEmptyZipWithComment(mintSha))
    } else if (url.includes("amzxyz/rime-wanxiang/releases/download/v18.1.0/")) {
      fs.writeFileSync(dest, cleanWanxiangZip)
    } else if (url.endsWith(`/${SENSEVOICE_FILE_NAME}`)) {
      svGguf.writeToFile(dest)
    } else if (url.endsWith(`/${SENSEVOICE_LICENSE_FILE_NAME}`)) {
      fs.writeFileSync(dest, svLicense)
    } else {
      fs.writeFileSync(dest, Buffer.from(`archive:${url}`))
    }
  }

  const storage = createMemoryStorage()
  const first = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: tinyAsrFixture.config,
    prebuiltSchemes: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    now: () => "2026-12-26T12:00:00Z",
  })

  assert.equal(first.schemes.keytao.version, "v1.4.2")
  assert.equal(
    first.schemes.keytao.url,
    "https://dl.keytao.rea.ink/schemes/packages/schemes/keytao/v1.4.2/keytao-v1.4.2.zip"
  )
  assert.equal(first.schemes.keydo.version, "v0.3.0-beta.1")
  assert.equal(first.addons.wanxiang.version, "v18.1.0")
  assert.equal(Object.keys(first.addons.wanxiang.variants).length, 12)
  assert.equal(first.addons.rime_ice.version, "2026.12.01")
  assert.equal(first.addons.rime_mint.version, `${mintSha.slice(0, 12)} (2026-12-22)`)
  assert.equal(
    first.addons.rime_mint.source,
    `https://github.com/Mintimate/oh-my-rime/commit/${mintSha}`
  )
  assert.ok(
    first.mirrors["https://codeload.github.com/rime/rime-pinyin-simp/zip/refs/heads/master"]
  )
  assert.ok(
    first.mirrors[
      "https://github.com/amzxyz/rime-wanxiang/releases/download/v17.0.0/rime-wanxiang-base.zip"
    ]
  )
  assert.ok(storage.objects.has(SCHEMES_MANIFEST_KEY))
  assert.equal(first.models[SENSEVOICE_MODEL_ID].format, SENSEVOICE_SMALL_FORMAT)
  assert.equal(first.models[SENSEVOICE_MODEL_ID].credit, SENSEVOICE_CREDIT)

  // The App has no other source, so the manifest must have every entry that it asks for.
  const rust = name =>
    fs.readFileSync(new URL(`../crates/keytao-app-core/src/${name}.rs`, import.meta.url), "utf8")
  const constant = (name, start) => {
    const source = rust(name)
    const from = source.indexOf(start)
    assert.ok(from >= 0, `${start} in ${name}.rs`)
    return source.slice(from, source.indexOf("];", from))
  }
  const strings = (text, pattern) => [...text.matchAll(pattern)].map(match => match[1])
  const logos = strings(constant("package_logos", "const BUILT_IN_LOGOS"), /"(https:[^"]+)"/g)
  const repos = strings(constant("git_import", "const RECOMMENDED_SCHEMES"), /repo: "([^"]+)"/g)
  const keys = strings(constant("scheme", "const BUILTIN_SCHEMES"), /"([^"]+)"/g)
  assert.deepEqual([logos.length, repos.length, keys.length], [5, 4, 6])
  for (const url of logos) assert.ok(first.mirrors[url]?.sha256, url)
  for (const repo of repos) assert.ok(first.git[repo]?.sha256, repo)
  for (const key of keys) assert.ok(first.schemes[key]?.sha256, key)

  const firstDownloads = downloads
  const firstPuts = storage.putFileCalls
  assert.ok(firstDownloads > 20)

  // Second run with identical upstream commits/tags must perform ZERO binary downloads or uploads
  await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: tinyAsrFixture.config,
    prebuiltSchemes: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    now: () => "2026-12-26T18:00:00Z",
  })
  assert.equal(downloads, firstDownloads)
  assert.equal(storage.putFileCalls, firstPuts)
  assert.ok(RERANKER_PINS["metasequoia-25m"].expectedSize === 25_480_184)

  // Third run when xkinput/KeyTao advances to v1.4.3 while another upstream fails
  apiResponses["https://api.github.com/repos/xkinput/KeyTao/releases/latest"] = {
    tag_name: "v1.4.3",
    name: "KeyTao v1.4.3",
    published_at: "2026-12-27T08:00:00Z",
    body: "Updated notes",
    html_url: "https://github.com/xkinput/KeyTao/releases/tag/v1.4.3",
    assets: [
      {
        name: "keytao-v1.4.3.zip",
        browser_download_url:
          "https://github.com/xkinput/KeyTao/releases/download/v1.4.3/keytao-v1.4.3.zip",
      },
    ],
  }
  delete apiResponses["https://api.github.com/repos/hugh7007/xmjd6-rere/releases/latest"]
  delete apiResponses["https://api.github.com/repos/wzxmer/rime-txjx/contents/tian.ico"]
  const warnings = []
  const third = await syncSchemesCdn({
    logger: { warn: message => warnings.push(message) },
    storage,
    includeModels: false,
    tinyAsr: tinyAsrFixture.config,
    prebuiltSchemes: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    now: () => "2026-12-27T12:00:00Z",
  })
  assert.equal(third.schemes.keytao.version, "v1.4.3")
  assert.equal(warnings.length, 3)
  assert.deepEqual(third.schemes.xmjd, first.schemes.xmjd)
  assert.deepEqual(third.schemes["xmjd-feiding"], first.schemes["xmjd-feiding"])
  const txjxLogo = logos.find(url => url.includes("rime-txjx"))
  assert.deepEqual(third.mirrors[txjxLogo], first.mirrors[txjxLogo])

  // Clients may still hold the second manifest, so its files stay for one more run.
  const oldKey = "schemes/packages/schemes/keytao/v1.4.2/keytao-v1.4.2.zip"
  const newKey = "schemes/packages/schemes/keytao/v1.4.3/keytao-v1.4.3.zip"
  assert.ok(storage.objects.has(newKey))
  assert.ok(storage.objects.has(oldKey))
  await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: tinyAsrFixture.config,
    prebuiltSchemes: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
  })
  assert.ok(storage.objects.has(newKey))
  assert.ok(!storage.objects.has(oldKey))
  assert.ok(storage.objects.has(first.schemes.xmjd.key), "a preserved entry keeps its file")

  // Without the previous manifest its entries would be lost, so nothing is written.
  const before = storage.objects.get(SCHEMES_MANIFEST_KEY)
  storage.getJson = async () => {
    throw new Error("R2 getJson failed: 503")
  }
  await assert.rejects(
    syncSchemesCdn({ storage, fetchImpl: mockFetch, downloadImpl: mockDownload }),
    /503/
  )
  assert.equal(storage.objects.get(SCHEMES_MANIFEST_KEY), before)
})

test("wanxiang sync strips .userdb entries into a new key, leaves clean archives byte-identical, reuses on second run, and keeps old entry on broken zip", async () => {
  const dirtyZip = makeZipBuffer({
    "wanxiang.schema.yaml": "schema:\n  schema_id: wanxiang\n",
    "lua/data/predict.userdb.txt": "sample userdb\n",
    "lua/data/Predict.USERDB.bak": "upper-case userdb\n",
    "extra.UserDb/item.txt": "nested userdb dir\n",
    "lua/data/userdb.txt": "no dot before userdb, must stay\n",
  })
  const cleanZip = makeZipBuffer({
    "wanxiang.schema.yaml": "schema:\n  schema_id: wanxiang_pure\n",
    "lua/data/ok.txt": "clean\n",
  })
  const cleanSha256 = crypto.createHash("sha256").update(cleanZip).digest("hex")
  const dirtySha256 = crypto.createHash("sha256").update(dirtyZip).digest("hex")

  let wanxiangTag = "v18.4.3"
  let brokenVariant = null

  const mockFetch = async url => {
    if (url === "https://api.github.com/repos/amzxyz/rime-wanxiang/releases/latest") {
      return new Response(JSON.stringify({ tag_name: wanxiangTag, assets: [] }), { status: 200 })
    }
    return new Response("not found", { status: 404 })
  }

  let downloads = 0
  let wanxiangDownloads = 0
  const mockDownload = async (url, dest) => {
    downloads += 1
    if (!url.includes("/v17.0.0/")) {
      wanxiangDownloads += 1
    }
    if (brokenVariant && url.endsWith(`/${wanxiangAssetName(brokenVariant)}`)) {
      fs.writeFileSync(dest, Buffer.from("corrupted-not-a-zip"))
      return
    }
    if (url.endsWith("/rime-wanxiang-pure.zip")) {
      fs.writeFileSync(dest, cleanZip)
    } else {
      fs.writeFileSync(dest, dirtyZip)
    }
  }

  // Seed a pre-fix manifest where v18.4.3 already existed under the old un-sanitized keys
  const storage = createMemoryStorage()
  const preFixVariants = {}
  const preFixMirrors = {}
  for (const variant of WANXIANG_VARIANTS) {
    const assetName = wanxiangAssetName(variant)
    const oldKey = `schemes/packages/addons/wanxiang/v18.4.3/${assetName}`
    const upstreamUrl = `https://github.com/amzxyz/rime-wanxiang/releases/download/v18.4.3/${assetName}`
    const buf = variant === "pure" ? cleanZip : dirtyZip
    const sha256 = variant === "pure" ? cleanSha256 : dirtySha256
    storage.objects.set(oldKey, { buffer: buf, sha256 })
    preFixVariants[variant] = {
      assetName,
      key: oldKey,
      url: `https://dl.keytao.rea.ink/${oldKey}`,
      fallbackUrl: upstreamUrl,
      size: buf.length,
      sha256,
    }
    preFixMirrors[upstreamUrl] = {
      key: oldKey,
      url: `https://dl.keytao.rea.ink/${oldKey}`,
      fallbackUrl: upstreamUrl,
      size: buf.length,
      sha256,
      version: "v18.4.3",
    }
  }
  await storage.putJson(SCHEMES_MANIFEST_KEY, {
    schemaVersion: 1,
    generatedAt: "2026-12-27T00:00:00Z",
    cdnBaseUrl: "https://dl.keytao.rea.ink",
    schemes: {},
    addons: {
      wanxiang: {
        version: "v18.4.3",
        source: "https://github.com/amzxyz/rime-wanxiang/releases/tag/v18.4.3",
        variants: preFixVariants,
      },
    },
    models: {},
    git: {},
    mirrors: preFixMirrors,
  })

  // Run 1: must NOT reuse the pre-fix broken v18.4.3 objects; strips .userdb into -app1 keys
  const first = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    prebuiltSchemes: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-28T01:00:00Z",
  })

  assert.equal(first.addons.wanxiang.version, "v18.4.3")
  assert.equal(wanxiangDownloads, WANXIANG_VARIANTS.length)

  // Changed archive (base): new key, removedFiles listed, archive valid and clean, mirror matches
  const base = first.addons.wanxiang.variants.base
  assert.equal(base.key, "schemes/packages/addons/wanxiang/v18.4.3-app1/rime-wanxiang-base.zip")
  assert.equal(
    base.url,
    "https://dl.keytao.rea.ink/schemes/packages/addons/wanxiang/v18.4.3-app1/rime-wanxiang-base.zip"
  )
  assert.deepEqual(base.removedFiles, [
    "extra.UserDb/",
    "extra.UserDb/item.txt",
    "lua/data/Predict.USERDB.bak",
    "lua/data/predict.userdb.txt",
  ])
  const storedBase = storage.objects.get(base.key)
  assert.ok(storedBase, "sanitized base object stored under new key")
  assert.equal(base.size, storedBase.buffer.length)
  assert.equal(base.sha256, storedBase.sha256)
  assert.notEqual(base.sha256, dirtySha256)
  const baseEntries = listZipEntriesWithUnzip(storedBase.buffer)
  assert.ok(baseEntries.includes("wanxiang.schema.yaml"))
  assert.ok(baseEntries.includes("lua/data/userdb.txt"))
  assert.ok(!baseEntries.some(p => p.toLowerCase().includes(".userdb")))

  const baseUpstream =
    "https://github.com/amzxyz/rime-wanxiang/releases/download/v18.4.3/rime-wanxiang-base.zip"
  assert.equal(first.mirrors[baseUpstream].key, base.key)
  assert.equal(first.mirrors[baseUpstream].url, base.url)
  assert.equal(first.mirrors[baseUpstream].size, base.size)
  assert.equal(first.mirrors[baseUpstream].sha256, base.sha256)
  assert.equal(first.mirrors[baseUpstream].version, "v18.4.3")
  assert.deepEqual(first.mirrors[baseUpstream].removedFiles, base.removedFiles)

  // Untouched archive (pure): stays byte-identical under original key
  const pure = first.addons.wanxiang.variants.pure
  assert.equal(pure.key, "schemes/packages/addons/wanxiang/v18.4.3/rime-wanxiang-pure.zip")
  assert.deepEqual(pure.removedFiles, [])
  assert.equal(pure.size, cleanZip.length)
  assert.equal(pure.sha256, cleanSha256)
  assert.equal(Buffer.compare(storage.objects.get(pure.key).buffer, cleanZip), 0)
  const pureUpstream =
    "https://github.com/amzxyz/rime-wanxiang/releases/download/v18.4.3/rime-wanxiang-pure.zip"
  assert.equal(first.mirrors[pureUpstream].key, pure.key)
  assert.equal(first.mirrors[pureUpstream].size, cleanZip.length)
  assert.equal(first.mirrors[pureUpstream].sha256, cleanSha256)

  // Run 2 without upstream changes: ZERO downloads and ZERO uploads
  const downloadsAfterFirst = downloads
  const putsAfterFirst = storage.putFileCalls
  const second = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    prebuiltSchemes: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-28T02:00:00Z",
  })
  assert.equal(downloads, downloadsAfterFirst)
  assert.equal(storage.putFileCalls, putsAfterFirst)
  assert.deepEqual(second.addons.wanxiang, first.addons.wanxiang)
  assert.deepEqual(second.mirrors[baseUpstream], first.mirrors[baseUpstream])
  assert.deepEqual(second.mirrors[pureUpstream], first.mirrors[pureUpstream])

  // Run 3 with a broken archive in a new release: keeps previous v18.4.3 entry and mirrors
  wanxiangTag = "v18.4.4"
  brokenVariant = "flypy"
  const warnings = []
  const third = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    prebuiltSchemes: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn: message => warnings.push(message) },
    now: () => "2026-12-28T03:00:00Z",
  })
  assert.ok(warnings.some(msg => msg.includes("addon:wanxiang")))
  assert.deepEqual(third.addons.wanxiang, first.addons.wanxiang)
  assert.deepEqual(third.mirrors[baseUpstream], first.mirrors[baseUpstream])
  assert.equal(
    third.mirrors[
      "https://github.com/amzxyz/rime-wanxiang/releases/download/v18.4.4/rime-wanxiang-base.zip"
    ],
    undefined
  )
  assert.ok(storage.objects.has(base.key), "preserved entry keeps its object")
})

test("verifySenseVoiceGgufHeader accepts valid sensevoice-small-1 and reports exact diffs on every mismatch", () => {
  const verifyFixture = opts => {
    const fixture = buildSenseVoiceGgufFixture(opts)
    return verifySenseVoiceGgufHeader(parseGgufHeader(fixture.headerBuf), {
      fileSize: fixture.totalSize,
    })
  }

  const validFixture = buildSenseVoiceGgufFixture()
  const ok = verifySenseVoiceGgufHeader(parseGgufHeader(validFixture.headerBuf), {
    fileSize: validFixture.totalSize,
  })
  assert.equal(ok.ok, true)
  assert.equal(ok.format, SENSEVOICE_SMALL_FORMAT)
  assert.deepEqual(ok.diffs, [])

  const badMagic = verifyFixture({ magic: "NOPE" })
  assert.equal(badMagic.ok, false)
  assert.equal(badMagic.format, null)
  assert.ok(badMagic.diffs.some(d => d.includes("GGUF magic")))

  const badVersion = verifyFixture({ version: 2 })
  assert.equal(badVersion.ok, false)
  assert.ok(badVersion.diffs.some(d => d.includes("GGUF version")))

  const metadataCases = [
    ["sv.output_size", { type: GGUF_VALUE_TYPES.UINT32, value: 768 }],
    ["sv.attention_heads", { type: GGUF_VALUE_TYPES.UINT32, value: 8 }],
    ["sv.num_blocks", { type: GGUF_VALUE_TYPES.UINT32, value: 48 }],
    ["sv.tp_blocks", { type: GGUF_VALUE_TYPES.UINT32, value: 16 }],
    ["sv.kernel_size", { type: GGUF_VALUE_TYPES.UINT32, value: 15 }],
    ["sv.vocab_size", { type: GGUF_VALUE_TYPES.UINT32, value: 32000 }],
    ["sv.blank_id", { type: GGUF_VALUE_TYPES.UINT32, value: 1 }],
    [
      "sv.query_tokens",
      { type: GGUF_VALUE_TYPES.ARRAY, elementType: GGUF_VALUE_TYPES.INT32, values: [0, 1, 2, 14, 99] },
    ],
    ["sv.extra_flag", { type: GGUF_VALUE_TYPES.UINT32, value: 1 }],
  ]
  for (const [key, spec] of metadataCases) {
    const res = verifyFixture({ metadataOverrides: { [key]: spec } })
    assert.equal(res.ok, false, `expected mismatch for ${key}`)
    assert.ok(
      res.diffs.some(d => d.includes(key)),
      `expected diff mentioning ${key}, got ${JSON.stringify(res.diffs)}`
    )
  }

  const missingTensor = verifyFixture({
    tensorMutator: tensors => {
      const idx = tensors.findIndex(t => t.name === "embed.weight")
      tensors.splice(idx, 1)
    },
  })
  assert.equal(missingTensor.ok, false)
  assert.ok(missingTensor.diffs.some(d => d.includes("missing tensor embed.weight")))

  const extraTensor = verifyFixture({
    tensorMutator: tensors => {
      tensors.push({ name: "encoder.extra.weight", dims: [512], type: 0 })
    },
  })
  assert.equal(extraTensor.ok, false)
  assert.ok(extraTensor.diffs.some(d => d.includes("unexpected tensor encoder.extra.weight")))

  const wrongShape = verifyFixture({
    tensorMutator: tensors => {
      const t = tensors.find(item => item.name === "ctc.ctc_lo.weight")
      t.dims = [512, 32000]
    },
  })
  assert.equal(wrongShape.ok, false)
  assert.ok(wrongShape.diffs.some(d => d.includes("ctc.ctc_lo.weight") && d.includes("shape")))

  const wrongType = verifyFixture({
    tensorMutator: tensors => {
      const t = tensors.find(item => item.name === "ctc.ctc_lo.weight")
      t.type = 2
    },
  })
  assert.equal(wrongType.ok, false)
  assert.ok(wrongType.diffs.some(d => d.includes("ctc.ctc_lo.weight") && d.includes("type")))

  assert.throws(() => parseGgufHeader(validFixture.headerBuf.subarray(0, 100)), /Truncated GGUF header/)
})

test("sensevoice-small mirrors GGUF and license, rejects incompatible structures without publishing, warns on unknown repos, and prunes old versions after two updates", async () => {
  const v1Fix = buildSenseVoiceGgufFixture({ marker: "version-1" })
  const v1Sha = v1Fix.sha256
  const v1Commit = "1111111111111111111111111111111111111111"
  const lic1Buf = Buffer.from("# SenseVoiceSmall license v1\n", "utf8")
  const lic1Oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  const lic1Commit = "1212121212121212121212121212121212121212"

  const badFix = buildSenseVoiceGgufFixture({
    metadataOverrides: { "sv.num_blocks": { type: GGUF_VALUE_TYPES.UINT32, value: 48 } },
    tensorMutator: tensors => {
      const t = tensors.find(item => item.name === "ctc.ctc_lo.weight")
      t.type = 2
    },
    marker: "bad-structure",
  })
  const badSha = badFix.sha256
  const badCommit = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

  const v2Fix = buildSenseVoiceGgufFixture({ marker: "version-2" })
  const v2Sha = v2Fix.sha256
  const v2Commit = "2222222222222222222222222222222222222222"
  const lic2Buf = Buffer.from("# SenseVoiceSmall license v2\n", "utf8")
  const lic2Oid = "cccccccccccccccccccccccccccccccccccccccc"
  const lic2Commit = "2323232323232323232323232323232323232323"

  const v3Fix = buildSenseVoiceGgufFixture({ marker: "version-3" })
  const v3Sha = v3Fix.sha256
  const v3Commit = "3333333333333333333333333333333333333333"
  const lic3Buf = Buffer.from("# SenseVoiceSmall license v3\n", "utf8")
  const lic3Oid = "dddddddddddddddddddddddddddddddddddddddd"
  const lic3Commit = "3434343434343434343434343434343434343434"

  let currentModel = { fixture: v1Fix, sha: v1Sha, commit: v1Commit, date: "2026-06-21T17:14:05.000Z" }
  let currentLicense = { buf: lic1Buf, oid: lic1Oid, commit: lic1Commit }
  let discoveryResponse = [
    { id: "FunAudioLLM/SenseVoiceSmall" },
    { id: "FunAudioLLM/SenseVoiceSmall-GGUF" },
    { id: "FunAudioLLM/SenseVoiceSmall-GGUF-audiocpp" },
  ]
  let failHfTree = false
  let failDiscovery = false
  let failDownloadMidway = false

  const mockFetch = async url => {
    if (url === `https://huggingface.co/api/models/${SENSEVOICE_GGUF_REPO}/tree/main?expand=true`) {
      if (failHfTree) return new Response("upstream error", { status: 500 })
      return new Response(
        JSON.stringify([
          {
            type: "file",
            path: "README.md",
            size: 4216,
            oid: "7772be7bcdf13f9a1d064762172a5e188e9fbd56",
            lastCommit: { id: "877b95ddcb4df6b80315616c9fabd407460aa895", date: "2026-12-27T12:22:21.000Z" },
          },
          {
            type: "file",
            path: SENSEVOICE_FILE_NAME,
            size: currentModel.fixture.totalSize,
            lfs: { oid: currentModel.sha, size: currentModel.fixture.totalSize },
            lastCommit: { id: currentModel.commit, date: currentModel.date },
          },
        ]),
        { status: 200 }
      )
    }
    if (url === `https://huggingface.co/api/models/${SENSEVOICE_LICENSE_REPO}/tree/main?expand=true`) {
      if (failHfTree) return new Response("upstream error", { status: 500 })
      return new Response(
        JSON.stringify([
          {
            type: "file",
            path: SENSEVOICE_LICENSE_FILE_NAME,
            size: currentLicense.buf.length,
            oid: currentLicense.oid,
            lastCommit: { id: currentLicense.commit, date: "2026-12-24T17:03:30.000Z" },
          },
        ]),
        { status: 200 }
      )
    }
    if (url === "https://huggingface.co/api/models?author=FunAudioLLM&search=SenseVoice") {
      if (failDiscovery) return new Response("rate limited", { status: 503 })
      return new Response(JSON.stringify(discoveryResponse), { status: 200 })
    }
    return new Response("not found", { status: 404 })
  }

  let svDownloads = 0
  let licenseDownloads = 0
  let lastTempPath = null
  const mockDownload = async (url, dest) => {
    lastTempPath = dest
    if (url.includes(`/${SENSEVOICE_GGUF_REPO}/resolve/`)) {
      svDownloads += 1
      if (failDownloadMidway) {
        fs.writeFileSync(dest, Buffer.from("partial-bytes"))
        throw new Error("simulated network reset")
      }
      assert.ok(url.endsWith(`/resolve/${currentModel.commit}/${SENSEVOICE_FILE_NAME}`))
      currentModel.fixture.writeToFile(dest)
      return
    }
    if (url.includes(`/${SENSEVOICE_LICENSE_REPO}/resolve/`)) {
      licenseDownloads += 1
      assert.ok(url.endsWith(`/resolve/${currentLicense.commit}/${SENSEVOICE_LICENSE_FILE_NAME}`))
      fs.writeFileSync(dest, currentLicense.buf)
      return
    }
    throw new Error(`Unexpected download URL: ${url}`)
  }

  const storage = createMemoryStorage()
  // Seed a grammar model to confirm --skip-models never deletes existing models either
  const grammarKey = "schemes/packages/models/wanxiang-lts-zh-hans/LTS_1/wanxiang-lts-zh-hans.gram"
  storage.objects.set(grammarKey, {
    buffer: Buffer.from("gram"),
    sha256: crypto.createHash("sha256").update("gram").digest("hex"),
  })
  await storage.putJson(SCHEMES_MANIFEST_KEY, {
    schemaVersion: 1,
    generatedAt: "2026-12-28T00:00:00Z",
    cdnBaseUrl: "https://dl.keytao.rea.ink",
    schemes: {},
    addons: {},
    models: {
      "wanxiang-lts-zh-hans": {
        version: "LTS@1",
        fileName: "wanxiang-lts-zh-hans.gram",
        source: "https://example.com/gram",
        key: grammarKey,
        url: `https://dl.keytao.rea.ink/${grammarKey}`,
        fallbackUrl: "https://example.com/gram",
        size: 4,
        sha256: crypto.createHash("sha256").update("gram").digest("hex"),
      },
    },
    git: {},
    mirrors: {},
  })

  // Run 1: initial mirror with --skip-models (includeModels: false)
  const run1 = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T01:00:00Z",
  })
  const sv1 = run1.models[SENSEVOICE_MODEL_ID]
  assert.equal(sv1.version, `2026-06-21-${v1Sha.slice(0, 8)}`)
  assert.equal(sv1.fileName, SENSEVOICE_FILE_NAME)
  assert.equal(
    sv1.source,
    `https://huggingface.co/${SENSEVOICE_GGUF_REPO}/resolve/${v1Commit}/${SENSEVOICE_FILE_NAME}`
  )
  assert.equal(
    sv1.key,
    `schemes/packages/models/${SENSEVOICE_MODEL_ID}/${v1Sha.slice(0, 12)}/${SENSEVOICE_FILE_NAME}`
  )
  assert.equal(sv1.url, `https://dl.keytao.rea.ink/${sv1.key}`)
  assert.equal(sv1.size, v1Fix.totalSize)
  assert.equal(sv1.sha256, v1Sha)
  assert.equal(sv1.format, SENSEVOICE_SMALL_FORMAT)
  assert.equal(sv1.credit, SENSEVOICE_CREDIT)
  assert.equal(sv1.licenseFile.url, `https://dl.keytao.rea.ink/${sv1.licenseFile.key}`)
  assert.equal(storage.objects.get(sv1.licenseFile.key)?.contentType, "text/markdown; charset=utf-8")
  assert.equal(run1.mirrors[sv1.source]?.key, sv1.key)
  assert.equal(svDownloads, 1)
  assert.equal(licenseDownloads, 1)
  assert.ok(storage.objects.has(grammarKey), "--skip-models preserves other models")

  // Run 2: same hash -> ZERO downloads, ZERO uploads
  const putsAfterRun1 = storage.putFileCalls
  await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T02:00:00Z",
  })
  assert.equal(svDownloads, 1)
  assert.equal(licenseDownloads, 1)
  assert.equal(storage.putFileCalls, putsAfterRun1)

  // Run 3: incompatible GGUF header -> keep old entry, warn with diffs, publish NOTHING, delete temp file
  currentModel = { fixture: badFix, sha: badSha, commit: badCommit, date: "2026-06-25T10:00:00.000Z" }
  const badWarnings = []
  const run3 = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn: msg => badWarnings.push(msg) },
    now: () => "2026-12-29T03:00:00Z",
  })
  assert.deepEqual(run3.models[SENSEVOICE_MODEL_ID], sv1)
  assert.equal(storage.putFileCalls, putsAfterRun1, "bad GGUF must publish nothing")
  assert.equal(licenseDownloads, 1, "license must not be downloaded when GGUF gate fails")
  assert.ok(!fs.existsSync(lastTempPath), "temporary GGUF file must be removed after gate rejection")
  assert.ok(
    badWarnings.some(
      w => w.includes("model:sensevoice-small") && w.includes("sv.num_blocks") && w.includes("ctc.ctc_lo.weight")
    ),
    `expected warning naming diffs, got: ${JSON.stringify(badWarnings)}`
  )

  // Run 3b: mid-download error removes temp file and preserves v1
  currentModel = { fixture: v2Fix, sha: v2Sha, commit: v2Commit, date: "2026-07-01T10:00:00.000Z" }
  failDownloadMidway = true
  const run3b = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T03:30:00Z",
  })
  failDownloadMidway = false
  assert.deepEqual(run3b.models[SENSEVOICE_MODEL_ID], sv1)
  assert.ok(!fs.existsSync(lastTempPath), "partial temp file must be removed after download error")

  // Run 4: update 1 -> v2 (also test unknown sibling repo warning)
  currentModel = { fixture: v2Fix, sha: v2Sha, commit: v2Commit, date: "2026-07-01T10:00:00.000Z" }
  currentLicense = { buf: lic2Buf, oid: lic2Oid, commit: lic2Commit }
  discoveryResponse = [
    ...discoveryResponse,
    { id: "FunAudioLLM/SenseVoiceLarge-GGUF" },
  ]
  const discoveryWarnings = []
  const run4 = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn: msg => discoveryWarnings.push(msg) },
    now: () => "2026-12-29T04:00:00Z",
  })
  const sv2 = run4.models[SENSEVOICE_MODEL_ID]
  assert.equal(sv2.sha256, v2Sha)
  assert.equal(sv2.version, `2026-07-01-${v2Sha.slice(0, 8)}`)
  assert.ok(
    discoveryWarnings.some(w => w.includes("FunAudioLLM/SenseVoiceLarge-GGUF")),
    `expected unknown repo warning, got: ${JSON.stringify(discoveryWarnings)}`
  )
  assert.ok(
    !discoveryWarnings.some(w => w.includes("SenseVoiceSmall-GGUF-audiocpp")),
    "known repos must not trigger warnings"
  )
  // After update 1: v1 stays in storage because previous manifest still referenced it
  assert.ok(storage.objects.has(sv1.key))
  assert.ok(storage.objects.has(sv1.licenseFile.key))
  assert.ok(storage.objects.has(sv2.key))
  assert.ok(storage.objects.has(sv2.licenseFile.key))

  // Run 5: update 2 -> v3 (also test discovery failure changes nothing)
  currentModel = { fixture: v3Fix, sha: v3Sha, commit: v3Commit, date: "2026-08-01T10:00:00.000Z" }
  currentLicense = { buf: lic3Buf, oid: lic3Oid, commit: lic3Commit }
  failDiscovery = true
  const run5Warnings = []
  const run5 = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn: msg => run5Warnings.push(msg) },
    now: () => "2026-12-29T05:00:00Z",
  })
  failDiscovery = false
  const sv3 = run5.models[SENSEVOICE_MODEL_ID]
  assert.equal(sv3.sha256, v3Sha)
  assert.ok(!run5Warnings.some(w => w.includes("SenseVoice")), "discovery failure changes nothing")
  // After two updates: v1 model AND v1 license copy are deleted; v2 and v3 stay
  assert.ok(!storage.objects.has(sv1.key), "first model file must be deleted after two updates")
  assert.ok(!storage.objects.has(sv1.licenseFile.key), "first license copy must be deleted after two updates")
  assert.ok(storage.objects.has(sv2.key), "previous manifest model stays for one run")
  assert.ok(storage.objects.has(sv2.licenseFile.key), "previous manifest license stays for one run")
  assert.ok(storage.objects.has(sv3.key), "current model in use must stay")
  assert.ok(storage.objects.has(sv3.licenseFile.key), "current license in use must stay")

  // Run 6: unchanged --skip-models run prunes v2, never deletes v3 (in use)
  const run6 = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T06:00:00Z",
  })
  assert.deepEqual(run6.models[SENSEVOICE_MODEL_ID], sv3)
  assert.ok(!storage.objects.has(sv2.key))
  assert.ok(!storage.objects.has(sv2.licenseFile.key))
  assert.ok(storage.objects.has(sv3.key), "active model must never be deleted")
  assert.ok(storage.objects.has(sv3.licenseFile.key), "active license must never be deleted")

  // Run 7: --skip-models when Hugging Face errors still preserves v3 and never deletes its files
  failHfTree = true
  const run7 = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T07:00:00Z",
  })
  assert.deepEqual(run7.models[SENSEVOICE_MODEL_ID], sv3)
  assert.ok(storage.objects.has(sv3.key), "--skip-models error must never delete active model")
  assert.ok(storage.objects.has(sv3.licenseFile.key), "--skip-models error must never delete active license")
  assert.ok(storage.objects.has(grammarKey), "--skip-models must never delete other models")
})

test("verifySenseVoiceGgufFile enforces alignment, sequential padded tensor offsets, tensor byte lengths, and exact file size with optional end padding", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-sv-layout-"))
  try {
    const checkFixture = (name, opts) => {
      const fixture = buildSenseVoiceGgufFixture(opts)
      const filePath = path.join(dir, `${name}.gguf`)
      fixture.writeToFile(filePath)
      return { fixture, result: verifySenseVoiceGgufFile(filePath) }
    }

    // Valid default alignment (32) sparse file passes
    const valid = checkFixture("valid-default", {})
    assert.equal(valid.result.ok, true, `expected valid sparse file to pass: ${JSON.stringify(valid.result)}`)
    assert.equal(valid.result.format, SENSEVOICE_SMALL_FORMAT)

    // Header-only buffer passed to verifySenseVoiceGgufHeader without full file size must fail
    const headerOnlyCheck = verifySenseVoiceGgufHeader(parseGgufHeader(valid.fixture.headerBuf))
    assert.equal(headerOnlyCheck.ok, false, "header-only buffer must be rejected")

    // Valid custom power-of-2 alignment (64) passes
    const validAlign64 = checkFixture("valid-align64", {
      alignment: 64,
      includeAlignmentMeta: true,
    })
    assert.equal(validAlign64.result.ok, true, `expected alignment 64 to pass: ${JSON.stringify(validAlign64.result)}`)

    // End padding check: move cmvn.shift (4 bytes, not multiple of 32) to be the last tensor
    const moveCmvnShiftLast = tensors => {
      const idx = tensors.findIndex(t => t.name === "cmvn.shift")
      const [cmvn] = tensors.splice(idx, 1)
      tensors.push(cmvn)
    }
    const unpaddedEnd = checkFixture("unpadded-end", {
      tensorMutator: moveCmvnShiftLast,
      usePaddedEnd: false,
    })
    assert.equal(unpaddedEnd.fixture.paddedFileSize - unpaddedEnd.fixture.minFileSize, 28)
    assert.equal(unpaddedEnd.result.ok, true, `unpadded exact end must pass: ${JSON.stringify(unpaddedEnd.result)}`)

    const paddedEnd = checkFixture("padded-end", {
      tensorMutator: moveCmvnShiftLast,
      usePaddedEnd: true,
    })
    assert.equal(paddedEnd.result.ok, true, `ggml padded end must pass: ${JSON.stringify(paddedEnd.result)}`)

    const partialPad = checkFixture("partial-pad", {
      tensorMutator: moveCmvnShiftLast,
      sizeOverride: unpaddedEnd.fixture.minFileSize + 1,
    })
    assert.equal(partialPad.result.ok, false, "partial end padding must be rejected")

    const overPaddedEnd = checkFixture("over-padded-end", {
      tensorMutator: moveCmvnShiftLast,
      sizeOverride: paddedEnd.fixture.paddedFileSize + 1,
    })
    assert.equal(overPaddedEnd.result.ok, false, "trailing byte beyond ggml padding must be rejected")

    // Header-only file (0 bytes of weights) must fail
    const headerOnly = checkFixture("header-only", {
      sizeOverride: valid.fixture.headerBytes,
    })
    assert.equal(headerOnly.result.ok, false, "header-only file must be rejected")

    // 1 byte short of weights must fail
    const oneByteShort = checkFixture("one-byte-short", {
      sizeOverride: valid.fixture.minFileSize - 1,
    })
    assert.equal(oneByteShort.result.ok, false, "file 1 byte short must be rejected")

    // 1 byte extra when last tensor is already aligned must fail
    const oneByteExtra = checkFixture("one-byte-extra", {
      sizeOverride: valid.fixture.paddedFileSize + 1,
    })
    assert.equal(oneByteExtra.result.ok, false, "file 1 byte longer than padded end must be rejected")

    // Wrong tensor offset must fail
    const wrongOffset = checkFixture("wrong-offset", {
      offsetMutator: tensors => {
        const t = tensors.find(item => item.name === "embed.weight")
        t.offset = 999_999_999n
      },
    })
    assert.equal(wrongOffset.result.ok, false, "wrong tensor offset must be rejected")
    assert.ok(
      wrongOffset.result.diffs.some(d => d.includes("embed.weight") && d.includes("offset")),
      `expected offset diff, got ${JSON.stringify(wrongOffset.result.diffs)}`
    )

    // Non-power-of-2 alignment (3 and 0) and wrong alignment type (INT32) must fail
    for (const [label, opts] of [
      ["align-3", { alignment: 3, includeAlignmentMeta: true }],
      ["align-0", { alignment: 0, includeAlignmentMeta: true }],
      [
        "align-int32",
        { alignment: 32, includeAlignmentMeta: true, alignmentMetaType: GGUF_VALUE_TYPES.INT32 },
      ],
    ]) {
      const res = checkFixture(label, opts).result
      assert.equal(res.ok, false, `${label} must be rejected`)
      assert.ok(
        res.diffs.some(d => d.includes("general.alignment")),
        `expected general.alignment diff for ${label}, got ${JSON.stringify(res.diffs)}`
      )
    }
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
})

test("sensevoice-gguf enforces exact UINT32 scalar types in gate and structure hash, rejects duplicate metadata keys, and bounds retained nested array elements", () => {
  const validFixture = buildSenseVoiceGgufFixture()
  const validHeader = parseGgufHeader(validFixture.headerBuf)
  const validCheck = verifySenseVoiceGgufHeader(validHeader, { fileSize: validFixture.totalSize })
  assert.equal(validCheck.ok, true)

  // Every sv.* scalar with INT32 instead of UINT32 (same numeric value) must be rejected and change structureHash
  const scalarKeys = [
    ["sv.input_size", SENSEVOICE_SMALL_1_METADATA.inputSize],
    ["sv.output_size", SENSEVOICE_SMALL_1_METADATA.outputSize],
    ["sv.attention_heads", SENSEVOICE_SMALL_1_METADATA.attentionHeads],
    ["sv.num_blocks", SENSEVOICE_SMALL_1_METADATA.numBlocks],
    ["sv.tp_blocks", SENSEVOICE_SMALL_1_METADATA.tpBlocks],
    ["sv.kernel_size", SENSEVOICE_SMALL_1_METADATA.kernelSize],
    ["sv.vocab_size", SENSEVOICE_SMALL_1_METADATA.vocabSize],
    ["sv.blank_id", SENSEVOICE_SMALL_1_METADATA.blankId],
  ]
  for (const [key, value] of scalarKeys) {
    const mutated = buildSenseVoiceGgufFixture({
      metadataOverrides: { [key]: { type: GGUF_VALUE_TYPES.INT32, value } },
    })
    const res = verifySenseVoiceGgufHeader(parseGgufHeader(mutated.headerBuf), {
      fileSize: mutated.totalSize,
    })
    assert.equal(res.ok, false, `${key} as INT32 must be rejected`)
    assert.notEqual(
      res.structureHash,
      validCheck.structureHash,
      `${key} type must be part of structureHash`
    )
    assert.ok(
      res.diffs.some(d => d.includes(key) && d.includes("UINT32")),
      `expected UINT32 type diff for ${key}, got ${JSON.stringify(res.diffs)}`
    )
  }

  // Duplicate metadata key must be refused
  const dupFixture = buildSenseVoiceGgufFixture({
    extraMetadataEntries: [
      ["sv.blank_id", { type: GGUF_VALUE_TYPES.UINT32, value: SENSEVOICE_SMALL_1_METADATA.blankId }],
    ],
  })
  assert.throws(() => parseGgufHeader(dupFixture.headerBuf), /[Dd]uplicate.*sv\.blank_id/)

  // Crafted 4-deep nested arrays (48^4 = 5.3M UINT8 elements): retained element count across all depths stays bounded
  const buildNestedArrayBody = (depth, fanout) => {
    if (depth === 1) {
      return Buffer.concat([
        ggufU32(GGUF_VALUE_TYPES.UINT8),
        ggufU64(fanout),
        Buffer.alloc(fanout),
      ])
    }
    const child = buildNestedArrayBody(depth - 1, fanout)
    const chunks = [ggufU32(GGUF_VALUE_TYPES.ARRAY), ggufU64(fanout)]
    for (let i = 0; i < fanout; i++) chunks.push(child)
    return Buffer.concat(chunks)
  }
  const nestedBody = buildNestedArrayBody(4, 48)
  const craftedBuf = Buffer.concat([
    Buffer.from("GGUF", "latin1"),
    ggufU32(3),
    ggufU64(0),
    ggufU64(1),
    ggufString("crafted.nested"),
    ggufU32(GGUF_VALUE_TYPES.ARRAY),
    nestedBody,
  ])
  const parsedCrafted = parseGgufHeader(craftedBuf)
  const countRetained = node => {
    if (!node || typeof node !== "object" || node.kind !== "array" || !Array.isArray(node.values)) {
      return 0
    }
    let total = node.values.length
    for (const item of node.values) total += countRetained(item)
    return total
  }
  const retainedCount = countRetained(parsedCrafted.metadata["crafted.nested"]?.value)
  assert.ok(
    retainedCount <= 4096,
    `expected cumulative retained array elements <= 4096, got ${retainedCount}`
  )
})

test("fetchJson and downloadUrlToFile enforce timeouts against a trickling/stalled local server without blocking other packages or manifest writes", async () => {
  assert.equal(DEFAULT_FETCH_TIMEOUT_MS, 30_000)
  assert.equal(DEFAULT_DOWNLOAD_TOTAL_TIMEOUT_MS, 15 * 60 * 1000)
  assert.equal(DEFAULT_DOWNLOAD_IDLE_TIMEOUT_MS, 60 * 1000)

  const timers = new Set()
  const sockets = new Set()
  const server = http.createServer((req, res) => {
    if (req.url === "/trickle-json") {
      res.writeHead(200, { "Content-Type": "application/json" })
      res.write('{"ok":')
      let count = 0
      const interval = setInterval(() => {
        count += 1
        if (res.writableEnded || res.destroyed || count >= 35) {
          clearInterval(interval)
          timers.delete(interval)
          if (!res.writableEnded && !res.destroyed) res.end("true}")
          return
        }
        res.write(" ")
      }, 40)
      timers.add(interval)
      res.on("close", () => {
        clearInterval(interval)
        timers.delete(interval)
      })
      return
    }
    if (req.url === "/trickle-bin") {
      res.writeHead(200, { "Content-Type": "application/octet-stream" })
      res.write("x")
      let count = 0
      const interval = setInterval(() => {
        count += 1
        if (res.writableEnded || res.destroyed || count >= 35) {
          clearInterval(interval)
          timers.delete(interval)
          if (!res.writableEnded && !res.destroyed) res.end("y")
          return
        }
        res.write("x")
      }, 40)
      timers.add(interval)
      res.on("close", () => {
        clearInterval(interval)
        timers.delete(interval)
      })
      return
    }
    if (req.url === "/stall-bin") {
      res.writeHead(200, { "Content-Type": "application/octet-stream" })
      res.write("init")
      const timer = setTimeout(() => {
        timers.delete(timer)
        if (!res.writableEnded && !res.destroyed) res.end("done")
      }, 1500)
      timers.add(timer)
      res.on("close", () => {
        clearTimeout(timer)
        timers.delete(timer)
      })
      return
    }
    if (req.url === "/silent-headers") {
      const timer = setTimeout(() => {
        timers.delete(timer)
        if (!res.writableEnded && !res.destroyed) {
          res.writeHead(200)
          res.end("late")
        }
      }, 1500)
      timers.add(timer)
      res.on("close", () => {
        clearTimeout(timer)
        timers.delete(timer)
      })
      return
    }
    res.writeHead(404)
    res.end("not found")
  })
  server.on("connection", socket => {
    sockets.add(socket)
    socket.on("close", () => sockets.delete(socket))
  })

  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve))
  const { port } = server.address()
  const baseUrl = `http://127.0.0.1:${port}`
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-timeout-test-"))
  const testStart = performance.now()

  try {
    // 0. fetchJson aborts trickling response body at timeoutMs
    const tJson = performance.now()
    await assert.rejects(
      fetchJson(globalThis.fetch, `${baseUrl}/trickle-json`, {}, { timeoutMs: 180 }),
      /Timed out after 180ms/
    )
    assert.ok(performance.now() - tJson < 700, "fetchJson must abort promptly including body")

    // 1. downloadUrlToFile total timeout stops trickling download, closes file, and throws
    const trickleDest = path.join(dir, "trickle.bin")
    const t0 = performance.now()
    await assert.rejects(
      downloadUrlToFile(`${baseUrl}/trickle-bin`, trickleDest, {}, {
        totalTimeoutMs: 200,
        idleTimeoutMs: 1200,
      }),
      /Timed out after 200ms/
    )
    assert.ok(performance.now() - t0 < 800, "trickle download must abort promptly at totalTimeoutMs")
    const sizeAfterAbort = fs.statSync(trickleDest).size
    await new Promise(resolve => setTimeout(resolve, 100))
    assert.equal(fs.statSync(trickleDest).size, sizeAfterAbort, "file must stay closed after abort")
    fs.rmSync(trickleDest, { force: true })

    // 2. downloadUrlToFile idle timeout stops stalled download without bytes (both mid-body and before headers)
    const stallDest = path.join(dir, "stall.bin")
    const t1 = performance.now()
    await assert.rejects(
      downloadUrlToFile(`${baseUrl}/stall-bin`, stallDest, {}, {
        totalTimeoutMs: 2000,
        idleTimeoutMs: 180,
      }),
      /Idle timeout after 180ms/
    )
    assert.ok(performance.now() - t1 < 700, "stalled download must abort promptly at idleTimeoutMs")
    fs.rmSync(stallDest, { force: true })

    const silentDest = path.join(dir, "silent.bin")
    const tSilent = performance.now()
    await assert.rejects(
      downloadUrlToFile(`${baseUrl}/silent-headers`, silentDest, {}, {
        totalTimeoutMs: 2000,
        idleTimeoutMs: 180,
      }),
      /Idle timeout after 180ms/
    )
    assert.ok(performance.now() - tSilent < 700, "silent headers must abort at idleTimeoutMs")
    assert.equal(fs.existsSync(silentDest), false, "no file created when headers never arrive")

    // 3. Stuck SenseVoice fetchJson (trickling body) does not block other packages or manifest write
    const prevSvEntry = {
      version: "2026-06-21-aaaaaaaa",
      fileName: SENSEVOICE_FILE_NAME,
      source: `https://huggingface.co/${SENSEVOICE_GGUF_REPO}/resolve/${"a".repeat(40)}/${SENSEVOICE_FILE_NAME}`,
      key: `schemes/packages/models/${SENSEVOICE_MODEL_ID}/aaaaaaaaaaaa/${SENSEVOICE_FILE_NAME}`,
      url: `https://dl.keytao.rea.ink/schemes/packages/models/${SENSEVOICE_MODEL_ID}/aaaaaaaaaaaa/${SENSEVOICE_FILE_NAME}`,
      fallbackUrl: `https://huggingface.co/${SENSEVOICE_GGUF_REPO}/resolve/${"a".repeat(40)}/${SENSEVOICE_FILE_NAME}`,
      size: 100,
      sha256: "a".repeat(64),
      format: SENSEVOICE_SMALL_FORMAT,
      license: {
        key: `schemes/packages/models/${SENSEVOICE_MODEL_ID}/aaaaaaaaaaaa/bbbbbbbbbbbb/${SENSEVOICE_LICENSE_FILE_NAME}`,
        url: `https://dl.keytao.rea.ink/schemes/packages/models/${SENSEVOICE_MODEL_ID}/aaaaaaaaaaaa/bbbbbbbbbbbb/${SENSEVOICE_LICENSE_FILE_NAME}`,
        size: 10,
        sha256: "b".repeat(64),
        source: `https://huggingface.co/${SENSEVOICE_LICENSE_REPO}/resolve/${"b".repeat(40)}/${SENSEVOICE_LICENSE_FILE_NAME}`,
      },
      credit: SENSEVOICE_CREDIT,
    }
    const wubiSha = "4444444444444444444444444444444444444444"
    const storage = createMemoryStorage()
    storage.objects.set(prevSvEntry.key, { buffer: Buffer.alloc(100), sha256: prevSvEntry.sha256 })
    storage.objects.set(prevSvEntry.license.key, {
      buffer: Buffer.alloc(10),
      sha256: prevSvEntry.license.sha256,
    })
    await storage.putJson(SCHEMES_MANIFEST_KEY, {
      schemaVersion: 1,
      generatedAt: "2026-12-28T00:00:00Z",
      cdnBaseUrl: "https://dl.keytao.rea.ink",
      schemes: {},
      addons: {},
      models: { [SENSEVOICE_MODEL_ID]: prevSvEntry },
      git: {},
      mirrors: {},
    })

    const warnings1 = []
    const t2 = performance.now()
    const m1 = await syncSchemesCdn({
      storage,
      includeModels: false,
      tinyAsr: null,
      fetchTimeoutMs: 200,
      downloadTimeoutMs: 200,
      downloadIdleTimeoutMs: 200,
      fetchImpl: (url, init) => {
        if (url.startsWith("https://huggingface.co/api/models/")) {
          return globalThis.fetch(`${baseUrl}/trickle-json`, init)
        }
        if (url === "https://huggingface.co/api/models?author=FunAudioLLM&search=SenseVoice") {
          return globalThis.fetch(`${baseUrl}/trickle-json`, init)
        }
        if (url === "https://api.github.com/repos/rime/rime-wubi/commits/master") {
          return Promise.resolve(new Response(JSON.stringify({ sha: wubiSha }), { status: 200 }))
        }
        return Promise.resolve(new Response("not found", { status: 404 }))
      },
      downloadImpl: async (url, dest) => {
        fs.writeFileSync(dest, Buffer.from(`zip:${url}`))
      },
      logger: { warn: msg => warnings1.push(msg) },
      now: () => "2026-12-29T02:00:00Z",
    })
    assert.ok(performance.now() - t2 < 1000, "stuck HF fetchJson must finish well under 1s")
    assert.ok(warnings1.some(w => w.includes("model:sensevoice-small") && /time|abort/i.test(w)))
    // A kept entry of an older manifest moves its license object out of the App's text field.
    const { license: movedLicense, ...keptSvEntry } = prevSvEntry
    assert.deepEqual(m1.models[SENSEVOICE_MODEL_ID], { ...keptSvEntry, licenseFile: movedLicense })
    assert.ok(collectManifestKeys(m1).has(movedLicense.key))
    assert.equal(m1.git["https://github.com/rime/rime-wubi"]?.commit, wubiSha)
    const written1 = await storage.getJson(SCHEMES_MANIFEST_KEY)
    assert.equal(written1.generatedAt, "2026-12-29T02:00:00Z")
    assert.equal(written1.git["https://github.com/rime/rime-wubi"]?.commit, wubiSha)

    // 4. Stuck SenseVoice download (trickling body) does not block other packages or manifest write
    const newSvSha = "c".repeat(64)
    const newCommit = "5555555555555555555555555555555555555555"
    const wubiSha2 = "6666666666666666666666666666666666666666"
    const warnings2 = []
    const t3 = performance.now()
    const m2 = await syncSchemesCdn({
      storage,
      includeModels: false,
      tinyAsr: null,
      fetchTimeoutMs: 250,
      downloadTimeoutMs: 200,
      downloadIdleTimeoutMs: 1200,
      fetchImpl: url => {
        if (url === `https://huggingface.co/api/models/${SENSEVOICE_GGUF_REPO}/tree/main?expand=true`) {
          return Promise.resolve(
            new Response(
              JSON.stringify([
                {
                  type: "file",
                  path: SENSEVOICE_FILE_NAME,
                  size: 1024,
                  lfs: { oid: newSvSha, size: 1024 },
                  lastCommit: { id: newCommit, date: "2026-09-01T00:00:00.000Z" },
                },
              ]),
              { status: 200 }
            )
          )
        }
        if (url === `https://huggingface.co/api/models/${SENSEVOICE_LICENSE_REPO}/tree/main?expand=true`) {
          return Promise.resolve(
            new Response(
              JSON.stringify([
                {
                  type: "file",
                  path: SENSEVOICE_LICENSE_FILE_NAME,
                  size: 10,
                  oid: "e".repeat(40),
                  lastCommit: { id: newCommit, date: "2026-09-01T00:00:00.000Z" },
                },
              ]),
              { status: 200 }
            )
          )
        }
        if (url === "https://huggingface.co/api/models?author=FunAudioLLM&search=SenseVoice") {
          return Promise.resolve(new Response(JSON.stringify([]), { status: 200 }))
        }
        if (url === "https://api.github.com/repos/rime/rime-wubi/commits/master") {
          return Promise.resolve(new Response(JSON.stringify({ sha: wubiSha2 }), { status: 200 }))
        }
        return Promise.resolve(new Response("not found", { status: 404 }))
      },
      downloadImpl: async (url, dest) => {
        if (url.includes(SENSEVOICE_GGUF_REPO)) {
          return downloadUrlToFile(`${baseUrl}/trickle-bin`, dest, {}, {
            totalTimeoutMs: 200,
            idleTimeoutMs: 1200,
          })
        }
        fs.writeFileSync(dest, Buffer.from(`zip:${url}`))
      },
      logger: { warn: msg => warnings2.push(msg) },
      now: () => "2026-12-29T03:00:00Z",
    })
    assert.ok(performance.now() - t3 < 1000, "stuck HF download must finish well under 1s")
    assert.ok(warnings2.some(w => w.includes("model:sensevoice-small") && /time|abort/i.test(w)))
    assert.deepEqual(m2.models[SENSEVOICE_MODEL_ID], m1.models[SENSEVOICE_MODEL_ID])
    assert.equal(m2.git["https://github.com/rime/rime-wubi"]?.commit, wubiSha2)
    const written2 = await storage.getJson(SCHEMES_MANIFEST_KEY)
    assert.equal(written2.generatedAt, "2026-12-29T03:00:00Z")
    assert.equal(written2.git["https://github.com/rime/rime-wubi"]?.commit, wubiSha2)
    assert.ok(performance.now() - testStart < 3000, "entire timeout test must finish under 3s")
  } finally {
    for (const timer of timers) clearTimeout(timer)
    for (const socket of sockets) socket.destroy()
    await new Promise(resolve => server.close(resolve))
    fs.rmSync(dir, { recursive: true, force: true })
  }
})

test("failed download removes temporary file immediately before run ends, and previous entry with missing or different format is not reused", async () => {
  const fixture = buildSenseVoiceGgufFixture({ marker: "format-check" })
  const commit = "7777777777777777777777777777777777777777"
  const licBuf = Buffer.from("# SenseVoiceSmall license\n", "utf8")
  const licSha = crypto.createHash("sha256").update(licBuf).digest("hex")
  const licOid = "8888888888888888888888888888888888888888"
  const licCommit = "9999999999999999999999999999999999999999"
  const svKey = `schemes/packages/models/${SENSEVOICE_MODEL_ID}/${fixture.sha256.slice(0, 12)}/${SENSEVOICE_FILE_NAME}`
  const licKey = `schemes/packages/models/${SENSEVOICE_MODEL_ID}/${fixture.sha256.slice(0, 12)}/${licOid.slice(0, 12)}/${SENSEVOICE_LICENSE_FILE_NAME}`
  const upstreamUrl = `https://huggingface.co/${SENSEVOICE_GGUF_REPO}/resolve/${commit}/${SENSEVOICE_FILE_NAME}`
  const licUrl = `https://huggingface.co/${SENSEVOICE_LICENSE_REPO}/resolve/${licCommit}/${SENSEVOICE_LICENSE_FILE_NAME}`

  const mockFetch = async url => {
    if (url === `https://huggingface.co/api/models/${SENSEVOICE_GGUF_REPO}/tree/main?expand=true`) {
      return new Response(
        JSON.stringify([
          {
            type: "file",
            path: SENSEVOICE_FILE_NAME,
            size: fixture.totalSize,
            lfs: { oid: fixture.sha256, size: fixture.totalSize },
            lastCommit: { id: commit, date: "2026-06-21T17:14:05.000Z" },
          },
        ]),
        { status: 200 }
      )
    }
    if (url === `https://huggingface.co/api/models/${SENSEVOICE_LICENSE_REPO}/tree/main?expand=true`) {
      return new Response(
        JSON.stringify([
          {
            type: "file",
            path: SENSEVOICE_LICENSE_FILE_NAME,
            size: licBuf.length,
            oid: licOid,
            lastCommit: { id: licCommit, date: "2026-12-24T17:03:30.000Z" },
          },
        ]),
        { status: 200 }
      )
    }
    if (url === "https://huggingface.co/api/models?author=FunAudioLLM&search=SenseVoice") {
      return new Response(JSON.stringify([]), { status: 200 })
    }
    return new Response("not found", { status: 404 })
  }

  // Part 1: failed download must remove its temporary file immediately (while tempDir still exists!)
  const storage1 = createMemoryStorage()
  let failedTempPath = null
  let dirExistedDuringWarn = null
  let fileExistedDuringWarn = null
  await syncSchemesCdn({
    storage: storage1,
    includeModels: false,
    tinyAsr: null,
    fetchImpl: mockFetch,
    downloadImpl: async (_url, dest) => {
      failedTempPath = dest
      fs.writeFileSync(dest, Buffer.from("partial-download-bytes"))
      throw new Error("simulated connection drop")
    },
    logger: {
      warn: msg => {
        if (msg.includes("model:sensevoice-small") && failedTempPath) {
          dirExistedDuringWarn = fs.existsSync(path.dirname(failedTempPath))
          fileExistedDuringWarn = fs.existsSync(failedTempPath)
        }
      },
    },
  })
  assert.ok(failedTempPath, "downloadImpl should have been invoked")
  assert.equal(dirExistedDuringWarn, true, "tempDir must still exist right after the failed step")
  assert.equal(
    fileExistedDuringWarn,
    false,
    "temporary file must already be deleted right after the failed download, before the run ends"
  )

  // Part 2: previous entry with missing format OR another format must NOT be reused
  for (const staleFormat of [undefined, "sensevoice-small-0"]) {
    const storage = createMemoryStorage()
    storage.objects.set(svKey, { size: fixture.totalSize, sha256: fixture.sha256 })
    storage.objects.set(licKey, { buffer: licBuf, size: licBuf.length, sha256: licSha })
    const prevEntry = {
      version: `2026-06-21-${fixture.sha256.slice(0, 8)}`,
      fileName: SENSEVOICE_FILE_NAME,
      source: upstreamUrl,
      key: svKey,
      url: `https://dl.keytao.rea.ink/${svKey}`,
      fallbackUrl: upstreamUrl,
      size: fixture.totalSize,
      sha256: fixture.sha256,
      ...(staleFormat !== undefined ? { format: staleFormat } : {}),
      license: {
        key: licKey,
        url: `https://dl.keytao.rea.ink/${licKey}`,
        size: licBuf.length,
        sha256: licSha,
        source: licUrl,
      },
      credit: SENSEVOICE_CREDIT,
    }
    await storage.putJson(SCHEMES_MANIFEST_KEY, {
      schemaVersion: 1,
      generatedAt: "2026-12-28T00:00:00Z",
      cdnBaseUrl: "https://dl.keytao.rea.ink",
      schemes: {},
      addons: {},
      models: { [SENSEVOICE_MODEL_ID]: prevEntry },
      git: {},
      mirrors: {},
    })

    let svDownloads = 0
    const next = await syncSchemesCdn({
      storage,
      includeModels: false,
      tinyAsr: null,
      fetchImpl: mockFetch,
      downloadImpl: async (url, dest) => {
        if (url.includes(SENSEVOICE_GGUF_REPO)) {
          svDownloads += 1
          fixture.writeToFile(dest)
          return
        }
        fs.writeFileSync(dest, licBuf)
      },
      logger: { warn() {} },
    })
    assert.equal(
      svDownloads,
      1,
      `previous entry with format=${JSON.stringify(staleFormat)} must not be reused`
    )
    assert.equal(next.models[SENSEVOICE_MODEL_ID].format, SENSEVOICE_SMALL_FORMAT)
  }
})

function assertReleasedAppManifestCompatibility(manifest) {
  const MAX_MANIFEST_BYTES = 2 * 1024 * 1024
  const serialized = `${JSON.stringify(manifest, null, 2)}\n`
  assert.ok(
    Buffer.byteLength(serialized, "utf8") <= MAX_MANIFEST_BYTES,
    `manifest exceeds ${MAX_MANIFEST_BYTES} bytes`
  )
  const isNonEmptyString = value => typeof value === "string" && value.trim().length > 0
  const isValidCdnUrl = value =>
    isNonEmptyString(value) && value.startsWith(`${manifest.cdnBaseUrl}/`)

  // v3.0.4: every entry in models must be a flat CdnModelEntry with string version & url.
  // v4.0.0-alpha.2: every model entry is a flat CdnEntry with valid CDN url, size > 0, 64-hex sha256.
  for (const [id, entry] of Object.entries(manifest.models || {})) {
    assert.equal(typeof entry, "object", `models.${id} must be an object`)
    assert.ok(entry !== null && !Array.isArray(entry), `models.${id} must not be null or array`)
    assert.ok(isNonEmptyString(entry.version), `models.${id} missing non-empty version (v3.0.4)`)
    assert.ok(isValidCdnUrl(entry.url), `models.${id} missing valid CDN url`)
    assert.equal(typeof entry.size, "number", `models.${id} size must be number`)
    assert.ok(entry.size > 0, `models.${id} size must be > 0`)
    assert.match(String(entry.sha256 || ""), /^[0-9a-f]{64}$/, `models.${id} sha256 must be 64-hex`)
  }
  for (const [id, entry] of Object.entries(manifest.schemes || {})) {
    assert.ok(isNonEmptyString(entry.version), `schemes.${id} missing non-empty version`)
    assert.ok(isValidCdnUrl(entry.url), `schemes.${id} missing valid CDN url`)
  }
  for (const [id, entry] of Object.entries(manifest.addons || {})) {
    assert.ok(isNonEmptyString(entry.version), `addons.${id} missing non-empty version`)
    if (id === "wanxiang") {
      for (const [variant, vEntry] of Object.entries(entry.variants || {})) {
        assert.ok(isValidCdnUrl(vEntry.url), `addons.wanxiang.variants.${variant} missing url`)
      }
    } else {
      assert.ok(isNonEmptyString(entry.source), `addons.${id} missing source (v3.0.4)`)
      assert.ok(isValidCdnUrl(entry.url), `addons.${id} missing valid CDN url`)
    }
  }
  for (const [repo, entry] of Object.entries(manifest.git || {})) {
    assert.ok(isNonEmptyString(entry.branch), `git.${repo} missing branch (v3.0.4)`)
    assert.ok(isNonEmptyString(entry.version), `git.${repo} missing version`)
    assert.ok(isValidCdnUrl(entry.url), `git.${repo} missing valid CDN url`)
  }
  for (const [upstream, entry] of Object.entries(manifest.mirrors || {})) {
    assert.ok(isValidCdnUrl(entry.url), `mirrors.${upstream} missing valid CDN url`)
  }
}

test("pinned tinyasr-packs table matches contract §3, produces v3.0.4 & v4.0.0-alpha.2 compatible manifest, and uses minimal requests when unchanged", async () => {
  assert.match(TINYASR_COMMIT, /^[0-9a-f]{40}$/)
  assert.match(TINYASR_MODELS_COMMIT, /^[0-9a-f]{40}$/)
  assert.match(TINYASR_MODELS_DATE, /^\d{4}-\d{2}-\d{2}$/)
  assert.equal(TINYASR_LICENSES.license.fileName, "LICENSE")
  assert.ok(TINYASR_LICENSES.license.size > 0)
  assert.match(TINYASR_LICENSES.license.sha256, /^[0-9a-f]{64}$/)
  assert.equal(TINYASR_LICENSES.licenseException.fileName, "LICENSE-EXCEPTION.md")
  assert.ok(TINYASR_LICENSES.licenseException.size > 0)
  assert.match(TINYASR_LICENSES.licenseException.sha256, /^[0-9a-f]{64}$/)

  const expectedIds = [
    "tinyasr-en-es-it-pt",
    "tinyasr-ja",
    "tinyasr-ko",
    "tinyasr-yue",
    "tinyasr-zh",
    "tinyasr-lid",
    "tinyasr-vad",
  ]
  assert.deepEqual(
    TINYASR_PACKS.map(p => p.id),
    expectedIds
  )
  for (const pack of TINYASR_PACKS) {
    assert.ok(Number.isSafeInteger(pack.packedSize) && pack.packedSize > 0, pack.id)
    assert.ok(Number.isSafeInteger(pack.unpackedSize) && pack.unpackedSize > pack.packedSize, pack.id)
    assert.match(pack.packedSha256, /^[0-9a-f]{64}$/, pack.id)
    assert.match(pack.unpackedSha256, /^[0-9a-f]{64}$/, pack.id)
    assert.ok(pack.fileName.endsWith(".gz"), pack.id)
    assert.equal(pack.remotePath, `models/${pack.fileName}`, pack.id)
    assert.ok(
      [TINYASR_PACK_FORMAT, TINYASR_LID_FORMAT, TINYASR_VAD_FORMAT].includes(pack.format),
      pack.id
    )
  }

  // Seed R2 storage with real pinned sizes & hashes (no downloads needed) and run default sync
  const storage = createMemoryStorage()
  for (const spec of [TINYASR_LICENSES.license, TINYASR_LICENSES.licenseException]) {
    const key = `schemes/packages/models/tinyasr/licenses/${spec.sha256.slice(0, 12)}/${spec.fileName}`
    storage.objects.set(key, { size: spec.size, sha256: spec.sha256 })
  }
  for (const pack of TINYASR_PACKS) {
    const key = `schemes/packages/models/${pack.id}/${pack.packedSha256.slice(0, 12)}/${pack.fileName}`
    storage.objects.set(key, { size: pack.packedSize, sha256: pack.packedSha256 })
  }

  let fetchCalls = 0
  let downloadCalls = 0
  const mockFetch = async url => {
    fetchCalls += 1
    if (url === `https://huggingface.co/api/models/${TINYASR_REPO}/tree/main?expand=true`) {
      return new Response(
        JSON.stringify([
          {
            type: "directory",
            path: "models",
            lastCommit: { id: TINYASR_MODELS_COMMIT, date: `${TINYASR_MODELS_DATE}T14:54:31.000Z` },
          },
        ]),
        { status: 200 }
      )
    }
    return new Response("not found", { status: 404 })
  }

  const manifest = await syncSchemesCdn({
    storage,
    includeModels: false,
    prebuiltSchemes: null,
    fetchImpl: mockFetch,
    downloadImpl: async url => {
      downloadCalls += 1
      throw new Error(`Unexpected download: ${url}`)
    },
    logger: { warn() {} },
    now: () => "2026-12-29T12:00:00Z",
  })

  assert.equal(Object.keys(manifest.models).length, 7)
  assertReleasedAppManifestCompatibility(manifest)

  const sharedLicKey = `schemes/packages/models/tinyasr/licenses/${TINYASR_LICENSES.license.sha256.slice(0, 12)}/LICENSE`
  const sharedExcKey = `schemes/packages/models/tinyasr/licenses/${TINYASR_LICENSES.licenseException.sha256.slice(0, 12)}/LICENSE-EXCEPTION.md`
  for (const pack of TINYASR_PACKS) {
    const entry = manifest.models[pack.id]
    assert.ok(entry, `missing ${pack.id}`)
    assert.equal(entry.version, `${TINYASR_MODELS_DATE}-${pack.packedSha256.slice(0, 8)}`)
    assert.equal(entry.fileName, pack.fileName)
    assert.equal(
      entry.source,
      `https://huggingface.co/${TINYASR_REPO}/resolve/${TINYASR_COMMIT}/${pack.remotePath}`
    )
    assert.equal(entry.fallbackUrl, entry.source)
    assert.equal(entry.size, pack.packedSize)
    assert.equal(entry.sha256, pack.packedSha256)
    assert.equal(entry.format, pack.format)
    assert.equal(entry.unpackedSize, pack.unpackedSize)
    assert.equal(entry.unpackedSha256, pack.unpackedSha256)
    assert.equal(entry.credit, TINYASR_CREDIT)
    assert.equal(entry.licenseFile.key, sharedLicKey)
    assert.equal(entry.licenseFile.url, `https://dl.keytao.rea.ink/${sharedLicKey}`)
    assert.equal(entry.licenseFile.size, TINYASR_LICENSES.license.size)
    assert.equal(entry.licenseFile.sha256, TINYASR_LICENSES.license.sha256)
    assert.equal(entry.licenseException.key, sharedExcKey)
    assert.equal(entry.licenseException.url, `https://dl.keytao.rea.ink/${sharedExcKey}`)
    assert.equal(entry.licenseException.size, TINYASR_LICENSES.licenseException.size)
    assert.equal(entry.licenseException.sha256, TINYASR_LICENSES.licenseException.sha256)
  }

  // Second run where nothing changed: 0 downloads, 0 uploads, 1 TinyASR HF fetch, 9 TinyASR R2 heads
  const headsBefore = storage.headObjectCalls
  const putsBefore = storage.putFileCalls
  const tinyAsrFetchesBefore = fetchCalls
  let tinyAsrDownloads = 0
  await syncSchemesCdn({
    storage,
    includeModels: false,
    prebuiltSchemes: null,
    fetchImpl: mockFetch,
    downloadImpl: async url => {
      if (url.includes(TINYASR_REPO)) tinyAsrDownloads += 1
      throw new Error(`Unexpected download: ${url}`)
    },
    logger: { warn() {} },
    now: () => "2026-12-29T13:00:00Z",
  })
  assert.equal(tinyAsrDownloads, 0)
  assert.equal(storage.putFileCalls, putsBefore)
  // 2 licenses + 7 models = 9 TinyASR headObject checks (plus 1 for dep:wanxiang-v17.0.0-base)
  assert.equal(storage.headObjectCalls - headsBefore, 9 + 1)
  assert.ok(fetchCalls > tinyAsrFetchesBefore)
})

test("TinyASR sync enforces application/gzip with no Content-Encoding, resumes cut-off runs, isolates one broken file, cleans up old commits after delay, and warns on newer upstream models/", async () => {
  // Verify Content-Type & no Content-Encoding at both inferContentType and aws CLI arg builder layers
  assert.equal(inferContentType("zh.tzf.gz"), "application/gzip")
  assert.equal(inferContentType("tinylid.bin.gz"), "application/gzip")
  assert.equal(inferContentType("silero_vad.onnx.gz"), "application/gzip")
  assert.equal(inferContentType("LICENSE"), "text/plain; charset=utf-8")
  assert.equal(inferContentType("LICENSE-EXCEPTION.md"), "text/markdown; charset=utf-8")
  const awsArgs = buildPutFileArgs(
    { bucket: "b", endpointUrl: "https://r2.example" },
    "schemes/packages/models/tinyasr-zh/1234567890ab/zh.tzf.gz",
    "/tmp/zh.tzf.gz",
    { contentType: inferContentType("zh.tzf.gz"), sha256: "a".repeat(64) }
  )
  const ctIndex = awsArgs.indexOf("--content-type")
  assert.ok(ctIndex >= 0 && awsArgs[ctIndex + 1] === "application/gzip")
  assert.ok(!awsArgs.includes("--content-encoding"), "aws s3 cp must never pass --content-encoding")

  const commitA = "a".repeat(40)
  const modelsCommitA = "1".repeat(40)
  const commitB = "b".repeat(40)
  const modelsCommitB = "2".repeat(40)
  const newerModelsCommit = "9".repeat(40)

  const fixA = buildTinyAsrFixtureSet({
    commit: commitA,
    modelsCommit: modelsCommitA,
    modelsDate: "2026-12-17",
    tag: "commitA",
  })
  const fixB = buildTinyAsrFixtureSet({
    commit: commitB,
    modelsCommit: modelsCommitB,
    modelsDate: "2026-12-29",
    tag: "commitB",
  })

  let activeFix = fixA
  let upstreamModelsCommit = modelsCommitA
  let failModelsTree = false
  let brokenPackId = null
  const downloadedUrls = []

  const mockFetch = async url => {
    if (url === `https://huggingface.co/api/models/${TINYASR_REPO}/tree/main?expand=true`) {
      if (failModelsTree) return new Response("unavailable", { status: 503 })
      return new Response(
        JSON.stringify([
          {
            type: "directory",
            path: "models",
            lastCommit: { id: upstreamModelsCommit, date: "2026-12-29T10:00:00.000Z" },
          },
        ]),
        { status: 200 }
      )
    }
    return new Response("not found", { status: 404 })
  }

  const mockDownload = async (url, dest) => {
    downloadedUrls.push(url)
    if (brokenPackId && url.includes(`/${brokenPackId.replace(/^tinyasr-/, "")}.tzf.gz`)) {
      fs.writeFileSync(dest, Buffer.from("broken-corrupt-pack-bytes"))
      return
    }
    const buf = activeFix.filesByUrl.get(url)
    if (!buf) throw new Error(`Unexpected URL: ${url}`)
    fs.writeFileSync(dest, buf)
  }

  // 1. Cut-off run: upload licenses + first 4 packs, then simulate 45-minute timeout kill before manifest write
  const storage = createMemoryStorage()
  const cutoffError = new Error("simulated 45m timeout kill")
  let tinyAsrPuts = 0
  const realPutFile = storage.putFile.bind(storage)
  const realPutJson = storage.putJson.bind(storage)
  let cutoffAfterPuts = 6 // 2 licenses + 4 packs
  storage.putFile = async (key, localPath, options) => {
    await realPutFile(key, localPath, options)
    if (key.includes("/tinyasr")) tinyAsrPuts += 1
  }
  storage.putJson = async (key, data) => {
    if (cutoffAfterPuts !== null) throw cutoffError
    return realPutJson(key, data)
  }

  // Simulate packs 5..7 not yet reached before cutoff by letting only first 4 packs succeed in run 1a
  let allowedPackDownloads = 4
  const run1aDownload = async (url, dest) => {
    if (url.includes("/models/")) {
      if (allowedPackDownloads <= 0) throw new Error("cut off before reaching pack")
      allowedPackDownloads -= 1
    }
    return mockDownload(url, dest)
  }
  await assert.rejects(
    syncSchemesCdn({
      storage,
      includeModels: false,
      tinyAsr: fixA.config,
      fetchImpl: mockFetch,
      downloadImpl: run1aDownload,
      logger: { warn() {} },
    }),
    /45m timeout kill/
  )
  assert.equal(storage.objects.has(SCHEMES_MANIFEST_KEY), false, "manifest was not written before cutoff")
  assert.equal(tinyAsrPuts, 6, "2 licenses + 4 packs uploaded before cutoff")

  // Run 1b (resume): must NOT re-download the 2 licenses or 4 already-uploaded packs!
  cutoffAfterPuts = null
  downloadedUrls.length = 0
  const putsBeforeResume = storage.putFileCalls
  const run1b = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: fixA.config,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T10:00:00Z",
  })
  const tinyAsrResumeDownloads = downloadedUrls.filter(u => u.includes(TINYASR_REPO))
  assert.equal(tinyAsrResumeDownloads.length, 3, "only the 3 remaining packs should be fetched on resume")
  assert.equal(
    storage.putFileCalls - putsBeforeResume,
    3,
    "only the 3 remaining packs should be uploaded on resume"
  )
  assert.equal(Object.keys(run1b.models).length, 7)
  assertReleasedAppManifestCompatibility(run1b)

  // Verify Content-Type and no Content-Encoding on all 7 uploaded .gz blobs and both licenses
  const licAKey = run1b.models["tinyasr-zh"].licenseFile.key
  const excAKey = run1b.models["tinyasr-zh"].licenseException.key
  assert.equal(storage.objects.get(licAKey)?.contentType, "text/plain; charset=utf-8")
  assert.equal(storage.objects.get(excAKey)?.contentType, "text/markdown; charset=utf-8")
  for (const pack of fixA.config.packs) {
    const entry = run1b.models[pack.id]
    const obj = storage.objects.get(entry.key)
    assert.ok(obj, `missing stored blob for ${pack.id}`)
    assert.equal(obj.contentType, "application/gzip", `${pack.id} must have application/gzip`)
    assert.equal(obj.contentEncoding, undefined, `${pack.id} must have no Content-Encoding`)
    assert.equal(entry.licenseFile.key, licAKey, "all entries share the single LICENSE object")
    assert.equal(entry.licenseException.key, excAKey, "all entries share the single LICENSE-EXCEPTION.md object")
  }
  const keysA = collectManifestKeys(run1b)
  assert.ok(keysA.has(licAKey), "collectManifestKeys includes license")
  assert.ok(keysA.has(excAKey), "collectManifestKeys includes licenseException")

  // 2. Unchanged run: zero TinyASR downloads or uploads, no upstream warning
  downloadedUrls.length = 0
  const putsBeforeNoop = storage.putFileCalls
  const noopWarnings = []
  await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: fixA.config,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn: msg => noopWarnings.push(msg) },
    now: () => "2026-12-29T11:00:00Z",
  })
  assert.equal(downloadedUrls.filter(u => u.includes(TINYASR_REPO)).length, 0)
  assert.equal(storage.putFileCalls, putsBeforeNoop)
  assert.ok(!noopWarnings.some(w => w.includes("TinyASR")), `unexpected warning: ${noopWarnings}`)

  // 3. One broken file on commit B: other 6 advance, broken one keeps commit A entry + old licenses stay
  activeFix = fixB
  upstreamModelsCommit = modelsCommitB
  brokenPackId = "tinyasr-zh"
  const brokenWarnings = []
  const runBroken = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: fixB.config,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn: msg => brokenWarnings.push(msg) },
    now: () => "2026-12-29T12:00:00Z",
  })
  brokenPackId = null
  assert.ok(brokenWarnings.some(w => w.includes("model:tinyasr-zh")), "broken pack must log warning")
  assert.deepEqual(
    runBroken.models["tinyasr-zh"],
    run1b.models["tinyasr-zh"],
    "broken pack preserves previous commit A entry"
  )
  for (const pack of fixB.config.packs.filter(p => p.id !== "tinyasr-zh")) {
    assert.equal(runBroken.models[pack.id].sha256, pack.packedSha256, `${pack.id} updated to commit B`)
  }
  assert.ok(storage.objects.has(run1b.models["tinyasr-zh"].key), "preserved commit A zh blob stays")
  assert.ok(storage.objects.has(licAKey), "commit A LICENSE stays while zh still names it")
  assert.ok(storage.objects.has(excAKey), "commit A LICENSE-EXCEPTION.md stays while zh still names it")

  // 4. Commit B heals completely: commit A zh + licenses stay for one more run (usual delay), then pruned on next run
  const runB2 = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: fixB.config,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T13:00:00Z",
  })
  const licBKey = runB2.models["tinyasr-zh"].licenseFile.key
  const excBKey = runB2.models["tinyasr-zh"].licenseException.key
  assert.notEqual(licBKey, licAKey)
  assert.notEqual(excBKey, excAKey)
  assert.equal(runB2.models["tinyasr-zh"].sha256, fixB.config.packs.find(p => p.id === "tinyasr-zh").packedSha256)
  // Usual 1-run delay: previous manifest (runBroken) still named commit A zh + commit A licenses
  assert.ok(storage.objects.has(run1b.models["tinyasr-zh"].key), "previous manifest zh stays for 1 run")
  assert.ok(storage.objects.has(licAKey), "previous manifest LICENSE stays for 1 run")
  assert.ok(storage.objects.has(excAKey), "previous manifest LICENSE-EXCEPTION.md stays for 1 run")
  // Commit A blobs that were already replaced in runBroken are now gone
  assert.ok(!storage.objects.has(run1b.models["tinyasr-ja"].key), "old commit A ja pruned after delay")
  assert.ok(!storage.objects.has(run1b.models["tinyasr-lid"].key), "old commit A lid pruned after delay")

  // Next run (unchanged commit B): commit A zh + commit A licenses are now pruned; all commit B files stay
  const runB3 = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: fixB.config,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T14:00:00Z",
  })
  assert.ok(!storage.objects.has(run1b.models["tinyasr-zh"].key), "old commit A zh deleted after delay")
  assert.ok(!storage.objects.has(licAKey), "old commit A LICENSE deleted after delay")
  assert.ok(!storage.objects.has(excAKey), "old commit A LICENSE-EXCEPTION.md deleted after delay")
  assert.ok(storage.objects.has(licBKey), "active commit B LICENSE must stay")
  assert.ok(storage.objects.has(excBKey), "active commit B LICENSE-EXCEPTION.md must stay")
  for (const pack of fixB.config.packs) {
    assert.ok(storage.objects.has(runB3.models[pack.id].key), `active ${pack.id} must stay`)
  }

  // 5. Upstream models/ has a newer commit: log warning, no failure, no automatic change
  upstreamModelsCommit = newerModelsCommit
  const newerWarnings = []
  const runWarn = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: fixB.config,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn: msg => newerWarnings.push(msg) },
    now: () => "2026-12-29T15:00:00Z",
  })
  assert.ok(
    newerWarnings.some(
      w => w.includes("models/") && w.includes(newerModelsCommit.slice(0, 12))
    ),
    `expected newer models/ commit warning, got: ${JSON.stringify(newerWarnings)}`
  )
  assert.deepEqual(runWarn.models, runB3.models, "newer upstream commit must not auto-change entries")

  // 6. Upstream discovery HTTP 503: no warning, no failure
  failModelsTree = true
  const errWarnings = []
  await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: fixB.config,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn: msg => errWarnings.push(msg) },
    now: () => "2026-12-29T16:00:00Z",
  })
  assert.ok(!errWarnings.some(w => w.includes("TinyASR")), "discovery failure changes nothing")
})

test("TinyASR catches at least four injected faults before uploading anything", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-tinyasr-faults-"))
  try {
    const validUnpacked = Buffer.from("TZF\x01valid-pack-body", "utf8")
    const validPacked = zlib.gzipSync(validUnpacked)
    const validSpec = {
      id: "tinyasr-zh",
      fileName: "zh.tzf.gz",
      remotePath: "models/zh.tzf.gz",
      format: TINYASR_PACK_FORMAT,
      packedSize: validPacked.length,
      packedSha256: sha256Buf(validPacked),
      unpackedSize: validUnpacked.length,
      unpackedSha256: sha256Buf(validUnpacked),
    }

    // Sanity check: valid file passes
    const validPath = path.join(dir, "valid.tzf.gz")
    fs.writeFileSync(validPath, validPacked)
    const okCheck = await verifyTinyAsrGzipFile(validPath, validSpec)
    assert.equal(okCheck.ok, true)

    // Fault 1: packed SHA-256 mismatch (same byte length, 1 bit flipped)
    const flipped = Buffer.from(validPacked)
    flipped[flipped.length - 1] ^= 0x01
    const flippedPath = path.join(dir, "flipped.tzf.gz")
    fs.writeFileSync(flippedPath, flipped)
    const fault1 = await verifyTinyAsrGzipFile(flippedPath, validSpec)
    assert.equal(fault1.ok, false, "Fault 1 (packed sha256/crc mismatch) must be caught")

    // Fault 2: corrupt / truncated gzip stream
    const corruptGz = validPacked.subarray(0, Math.floor(validPacked.length / 2))
    const corruptPath = path.join(dir, "corrupt.tzf.gz")
    fs.writeFileSync(corruptPath, corruptGz)
    const fault2 = await verifyTinyAsrGzipFile(corruptPath, {
      ...validSpec,
      packedSize: corruptGz.length,
      packedSha256: sha256Buf(corruptGz),
    })
    assert.equal(fault2.ok, false, "Fault 2 (truncated gzip) must be caught")

    // Fault 3: pack missing "TZF" magic header
    const badMagicUnpacked = Buffer.from("NOPE-not-tzf-body", "utf8")
    const badMagicPacked = zlib.gzipSync(badMagicUnpacked)
    const badMagicPath = path.join(dir, "bad-magic.tzf.gz")
    fs.writeFileSync(badMagicPath, badMagicPacked)
    const fault3 = await verifyTinyAsrGzipFile(badMagicPath, {
      ...validSpec,
      packedSize: badMagicPacked.length,
      packedSha256: sha256Buf(badMagicPacked),
      unpackedSize: badMagicUnpacked.length,
      unpackedSha256: sha256Buf(badMagicUnpacked),
    })
    assert.equal(fault3.ok, false, "Fault 3 (missing TZF magic) must be caught")
    assert.ok(fault3.diffs.some(d => d.includes("pack magic")), JSON.stringify(fault3.diffs))

    // Fault 4: unpacked SHA-256 mismatch despite matching packed hash in a poisoned config
    const fault4 = await verifyTinyAsrGzipFile(validPath, {
      ...validSpec,
      unpackedSha256: "0".repeat(64),
    })
    assert.equal(fault4.ok, false, "Fault 4 (unpacked sha256 mismatch) must be caught")
    assert.ok(fault4.diffs.some(d => d.includes("unpacked sha256")), JSON.stringify(fault4.diffs))

    // Fault 5: Content-Encoding injection rejected by buildPutFileArgs
    assert.throws(
      () =>
        buildPutFileArgs(
          { bucket: "b", endpointUrl: "https://r2.example" },
          "schemes/packages/models/tinyasr-zh/1234567890ab/zh.tzf.gz",
          validPath,
          { contentType: "application/gzip", contentEncoding: "gzip" }
        ),
      /Content-Encoding/
    )

    // Fault 6: end-to-end sync rejects poisoned pack (Fault 3) and corrupted license without uploading
    const storage = createMemoryStorage()
    const licBuf = Buffer.from("GPL-3.0\n", "utf8")
    const excBuf = Buffer.from("Exception\n", "utf8")
    const baseCfg = {
      repo: TINYASR_REPO,
      commit: "c".repeat(40),
      modelsCommit: "d".repeat(40),
      modelsDate: "2026-12-17",
      licenses: {
        license: { fileName: "LICENSE", size: licBuf.length, sha256: sha256Buf(licBuf) },
        licenseException: {
          fileName: "LICENSE-EXCEPTION.md",
          size: excBuf.length,
          sha256: sha256Buf(excBuf),
        },
      },
      packs: [
        {
          ...validSpec,
          packedSize: badMagicPacked.length,
          packedSha256: sha256Buf(badMagicPacked),
          unpackedSize: badMagicUnpacked.length,
          unpackedSha256: sha256Buf(badMagicUnpacked),
        },
      ],
      credit: TINYASR_CREDIT,
    }
    let lastTemp = null
    const warnings = []
    const res = await syncSchemesCdn({
      storage,
      includeModels: false,
      tinyAsr: baseCfg,
      fetchImpl: async () => new Response("not found", { status: 404 }),
      downloadImpl: async (url, dest) => {
        if (url.endsWith("/LICENSE")) fs.writeFileSync(dest, licBuf)
        else if (url.endsWith("/LICENSE-EXCEPTION.md")) fs.writeFileSync(dest, excBuf)
        else if (url.endsWith("/zh.tzf.gz")) {
          lastTemp = dest
          fs.writeFileSync(dest, badMagicPacked)
        } else {
          throw new Error(`Unexpected URL: ${url}`)
        }
      },
      logger: { warn: msg => warnings.push(msg) },
    })
    assert.equal(res.models["tinyasr-zh"], undefined, "bad-magic pack must not be published")
    assert.ok(
      warnings.some(w => w.includes("model:tinyasr-zh") && w.includes("pack magic")),
      JSON.stringify(warnings)
    )
    assert.ok(lastTemp && !fs.existsSync(lastTemp), "rejected temp file must be deleted")

    // Corrupted license file blocks publishing packs
    const storage2 = createMemoryStorage()
    const licWarnings = []
    const res2 = await syncSchemesCdn({
      storage: storage2,
      includeModels: false,
      tinyAsr: { ...baseCfg, packs: [validSpec] },
      fetchImpl: async () => new Response("not found", { status: 404 }),
      downloadImpl: async (url, dest) => {
        if (url.endsWith("/LICENSE")) fs.writeFileSync(dest, licBuf)
        else if (url.endsWith("/LICENSE-EXCEPTION.md")) fs.writeFileSync(dest, Buffer.from("tampered"))
        else fs.writeFileSync(dest, validPacked)
      },
      logger: { warn: msg => licWarnings.push(msg) },
    })
    assert.equal(res2.models["tinyasr-zh"], undefined, "bad license must block publishing packs")
    assert.ok(
      licWarnings.some(w => w.includes("model:tinyasr:licenses")),
      JSON.stringify(licWarnings)
    )
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
})

function buildTestZipBuffer(files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-zip-fixture-"))
  try {
    const src = path.join(dir, "src")
    const out = path.join(dir, "out.zip")
    for (const [rel, content] of Object.entries(files)) {
      const target = path.join(src, rel)
      fs.mkdirSync(path.dirname(target), { recursive: true })
      fs.writeFileSync(target, content)
    }
    execFileSync("zip", ["-q", "-r", out, "."], { cwd: src })
    return fs.readFileSync(out)
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}

function readZipFileWithUnzip(zipBuffer, entryPath) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-zip-read-"))
  try {
    const zipFile = path.join(dir, "archive.zip")
    fs.writeFileSync(zipFile, zipBuffer)
    return execFileSync("unzip", ["-p", zipFile, entryPath], {
      encoding: "utf8",
      maxBuffer: 16 * 1024 * 1024,
    })
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
}

// Exact file lists from the 5 real pinned upstream archives so a wrong path in
// prebuilt-schemes.mjs immediately fails tests.
const REAL_PINNED_ARCHIVE_FILES = {
  kagiroiMain: [
    ".github/workflows/build.yml", ".github/workflows/test.yml", ".gitignore", "LICENSE",
    "Makefile", "README-zh-hans.md", "README.md", "default.yaml", "kagiroi.dict.yaml",
    "kagiroi.ico", "kagiroi.manual.dict.yaml", "kagiroi.mozc.dict.yaml",
    "kagiroi.nico.dict.yaml", "kagiroi.schema.yaml", "kagiroi.yaml",
    "kagiroi_ansikana.dict.yaml", "kagiroi_ansikana.schema.yaml", "kagiroi_custom_phrases.txt",
    "kagiroi_kanji.dict.yaml", "kagiroi_kanji.schema.yaml", "kagiroi_kaomoji.dict.yaml",
    "kagiroi_matrix.dict.yaml", "kagiroi_matrix.schema.yaml", "kagiroi_romaji.dict.yaml",
    "kagiroi_romaji.schema.yaml", "kagiroi_symbols.dict.yaml", "kagiroi_szromaji.dict.yaml",
    "kagiroi_szromaji.schema.yaml", "key_bindings.yaml", "lua/kagiroi/dic/kagiroi_id.def",
    "lua/kagiroi/dic/lex_excluded.csv", "lua/kagiroi/dic/matrix_custom.def",
    "lua/kagiroi/kagiroi.lua", "lua/kagiroi/kagiroi_kana_speller.lua",
    "lua/kagiroi/kagiroi_translator.lua", "lua/kagiroi/kagiroi_viterbi.lua",
    "lua/kagiroi/lru.lua", "lua/kagiroi/priority_queue.lua", "lua/kagiroi/segmenter.lua",
    "misc/example.png", "opencc/kagiroi_emoji.json", "opencc/kagiroi_emoji.txt",
    "opencc/kagiroi_h2k.json", "opencc/kagiroi_h2k.txt", "opencc/kagiroi_h2kh.json",
    "opencc/kagiroi_k2kh.txt", "punctuation.yaml", "pyproject.toml", "recipe.toml",
    "recipe.yaml", "tests/kagiroi.test.yaml", "tools/convert_jisho.py",
    "tools/convert_mozc_dictionary.py", "tools/filter_nico_dictionary.py",
    "tools/gen_segmenter_code_lua.py", "tools/generate_matrix_def.py",
    "tools/prefix_suffix_penalty.py", "uv.lock",
  ],
  kagiroiFlick: [
    ".github/workflows/commit-ci.yml", ".gitignore", "LICENSE", "Makefile",
    "README-zh-hans.md", "README.md", "default.yaml", "kagiroi.dict.yaml", "kagiroi.ico",
    "kagiroi.schema.yaml", "kagiroi.yaml", "kagiroi_ansikana.dict.yaml",
    "kagiroi_ansikana.schema.yaml", "kagiroi_flick.dict.yaml", "kagiroi_flick.schema.yaml",
    "kagiroi_kanji.dict.yaml", "kagiroi_kanji.schema.yaml", "kagiroi_romaji.dict.yaml",
    "kagiroi_romaji.schema.yaml", "kagiroi_szromaji.dict.yaml", "kagiroi_szromaji.schema.yaml",
    "key_bindings.yaml", "lua/kagiroi/dic.userdb/CURRENT", "lua/kagiroi/dic.userdb/000153.ldb",
    "lua/kagiroi/dic/lex_excluded.csv", "lua/kagiroi/dic/lex_manual.csv",
    "lua/kagiroi/dic/matrix_custom.def", "lua/kagiroi/kagiroi.lua",
    "lua/kagiroi/kagiroi_dict.lua", "lua/kagiroi/kagiroi_flick_speller.lua",
    "lua/kagiroi/kagiroi_kana_speller.lua", "lua/kagiroi/kagiroi_translator.lua",
    "lua/kagiroi/kagiroi_viterbi.lua", "lua/kagiroi/lru.lua",
    "lua/kagiroi/priority_queue.lua", "lua/kagiroi/segmenter.lua", "misc/example.png",
    "opencc/kagiroi_h2k.json", "opencc/kagiroi_h2k.txt", "opencc/kagiroi_h2kh.json",
    "opencc/kagiroi_k2kh.txt", "poetry.lock", "punctuation.yaml", "pyproject.toml",
    "recipe.yaml", "tests/kagiroi.test.yaml", "tools/convert_jisho.py",
    "tools/filter_nico_dictionary.py", "tools/gen_segmenter_code_lua.py",
    "tools/generate_matrix_def.py", "tools/prefix_suffix_penalty.py",
  ],
  jaroomaji: [
    ".github/workflows/AutoUpdate.yml", "LICENSE", "README.md",
    "dict_tools/ConvertJmDict.py", "dict_tools/ConvertKanjiDic2.py",
    "dict_tools/ConvertMozcDict.py", "dict_tools/ConvertMozcEmojiDict.py",
    "dict_tools/CreateUserDict.py", "dict_tools/README.md", "dict_tools/convcommon.py",
    "dict_tools/convrules.py", "dict_tools/user_dict.tsv", "img4md/demo.gif",
    "jaroomaji.dict.yaml", "jaroomaji.jmdict.dict.yaml", "jaroomaji.kana_kigou.dict.yaml",
    "jaroomaji.kanjidic2.dict.yaml", "jaroomaji.mozc.dict.yaml",
    "jaroomaji.mozcemoji.dict.yaml", "jaroomaji.schema.yaml", "jaroomaji.user.dict.yaml",
  ],
  bopomofo: [
    "AUTHORS", "LICENSE", "README.md", "bopomofo.schema.yaml",
    "bopomofo_express.schema.yaml", "bopomofo_tw.schema.yaml",
    "detenele.schema.yaml", "zhuyin.yaml",
  ],
  terraPinyin: [
    "AUTHORS", "LICENSE", "README.md", "terra_pinyin.dict.yaml",
    "terra_pinyin.schema.yaml", "terra_pinyin_12345.schema.yaml",
  ],
}

function buildMockArchiveFromFileList(prefix, fileList, overrides) {
  const entries = {}
  for (const rel of fileList) {
    entries[`${prefix}/${rel}`] = overrides[rel] ?? `# stub ${rel}\n`
  }
  return buildTestZipBuffer(entries)
}

// The upstream lines that the real patch expects, at their line numbers.
function patchedFileFixtures(patchPath) {
  const files = {}
  let lines
  for (const line of fs.readFileSync(patchPath, "utf8").split("\n")) {
    const file = line.match(/^--- a\/(.+)$/)
    const hunk = line.match(/^@@ -(\d+)/)
    if (file) lines = files[file[1]] = []
    else if (hunk) while (lines.length < Number(hunk[1]) - 1) lines.push(`-- line ${lines.length + 1}`)
    else if (lines && /^[ -]/.test(line)) lines.push(line.slice(1))
  }
  return Object.fromEntries(Object.entries(files).map(([name, text]) => [name, `${text.join("\n")}\n`]))
}

test("prebuilt kagiroi, jaroomaji, and bopomofo packages collect licenses, bind librime major.minor, publish corresponding sources, stay deterministic, and preserve older librime entries", async () => {
  const librimeVersion = readPinnedLibrimeVersion()
  const majorMinor = librimeMajorMinor(librimeVersion)
  assert.match(librimeVersion, /^\d+\.\d+\.\d+/)

  const specs = buildPrebuiltSchemeSpecs({ librimeVersion })
  const rimePkgHash = computePackagingHash({ includeLibrime: true, librimeVersion })
  const plainPkgHash = computePackagingHash({ includeLibrime: false, librimeVersion })
  assert.equal(specs.kagiroi.commit, PINNED_SCHEME_SOURCES.kagiroi.commit)
  assert.equal(specs.kagiroi.flickCommit, PINNED_SCHEME_SOURCES.kagiroi.flickCommit)
  assert.equal(specs.kagiroi.manifestId, `kagiroi@${majorMinor}`)
  assert.equal(specs.jaroomaji.manifestId, `jaroomaji@${majorMinor}`)
  assert.equal(specs.bopomofo.manifestId, "bopomofo")
  assert.ok(specs.kagiroi.key.includes(`rime${librimeVersion}-${rimePkgHash}`))
  assert.ok(specs.jaroomaji.key.includes(`rime${librimeVersion}-${rimePkgHash}`))
  assert.ok(specs.bopomofo.key.includes(`-${plainPkgHash}/bopomofo.zip`))
  assert.ok(specs.kagiroi.sourceKey.endsWith("/kagiroi-source.zip"))
  assert.ok(specs.jaroomaji.sourceKey.endsWith("/jaroomaji-source.zip"))
  assert.ok(specs.bopomofo.sourceKey.endsWith("/bopomofo-source.zip"))
  assert.match(FIXED_KAGIROI_FLICK_DICT, /^に\tw$/m)
  assert.match(FIXED_KAGIROI_FLICK_DICT, /^っ\tつ\^$/m)
  assert.match(FIXED_KAGIROI_FLICK_DICT, /^で\tて\^$/m)

  const kagiroiFixtures = patchedFileFixtures(KAGIROI_PATCH_PATH)
  const kagMainZip = buildMockArchiveFromFileList(
    `rime-kagiroi-${specs.kagiroi.commit}`,
    REAL_PINNED_ARCHIVE_FILES.kagiroiMain,
    {
      LICENSE: "GNU GENERAL PUBLIC LICENSE Version 3\nIPAdic NAIST ICOT Okinawa\n",
      "kagiroi.schema.yaml": [
        "schema:",
        "  schema_id: kagiroi",
        "  name: カギロイ",
        "  dependencies:",
        "    - kagiroi_romaji",
        "    - kagiroi_kanji",
        "    - kagiroi_ansikana",
        "    - kagiroi_szromaji",
        "    - kagiroi_matrix",
        "    # - moran",
        "",
        "switches:",
        "  - name: ascii_mode",
        "    reset: 0",
        "",
      ].join("\n"),
      "kagiroi.dict.yaml": "# Dictionary for kagiroi\n---\nname: kagiroi\n...\n",
      "kagiroi.mozc.dict.yaml": "# license: see LICENSE\n# Dictionary mozc\n---\nname: kagiroi.mozc\n...\n",
      "kagiroi.nico.dict.yaml": "# source: https://tkido.com/blog/1019.html\n# Dictionary ニコニコ大百科\n---\nname: kagiroi.nico\n...\n",
      "kagiroi.manual.dict.yaml": "# license: GPLv3\n---\nname: kagiroi.manual\n...\n",
      "kagiroi_kanji.dict.yaml": "# license: BSD-3-Clause\n# Copyright 2010-2018 Google Inc.\n---\nname: kagiroi_kanji\n...\n",
      "kagiroi_kaomoji.dict.yaml": "# encoding: utf-8\n---\nname: kagiroi_kaomoji\n...\n",
      "kagiroi_symbols.dict.yaml": "# license: BSD-3-Clause\n# Copyright 2010-2018 Google Inc.\n---\nname: kagiroi_symbols\n...\n",
      "kagiroi_romaji.dict.yaml": "# license: public domain\n---\nname: kagiroi_romaji\n...\n",
      "kagiroi_matrix.dict.yaml": "# Connection data from mozc\n---\nname: kagiroi_matrix\n...\n",
      "kagiroi_kanji.schema.yaml": "schema:\n  schema_id: kagiroi_kanji\n",
      "kagiroi_romaji.schema.yaml": "schema:\n  schema_id: kagiroi_romaji\n",
      "kagiroi_matrix.schema.yaml": "schema:\n  schema_id: kagiroi_matrix\n",
      "kagiroi_custom_phrases.txt": "# phrases\n",
      ...kagiroiFixtures,
      "opencc/kagiroi_h2k.json": "{}\n",
    }
  )
  const kagFlickZip = buildMockArchiveFromFileList(
    `rime-kagiroi-${specs.kagiroi.flickCommit}`,
    REAL_PINNED_ARCHIVE_FILES.kagiroiFlick,
    {
      "kagiroi_flick.schema.yaml": [
        "schema:",
        "  schema_id: kagiroi_flick",
        "  name: カギロイ~フリック",
        "  dependencies:",
        "    - kagiroi_kanji",
        "",
        "recognizer:",
        "  import_preset: default",
        "",
      ].join("\n"),
      "kagiroi_flick.dict.yaml": "corrupted upstream\n",
      ...kagiroiFixtures,
    }
  )
  const jarZip = buildMockArchiveFromFileList(
    `rime-jaroomaji-${specs.jaroomaji.commit}`,
    REAL_PINNED_ARCHIVE_FILES.jaroomaji,
    {
      LICENSE: "Apache License Version 2.0\nCopyright 2023 lazy fox chan\n",
      "jaroomaji.schema.yaml": [
        "schema:",
        "  schema_id: jaroomaji",
        "  name: 日本語ローマ字",
        "switches:",
        "  - name: ascii_mode",
        "    states: [ あ, A ]",
        "    reset: 1  # default ascii",
        "",
      ].join("\n"),
      "jaroomaji.dict.yaml": "# jaroomaji\n---\nname: jaroomaji\n...\n",
      "jaroomaji.jmdict.dict.yaml": "# Converted from JMdict\n# https://www.edrdg.org/edrdg/licence.html\n# https://creativecommons.org/licenses/by-sa/4.0/\n---\n",
      "jaroomaji.kana_kigou.dict.yaml": "# kana_kigou\n---\n",
      "jaroomaji.kanjidic2.dict.yaml": "# Converted from KANJIDIC2\n# https://www.edrdg.org/edrdg/licence.html\n---\n",
      "jaroomaji.mozc.dict.yaml": "## Copyright 2010-2018, Google Inc.\n## Nara Institute of Science and Technology\n## NO WARRANTY\n---\n",
      "jaroomaji.mozcemoji.dict.yaml": "## Copyright 2010-2018, Google Inc.\n---\n",
      "jaroomaji.user.dict.yaml": "# user dict\n---\n",
    }
  )
  const bopZip = buildMockArchiveFromFileList(
    `rime-bopomofo-${specs.bopomofo.commit}`,
    REAL_PINNED_ARCHIVE_FILES.bopomofo,
    {
      LICENSE: "GNU LESSER GENERAL PUBLIC LICENSE Version 3\n",
      AUTHORS: "Gong Chen <chen.sst@gmail.com> : (LGPL)\n  bopomofo*.schema.yaml\n",
      "bopomofo.schema.yaml": "schema:\n  schema_id: bopomofo\n",
      "bopomofo_tw.schema.yaml": "schema:\n  schema_id: bopomofo_tw\n",
      "bopomofo_express.schema.yaml": "schema:\n  schema_id: bopomofo_express\n",
      "detenele.schema.yaml": "schema:\n  schema_id: detenele\n",
      "zhuyin.yaml": "zhuyin: {}\n",
    }
  )
  const terraZip = buildMockArchiveFromFileList(
    `rime-terra-pinyin-${specs.bopomofo.terraCommit}`,
    REAL_PINNED_ARCHIVE_FILES.terraPinyin,
    {
      LICENSE: "GNU LESSER GENERAL PUBLIC LICENSE Version 3\n",
      AUTHORS: "Gong Chen, Kunki Chiu : (LGPL)\nrefined data from Chewing (LGPL), opencc (Apache License version 2), Android Pinyin IME (Apache License version 2) and moedict.tw (CC0 1.0)\n",
      "terra_pinyin.schema.yaml": "schema:\n  schema_id: terra_pinyin\n",
      "terra_pinyin.dict.yaml": "# referenced works: CC-CEDICT\n# http://creativecommons.org/licenses/by-sa/3.0/\n---\nname: terra_pinyin\n...\n",
    }
  )

  let deployCalls = 0
  let verifyCalls = 0
  const fakeDeploy = async ({ userDir, verify }) => {
    if (verify) {
      verifyCalls += 1
      return
    }
    deployCalls += 1
    const buildDir = path.join(userDir, "build")
    fs.mkdirSync(buildDir, { recursive: true })
    if (fs.existsSync(path.join(userDir, "kagiroi.dict.yaml"))) {
      const flickDict = fs.readFileSync(path.join(userDir, "kagiroi_flick.dict.yaml"), "utf8")
      assert.match(flickDict, /^に\tw$/m)
      assert.ok(fs.existsSync(path.join(userDir, "lua/kagiroi/kagiroi_flick_speller.lua")))
      for (const stem of ["kagiroi", "kagiroi_kanji", "kagiroi_romaji", "kagiroi_flick", "kagiroi_matrix"]) {
        for (const ext of ["table.bin", "prism.bin", "reverse.bin"]) {
          fs.writeFileSync(path.join(buildDir, `${stem}.${ext}`), `bin:${stem}.${ext}`)
        }
      }
    } else if (fs.existsSync(path.join(userDir, "jaroomaji.dict.yaml"))) {
      for (const ext of ["table.bin", "prism.bin", "reverse.bin"]) {
        fs.writeFileSync(path.join(buildDir, `jaroomaji.${ext}`), `bin:jaroomaji.${ext}`)
      }
    }
  }

  let downloadCalls = 0
  const mockDownload = async (url, dest) => {
    if (url === specs.kagiroi.upstreamUrl) { downloadCalls += 1; fs.writeFileSync(dest, kagMainZip) }
    else if (url === specs.kagiroi.flickUpstreamUrl) { downloadCalls += 1; fs.writeFileSync(dest, kagFlickZip) }
    else if (url === specs.jaroomaji.upstreamUrl) { downloadCalls += 1; fs.writeFileSync(dest, jarZip) }
    else if (url === specs.bopomofo.upstreamUrl) { downloadCalls += 1; fs.writeFileSync(dest, bopZip) }
    else if (url === specs.bopomofo.terraUpstreamUrl) { downloadCalls += 1; fs.writeFileSync(dest, terraZip) }
    else throw new Error(`Unexpected download URL: ${url}`)
  }

  const storage = createMemoryStorage()
  assert.deepEqual(
    await prebuiltPackagesNeedingLibrime({ storage, previousManifest: {}, librimeVersion }),
    [specs.kagiroi.manifestId, specs.jaroomaji.manifestId]
  )

  const run1 = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    prebuiltSchemes: specs,
    deployRimeImpl: fakeDeploy,
    fetchImpl: async () => new Response("not found", { status: 404 }),
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-30T01:00:00Z",
  })

  assertReleasedAppManifestCompatibility(run1)
  assert.equal(deployCalls, 2)
  assert.equal(verifyCalls, 4)
  assert.equal(downloadCalls, 5)
  const kagId = specs.kagiroi.manifestId
  const jarId = specs.jaroomaji.manifestId
  assert.equal(run1.addons.kagiroi, undefined, "kagiroi must be keyed under kagiroi@<major.minor>")
  assert.equal(run1.addons.jaroomaji, undefined, "jaroomaji must be keyed under jaroomaji@<major.minor>")
  assert.equal(run1.addons[kagId].version, specs.kagiroi.version)
  assert.equal(run1.addons[kagId].librimeVersion, librimeVersion)
  assert.equal(run1.addons[kagId].license, "GPL-3.0-only")
  assert.equal(run1.addons[kagId].commits.main, specs.kagiroi.commit)
  assert.equal(run1.addons[kagId].commits.flick, specs.kagiroi.flickCommit)
  assert.equal(run1.addons[kagId].correspondingSource.key, specs.kagiroi.sourceKey)
  assert.equal(run1.addons[jarId].version, specs.jaroomaji.version)
  assert.equal(run1.addons[jarId].license, "Apache-2.0")
  assert.equal(run1.addons[jarId].correspondingSource.key, specs.jaroomaji.sourceKey)
  assert.equal(run1.addons.bopomofo.version, specs.bopomofo.version)
  assert.equal(run1.addons.bopomofo.license, "LGPL-3.0-only")
  assert.equal(run1.addons.bopomofo.correspondingSource.key, specs.bopomofo.sourceKey)

  const keys = collectManifestKeys(run1)
  for (const k of [
    specs.kagiroi.key, specs.kagiroi.sourceKey,
    specs.jaroomaji.key, specs.jaroomaji.sourceKey,
    specs.bopomofo.key, specs.bopomofo.sourceKey,
  ]) {
    assert.ok(keys.has(k), `collectManifestKeys missing ${k}`)
  }

  // Inspect kagiroi zip contents: zero *.custom.yaml, patched schemas, complete notices
  const kagBuf = storage.objects.get(specs.kagiroi.key).buffer
  const kagEntries = listZipEntriesWithUnzip(kagBuf)
  for (const forbidden of FORBIDDEN_SHARED_FILES) {
    assert.ok(!kagEntries.includes(forbidden), `kagiroi must not contain ${forbidden}`)
  }
  assert.ok(!kagEntries.some(e => e.endsWith(".dict.yaml")), "kagiroi must omit *.dict.yaml")
  assert.ok(!kagEntries.some(e => e.endsWith(".custom.yaml")), "kagiroi must ship no *.custom.yaml")
  assert.ok(!kagEntries.includes("build/kagiroi_matrix.table.bin"))
  assert.ok(!kagEntries.includes("build/kagiroi_matrix.prism.bin"))
  assert.ok(!kagEntries.includes("kagiroi_ansikana.schema.yaml"))
  assert.ok(kagEntries.includes("LICENSE"))
  assert.ok(kagEntries.includes("MOZC-LICENSE.txt"))
  assert.ok(kagEntries.includes("NOTICE.txt"))
  assert.ok(kagEntries.includes("SOURCE.txt"))
  assert.ok(kagEntries.includes("lua/kagiroi/kagiroi_flick_speller.lua"))
  assert.ok(kagEntries.includes("opencc/kagiroi_h2k.json"))
  assert.ok(kagEntries.includes("build/kagiroi.table.bin"))
  assert.ok(kagEntries.includes("build/kagiroi_flick.table.bin"))
  assert.ok(kagEntries.includes("build/kagiroi_matrix.reverse.bin"))
  const kagNotice = readZipFileWithUnzip(kagBuf, "NOTICE.txt")
  assert.ok(kagNotice.includes(KEYTAO_MODIFICATION_DATE))
  assert.ok(kagNotice.includes("https://tkido.com/blog/1019.html"))
  assert.ok(kagNotice.includes("Copyright 2010-2018 Google Inc."))
  assert.ok(kagNotice.includes("license: GPLv3"))
  const kagSourceTxt = readZipFileWithUnzip(kagBuf, "SOURCE.txt")
  assert.ok(kagSourceTxt.includes(specs.kagiroi.sourceKey))
  const kagSchema = readZipFileWithUnzip(kagBuf, "kagiroi.schema.yaml")
  assert.ok(!kagSchema.includes("kagiroi_matrix"))
  assert.ok(kagSchema.includes("kagiroi_romaji"))
  assert.ok(readZipFileWithUnzip(kagBuf, "kagiroi.yaml").includes("accept: minus, send: minus"))
  assert.ok(readZipFileWithUnzip(kagBuf, "lua/kagiroi/kagiroi_viterbi.lua").includes("clear_lattice"))
  assert.ok(readZipFileWithUnzip(kagBuf, "lua/kagiroi/kagiroi_flick_speller.lua").includes("lru.new(256)"))
  const kagFlickSchema = readZipFileWithUnzip(kagBuf, "kagiroi_flick.schema.yaml")
  assert.ok(kagFlickSchema.includes('uppercase: ""'))
  assert.ok(kagFlickSchema.includes("- kagiroi\n"))
  const kagSrcEntries = listZipEntriesWithUnzip(storage.objects.get(specs.kagiroi.sourceKey).buffer)
  assert.ok(kagSrcEntries.includes(`upstream/rime-kagiroi-${specs.kagiroi.commit}.zip`))
  assert.ok(kagSrcEntries.includes(`upstream/rime-kagiroi-flick-${specs.kagiroi.flickCommit}.zip`))
  assert.ok(kagSrcEntries.includes("modified/kagiroi_flick.dict.yaml"))
  assert.ok(kagSrcEntries.includes("modified/kagiroi.schema.yaml"))
  assert.ok(kagSrcEntries.includes("build-scripts/scripts/lib/prebuilt-schemes.mjs"))
  assert.ok(kagSrcEntries.includes("build-scripts/scripts/rime-deploy.c"))
  assert.ok(kagSrcEntries.includes("build-scripts/scripts/lib/patches/kagiroi.patch"))

  // Inspect jaroomaji zip contents
  const jarBuf = storage.objects.get(specs.jaroomaji.key).buffer
  const jarEntries = listZipEntriesWithUnzip(jarBuf)
  assert.ok(!jarEntries.some(e => e.endsWith(".dict.yaml")))
  assert.ok(!jarEntries.some(e => e.endsWith(".custom.yaml")), "jaroomaji must ship no *.custom.yaml")
  assert.ok(!jarEntries.some(e => e.startsWith("dict_tools/")))
  assert.ok(jarEntries.includes("LICENSE"))
  assert.ok(jarEntries.includes("NOTICE.txt"))
  assert.ok(jarEntries.includes("SOURCE.txt"))
  assert.ok(jarEntries.includes("jaroomaji.schema.yaml"))
  assert.ok(jarEntries.includes("build/jaroomaji.table.bin"))
  const jarNotice = readZipFileWithUnzip(jarBuf, "NOTICE.txt")
  assert.ok(jarNotice.includes("Copyright 2010-2018, Google Inc."))
  assert.ok(jarNotice.includes("Nara Institute of Science and Technology"))
  assert.ok(jarNotice.includes("NO WARRANTY"))
  assert.ok(jarNotice.includes("https://www.edrdg.org/edrdg/licence.html"))
  assert.ok(jarNotice.includes("https://creativecommons.org/licenses/by-sa/4.0/"))
  const jarSchema = readZipFileWithUnzip(jarBuf, "jaroomaji.schema.yaml")
  assert.match(jarSchema, /reset:\s*0/)
  assert.ok(!/reset:\s*1/.test(jarSchema))
  const jarSourceTxt = readZipFileWithUnzip(jarBuf, "SOURCE.txt")
  assert.ok(jarSourceTxt.includes(specs.jaroomaji.sourceKey))

  // Inspect bopomofo zip contents
  const bopBuf = storage.objects.get(specs.bopomofo.key).buffer
  const bopEntries = listZipEntriesWithUnzip(bopBuf)
  assert.ok(!bopEntries.some(e => e.endsWith(".custom.yaml")), "bopomofo must ship no *.custom.yaml")
  for (const required of [
    "LICENSE",
    "GPL-3.0.txt",
    "APACHE-2.0.txt",
    "AUTHORS",
    "terra_pinyin-AUTHORS",
    "NOTICE.txt",
    "SOURCE.txt",
    "bopomofo.schema.yaml",
    "bopomofo_tw.schema.yaml",
    "bopomofo_express.schema.yaml",
    "detenele.schema.yaml",
    "terra_pinyin.schema.yaml",
    "terra_pinyin.dict.yaml",
    "zhuyin.yaml",
  ]) {
    assert.ok(bopEntries.includes(required), `bopomofo missing ${required}`)
  }
  const bopNotice = readZipFileWithUnzip(bopBuf, "NOTICE.txt")
  assert.ok(bopNotice.includes("Gong Chen"))
  assert.ok(bopNotice.includes("CC-CEDICT"))
  assert.ok(bopNotice.includes("moedict.tw"))

  // Second run with unchanged pins + librimeVersion: ZERO downloads, ZERO deploys, ZERO uploads!
  assert.deepEqual(
    await prebuiltPackagesNeedingLibrime({ storage, previousManifest: run1, librimeVersion }),
    []
  )
  const putsBefore = storage.putFileCalls
  await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    prebuiltSchemes: specs,
    deployRimeImpl: async () => {
      throw new Error("librime must not run when pins and librimeVersion are unchanged")
    },
    fetchImpl: async () => new Response("not found", { status: 404 }),
    downloadImpl: async url => {
      throw new Error(`Unexpected download on cached run: ${url}`)
    },
    logger: { warn() {} },
    now: () => "2026-12-30T02:00:00Z",
  })
  assert.equal(storage.putFileCalls, putsBefore)

  // Third run when librimeVersion bumps: adds @1.20 entries while KEEPING @1.19 entries AND their blobs!
  const bumpedSpecs = buildPrebuiltSchemeSpecs({ librimeVersion: "1.20.0" })
  assert.equal(bumpedSpecs.kagiroi.manifestId, "kagiroi@1.20")
  assert.equal(bumpedSpecs.jaroomaji.manifestId, "jaroomaji@1.20")
  assert.deepEqual(
    await prebuiltPackagesNeedingLibrime({
      storage,
      previousManifest: run1,
      librimeVersion: "1.20.0",
    }),
    ["kagiroi@1.20", "jaroomaji@1.20"]
  )
  const downloadsBeforeBump = downloadCalls
  const run3 = await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    prebuiltSchemes: bumpedSpecs,
    deployRimeImpl: fakeDeploy,
    fetchImpl: async () => new Response("not found", { status: 404 }),
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-30T03:00:00Z",
  })
  assert.equal(downloadCalls - downloadsBeforeBump, 3, "only kagiroi (2) + jaroomaji (1), not bopomofo")
  assert.equal(run3.addons["kagiroi@1.20"].librimeVersion, "1.20.0")
  assert.equal(run3.addons["jaroomaji@1.20"].librimeVersion, "1.20.0")
  assert.deepEqual(run3.addons[kagId], run1.addons[kagId], "older librime kagiroi entry must remain in manifest")
  assert.deepEqual(run3.addons[jarId], run1.addons[jarId], "older librime jaroomaji entry must remain in manifest")
  assert.deepEqual(run3.addons.bopomofo, run1.addons.bopomofo)
  // Even after another run (pruneOldBlobs=true), older librime blobs remain in storage because they are in manifest!
  assert.ok(storage.objects.has(specs.kagiroi.key), "older librime kagiroi blob must not be pruned")
  assert.ok(storage.objects.has(specs.kagiroi.sourceKey), "older librime kagiroi source blob must not be pruned")
  assert.ok(storage.objects.has(specs.jaroomaji.key), "older librime jaroomaji blob must not be pruned")

  // Existing immutable key is NEVER overwritten even if headObject lacks sha256 metadata
  const existingObj = storage.objects.get(specs.bopomofo.key)
  storage.objects.set(specs.bopomofo.key, { ...existingObj, sha256: "" })
  const badManifest = structuredClone(run3)
  delete badManifest.addons.bopomofo
  await storage.putJson(SCHEMES_MANIFEST_KEY, badManifest)
  const putsBeforeRefuse = storage.putFileCalls
  const refuseWarnings = []
  await syncSchemesCdn({
    storage,
    includeModels: false,
    tinyAsr: null,
    prebuiltSchemes: { bopomofo: specs.bopomofo },
    fetchImpl: async () => new Response("not found", { status: 404 }),
    downloadImpl: mockDownload,
    logger: { warn: msg => refuseWarnings.push(msg) },
  })
  assert.equal(storage.putFileCalls, putsBeforeRefuse, "must never overwrite existing immutable key")
  assert.ok(refuseWarnings.some(w => w.includes("Refusing to overwrite existing immutable object")))
})

test("createZipFromDir is byte-deterministic across shifted file times and extractGitHubZipSafely rejects symlinks before unpacking", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-zip-det-"))
  try {
    const srcA = path.join(dir, "a")
    const srcB = path.join(dir, "b")
    fs.mkdirSync(path.join(srcA, "sub"), { recursive: true })
    fs.mkdirSync(path.join(srcB, "sub"), { recursive: true })
    fs.writeFileSync(path.join(srcA, "b.txt"), "hello\n")
    fs.writeFileSync(path.join(srcA, "sub/a.txt"), "world\n")
    fs.writeFileSync(path.join(srcB, "sub/a.txt"), "world\n")
    fs.writeFileSync(path.join(srcB, "b.txt"), "hello\n")
    // Shift mtimes differently on srcA and srcB
    fs.utimesSync(path.join(srcA, "b.txt"), new Date("2025-01-02T03:04:05Z"), new Date("2025-01-02T03:04:05Z"))
    fs.utimesSync(path.join(srcB, "b.txt"), new Date("2026-09-10T11:12:13Z"), new Date("2026-09-10T11:12:13Z"))

    const zipA = path.join(dir, "a.zip")
    const zipB = path.join(dir, "b.zip")
    await createZipFromDir(srcA, zipA)
    await createZipFromDir(srcB, zipB)
    assert.deepEqual(fs.readFileSync(zipA), fs.readFileSync(zipB), "identical content must produce byte-identical zips")

    // Symlink zip must be refused BEFORE creating anything in destDir
    const symSrc = path.join(dir, "sym-src")
    fs.mkdirSync(path.join(symSrc, "pkg"), { recursive: true })
    fs.writeFileSync(path.join(symSrc, "pkg/ok.txt"), "ok\n")
    fs.symlinkSync("/etc/hosts", path.join(symSrc, "pkg/link"))
    const symZip = path.join(dir, "sym.zip")
    execFileSync("zip", ["-q", "-r", "--symlinks", symZip, "pkg"], { cwd: symSrc })
    const extractDst = path.join(dir, "extracted")
    await assert.rejects(
      () => extractGitHubZipSafely(symZip, extractDst),
      /Refusing symlink in archive/
    )
    assert.ok(!fs.existsSync(extractDst), "destDir must not be unpacked when archive contains a symlink")
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
})

test("findNewRerankers reports newer models and stays quiet for the reviewed ones", async () => {
  const upstream = (tag, oid) => async url =>
    Response.json(
      url.includes("api.github.com")
        ? [
            { tag_name: "tinyasr-v10", assets: [{ name: "tinyasr.tar.bz2" }] },
            { tag_name: tag, assets: [{ name: "rerank.safetensors" }] },
            { tag_name: "model-v1", assets: [{ name: "sentence-model.safetensors" }] },
          ]
        : [{ path: "README.md" }, { path: "sentence-model.safetensors", lfs: { oid } }]
    )
  const pinned = RERANKER_PINS["metasequoia-25m"].expectedSha256
  assert.deepEqual(await findNewRerankers(upstream(RERANKER_REVIEWED_RELEASE, pinned)), [])
  assert.deepEqual(await findNewRerankers(upstream("rerank-v3", "ab".repeat(32))), [
    "chinese-ime-lm published rerank-v3",
    "msime/pinyin-ime-reranker-25M has a new model abababababab",
  ])
})

test("every scheduled CDN run checks the models", () => {
  const workflow = fs.readFileSync(new URL("../.github/workflows/sync-cdn.yml", import.meta.url), "utf8")
  assert.match(workflow, /SYNC_MODELS: \$\{\{ github\.event_name == 'schedule' \|\| inputs\.sync_models \}\}/)
})

test("the CDN workflow checks out every file the package builder needs", () => {
  const workflow = fs.readFileSync(new URL("../.github/workflows/sync-cdn.yml", import.meta.url), "utf8")
  const checkedOut = workflow.match(/sparse-checkout: \|\n((?: {12}\S+\n)+)/)[1].split("\n").map((line) => line.trim())
  for (const file of BUILD_SCRIPT_FILES) {
    assert.ok(checkedOut.includes(file), `${file} is missing in the sparse checkout of sync-cdn.yml`)
  }
})

test("refuses to publish a manifest that released Apps cannot read", async () => {
  const good = {
    schemes: { keytao: { version: "v1", publishedAt: null, size: 1, url: "https://x/y" } },
    addons: { wanxiang: { version: "1", source: "s", variants: { base: { url: "u", size: 2 } } } },
    models: { m: { version: "1", license: "MIT", licenseFile: { key: "k" }, unpackedSize: 3 } },
    git: {},
    mirrors: { u: { url: "u", size: 1 } },
  }
  assertAppCanReadManifest(good)
  for (const [section, id, change] of [
    ["models", "m", { license: { key: "k" } }],
    ["schemes", "keytao", { version: 1 }],
    ["addons", "wanxiang", { variants: { base: { url: "u", size: "2" } } }],
    ["mirrors", "u", { size: 1.5 }],
  ]) {
    const bad = structuredClone(good)
    Object.assign(bad[section][id], change)
    assert.throws(() => assertAppCanReadManifest(bad), /Released Apps cannot read/)
  }
})

test("handwriting models upload immutable without manifest entry and survive pruning of older hashes", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-hw-cdn-"))
  try {
    const smallBuf = Buffer.from("fake-ppocrv6-small-kthw-payload", "utf8")
    const tinyBuf = Buffer.from("fake-ppocrv6-tiny-kthw-payload", "utf8")
    const licBuf = Buffer.from("Apache License Version 2.0\n", "utf8")
    fs.writeFileSync(path.join(dir, "ppocrv6-small.kthw"), smallBuf)
    fs.writeFileSync(path.join(dir, "ppocrv6-tiny.kthw"), tinyBuf)
    fs.writeFileSync(path.join(dir, "LICENSE-APACHE-2.0.txt"), licBuf)

    const smallSha = sha256Buf(smallBuf)
    const tinySha = sha256Buf(tinyBuf)
    const smallKey = `schemes/packages/models/handwriting-small/${smallSha.slice(0, 12)}/ppocrv6-small.kthw`
    const smallLicKey = `schemes/packages/models/handwriting-small/${smallSha.slice(0, 12)}/LICENSE-APACHE-2.0.txt`
    const tinyKey = `schemes/packages/models/handwriting-tiny/${tinySha.slice(0, 12)}/ppocrv6-tiny.kthw`
    const tinyLicKey = `schemes/packages/models/handwriting-tiny/${tinySha.slice(0, 12)}/LICENSE-APACHE-2.0.txt`
    const olderHwKey = "schemes/packages/models/handwriting-small/000000000000/ppocrv6-small.kthw"
    const staleOtherKey = "schemes/packages/schemes/stale-old-blob.zip"

    const storage = createMemoryStorage()
    const deleted = []
    const origDelete = storage.deleteObject
    storage.deleteObject = async (key) => {
      deleted.push(key)
      return origDelete(key)
    }
    const putCalls = []
    const origPutFile = storage.putFile
    storage.putFile = async (key, filePath, opts) => {
      putCalls.push({ key, opts })
      return origPutFile(key, filePath, opts)
    }
    // Seed an older handwriting model (for older Apps) and an unrelated stale blob.
    await storage.putFile(olderHwKey, path.join(dir, "ppocrv6-small.kthw"), {
      contentType: "application/octet-stream",
      cacheControl: "public, max-age=31536000, immutable",
      sha256: smallSha,
    })
    await storage.putFile(staleOtherKey, path.join(dir, "LICENSE-APACHE-2.0.txt"), {
      contentType: "application/zip",
      cacheControl: "public, max-age=31536000, immutable",
      sha256: sha256Buf(licBuf),
    })
    putCalls.length = 0

    const runSync = () =>
      syncSchemesCdn({
        storage,
        includeModels: true,
        pruneOldBlobs: true,
        tinyAsr: null,
        prebuiltSchemes: null,
        handwritingModelsDir: dir,
        fetchImpl: async () => new Response("not found", { status: 404 }),
        downloadImpl: async () => {
          throw new Error("no remote downloads expected")
        },
        logger: { warn: () => {} },
      })

    const manifest = await runSync()
    // Manifest must NOT contain any handwriting model keys.
    assert.equal(manifest.models["handwriting-small"], undefined)
    assert.equal(manifest.models["handwriting-tiny"], undefined)
    assert.ok(!JSON.stringify(manifest).includes("handwriting-"))

    // All four files uploaded with immutable cache control.
    const uploadedKeys = putCalls.map((c) => c.key).sort()
    assert.deepEqual(
      uploadedKeys,
      [smallKey, smallLicKey, tinyKey, tinyLicKey].sort()
    )
    for (const call of putCalls) {
      assert.match(call.opts.cacheControl, /immutable/)
    }

    // Pruning kept both current and older handwriting models, while deleting stale unrelated blobs.
    assert.ok(deleted.includes(staleOtherKey), "stale non-handwriting blob should be pruned")
    assert.ok(!deleted.includes(olderHwKey), "older handwriting model must be retained")
    assert.ok(!deleted.includes(smallKey), "current handwriting-small must be retained")
    assert.ok(!deleted.includes(tinyKey), "current handwriting-tiny must be retained")

    // Second run skips already-uploaded handwriting objects (idempotent).
    putCalls.length = 0
    await runSync()
    assert.deepEqual(putCalls, [])

    // Workflow sparse-checkout includes the committed models and licence.
    const workflow = fs.readFileSync(
      new URL("../.github/workflows/sync-cdn.yml", import.meta.url),
      "utf8"
    )
    assert.ok(workflow.includes("crates/keytao-handwriting/models/ppocrv6-small.kthw"))
    assert.ok(workflow.includes("crates/keytao-handwriting/models/ppocrv6-tiny.kthw"))
    assert.ok(workflow.includes("crates/keytao-handwriting/models/LICENSE-APACHE-2.0.txt"))
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
})

test("handwriting model sync throws when LICENSE-APACHE-2.0.txt is missing", async () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-hw-cdn-nolic-"))
  try {
    fs.writeFileSync(path.join(dir, "ppocrv6-small.kthw"), Buffer.from("small", "utf8"))
    fs.writeFileSync(path.join(dir, "ppocrv6-tiny.kthw"), Buffer.from("tiny", "utf8"))
    const storage = createMemoryStorage()
    await assert.rejects(
      () =>
        syncSchemesCdn({
          storage,
          includeModels: true,
          pruneOldBlobs: false,
          tinyAsr: null,
          prebuiltSchemes: null,
          handwritingModelsDir: dir,
          fetchImpl: async () => new Response("not found", { status: 404 }),
          downloadImpl: async () => {
            throw new Error("no remote downloads expected")
          },
          logger: { warn: () => {} },
        }),
      /Missing handwriting model license/
    )
  } finally {
    fs.rmSync(dir, { recursive: true, force: true })
  }
})
