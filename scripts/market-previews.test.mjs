import assert from "node:assert/strict"
import { spawnSync } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import test from "node:test"
import { fileURLToPath } from "node:url"
import {
  ALLOWED_NAMES,
  INDEX_CACHE_CONTROL,
  INDEX_KEY,
  MAX_IMAGE_BYTES,
  PICTURE_CACHE_CONTROL,
  PREVIEW_PREFIX,
  RENDERER_VERSION,
  assertPreviewKey,
  assertPreviewPrefix,
  checkRenderedFolder,
  createScopedPreviewStorage,
  fetchPreviewIndex,
  fetchPublicMarketItems,
  parseWebpHeader,
  planMarketPreviews,
  previewDirFor,
  previewItemPrefix,
  previewObjectKey,
  publishMarketPreviews,
  validateIndex,
} from "./market-previews.mjs"

const SCRIPT_PATH = fileURLToPath(new URL("./market-previews.mjs", import.meta.url))

function hexHash(seed) {
  return String(seed).repeat(64).slice(0, 64)
}

function makeVp8Webp(width, height, extraPad = 0) {
  const payloadLen = 22 + extraPad
  const buf = Buffer.alloc(12 + 8 + payloadLen)
  buf.write("RIFF", 0, "ascii")
  buf.writeUInt32LE(buf.length - 8, 4)
  buf.write("WEBP", 8, "ascii")
  buf.write("VP8 ", 12, "ascii")
  buf.writeUInt32LE(payloadLen, 16)
  // Keyframe tag (bit 0 = 0), then VP8 start code 9D 01 2A
  buf[20] = 0x10
  buf[21] = 0x00
  buf[22] = 0x00
  buf[23] = 0x9d
  buf[24] = 0x01
  buf[25] = 0x2a
  buf.writeUInt16LE(width & 0x3fff, 26)
  buf.writeUInt16LE(height & 0x3fff, 28)
  return buf
}

function makeVp8xWebp(width, height, extraPad = 0) {
  const alphSize = 3 // odd size to exercise 1-byte RIFF padding
  const vp8Size = 10 + extraPad
  const vp8Padded = vp8Size + (vp8Size % 2)
  const totalLen = 12 + (8 + 10) + (8 + alphSize + 1) + (8 + vp8Padded)
  const buf = Buffer.alloc(totalLen)
  buf.write("RIFF", 0, "ascii")
  buf.writeUInt32LE(buf.length - 8, 4)
  buf.write("WEBP", 8, "ascii")
  // VP8X chunk
  buf.write("VP8X", 12, "ascii")
  buf.writeUInt32LE(10, 16)
  buf[20] = 0x10 // alpha flag
  const w = width - 1
  const h = height - 1
  buf[24] = w & 0xff
  buf[25] = (w >> 8) & 0xff
  buf[26] = (w >> 16) & 0xff
  buf[27] = h & 0xff
  buf[28] = (h >> 8) & 0xff
  buf[29] = (h >> 16) & 0xff
  // ALPH chunk (3 bytes + 1 padding byte)
  buf.write("ALPH", 30, "ascii")
  buf.writeUInt32LE(alphSize, 34)
  // VP8 image chunk
  const vp8Off = 42
  buf.write("VP8 ", vp8Off, "ascii")
  buf.writeUInt32LE(vp8Size, vp8Off + 4)
  buf[vp8Off + 8] = 0x10
  buf[vp8Off + 11] = 0x9d
  buf[vp8Off + 12] = 0x01
  buf[vp8Off + 13] = 0x2a
  buf.writeUInt16LE(width & 0x3fff, vp8Off + 14)
  buf.writeUInt16LE(height & 0x3fff, vp8Off + 16)
  return buf
}

function makeVp8lWebp(width, height) {
  const buf = Buffer.alloc(28)
  buf.write("RIFF", 0, "ascii")
  buf.writeUInt32LE(buf.length - 8, 4)
  buf.write("WEBP", 8, "ascii")
  buf.write("VP8L", 12, "ascii")
  buf.writeUInt32LE(8, 16)
  buf[20] = 0x2f
  const bits = ((width - 1) & 0x3fff) | (((height - 1) & 0x3fff) << 14)
  buf.writeUInt32LE(bits >>> 0, 21)
  return buf
}

function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  })
}

function createMemoryStorage(initialIndex = null, initialKeys = {}) {
  const ops = []
  const objects = new Map(Object.entries(initialKeys))
  let indexData = initialIndex ? structuredClone(initialIndex) : null

  return {
    ops,
    objects,
    getIndex: () => indexData,
    storage: {
      async getJson(key) {
        ops.push({ op: "getJson", key })
        if (key === INDEX_KEY) return indexData ? structuredClone(indexData) : null
        return null
      },
      async putFile(key, localPath, options) {
        ops.push({ op: "putFile", key, localPath, options })
        objects.set(key, { bytes: fs.readFileSync(localPath), options })
      },
      async putJson(key, data, options) {
        ops.push({ op: "putJson", key, data: structuredClone(data), options })
        if (key === INDEX_KEY) indexData = structuredClone(data)
      },
      async listKeys(prefix) {
        ops.push({ op: "listKeys", prefix })
        return Array.from(objects.keys())
          .filter(k => k.startsWith(prefix))
          .sort()
      },
      async deleteObject(key) {
        ops.push({ op: "deleteObject", key })
        objects.delete(key)
      },
    },
  }
}

test("assertPreviewKey and scoped storage confine all keys strictly below market/previews/", async () => {
  assert.equal(assertPreviewKey(INDEX_KEY), INDEX_KEY)
  assert.equal(
    assertPreviewKey(`market/previews/Item1234/${hexHash("a").slice(0, 16)}-r1/card.webp`),
    `market/previews/Item1234/${hexHash("a").slice(0, 16)}-r1/card.webp`
  )
  assert.equal(assertPreviewPrefix("market/previews/"), "market/previews/")
  assert.equal(previewItemPrefix("Item1234"), "market/previews/Item1234/")
  assert.equal(
    previewObjectKey("Item1234", `${hexHash("a").slice(0, 16)}-r1`, "card.webp"),
    `market/previews/Item1234/${hexHash("a").slice(0, 16)}-r1/card.webp`
  )

  for (const bad of [
    "",
    "market/previews/",
    "market/previews",
    "market/themes/foo.json",
    "releases/index.json",
    "market/previews/../secret.json",
    "market/previews/Item1234/../../other",
    "market/previews//Item1234/card.webp",
    "market/previews/Item1234\\card.webp",
    "market/previews/Item1234/card.webp ",
    "market/previews/Item1234/\ncard.webp",
    "/market/previews/index.json",
  ]) {
    assert.throws(() => assertPreviewKey(bad), `expected rejection for key ${JSON.stringify(bad)}`)
  }

  for (const badPrefix of [
    "",
    "market/",
    "market/previews",
    "market/previews/../",
    "market/previews/Item1234",
  ]) {
    assert.throws(
      () => assertPreviewPrefix(badPrefix),
      `expected rejection for prefix ${JSON.stringify(badPrefix)}`
    )
  }

  const mem = createMemoryStorage()
  const scoped = createScopedPreviewStorage(mem.storage)
  await assert.rejects(() => scoped.putJson("market/other.json", {}))
  await assert.rejects(() => scoped.deleteObject("schemes/index.json"))
  await assert.rejects(() => scoped.listKeys("market/"))
  assert.equal(mem.ops.length, 0)
})

