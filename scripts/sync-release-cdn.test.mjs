import assert from "node:assert/strict"
import crypto from "node:crypto"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import {
  RELEASE_INDEX_KEY,
  compareSemver,
  computeLatestTrackTags,
  formatReleaseNotes,
  parseAppReleaseTag,
  selectReleasesToMirror,
  syncAppReleaseCdn,
} from "./sync-release-cdn.mjs"

function createMemoryStorage(cdnBaseUrl = "https://dl.keytao.rea.ink") {
  const objects = new Map()
  const deleted = []
  return {
    cdnBaseUrl,
    objects,
    deleted,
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
      const buffer = fs.readFileSync(localPath)
      objects.set(key, {
        buffer,
        sha256: options.sha256 || crypto.createHash("sha256").update(buffer).digest("hex"),
        contentType: options.contentType,
        cacheControl: options.cacheControl,
      })
    },
    async putJson(key, data, options = {}) {
      const buffer = Buffer.from(`${JSON.stringify(data, null, 2)}\n`, "utf8")
      objects.set(key, {
        buffer,
        sha256: crypto.createHash("sha256").update(buffer).digest("hex"),
        contentType: "application/json; charset=utf-8",
        cacheControl: options.cacheControl,
      })
    },
    async listKeys(prefix) {
      return [...objects.keys()].filter(key => key.startsWith(prefix))
    },
    async deleteObject(key) {
      deleted.push(key)
      objects.delete(key)
    },
  }
}

test("parses flutter and exact release tags and orders SemVer prereleases accurately", () => {
  const flutterStable = parseAppReleaseTag("v2.4.0")
  const flutterAlpha9 = parseAppReleaseTag("v2.4.0-alpha.9")
  const flutterAlpha10 = parseAppReleaseTag("v2.4.0-alpha.10")
  const exactAlpha = parseAppReleaseTag("exact-v6.0.0-alpha.2")

  assert.equal(flutterStable.runtime, "flutter")
  assert.equal(flutterStable.prerelease, false)
  assert.equal(exactAlpha.runtime, "exact")
  assert.equal(exactAlpha.version, "6.0.0-alpha.2")
  assert.equal(parseAppReleaseTag("nightly"), null)

  assert.ok(compareSemver(flutterAlpha10.semver, flutterAlpha9.semver) > 0)
  assert.ok(compareSemver(flutterStable.semver, flutterAlpha10.semver) > 0)
})

test("selectReleasesToMirror always includes highest stable and alpha per runtime even past backfillLimit", () => {
  const githubReleases = [
    ...Array.from({ length: 10 }, (_, idx) => ({
      tag_name: `v2.5.0-alpha.${10 - idx}`,
      draft: false,
    })),
    { tag_name: "v2.4.2", draft: false },
    { tag_name: "exact-v6.0.0-alpha.3", draft: false },
    { tag_name: "v2.3.0", draft: false },
    { tag_name: "v2.1.0", draft: false },
  ]
  const selected = selectReleasesToMirror(githubReleases, 2).map(item => item.info.tag)
  assert.ok(selected.includes("v2.5.0-alpha.10"), "includes highest flutter alpha")
  assert.ok(selected.includes("v2.4.2"), "includes highest flutter stable even beyond top 2")
  assert.ok(selected.includes("v2.3.0"), "includes second recent flutter stable")
  assert.ok(selected.includes("exact-v6.0.0-alpha.3"), "includes highest exact alpha")
  assert.ok(!selected.includes("v2.1.0"), "skips superseded 3rd older stable")
})

