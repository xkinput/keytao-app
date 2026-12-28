import assert from "node:assert/strict"
import { execFileSync } from "node:child_process"
import crypto from "node:crypto"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import { readZipComment } from "./lib/r2-storage.mjs"
import {
  RERANKER_PINS,
  SCHEMES_MANIFEST_KEY,
  WANXIANG_VARIANTS,
  isValidRimeIceVersion,
  syncSchemesCdn,
  wanxiangAssetName,
} from "./sync-schemes-cdn.mjs"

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