test("parseWebpHeader parses VP8, VP8X, and VP8L and rejects non-WebP or malformed data", () => {
  assert.deepEqual(parseWebpHeader(makeVp8Webp(720, 592)), {
    width: 720,
    height: 592,
    format: "VP8",
  })
  assert.deepEqual(parseWebpHeader(makeVp8xWebp(1240, 251)), {
    width: 1240,
    height: 251,
    format: "VP8X",
  })
  assert.deepEqual(parseWebpHeader(makeVp8lWebp(780, 416)), {
    width: 780,
    height: 416,
    format: "VP8L",
  })

  // PNG magic bytes rejected
  const fakePng = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, ...new Array(32).fill(0)])
  assert.equal(parseWebpHeader(fakePng), null)

  // Trailing garbage rejected
  const trailing = Buffer.concat([makeVp8Webp(100, 100), Buffer.from([0, 0, 0, 0])])
  assert.equal(parseWebpHeader(trailing), null)

  // Too short rejected
  assert.equal(parseWebpHeader(Buffer.from("RIFF1234WEBP")), null)
})

test("fetchPublicMarketItems paginates themes and keyboards and stops on HTTP errors, wrong kind, or broken paging", async () => {
  const h1 = hexHash("1")
  const h2 = hexHash("2")
  const h3 = hexHash("3")
  const seenUrls = []

  const items = await fetchPublicMarketItems({
    apiBase: "https://market.example",
    fetchImpl: async url => {
      seenUrls.push(url)
      const parsed = new URL(url)
      const kind = parsed.searchParams.get("kind")
      const cursor = parsed.searchParams.get("cursor")
      if (kind === "theme" && cursor === "") {
        return jsonResponse({
          items: [
            {
              id: "theme_item_1",
              kind: "theme",
              name: "Should Never Be Logged",
              contentHash: h1.toUpperCase(),
              publishedAt: "2026-12-01T00:00:00Z",
            },
          ],
          nextCursor: "cur-2",
        })
      }
      if (kind === "theme" && cursor === "cur-2") {
        return jsonResponse({
          items: [
            {
              id: "theme_item_2",
              kind: "theme",
              contentHash: h2,
              publishedAt: "2026-12-02T00:00:00Z",
            },
          ],
          nextCursor: null,
        })
      }
      if (kind === "keyboard" && cursor === "") {
        return jsonResponse({
          items: [
            {
              id: "kb_item_0001",
              kind: "keyboard",
              contentHash: h3,
              publishedAt: "2026-12-03T00:00:00Z",
            },
          ],
          nextCursor: null,
        })
      }
      throw new Error(`Unexpected URL: ${url}`)
    },
  })

  assert.equal(items.length, 3)
  assert.equal(items[0].hash, h1)
  assert.equal(seenUrls.some(u => u.includes("kind=scheme")), false)

  // HTTP 500 error stops
  await assert.rejects(
    () =>
      fetchPublicMarketItems({
        fetchImpl: async () => jsonResponse({ error: "down" }, 500),
      }),
    /HTTP 500/
  )

  // Wrong kind in theme list stops
  await assert.rejects(
    () =>
      fetchPublicMarketItems({
        fetchImpl: async () =>
          jsonResponse({
            items: [
              {
                id: "scheme_00001",
                kind: "scheme",
                contentHash: h1,
                publishedAt: "2026-12-01T00:00:00Z",
              },
            ],
            nextCursor: null,
          }),
      }),
    /Unsupported market item kind/
  )

  // Broken paging: repeated nextCursor stops
  await assert.rejects(
    () =>
      fetchPublicMarketItems({
        fetchImpl: async () =>
          jsonResponse({
            items: [
              {
                id: "theme_item_1",
                kind: "theme",
                contentHash: h1,
                publishedAt: "2026-12-01T00:00:00Z",
              },
            ],
            nextCursor: "loop-cursor",
          }),
      }),
    /repeated nextCursor/
  )

  // Broken paging: empty page with non-null nextCursor stops
  await assert.rejects(
    () =>
      fetchPublicMarketItems({
        fetchImpl: async () => jsonResponse({ items: [], nextCursor: "ghost" }),
      }),
    /empty page with nextCursor/
  )
})

test("fetchPreviewIndex treats 404 as empty and fails on other HTTP errors or bad JSON", async () => {
  const empty = await fetchPreviewIndex({
    fetchImpl: async () => new Response("not found", { status: 404 }),
  })
  assert.deepEqual(empty, { version: 1, items: Object.create(null) })

  await assert.rejects(
    () => fetchPreviewIndex({ fetchImpl: async () => new Response("err", { status: 503 }) }),
    /HTTP 503/
  )
  await assert.rejects(
    () => fetchPreviewIndex({ fetchImpl: async () => jsonResponse({ version: 2, items: {} }) }),
    /Unsupported preview index version/
  )
})

test("planMarketPreviews selects oldest missing/outdated items (max 20), supports redraw, and finds removed items", () => {
  const publicItems = []
  for (let i = 1; i <= 25; i++) {
    const day = String(i).padStart(2, "0")
    publicItems.push({
      id: `item_${String(i).padStart(4, "0")}`,
      kind: i % 2 === 0 ? "keyboard" : "theme",
      hash: hexHash((i % 9) + 1),
      publishedAt: `2026-12-${day}T00:00:00Z`,
    })
  }
  // Shuffle input to confirm oldest-first sorting.
  const shuffled = [...publicItems].reverse()

  const h1 = publicItems[0].hash
  const h2 = publicItems[1].hash
  const h3 = publicItems[2].hash
  const index = {
    version: 1,
    items: {
      // Current and up to date (including an invalid entry with empty files) -> skipped unless redraw
      item_0001: {
        kind: "theme",
        hash: h1,
        dir: previewDirFor(h1, RENDERER_VERSION),
        files: { card: [720, 592] },
      },
      item_0002: {
        kind: "keyboard",
        hash: h2,
        dir: previewDirFor(h2, RENDERER_VERSION),
        files: {},
      },
      // Stale renderer version -> must be redrawn
      item_0003: {
        kind: "theme",
        hash: h3,
        dir: previewDirFor(h3, RENDERER_VERSION + 1),
        files: { card: [720, 592] },
      },
      // No longer in publicItems -> must be in remove list
      withdrawn_01: {
        kind: "theme",
        hash: hexHash("f"),
        dir: previewDirFor(hexHash("f"), RENDERER_VERSION),
        files: { card: [720, 592] },
      },
    },
  }

  const plan = planMarketPreviews({
    publicItems: shuffled,
    index,
    rendererVersion: RENDERER_VERSION,
    redraw: false,
  })
  assert.equal(plan.work.length, 20)
  // item_0001 and item_0002 are current so item_0003 is oldest due item
  assert.equal(plan.work[0].id, "item_0003")
  assert.equal(plan.work[19].id, "item_0022")
  assert.deepEqual(plan.remove, ["withdrawn_01"])

  // With redraw: true and only 2 current items, both are included
  const redrawPlan = planMarketPreviews({
    publicItems: publicItems.slice(0, 2),
    index,
    rendererVersion: RENDERER_VERSION,
    redraw: true,
  })
  assert.deepEqual(
    redrawPlan.work.map(w => w.id),
    ["item_0001", "item_0002"]
  )
})