test("uploads local release build artifacts to R2 and updates releases/app/index.json", async t => {
  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-sync-rel-test-"))
  t.after(() => fs.rmSync(tempDir, { recursive: true, force: true }))

  const dmgBytes = Buffer.from("macos-arm64-dmg-payload")
  const exeBytes = Buffer.from("windows-x64-exe-payload")
  fs.writeFileSync(path.join(tempDir, "keytao-app-2.4.0-macos-arm64.dmg"), dmgBytes)
  fs.writeFileSync(path.join(tempDir, "keytao-app-2.4.0-windows-x64-setup.exe"), exeBytes)
  fs.writeFileSync(path.join(tempDir, "unrelated-notes.txt"), "ignored")

  const storage = createMemoryStorage()
  // Seed an earlier exact alpha release in existing index.json
  await storage.putJson(RELEASE_INDEX_KEY, {
    schemaVersion: 1,
    releases: [
      {
        tag: "exact-v6.0.0-alpha.5",
        version: "6.0.0-alpha.5",
        runtime: "exact",
        prerelease: true,
        publishedAt: "2026-12-20T00:00:00Z",
        releaseUrl: "https://github.com/xkinput/keytao-app/releases/tag/exact-v6.0.0-alpha.5",
        assets: [
          {
            name: "keytao-exact-6.0.0-alpha.5-windows-x64-setup.exe",
            size: 12,
            sha256: "a".repeat(64),
            key: "releases/app/exact-v6.0.0-alpha.5/keytao-exact-6.0.0-alpha.5-windows-x64-setup.exe",
            url: "https://dl.keytao.rea.ink/releases/app/exact-v6.0.0-alpha.5/keytao-exact-6.0.0-alpha.5-windows-x64-setup.exe",
          },
        ],
      },
    ],
  })

  const mockFetch = async () =>
    new Response(
      JSON.stringify([
        {
          tag_name: "v2.4.0",
          name: "KeyTao (Flutter) v2.4.0",
          draft: false,
          prerelease: false,
          published_at: "2026-12-26T10:00:00Z",
          html_url: "https://github.com/xkinput/keytao-app/releases/tag/v2.4.0",
          assets: [],
        },
      ]),
      { status: 200 }
    )

  const index = await syncAppReleaseCdn({
    storage,
    repo: "xkinput/keytao-app",
    tag: "v2.4.0",
    assetsDir: tempDir,
    syncIndex: true,
    fetchImpl: mockFetch,
    now: () => "2026-12-26T12:00:00Z",
  })

  assert.deepEqual(index.latest, {
    flutter: { stable: "v2.4.0", alpha: "v2.4.0" },
    exact: { stable: null, alpha: "exact-v6.0.0-alpha.5" },
  })
  const uploadedRel = index.releases.find(r => r.tag === "v2.4.0")
  assert.ok(uploadedRel)
  assert.equal(uploadedRel.assets.length, 2)
  assert.equal(
    uploadedRel.assets[0].sha256,
    crypto.createHash("sha256").update(dmgBytes).digest("hex")
  )
  assert.equal(
    uploadedRel.assets[0].url,
    "https://dl.keytao.rea.ink/releases/app/v2.4.0/keytao-app-2.4.0-macos-arm64.dmg"
  )
  assert.ok(storage.objects.has("releases/app/v2.4.0/keytao-app-2.4.0-macos-arm64.dmg"))
  assert.ok(storage.objects.has("releases/app/v2.4.0/keytao-app-2.4.0-windows-x64-setup.exe"))
  assert.deepEqual(computeLatestTrackTags(index.releases), index.latest)
})

