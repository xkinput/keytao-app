import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import crypto from "node:crypto"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import { readZipComment } from "./lib/r2-storage.mjs"
import {
  GGUF_VALUE_TYPES,
  SENSEVOICE_SMALL_1_METADATA,
  SENSEVOICE_SMALL_FORMAT,
  buildExpectedSenseVoiceSmallTensors,
  parseGgufHeader,
  verifySenseVoiceGgufHeader,
} from "./lib/sensevoice-gguf.mjs"
import {
  RERANKER_PINS,
  SCHEMES_MANIFEST_KEY,
  SENSEVOICE_CREDIT,
  SENSEVOICE_FILE_NAME,
  SENSEVOICE_GGUF_REPO,
  SENSEVOICE_LICENSE_FILE_NAME,
  SENSEVOICE_LICENSE_REPO,
  SENSEVOICE_MODEL_ID,
  WANXIANG_VARIANTS,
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

function buildSenseVoiceGgufBuffer({
  magic = "GGUF",
  version = 3,
  metadataOverrides = {},
  tensorMutator = null,
  trailingPayload = "",
} = {}) {
  const meta = new Map([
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
  ])
  for (const [key, spec] of Object.entries(metadataOverrides)) {
    if (spec === null) meta.delete(key)
    else meta.set(key, spec)
  }

  const tensors = [...buildExpectedSenseVoiceSmallTensors().entries()].map(([name, info]) => ({
    name,
    dims: [...info.dims],
    type: info.type,
  }))
  if (tensorMutator) tensorMutator(tensors)

  const parts = [
    Buffer.from(magic, "latin1").subarray(0, 4),
    ggufU32(version),
    ggufU64(tensors.length),
    ggufU64(meta.size),
  ]

  for (const [key, spec] of meta.entries()) {
    parts.push(ggufString(key), ggufU32(spec.type))
    if (spec.type === GGUF_VALUE_TYPES.STRING) {
      parts.push(ggufString(spec.value))
    } else if (spec.type === GGUF_VALUE_TYPES.UINT32) {
      parts.push(ggufU32(spec.value))
    } else if (spec.type === GGUF_VALUE_TYPES.INT32) {
      parts.push(ggufI32(spec.value))
    } else if (spec.type === GGUF_VALUE_TYPES.ARRAY) {
      if (spec.emptyStringCount !== undefined) {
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
    parts.push(ggufU32(tensor.type), ggufU64(0))
  }

  if (trailingPayload) {
    parts.push(Buffer.isBuffer(trailingPayload) ? trailingPayload : Buffer.from(trailingPayload))
  }
  return Buffer.concat(parts)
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
  return {
    cdnBaseUrl,
    objects,
    get putFileCalls() {
      return putFileCalls
    },
    async headObject(key) {
      const obj = objects.get(key)
      if (!obj) return null
      return { size: obj.buffer.length, sha256: obj.sha256 }
    },
    async getJson(key) {
      const obj = objects.get(key)
      if (!obj) return null
      return JSON.parse(obj.buffer.toString("utf8"))
    },
    async putFile(key, localPath, options = {}) {
      putFileCalls += 1
      const buffer = fs.readFileSync(localPath)
      objects.set(key, {
        buffer,
        contentType: options.contentType || null,
        sha256: options.sha256 || crypto.createHash("sha256").update(buffer).digest("hex"),
      })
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
  const svGguf = buildSenseVoiceGgufBuffer({ trailingPayload: "sv-test-1" })
  const svSha = crypto.createHash("sha256").update(svGguf).digest("hex")
  const svLicense = Buffer.from("# SenseVoiceSmall model license\n", "utf8")
  const svLicenseOid = "d04eff8b8e47ce45412c72a6f8a1e34dd5be780d"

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
        size: svGguf.length,
        lfs: { oid: svSha, size: svGguf.length },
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
    if (url.includes("Mintimate/oh-my-rime")) {
      fs.writeFileSync(dest, makeEmptyZipWithComment(mintSha))
    } else if (url.includes("amzxyz/rime-wanxiang/releases/download/v18.1.0/")) {
      fs.writeFileSync(dest, cleanWanxiangZip)
    } else if (url.endsWith(`/${SENSEVOICE_FILE_NAME}`)) {
      fs.writeFileSync(dest, svGguf)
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
  const validBuf = buildSenseVoiceGgufBuffer()
  const ok = verifySenseVoiceGgufHeader(parseGgufHeader(validBuf))
  assert.equal(ok.ok, true)
  assert.equal(ok.format, SENSEVOICE_SMALL_FORMAT)
  assert.deepEqual(ok.diffs, [])

  const badMagic = verifySenseVoiceGgufHeader(
    parseGgufHeader(buildSenseVoiceGgufBuffer({ magic: "NOPE" }))
  )
  assert.equal(badMagic.ok, false)
  assert.equal(badMagic.format, null)
  assert.ok(badMagic.diffs.some(d => d.includes("GGUF magic")))

  const badVersion = verifySenseVoiceGgufHeader(
    parseGgufHeader(buildSenseVoiceGgufBuffer({ version: 2 }))
  )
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
    const res = verifySenseVoiceGgufHeader(
      parseGgufHeader(buildSenseVoiceGgufBuffer({ metadataOverrides: { [key]: spec } }))
    )
    assert.equal(res.ok, false, `expected mismatch for ${key}`)
    assert.ok(
      res.diffs.some(d => d.includes(key)),
      `expected diff mentioning ${key}, got ${JSON.stringify(res.diffs)}`
    )
  }

  const missingTensor = verifySenseVoiceGgufHeader(
    parseGgufHeader(
      buildSenseVoiceGgufBuffer({
        tensorMutator: tensors => {
          const idx = tensors.findIndex(t => t.name === "embed.weight")
          tensors.splice(idx, 1)
        },
      })
    )
  )
  assert.equal(missingTensor.ok, false)
  assert.ok(missingTensor.diffs.some(d => d.includes("missing tensor embed.weight")))

  const extraTensor = verifySenseVoiceGgufHeader(
    parseGgufHeader(
      buildSenseVoiceGgufBuffer({
        tensorMutator: tensors => {
          tensors.push({ name: "encoder.extra.weight", dims: [512], type: 0 })
        },
      })
    )
  )
  assert.equal(extraTensor.ok, false)
  assert.ok(extraTensor.diffs.some(d => d.includes("unexpected tensor encoder.extra.weight")))

  const wrongShape = verifySenseVoiceGgufHeader(
    parseGgufHeader(
      buildSenseVoiceGgufBuffer({
        tensorMutator: tensors => {
          const t = tensors.find(item => item.name === "ctc.ctc_lo.weight")
          t.dims = [512, 32000]
        },
      })
    )
  )
  assert.equal(wrongShape.ok, false)
  assert.ok(wrongShape.diffs.some(d => d.includes("ctc.ctc_lo.weight") && d.includes("shape")))

  const wrongType = verifySenseVoiceGgufHeader(
    parseGgufHeader(
      buildSenseVoiceGgufBuffer({
        tensorMutator: tensors => {
          const t = tensors.find(item => item.name === "ctc.ctc_lo.weight")
          t.type = 2
        },
      })
    )
  )
  assert.equal(wrongType.ok, false)
  assert.ok(wrongType.diffs.some(d => d.includes("ctc.ctc_lo.weight") && d.includes("type")))

  assert.throws(() => parseGgufHeader(validBuf.subarray(0, 100)), /Truncated GGUF header/)
})

test("sensevoice-small mirrors GGUF and license, rejects incompatible structures without publishing, warns on unknown repos, and prunes old versions after two updates", async () => {
  const v1Buf = buildSenseVoiceGgufBuffer({ trailingPayload: "version-1" })
  const v1Sha = crypto.createHash("sha256").update(v1Buf).digest("hex")
  const v1Commit = "1111111111111111111111111111111111111111"
  const lic1Buf = Buffer.from("# SenseVoiceSmall license v1\n", "utf8")
  const lic1Oid = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  const lic1Commit = "1212121212121212121212121212121212121212"

  const badBuf = buildSenseVoiceGgufBuffer({
    metadataOverrides: { "sv.num_blocks": { type: GGUF_VALUE_TYPES.UINT32, value: 48 } },
    tensorMutator: tensors => {
      const t = tensors.find(item => item.name === "ctc.ctc_lo.weight")
      t.type = 2
    },
    trailingPayload: "bad-structure",
  })
  const badSha = crypto.createHash("sha256").update(badBuf).digest("hex")
  const badCommit = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

  const v2Buf = buildSenseVoiceGgufBuffer({ trailingPayload: "version-2" })
  const v2Sha = crypto.createHash("sha256").update(v2Buf).digest("hex")
  const v2Commit = "2222222222222222222222222222222222222222"
  const lic2Buf = Buffer.from("# SenseVoiceSmall license v2\n", "utf8")
  const lic2Oid = "cccccccccccccccccccccccccccccccccccccccc"
  const lic2Commit = "2323232323232323232323232323232323232323"

  const v3Buf = buildSenseVoiceGgufBuffer({ trailingPayload: "version-3" })
  const v3Sha = crypto.createHash("sha256").update(v3Buf).digest("hex")
  const v3Commit = "3333333333333333333333333333333333333333"
  const lic3Buf = Buffer.from("# SenseVoiceSmall license v3\n", "utf8")
  const lic3Oid = "dddddddddddddddddddddddddddddddddddddddd"
  const lic3Commit = "3434343434343434343434343434343434343434"

  let currentModel = { buf: v1Buf, sha: v1Sha, commit: v1Commit, date: "2026-06-21T17:14:05.000Z" }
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
            size: currentModel.buf.length,
            lfs: { oid: currentModel.sha, size: currentModel.buf.length },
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
      fs.writeFileSync(dest, currentModel.buf)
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
  assert.equal(sv1.size, v1Buf.length)
  assert.equal(sv1.sha256, v1Sha)
  assert.equal(sv1.format, SENSEVOICE_SMALL_FORMAT)
  assert.equal(sv1.credit, SENSEVOICE_CREDIT)
  assert.equal(sv1.license.url, `https://dl.keytao.rea.ink/${sv1.license.key}`)
  assert.equal(storage.objects.get(sv1.license.key)?.contentType, "text/markdown; charset=utf-8")
  assert.equal(run1.mirrors[sv1.source]?.key, sv1.key)
  assert.equal(svDownloads, 1)
  assert.equal(licenseDownloads, 1)
  assert.ok(storage.objects.has(grammarKey), "--skip-models preserves other models")

  // Run 2: same hash -> ZERO downloads, ZERO uploads
  const putsAfterRun1 = storage.putFileCalls
  await syncSchemesCdn({
    storage,
    includeModels: false,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T02:00:00Z",
  })
  assert.equal(svDownloads, 1)
  assert.equal(licenseDownloads, 1)
  assert.equal(storage.putFileCalls, putsAfterRun1)

  // Run 3: incompatible GGUF header -> keep old entry, warn with diffs, publish NOTHING, delete temp file
  currentModel = { buf: badBuf, sha: badSha, commit: badCommit, date: "2026-06-25T10:00:00.000Z" }
  const badWarnings = []
  const run3 = await syncSchemesCdn({
    storage,
    includeModels: false,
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
  currentModel = { buf: v2Buf, sha: v2Sha, commit: v2Commit, date: "2026-07-01T10:00:00.000Z" }
  failDownloadMidway = true
  const run3b = await syncSchemesCdn({
    storage,
    includeModels: false,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T03:30:00Z",
  })
  failDownloadMidway = false
  assert.deepEqual(run3b.models[SENSEVOICE_MODEL_ID], sv1)
  assert.ok(!fs.existsSync(lastTempPath), "partial temp file must be removed after download error")

  // Run 4: update 1 -> v2 (also test unknown sibling repo warning)
  currentModel = { buf: v2Buf, sha: v2Sha, commit: v2Commit, date: "2026-07-01T10:00:00.000Z" }
  currentLicense = { buf: lic2Buf, oid: lic2Oid, commit: lic2Commit }
  discoveryResponse = [
    ...discoveryResponse,
    { id: "FunAudioLLM/SenseVoiceLarge-GGUF" },
  ]
  const discoveryWarnings = []
  const run4 = await syncSchemesCdn({
    storage,
    includeModels: false,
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
  assert.ok(storage.objects.has(sv1.license.key))
  assert.ok(storage.objects.has(sv2.key))
  assert.ok(storage.objects.has(sv2.license.key))

  // Run 5: update 2 -> v3 (also test discovery failure changes nothing)
  currentModel = { buf: v3Buf, sha: v3Sha, commit: v3Commit, date: "2026-08-01T10:00:00.000Z" }
  currentLicense = { buf: lic3Buf, oid: lic3Oid, commit: lic3Commit }
  failDiscovery = true
  const run5Warnings = []
  const run5 = await syncSchemesCdn({
    storage,
    includeModels: false,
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
  assert.ok(!storage.objects.has(sv1.license.key), "first license copy must be deleted after two updates")
  assert.ok(storage.objects.has(sv2.key), "previous manifest model stays for one run")
  assert.ok(storage.objects.has(sv2.license.key), "previous manifest license stays for one run")
  assert.ok(storage.objects.has(sv3.key), "current model in use must stay")
  assert.ok(storage.objects.has(sv3.license.key), "current license in use must stay")

  // Run 6: unchanged --skip-models run prunes v2, never deletes v3 (in use)
  const run6 = await syncSchemesCdn({
    storage,
    includeModels: false,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T06:00:00Z",
  })
  assert.deepEqual(run6.models[SENSEVOICE_MODEL_ID], sv3)
  assert.ok(!storage.objects.has(sv2.key))
  assert.ok(!storage.objects.has(sv2.license.key))
  assert.ok(storage.objects.has(sv3.key), "active model must never be deleted")
  assert.ok(storage.objects.has(sv3.license.key), "active license must never be deleted")

  // Run 7: --skip-models when Hugging Face errors still preserves v3 and never deletes its files
  failHfTree = true
  const run7 = await syncSchemesCdn({
    storage,
    includeModels: false,
    fetchImpl: mockFetch,
    downloadImpl: mockDownload,
    logger: { warn() {} },
    now: () => "2026-12-29T07:00:00Z",
  })
  assert.deepEqual(run7.models[SENSEVOICE_MODEL_ID], sv3)
  assert.ok(storage.objects.has(sv3.key), "--skip-models error must never delete active model")
  assert.ok(storage.objects.has(sv3.license.key), "--skip-models error must never delete active license")
  assert.ok(storage.objects.has(grammarKey), "--skip-models must never delete other models")
})