test("checkRenderedFolder verifies valid items and refuses bad names, types, symlinks, path tricks, bad sizes, and foreign text leaks", async () => {
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "market-previews-check-"))
  try {
    const hOk = hexHash("a")
    const hBadName = hexHash("b")
    const hBadType = hexHash("c")
    const hSymlink = hexHash("d")
    const hBadDim = hexHash("e")
    const hNoCard = hexHash("1")
    const hTooBig = hexHash("2")
    const hPathTrick = hexHash("3")
    const hAbsTrick = hexHash("7")
    const hSymlinkDir = hexHash("8")
    const hChanged = hexHash("4")
    const hInvalid = hexHash("5")
    const hLater = hexHash("6")

    const workList = [
      { id: "theme_ok_01", kind: "theme", hash: hOk },
      { id: "kb_badname1", kind: "keyboard", hash: hBadName },
      { id: "theme_png01", kind: "theme", hash: hBadType },
      { id: "theme_sym01", kind: "theme", hash: hSymlink },
      { id: "theme_dim01", kind: "theme", hash: hBadDim },
      { id: "theme_nocrd", kind: "theme", hash: hNoCard },
      { id: "theme_big01", kind: "theme", hash: hTooBig },
      { id: "theme_path1", kind: "theme", hash: hPathTrick },
      { id: "theme_abs01", kind: "theme", hash: hAbsTrick },
      { id: "theme_sdir1", kind: "theme", hash: hSymlinkDir },
      { id: "theme_hash1", kind: "theme", hash: hChanged },
      { id: "theme_inv01", kind: "theme", hash: hInvalid },
      { id: "theme_lat01", kind: "theme", hash: hLater },
    ]

    const liveItems = new Map(
      workList.map(w => [
        w.id,
        {
          id: w.id,
          kind: w.kind,
          name: `FOREIGN_SECRET_NAME_${w.id}`,
          description: `FOREIGN_SECRET_DESC_${w.id}`,
          contentHash: w.id === "theme_hash1" ? hexHash("9") : w.hash,
          publishedAt: "2026-12-01T00:00:00Z",
        },
      ])
    )

    const writeItem = (id, files) => {
      const dir = path.join(tempRoot, id)
      fs.mkdirSync(dir, { recursive: true })
      for (const [filename, content] of Object.entries(files)) {
        fs.writeFileSync(path.join(dir, filename), content)
      }
    }

    // 1. Valid theme item
    writeItem("theme_ok_01", {
      "card.webp": makeVp8Webp(720, 592),
      "pc-light.webp": makeVp8xWebp(900, 240),
      "pc-dark.webp": makeVp8xWebp(900, 240),
      "phone-light.webp": makeVp8xWebp(780, 416),
      "phone-dark.webp": makeVp8xWebp(780, 416),
    })
    // 2. Keyboard with theme-only name pc-light
    writeItem("kb_badname1", {
      "card.webp": makeVp8Webp(720, 468),
      "pc-light.webp": makeVp8Webp(780, 400),
    })
    // 3. Wrong file type (PNG bytes disguised as .webp)
    writeItem("theme_png01", {
      "card.webp": Buffer.from([0x89, 0x50, 0x4e, 0x47, ...new Array(32).fill(0)]),
    })
    // 4. Symlink trick inside item folder
    const outsideFile = path.join(os.tmpdir(), `outside-${Date.now()}.webp`)
    fs.writeFileSync(outsideFile, makeVp8Webp(720, 592))
    fs.mkdirSync(path.join(tempRoot, "theme_sym01"), { recursive: true })
    fs.symlinkSync(outsideFile, path.join(tempRoot, "theme_sym01", "card.webp"))
    // 5. WebP header dimensions do not match result.json
    writeItem("theme_dim01", {
      "card.webp": makeVp8Webp(720, 592),
    })
    // 6. Missing card
    writeItem("theme_nocrd", {
      "pc-light.webp": makeVp8xWebp(900, 240),
    })
    // 7. File larger than 600 KB
    writeItem("theme_big01", {
      "card.webp": makeVp8Webp(720, 592, MAX_IMAGE_BYTES),
    })
    // 8. Path traversal & absolute path name in result.json
    writeItem("theme_path1", {
      "card.webp": makeVp8Webp(720, 592),
    })
    writeItem("theme_abs01", {
      "card.webp": makeVp8Webp(720, 592),
    })
    // 8b. Symlinked item directory
    const outsideDir = fs.mkdtempSync(path.join(os.tmpdir(), "outside-dir-"))
    fs.writeFileSync(path.join(outsideDir, "card.webp"), makeVp8Webp(720, 592))
    fs.symlinkSync(outsideDir, path.join(tempRoot, "theme_sdir1"))
    // 9. Hash changed on live API
    writeItem("theme_hash1", {
      "card.webp": makeVp8Webp(720, 592),
    })

    fs.writeFileSync(
      path.join(tempRoot, "result.json"),
      JSON.stringify({
        items: {
          theme_ok_01: {
            status: "ok",
            kind: "theme",
            hash: hOk,
            files: {
              card: [720, 592],
              "pc-light": [900, 240],
              "pc-dark": [900, 240],
              "phone-light": [780, 416],
              "phone-dark": [780, 416],
            },
          },
          kb_badname1: {
            status: "ok",
            kind: "keyboard",
            hash: hBadName,
            files: { card: [720, 468], "pc-light": [780, 400] },
          },
          theme_png01: {
            status: "ok",
            kind: "theme",
            hash: hBadType,
            files: { card: [720, 592] },
          },
          theme_sym01: {
            status: "ok",
            kind: "theme",
            hash: hSymlink,
            files: { card: [720, 592] },
          },
          theme_dim01: {
            status: "ok",
            kind: "theme",
            hash: hBadDim,
            files: { card: [700, 592] },
          },
          theme_nocrd: {
            status: "ok",
            kind: "theme",
            hash: hNoCard,
            files: { "pc-light": [900, 240] },
          },
          theme_big01: {
            status: "ok",
            kind: "theme",
            hash: hTooBig,
            files: { card: [720, 592] },
          },
          theme_path1: {
            status: "ok",
            kind: "theme",
            hash: hPathTrick,
            files: { card: [720, 592], "../escape": [100, 100] },
          },
          theme_abs01: {
            status: "ok",
            kind: "theme",
            hash: hAbsTrick,
            files: { card: [720, 592], "/etc/passwd": [100, 100] },
          },
          theme_sdir1: {
            status: "ok",
            kind: "theme",
            hash: hSymlinkDir,
            files: { card: [720, 592] },
          },
          theme_hash1: {
            status: "ok",
            kind: "theme",
            hash: hChanged,
            files: { card: [720, 592] },
          },
          theme_inv01: {
            status: "invalid",
            kind: "theme",
            hash: hInvalid,
          },
          theme_lat01: {
            status: "later",
            kind: "theme",
            hash: hLater,
          },
          // Extra item not in work list
          unsolicited1: {
            status: "ok",
            kind: "theme",
            hash: hexHash("0"),
            files: { card: [720, 592] },
          },
        },
      })
    )

    const logs = []
    const checked = await checkRenderedFolder({
      folder: tempRoot,
      workList,
      apiBase: "https://market.example",
      fetchImpl: async url => {
        const id = decodeURIComponent(url.split("/").pop())
        const item = liveItems.get(id)
        return item ? jsonResponse({ item }) : jsonResponse({ error: "not found" }, 404)
      },
      log: msg => logs.push(msg),
    })

    // Only theme_ok_01 and theme_inv01 are accepted; theme_lat01 is later.
    assert.deepEqual(
      checked.accepted.map(a => [a.id, a.status]),
      [
        ["theme_ok_01", "ok"],
        ["theme_inv01", "invalid"],
      ]
    )
    assert.deepEqual(
      checked.later.map(l => l.id),
      ["theme_lat01"]
    )
    const refusedIds = new Set(checked.refused.map(r => r.id))
    for (const id of [
      "kb_badname1",
      "theme_png01",
      "theme_sym01",
      "theme_dim01",
      "theme_nocrd",
      "theme_big01",
      "theme_path1",
      "theme_abs01",
      "theme_sdir1",
      "theme_hash1",
      "unsolicited1",
    ]) {
      assert.equal(refusedIds.has(id), true, `expected ${id} to be refused`)
      assert.equal(
        logs.some(line => line.includes(id)),
        true,
        `expected ${id} in refusal log`
      )
    }
    // Never log foreign names or descriptions
    assert.equal(
      logs.some(line => line.includes("FOREIGN_SECRET_")),
      false,
      "must never log foreign item name or description"
    )

    fs.rmSync(outsideFile, { force: true })
    fs.rmSync(outsideDir, { recursive: true, force: true })
  } finally {
    fs.rmSync(tempRoot, { recursive: true, force: true })
  }
})