test("prunes superseded older alphas and excess historical releases from R2 after updating index.json", async t => {
  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-prune-rel-test-"))
  t.after(() => fs.rmSync(tempDir, { recursive: true, force: true }))
  fs.writeFileSync(path.join(tempDir, "keytao-app-2.4.0-macos-arm64.dmg"), "v240")

  const storage = createMemoryStorage()
  const seedTags = ["v2.1.0", "v2.2.0", "v2.3.0", "v2.4.0-alpha.1", "v2.5.0-alpha.1", "v2.5.0-alpha.2", "v2.5.0-alpha.3"]
  const seededReleases = []
  for (const tag of seedTags) {
    const parsed = parseAppReleaseTag(tag)
    const key = `releases/app/${tag}/keytao-app-${parsed.version}-macos-arm64.dmg`
    storage.objects.set(key, { buffer: Buffer.from(tag), sha256: "a".repeat(64) })
    seededReleases.push({
      tag,
      version: parsed.version,
      runtime: "flutter",
      prerelease: parsed.prerelease,
      publishedAt: "2026-12-01T00:00:00Z",
      releaseUrl: `https://github.com/xkinput/keytao-app/releases/tag/${tag}`,
      assets: [{ name: `keytao-app-${parsed.version}-macos-arm64.dmg`, size: 4, sha256: "a".repeat(64), key, url: `https://dl.keytao.rea.ink/${key}` }],
    })
  }
  await storage.putJson(RELEASE_INDEX_KEY, { schemaVersion: 1, releases: seededReleases })

  const index = await syncAppReleaseCdn({
    storage,
    repo: "xkinput/keytao-app",
    tag: "v2.4.0",
    assetsDir: tempDir,
    syncIndex: true,
    fetchImpl: async () => new Response("[]", { status: 200 }),
  })

  const keptTags = index.releases.map(r => r.tag)
  // Keep top 2 stables (v2.4.0, v2.3.0) + top 2 newer alphas (v2.5.0-alpha.3, v2.5.0-alpha.2)
  assert.deepEqual(keptTags, ["v2.5.0-alpha.3", "v2.5.0-alpha.2", "v2.4.0", "v2.3.0"])
  assert.ok(!storage.objects.has("releases/app/v2.4.0-alpha.1/keytao-app-2.4.0-alpha.1-macos-arm64.dmg"))
  assert.ok(!storage.objects.has("releases/app/v2.1.0/keytao-app-2.1.0-macos-arm64.dmg"))
  assert.ok(!storage.objects.has("releases/app/v2.2.0/keytao-app-2.2.0-macos-arm64.dmg"))
  assert.ok(!storage.objects.has("releases/app/v2.5.0-alpha.1/keytao-app-2.5.0-alpha.1-macos-arm64.dmg"))
  assert.ok(storage.objects.has("releases/app/v2.3.0/keytao-app-2.3.0-macos-arm64.dmg"))
  assert.ok(storage.objects.has("releases/app/v2.5.0-alpha.3/keytao-app-2.5.0-alpha.3-macos-arm64.dmg"))
})

test("a draft release gets its CDN entry from the tag, so an alpha is never stable", async t => {
  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-draft-rel-test-"))
  t.after(() => fs.rmSync(tempDir, { recursive: true, force: true }))
  fs.writeFileSync(path.join(tempDir, "keytao-app-3.1.0-alpha.1-macos-arm64.dmg"), "alpha")
  const storage = createMemoryStorage()
  const draft = {
    tag_name: "v3.1.0-alpha.1",
    name: "Draft",
    draft: true,
    prerelease: false,
    published_at: null,
    html_url: "https://github.com/xkinput/keytao-app/releases/tag/untagged-0123456789abcdef",
    assets: [],
  }
  const index = await syncAppReleaseCdn({
    storage,
    repo: "xkinput/keytao-app",
    tag: draft.tag_name,
    assetsDir: tempDir,
    fetchImpl: async () => new Response(JSON.stringify([draft]), { status: 200 }),
  })
  const [entry] = index.releases
  assert.equal(entry.prerelease, true)
  assert.equal(entry.name, "KeyTao (Flutter) v3.1.0-alpha.1")
  assert.equal(
    entry.releaseUrl,
    "https://github.com/xkinput/keytao-app/releases/tag/v3.1.0-alpha.1"
  )
  assert.ok(Date.parse(entry.publishedAt))
  assert.deepEqual(index.latest.flutter, { stable: null, alpha: "v3.1.0-alpha.1" })
  assert.equal(entry.notes, "")
})

test("formatReleaseNotes cuts the download table, drops changelog link lines, and enforces the 8000-char line limit", () => {
  const raw = [
    "Intro line.\r",
    "\r",
    "**主题**\r",
    "- 新主题\r",
    "\r",
    "**完整改动**：https://github.com/xkinput/keytao-app/compare/v1...v2\r",
    "**Full Changelog**: https://github.com/xkinput/keytao-app/compare/v1...v2\r",
    "\r",
    "<!-- keytao-downloads:start -->\r",
    "<table><tr><td>macOS</td></tr></table>\r",
    "<!-- keytao-downloads:end -->\r",
  ].join("\n")

  assert.equal(formatReleaseNotes(raw), "Intro line.\n\n**主题**\n- 新主题")
  assert.equal(formatReleaseNotes(null), "")
  assert.equal(formatReleaseNotes(""), "")

  const line = "a".repeat(3000)
  const longText = `${line}\n${line}\n${line}`
  const capped = formatReleaseNotes(longText)
  assert.ok(capped.length <= 8000)
  assert.equal(capped, `${line}\n${line}`)
})

