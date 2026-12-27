import assert from "node:assert/strict"
import crypto from "node:crypto"
import fs from "node:fs"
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

  let downloads = 0
  const mockDownload = async (url, dest) => {
    downloads += 1
    if (url.includes("Mintimate/oh-my-rime")) {
      fs.writeFileSync(dest, makeEmptyZipWithComment(mintSha))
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