test("checkRenderedFolder refuses out-of-range dimensions (<16 or >2000) and non-webp files on disk", async () => {
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "market-previews-dim-"))
  try {
    const hSmall = hexHash("a")
    const hLarge = hexHash("b")
    const hExtraPng = hexHash("c")
    const workList = [
      { id: "item_small_1", kind: "theme", hash: hSmall },
      { id: "item_large_1", kind: "theme", hash: hLarge },
      { id: "item_extra_1", kind: "theme", hash: hExtraPng },
    ]
    fs.mkdirSync(path.join(tempRoot, "item_small_1"))
    fs.writeFileSync(path.join(tempRoot, "item_small_1", "card.webp"), makeVp8Webp(15, 100))
    fs.mkdirSync(path.join(tempRoot, "item_large_1"))
    fs.writeFileSync(path.join(tempRoot, "item_large_1", "card.webp"), makeVp8Webp(2001, 100))
    fs.mkdirSync(path.join(tempRoot, "item_extra_1"))
    fs.writeFileSync(path.join(tempRoot, "item_extra_1", "card.webp"), makeVp8Webp(720, 592))
    fs.writeFileSync(path.join(tempRoot, "item_extra_1", "card.png"), Buffer.from("png"))

    fs.writeFileSync(
      path.join(tempRoot, "result.json"),
      JSON.stringify({
        items: {
          item_small_1: { status: "ok", kind: "theme", hash: hSmall, files: { card: [15, 100] } },
          item_large_1: { status: "ok", kind: "theme", hash: hLarge, files: { card: [2001, 100] } },
          item_extra_1: { status: "ok", kind: "theme", hash: hExtraPng, files: { card: [720, 592] } },
        },
      })
    )

    const checked = await checkRenderedFolder({
      folder: tempRoot,
      workList,
      fetchImpl: async url => {
        const id = decodeURIComponent(url.split("/").pop())
        const entry = workList.find(w => w.id === id)
        return jsonResponse({
          item: {
            id: entry.id,
            kind: entry.kind,
            contentHash: entry.hash,
            publishedAt: "2026-12-01T00:00:00Z",
          },
        })
      },
      log: () => {},
    })
    assert.equal(checked.accepted.length, 0)
    assert.equal(checked.refused.length, 3)
  } finally {
    fs.rmSync(tempRoot, { recursive: true, force: true })
  }
})