test("draft release in a release run supplies notes while tag-derived metadata stays intact", async t => {
  const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-draft-notes-test-"))
  t.after(() => fs.rmSync(tempDir, { recursive: true, force: true }))
  fs.writeFileSync(path.join(tempDir, "keytao-app-4.0.0-alpha.3-macos-arm64.dmg"), "alpha3")

  const storage = createMemoryStorage()
  const draft = {
    tag_name: "v4.0.0-alpha.3",
    name: "Draft Title",
    draft: true,
    prerelease: false,
    published_at: null,
    html_url: "https://github.com/xkinput/keytao-app/releases/tag/untagged-abcdef",
    body: "测试版说明\r\n\r\n**语音输入**\r\n- 离线识别\r\n\r\n**完整改动**：https://github.com/xkinput/keytao-app/compare/a...b\r\n\r\n<!-- keytao-downloads:start -->\r\n<table></table>",
    assets: [],
  }
  const index = await syncAppReleaseCdn({
    storage,
    repo: "xkinput/keytao-app",
    tag: "v4.0.0-alpha.3",
    assetsDir: tempDir,
    syncIndex: true,
    fetchImpl: async () => new Response(JSON.stringify([draft]), { status: 200 }),
  })
  const [entry] = index.releases
  assert.equal(entry.name, "KeyTao (Flutter) v4.0.0-alpha.3")
  assert.equal(
    entry.releaseUrl,
    "https://github.com/xkinput/keytao-app/releases/tag/v4.0.0-alpha.3"
  )
  assert.equal(entry.notes, "测试版说明\n\n**语音输入**\n- 离线识别")
})

test("syncAppReleaseCdn refreshes notes for published entries and preserves notes when GitHub omits a tag", async () => {
  const storage = createMemoryStorage()
  const keyOld = "releases/app/v2.4.0/keytao-app-2.4.0-macos-arm64.dmg"
  const keyKept = "releases/app/v2.3.0/keytao-app-2.3.0-macos-arm64.dmg"
  storage.objects.set(keyOld, { buffer: Buffer.from("v240"), sha256: "a".repeat(64) })
  storage.objects.set(keyKept, { buffer: Buffer.from("v230"), sha256: "b".repeat(64) })
  await storage.putJson(RELEASE_INDEX_KEY, {
    schemaVersion: 1,
    releases: [
      {
        tag: "v2.4.0",
        version: "2.4.0",
        runtime: "flutter",
        prerelease: false,
        name: "Old Name",
        publishedAt: "2026-12-20T00:00:00Z",
        releaseUrl: "https://github.com/xkinput/keytao-app/releases/tag/v2.4.0",
        notes: "stale notes",
        assets: [{ name: "keytao-app-2.4.0-macos-arm64.dmg", size: 4, sha256: "a".repeat(64), key: keyOld, url: `https://dl.keytao.rea.ink/${keyOld}` }],
      },
      {
        tag: "v2.3.0",
        version: "2.3.0",
        runtime: "flutter",
        prerelease: false,
        name: "KeyTao v2.3.0",
        publishedAt: "2026-12-10T00:00:00Z",
        releaseUrl: "https://github.com/xkinput/keytao-app/releases/tag/v2.3.0",
        notes: "kept notes",
        assets: [{ name: "keytao-app-2.3.0-macos-arm64.dmg", size: 4, sha256: "b".repeat(64), key: keyKept, url: `https://dl.keytao.rea.ink/${keyKept}` }],
      },
    ],
  })

  const index = await syncAppReleaseCdn({
    storage,
    repo: "xkinput/keytao-app",
    syncIndex: true,
    fetchImpl: async () =>
      new Response(
        JSON.stringify([
          {
            tag_name: "v2.4.0",
            name: "Updated Name",
            draft: false,
            prerelease: false,
            published_at: "2026-12-21T00:00:00Z",
            html_url: "https://github.com/xkinput/keytao-app/releases/tag/v2.4.0",
            body: "Updated notes\n\n**Full Changelog**: https://example.invalid/compare\n<!-- keytao-downloads:start -->\ntable",
            assets: [],
          },
        ]),
        { status: 200 }
      ),
  })

  const refreshed = index.releases.find(r => r.tag === "v2.4.0")
  const kept = index.releases.find(r => r.tag === "v2.3.0")
  assert.equal(refreshed.name, "Updated Name")
  assert.equal(refreshed.notes, "Updated notes")
  assert.equal(kept.notes, "kept notes")
})