test("publishMarketPreviews uploads pictures first, writes contract index.json with cache headers, handles invalid/later, and removes only after 404", async () => {
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "market-previews-pub-"))
  try {
    const oldHash = hexHash("1")
    const newHash = hexHash("2")
    const invalidHash = hexHash("3")
    const withdrawnHash = hexHash("4")
    const stillLiveHash = hexHash("5")
    const errorCheckHash = hexHash("6")

    const oldDir = previewDirFor(oldHash, RENDERER_VERSION)
    const newDir = previewDirFor(newHash, RENDERER_VERSION)
    const invalidDir = previewDirFor(invalidHash, RENDERER_VERSION)
    const withdrawnDir = previewDirFor(withdrawnHash, RENDERER_VERSION)
    const stillLiveDir = previewDirFor(stillLiveHash, RENDERER_VERSION)
    const errorCheckDir = previewDirFor(errorCheckHash, RENDERER_VERSION)

    const initialIndex = {
      version: 1,
      items: {
        theme_upd_01: {
          kind: "theme",
          hash: oldHash,
          dir: oldDir,
          files: { card: [720, 592] },
        },
        withdrawn_01: {
          kind: "theme",
          hash: withdrawnHash,
          dir: withdrawnDir,
          files: { card: [720, 592] },
        },
        still_live_1: {
          kind: "keyboard",
          hash: stillLiveHash,
          dir: stillLiveDir,
          files: { card: [720, 468] },
        },
        api_error_01: {
          kind: "theme",
          hash: errorCheckHash,
          dir: errorCheckDir,
          files: { card: [720, 592] },
        },
      },
    }

    const oldKey = `${PREVIEW_PREFIX}theme_upd_01/${oldDir}/card.webp`
    const withdrawnKey = `${PREVIEW_PREFIX}withdrawn_01/${withdrawnDir}/card.webp`
    const stillLiveKey = `${PREVIEW_PREFIX}still_live_1/${stillLiveDir}/card.webp`
    const errorKey = `${PREVIEW_PREFIX}api_error_01/${errorCheckDir}/card.webp`

    const mem = createMemoryStorage(initialIndex, {
      [oldKey]: { bytes: Buffer.from("old") },
      [withdrawnKey]: { bytes: Buffer.from("withdrawn") },
      [stillLiveKey]: { bytes: Buffer.from("live") },
      [errorKey]: { bytes: Buffer.from("err") },
    })

    const cardPath = path.join(tempRoot, "card.webp")
    const pcLightPath = path.join(tempRoot, "pc-light.webp")
    fs.writeFileSync(cardPath, makeVp8Webp(720, 592))
    fs.writeFileSync(pcLightPath, makeVp8xWebp(900, 240))

    const outcome = await publishMarketPreviews({
      storage: mem.storage,
      checkedItems: [
        {
          id: "theme_upd_01",
          kind: "theme",
          hash: newHash,
          status: "ok",
          files: { card: [720, 592], "pc-light": [900, 240] },
          localPaths: { card: cardPath, "pc-light": pcLightPath },
        },
        {
          id: "theme_inv_01",
          kind: "theme",
          hash: invalidHash,
          status: "invalid",
          files: {},
          localPaths: {},
        },
      ],
      removeIds: ["withdrawn_01", "still_live_1", "api_error_01"],
      apiBase: "https://market.example",
      fetchImpl: async url => {
        const id = decodeURIComponent(url.split("/").pop())
        if (id === "withdrawn_01") return jsonResponse({ error: "not found" }, 404)
        if (id === "still_live_1") {
          return jsonResponse({
            item: {
              id,
              kind: "keyboard",
              contentHash: stillLiveHash,
              publishedAt: "2026-12-01T00:00:00Z",
            },
          })
        }
        return jsonResponse({ error: "rate limited" }, 429)
      },
      log: () => {},
    })

    // Order: new pictures -> index.json -> old pictures; withdrawn pictures before index.json
    const putFileIndices = mem.ops
      .map((o, i) => (o.op === "putFile" ? i : -1))
      .filter(i => i >= 0)
    const putIndexIdx = mem.ops.findIndex(o => o.op === "putJson" && o.key === INDEX_KEY)
    const deleteIdx = key => mem.ops.findIndex(o => o.op === "deleteObject" && o.key === key)

    assert.equal(putFileIndices.length, 2)
    assert.ok(putFileIndices.every(i => i < putIndexIdx), "pictures must upload before index.json")
    assert.ok(deleteIdx(oldKey) > putIndexIdx, "old pictures go after index.json")
    assert.ok(deleteIdx(withdrawnKey) < putIndexIdx, "withdrawn pictures go before index.json")

    // Cache headers match contract
    for (const i of putFileIndices) {
      assert.equal(mem.ops[i].options.contentType, "image/webp")
      assert.equal(mem.ops[i].options.cacheControl, PICTURE_CACHE_CONTROL)
    }
    assert.equal(mem.ops[putIndexIdx].options.cacheControl, INDEX_CACHE_CONTROL)

    // Exact index contract format
    assert.deepEqual(outcome.index, {
      version: 1,
      items: Object.assign(Object.create(null), {
        api_error_01: {
          kind: "theme",
          hash: errorCheckHash,
          dir: errorCheckDir,
          files: { card: [720, 592] },
        },
        still_live_1: {
          kind: "keyboard",
          hash: stillLiveHash,
          dir: stillLiveDir,
          files: { card: [720, 468] },
        },
        theme_inv_01: {
          kind: "theme",
          hash: invalidHash,
          dir: invalidDir,
          files: {},
        },
        theme_upd_01: {
          kind: "theme",
          hash: newHash,
          dir: newDir,
          files: {
            card: [720, 592],
            "pc-light": [900, 240],
          },
        },
      }),
    })

    // Only old folder of updated item + 404-confirmed withdrawn item were deleted
    assert.deepEqual(outcome.confirmedWithdrawals, ["withdrawn_01"])
    assert.deepEqual(outcome.deletedKeys.sort(), [oldKey, withdrawnKey].sort())
    assert.equal(mem.objects.has(stillLiveKey), true)
    assert.equal(mem.objects.has(errorKey), true)
    assert.equal(
      mem.objects.has(`${PREVIEW_PREFIX}theme_upd_01/${newDir}/card.webp`),
      true
    )
    assert.equal(
      mem.objects.has(`${PREVIEW_PREFIX}theme_upd_01/${newDir}/pc-light.webp`),
      true
    )

    // When `later` items exist, publish records a retry entry with empty files and retryAt.
    const laterMem = createMemoryStorage(null)
    const laterNow = new Date("2026-12-01T00:00:00.000Z")
    const laterHash = hexHash("a")
    const laterOutcome = await publishMarketPreviews({
      storage: laterMem.storage,
      checkedItems: [
        {
          id: "theme_lat_01",
          kind: "theme",
          hash: laterHash,
          status: "later",
          files: {},
          localPaths: {},
        },
      ],
      removeIds: [],
      now: laterNow,
      log: () => {},
    })
    assert.equal(laterOutcome.indexWritten, true)
    assert.deepEqual(laterMem.getIndex().items.theme_lat_01, {
      kind: "theme",
      hash: laterHash,
      dir: previewDirFor(laterHash, RENDERER_VERSION),
      files: {},
      tries: 1,
      retryAt: "2026-12-01T00:15:00.000Z",
    })
    assert.deepEqual(laterOutcome.uploadedKeys, [])
  } finally {
    fs.rmSync(tempRoot, { recursive: true, force: true })
  }
})

test("a withdrawn item stays in the index until its pictures are deleted", async () => {
  const hash = hexHash("4")
  const dir = previewDirFor(hash, RENDERER_VERSION)
  const entry = { kind: "theme", hash, dir, files: { card: [720, 592] } }
  const mem = createMemoryStorage(
    { version: 1, items: { withdrawn_01: entry } },
    { [`${PREVIEW_PREFIX}withdrawn_01/${dir}/card.webp`]: { bytes: Buffer.from("x") } }
  )
  mem.storage.deleteObject = async () => {
    throw new Error("R2 is down")
  }
  await assert.rejects(
    publishMarketPreviews({
      storage: mem.storage,
      removeIds: ["withdrawn_01"],
      fetchImpl: async () => jsonResponse({ error: "not found" }, 404),
      log: () => {},
    }),
    /R2 is down/
  )
  assert.deepEqual(mem.getIndex().items.withdrawn_01, entry)
})

test("a failed redraw keeps pictures that are still right", async () => {
  const hash = hexHash("5")
  const dir = previewDirFor(hash, RENDERER_VERSION)
  const entry = { kind: "theme", hash, dir, files: { card: [720, 592] } }
  const mem = createMemoryStorage(
    { version: 1, items: { item_keep_01: entry } },
    { [`${PREVIEW_PREFIX}item_keep_01/${dir}/card.webp`]: { bytes: Buffer.from("x") } }
  )
  const result = await publishMarketPreviews({
    storage: mem.storage,
    retryItems: [{ id: "item_keep_01", kind: "theme", hash }],
    log: () => {},
  })
  assert.deepEqual(result.deletedKeys, [])
  assert.deepEqual(mem.getIndex().items.item_keep_01, entry)
})

test("ALLOWED_NAMES matches the contract for themes and keyboards", () => {
  assert.deepEqual(ALLOWED_NAMES.theme, [
    "card",
    "pc-light",
    "pc-dark",
    "phone-light",
    "phone-dark",
  ])
  assert.deepEqual(ALLOWED_NAMES.keyboard, [
    "card",
    "letters-light",
    "letters-dark",
    "numbers-light",
    "numbers-dark",
    "symbols-light",
    "symbols-dark",
  ])
})

test("Finding 1: parseWebpHeader rejects WebP polyglots, chunkless VP8X, extra chunks on VP8/VP8L, and unknown FourCCs", () => {
  const html = Buffer.from("<html><body><script>alert(1)</script></body></html>")

  // Chunkless VP8X (no image chunk at all)
  const chunklessVp8x = Buffer.alloc(30)
  chunklessVp8x.write("RIFF", 0, "ascii")
  chunklessVp8x.writeUInt32LE(chunklessVp8x.length - 8, 4)
  chunklessVp8x.write("WEBP", 8, "ascii")
  chunklessVp8x.write("VP8X", 12, "ascii")
  chunklessVp8x.writeUInt32LE(10, 16)
  chunklessVp8x[24] = 0xcf
  chunklessVp8x[25] = 0x02
  chunklessVp8x[27] = 0x4f
  chunklessVp8x[28] = 0x02
  assert.equal(parseWebpHeader(chunklessVp8x), null)

  // VP8X followed immediately by arbitrary HTML (polyglot)
  const vp8xPolyglot = Buffer.concat([chunklessVp8x, html])
  vp8xPolyglot.writeUInt32LE(vp8xPolyglot.length - 8, 4)
  assert.equal(parseWebpHeader(vp8xPolyglot), null)

  // VP8X with unknown FourCC chunk + valid image chunk
  const unknownChunk = Buffer.alloc(12)
  unknownChunk.write("JUNK", 0, "ascii")
  unknownChunk.writeUInt32LE(4, 4)
  const vp8xWithUnknown = Buffer.concat([makeVp8xWebp(720, 592), unknownChunk])
  vp8xWithUnknown.writeUInt32LE(vp8xWithUnknown.length - 8, 4)
  assert.equal(parseWebpHeader(vp8xWithUnknown), null)

  // Simple VP8 with riffSize stretched to cover trailing HTML
  const vp8Polyglot = Buffer.concat([makeVp8Webp(720, 592), html])
  vp8Polyglot.writeUInt32LE(vp8Polyglot.length - 8, 4)
  assert.equal(parseWebpHeader(vp8Polyglot), null)

  // Simple VP8 followed by a second valid WebP chunk (must have only that one chunk)
  const xmpChunk = Buffer.alloc(12)
  xmpChunk.write("XMP ", 0, "ascii")
  xmpChunk.writeUInt32LE(4, 4)
  const vp8TwoChunks = Buffer.concat([makeVp8Webp(720, 592), xmpChunk])
  vp8TwoChunks.writeUInt32LE(vp8TwoChunks.length - 8, 4)
  assert.equal(parseWebpHeader(vp8TwoChunks), null)

  // Simple VP8L with riffSize stretched to cover trailing HTML
  const vp8lPolyglot = Buffer.concat([makeVp8lWebp(780, 416), html])
  vp8lPolyglot.writeUInt32LE(vp8lPolyglot.length - 8, 4)
  assert.equal(parseWebpHeader(vp8lPolyglot), null)

  // Simple VP8L followed by a second chunk
  const vp8lTwoChunks = Buffer.concat([makeVp8lWebp(780, 416), xmpChunk])
  vp8lTwoChunks.writeUInt32LE(vp8lTwoChunks.length - 8, 4)
  assert.equal(parseWebpHeader(vp8lTwoChunks), null)
})

test("Finding 2: item-id maps are null-prototype and safe for __proto__, constructor, toString, hasOwnProperty", async () => {
  const hash = hexHash("a")
  const dir = previewDirFor(hash, RENDERER_VERSION)
  // JSON.parse creates an own "__proto__" property on wire payloads
  const parsedWire = JSON.parse(
    `{"version":1,"items":{"__proto__":{"kind":"theme","hash":"${hash}","dir":"${dir}","files":{"card":[720,592]}}}}`
  )
  const validated = validateIndex(parsedWire)
  assert.equal(Object.getPrototypeOf(validated.items), null)
  assert.equal(Object.hasOwn(validated.items, "__proto__"), true)
  assert.deepEqual(Object.keys(validated.items), ["__proto__"])
  assert.equal(validated.items.kind, undefined)

  // publishMarketPreviews against an empty index must ignore prototype names in removeIds
  const mem = createMemoryStorage(null)
  let fetchCount = 0
  const pubOutcome = await publishMarketPreviews({
    storage: mem.storage,
    removeIds: ["toString", "constructor", "__proto__", "hasOwnProperty"],
    fetchImpl: async () => {
      fetchCount += 1
      return jsonResponse({ error: "not found" }, 404)
    },
    log: () => {},
  })
  assert.equal(fetchCount, 0)
  assert.equal(pubOutcome.indexWritten, false)
  assert.equal(Object.getPrototypeOf(pubOutcome.index.items), null)
  assert.equal(mem.ops.some(o => o.op === "listKeys" || o.op === "putJson"), false)

  // planMarketPreviews must not mistake Object.prototype properties for existing items
  const plan = planMarketPreviews({
    publicItems: [
      { id: "toString", kind: "theme", hash, publishedAt: "2026-12-01T00:00:00Z" },
      { id: "__proto__", kind: "theme", hash, publishedAt: "2026-12-02T00:00:00Z" },
    ],
    index: { version: 1, items: {} },
    rendererVersion: RENDERER_VERSION,
  })
  assert.deepEqual(
    plan.work.map(w => w.id),
    ["toString", "__proto__"]
  )

  // checkRenderedFolder must treat missing "__proto__" in result.json as missing (not Object.prototype)
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "market-previews-proto-"))
  try {
    fs.writeFileSync(path.join(tempRoot, "result.json"), JSON.stringify({ items: {} }))
    const checked = await checkRenderedFolder({
      folder: tempRoot,
      workList: [{ id: "__proto__", kind: "theme", hash }],
      fetchImpl: async () => {
        throw new Error("should not call API for missing result entry")
      },
      log: () => {},
    })
    assert.equal(checked.accepted.length, 0)
    assert.equal(checked.refused.length, 1)
    assert.equal(checked.refused[0].reason, "missing result entry")
  } finally {
    fs.rmSync(tempRoot, { recursive: true, force: true })
  }
})

test("Finding 3: unified retry backoff, validation, old-picture cleanup, and new-before-retry priority", async () => {
  const h1 = hexHash("1")
  const h2 = hexHash("2")
  const h3 = hexHash("3")
  const h4 = hexHash("4")
  const d1 = previewDirFor(h1, RENDERER_VERSION)
  const d2 = previewDirFor(h2, RENDERER_VERSION)

  // 1. validateIndex accepts valid tries + retryAt and rejects invalid ones
  const validRetryIndex = validateIndex({
    version: 1,
    items: {
      retry_item_1: {
        kind: "theme",
        hash: h1,
        dir: d1,
        files: {},
        tries: 2,
        retryAt: "2026-12-01T01:00:00.000Z",
      },
    },
  })
  assert.equal(validRetryIndex.items.retry_item_1.tries, 2)
  assert.equal(validRetryIndex.items.retry_item_1.retryAt, "2026-12-01T01:00:00.000Z")

  for (const badEntry of [
    { kind: "theme", hash: h1, dir: d1, files: {}, tries: 0, retryAt: "2026-12-01T01:00:00.000Z" },
    { kind: "theme", hash: h1, dir: d1, files: {}, tries: 1.5, retryAt: "2026-12-01T01:00:00.000Z" },
    { kind: "theme", hash: h1, dir: d1, files: {}, tries: 1, retryAt: "not-a-date" },
    { kind: "theme", hash: h1, dir: d1, files: {}, tries: 1 },
    { kind: "theme", hash: h1, dir: d1, files: {}, retryAt: "2026-12-01T01:00:00.000Z" },
    {
      kind: "theme",
      hash: h1,
      dir: d1,
      files: { card: [720, 592] },
      tries: 1,
      retryAt: "2026-12-01T01:00:00.000Z",
    },
  ]) {
    assert.throws(() => validateIndex({ version: 1, items: { bad_entry_01: badEntry } }))
  }

  // 2. checkRenderedFolder puts later, refused, and missing work items into retry (never unsolicited items)
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "market-previews-retry-"))
  try {
    fs.mkdirSync(path.join(tempRoot, "item_refuse1"))
    fs.writeFileSync(
      path.join(tempRoot, "result.json"),
      JSON.stringify({
        items: {
          item_later_1: { status: "later", kind: "theme", hash: h1 },
          item_refuse1: { status: "ok", kind: "theme", hash: h2, files: { card: [720, 592] } },
          // item_miss_01 intentionally omitted
          unsolicited9: { status: "ok", kind: "theme", hash: h4, files: { card: [720, 592] } },
        },
      })
    )
    const checked = await checkRenderedFolder({
      folder: tempRoot,
      workList: [
        { id: "item_later_1", kind: "theme", hash: h1 },
        { id: "item_refuse1", kind: "theme", hash: h2 },
        { id: "item_miss_01", kind: "keyboard", hash: h3 },
      ],
      fetchImpl: async url => {
        const id = decodeURIComponent(url.split("/").pop())
        const hash = id === "item_refuse1" ? h2 : h1
        return jsonResponse({
          item: { id, kind: "theme", contentHash: hash, publishedAt: "2026-12-01T00:00:00Z" },
        })
      },
      log: () => {},
    })
    assert.deepEqual(
      checked.retry.map(r => r.id),
      ["item_later_1", "item_refuse1", "item_miss_01"]
    )

    // CLI check must still exit 0 and write --out when items are refused
    const workPath = path.join(tempRoot, "work.json")
    const outPath = path.join(tempRoot, "checked.json")
    fs.writeFileSync(
      workPath,
      JSON.stringify([{ id: "item_miss_01", kind: "keyboard", hash: h3 }])
    )
    const cli = spawnSync(
      process.execPath,
      [SCRIPT_PATH, "check", tempRoot, "--work", workPath, "--out", outPath],
      { encoding: "utf8" }
    )
    assert.equal(cli.status, 0, cli.stderr)
    const written = JSON.parse(fs.readFileSync(outPath, "utf8"))
    assert.deepEqual(
      written.retry.map(r => r.id),
      ["item_miss_01"]
    )
  } finally {
    fs.rmSync(tempRoot, { recursive: true, force: true })
  }

  // 3. Backoff schedule: 15m -> 1h -> 6h -> 24h -> 24h, resets on hash change, cleans old pictures
  const oldKey = `${PREVIEW_PREFIX}item_retry_1/${d1}/card.webp`
  const mem = createMemoryStorage(
    {
      version: 1,
      items: {
        item_retry_1: { kind: "theme", hash: h1, dir: d1, files: { card: [720, 592] } },
      },
    },
    { [oldKey]: { bytes: Buffer.from("old-good-pic") } }
  )

  const baseMs = Date.parse("2026-12-01T00:00:00.000Z")
  const expectedDelaysMin = [15, 60, 360, 1440, 1440]
  for (let i = 0; i < expectedDelaysMin.length; i++) {
    const now = new Date(baseMs + i * 24 * 60 * 60 * 1000)
    const out = await publishMarketPreviews({
      storage: mem.storage,
      retryItems: [{ id: "item_retry_1", kind: "theme", hash: h2 }],
      now,
      log: () => {},
    })
    assert.equal(out.indexWritten, true)
    assert.deepEqual(out.index.items.item_retry_1, {
      kind: "theme",
      hash: h2,
      dir: d2,
      files: {},
      tries: i + 1,
      retryAt: new Date(now.getTime() + expectedDelaysMin[i] * 60 * 1000).toISOString(),
    })
    if (i === 0) {
      // Old pictures from hash h1 must be deleted after index.json was written
      assert.equal(mem.objects.has(oldKey), false)
      const putIndexIdx = mem.ops.findIndex(o => o.op === "putJson" && o.key === INDEX_KEY)
      const delOldIdx = mem.ops.findIndex(o => o.op === "deleteObject" && o.key === oldKey)
      assert.ok(delOldIdx > putIndexIdx, "old pictures must be cleaned up after index.json")
    }
  }

  // Changing hash resets tries to 1
  const resetNow = new Date("2026-12-10T00:00:00.000Z")
  const resetOut = await publishMarketPreviews({
    storage: mem.storage,
    retryItems: [{ id: "item_retry_1", kind: "theme", hash: h3 }],
    now: resetNow,
    log: () => {},
  })
  assert.equal(resetOut.index.items.item_retry_1.tries, 1)
  assert.equal(
    resetOut.index.items.item_retry_1.retryAt,
    new Date(resetNow.getTime() + 15 * 60 * 1000).toISOString()
  )

  // 4. planMarketPreviews: respects retryAt, prioritizes new items before due retries, redraw takes all
  const planIndex = {
    version: 1,
    items: {
      retry_due_01: {
        kind: "theme",
        hash: h1,
        dir: d1,
        files: {},
        tries: 2,
        retryAt: "2026-12-01T01:00:00.000Z",
      },
      retry_wait_1: {
        kind: "theme",
        hash: h2,
        dir: d2,
        files: {},
        tries: 1,
        retryAt: "2026-12-01T03:00:00.000Z",
      },
      invalid_it_1: {
        kind: "theme",
        hash: h3,
        dir: previewDirFor(h3, RENDERER_VERSION),
        files: {},
      },
    },
  }
  const publicItems = [
    // Oldest publishedAt is a due retry, newest is a brand-new item
    { id: "retry_due_01", kind: "theme", hash: h1, publishedAt: "2026-11-01T00:00:00Z" },
    { id: "retry_wait_1", kind: "theme", hash: h2, publishedAt: "2026-11-02T00:00:00Z" },
    { id: "invalid_it_1", kind: "theme", hash: h3, publishedAt: "2026-11-03T00:00:00Z" },
    { id: "brand_new_01", kind: "theme", hash: h4, publishedAt: "2026-12-01T00:00:00Z" },
  ]
  const planNow = new Date("2026-12-01T02:00:00.000Z")

  // With maxItems=1, brand-new item must beat older due retry
  const capped = planMarketPreviews({
    publicItems,
    index: planIndex,
    maxItems: 1,
    now: planNow,
  })
  assert.deepEqual(
    capped.work.map(w => w.id),
    ["brand_new_01"]
  )

  // With maxItems=10, new item first, then due retry; waiting retry and invalid are skipped
  const uncapped = planMarketPreviews({
    publicItems,
    index: planIndex,
    maxItems: 10,
    now: planNow,
  })
  assert.deepEqual(
    uncapped.work.map(w => w.id),
    ["brand_new_01", "retry_due_01"]
  )

  // With redraw=true, all items including waiting retry and invalid are selected
  const redrawAll = planMarketPreviews({
    publicItems,
    index: planIndex,
    redraw: true,
    maxItems: 10,
    now: planNow,
  })
  assert.deepEqual(
    new Set(redrawAll.work.map(w => w.id)),
    new Set(["brand_new_01", "retry_due_01", "retry_wait_1", "invalid_it_1"])
  )
})

test("Finding 4: failed delete keeps that entry, logs it, lets other items and index.json proceed, and fails at the end", async () => {
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "market-previews-deliso-"))
  try {
    const hOld1 = hexHash("1")
    const hOld2 = hexHash("2")
    const hNew1 = hexHash("3")
    const hNew2 = hexHash("4")
    const hW1 = hexHash("5")
    const hW2 = hexHash("6")
    const dOld1 = previewDirFor(hOld1, RENDERER_VERSION)
    const dOld2 = previewDirFor(hOld2, RENDERER_VERSION)
    const dNew1 = previewDirFor(hNew1, RENDERER_VERSION)
    const dNew2 = previewDirFor(hNew2, RENDERER_VERSION)
    const dW1 = previewDirFor(hW1, RENDERER_VERSION)
    const dW2 = previewDirFor(hW2, RENDERER_VERSION)

    const kOld1 = `${PREVIEW_PREFIX}upd_fail_001/${dOld1}/card.webp`
    const kOld2 = `${PREVIEW_PREFIX}upd_ok_00002/${dOld2}/card.webp`
    const kW1 = `${PREVIEW_PREFIX}wd_fail_0001/${dW1}/card.webp`
    const kW2 = `${PREVIEW_PREFIX}wd_ok_000002/${dW2}/card.webp`

    const mem = createMemoryStorage(
      {
        version: 1,
        items: {
          upd_fail_001: { kind: "theme", hash: hOld1, dir: dOld1, files: { card: [720, 592] } },
          upd_ok_00002: { kind: "theme", hash: hOld2, dir: dOld2, files: { card: [720, 592] } },
          wd_fail_0001: { kind: "theme", hash: hW1, dir: dW1, files: { card: [720, 592] } },
          wd_ok_000002: { kind: "theme", hash: hW2, dir: dW2, files: { card: [720, 592] } },
        },
      },
      {
        [kOld1]: { bytes: Buffer.from("old1") },
        [kOld2]: { bytes: Buffer.from("old2") },
        [kW1]: { bytes: Buffer.from("w1") },
        [kW2]: { bytes: Buffer.from("w2") },
      }
    )

    const origDelete = mem.storage.deleteObject.bind(mem.storage)
    mem.storage.deleteObject = async key => {
      if (key === kW1 || key === kOld1) {
        throw new Error(`delete failed for ${key}`)
      }
      return origDelete(key)
    }

    const cardPath = path.join(tempRoot, "card.webp")
    fs.writeFileSync(cardPath, makeVp8Webp(720, 592))

    const logs = []
    await assert.rejects(
      publishMarketPreviews({
        storage: mem.storage,
        checkedItems: [
          {
            id: "upd_fail_001",
            kind: "theme",
            hash: hNew1,
            status: "ok",
            files: { card: [720, 592] },
            localPaths: { card: cardPath },
          },
          {
            id: "upd_ok_00002",
            kind: "theme",
            hash: hNew2,
            status: "ok",
            files: { card: [720, 592] },
            localPaths: { card: cardPath },
          },
        ],
        removeIds: ["wd_fail_0001", "wd_ok_000002"],
        fetchImpl: async () => jsonResponse({ error: "not found" }, 404),
        log: msg => logs.push(msg),
      }),
      /Failed to delete pictures/
    )

    // index.json was still written: wd_fail_0001 kept, wd_ok_000002 removed, both updates published
    const savedIndex = mem.getIndex()
    assert.equal(Object.hasOwn(savedIndex.items, "wd_fail_0001"), true)
    assert.equal(Object.hasOwn(savedIndex.items, "wd_ok_000002"), false)
    assert.equal(savedIndex.items.upd_fail_001.dir, dNew1)
    assert.equal(savedIndex.items.upd_ok_00002.dir, dNew2)

    // wd_ok_000002 and superseded upd_ok_00002 were still deleted despite earlier failures
    assert.equal(mem.objects.has(kW2), false)
    assert.equal(mem.objects.has(kOld2), false)
    assert.equal(mem.objects.has(kW1), true)
    assert.equal(mem.objects.has(kOld1), true)

    // Both failures were logged
    assert.equal(logs.some(l => l.includes("wd_fail_0001")), true)
    assert.equal(logs.some(l => l.includes("upd_fail_001")), true)
  } finally {
    fs.rmSync(tempRoot, { recursive: true, force: true })
  }
})

test("Finding 6: main sanitizes control characters and :: before printing errors", () => {
  const tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), "market-previews-log-"))
  try {
    const workPath = path.join(tempRoot, "work.json")
    fs.writeFileSync(workPath, "[]")
    const malicious = "/nonexistent\n::error::pwned\r:::add-mask::secret\x1b[31m"
    const res = spawnSync(process.execPath, [SCRIPT_PATH, "check", malicious, "--work", workPath], {
      encoding: "utf8",
    })
    assert.notEqual(res.status, 0)
    const stderr = res.stderr.replace(/\n$/, "")
    assert.match(stderr, /Render folder does not exist/)
    assert.equal(stderr.includes("::"), false, `stderr still contains :: -> ${JSON.stringify(stderr)}`)
    assert.equal(
      /[\u0000-\u001f\u007f-\u009f]/.test(stderr),
      false,
      `stderr still contains control chars -> ${JSON.stringify(stderr)}`
    )
  } finally {
    fs.rmSync(tempRoot, { recursive: true, force: true })
  }
})
