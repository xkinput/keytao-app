// Pinned Japanese (kagiroi, jaroomaji) and Bopomofo (bopomofo + terra_pinyin)
// scheme package definitions and repacking/precompilation builders for sync-schemes-cdn.mjs.

import { execFile, spawn } from "node:child_process"
import crypto from "node:crypto"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { promisify } from "node:util"
import { DEFAULT_CDN_BASE_URL } from "./r2-storage.mjs"

const execFileAsync = promisify(execFile)
const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(SCRIPT_DIR, "../..")

export const KEYTAO_MODIFICATION_DATE = "2026-12-30"
const FIXED_ZIP_MTIME = new Date("2026-01-01T00:00:00Z")

const GPL3_LICENSE_PATH = path.join(REPO_ROOT, "flutter_app/assets/licenses/libjd-engine-LICENSE.txt")
const APACHE2_LICENSE_PATH = path.join(REPO_ROOT, "flutter_app/assets/licenses/opencc-LICENSE.txt")
const MOZC_LICENSE_PATH = path.join(SCRIPT_DIR, "licenses/mozc-BSD-3-Clause.txt")
export const KAGIROI_PATCH_PATH = path.join(SCRIPT_DIR, "patches/kagiroi.patch")
const KAGIROI_PATCHED_FILES = [
  "kagiroi.yaml",
  "lua/kagiroi/kagiroi_viterbi.lua",
  "lua/kagiroi/kagiroi_translator.lua",
  "lua/kagiroi/kagiroi_kana_speller.lua",
  "lua/kagiroi/kagiroi_flick_speller.lua",
]
const RIME_DEPLOY_C_PATH = path.join(REPO_ROOT, "scripts/rime-deploy.c")
const LIBRIME_VERSIONS_ENV_PATH = path.join(REPO_ROOT, "scripts/librime-versions.env")
const SELF_PATH = fileURLToPath(import.meta.url)
// Every repository file this script needs; sync-cdn.yml must check out all of them.
export const BUILD_SCRIPT_FILES = [
  SELF_PATH,
  path.join(SCRIPT_DIR, "r2-storage.mjs"),
  MOZC_LICENSE_PATH,
  KAGIROI_PATCH_PATH,
  GPL3_LICENSE_PATH,
  APACHE2_LICENSE_PATH,
  RIME_DEPLOY_C_PATH,
  LIBRIME_VERSIONS_ENV_PATH,
].map((filePath) => path.relative(REPO_ROOT, filePath).split(path.sep).join("/"))

export function readPinnedVersions(envFilePath = LIBRIME_VERSIONS_ENV_PATH) {
  const content = fs.readFileSync(envFilePath, "utf8")
  const parse = key => {
    const match = content.match(new RegExp(`^${key}=([^\\s#]+)`, "m"))
    if (!match) {
      throw new Error(`Unable to parse ${key} from ${envFilePath}`)
    }
    return match[1].trim()
  }
  const librimeVersion = parse("LIBRIME_VERSION")
  if (!/^\d+\.\d+\.\d+/.test(librimeVersion)) {
    throw new Error(`Invalid LIBRIME_VERSION in ${envFilePath}: ${librimeVersion}`)
  }
  return {
    librimeVersion,
    librimeLuaRef: parse("LIBRIME_LUA_REF"),
    librimeLuaThirdpartyRef: parse("LIBRIME_LUA_THIRDPARTY_REF"),
    openccPortableVersion: parse("OPENCC_PORTABLE_VERSION"),
  }
}

export function readPinnedLibrimeVersion(envFilePath = LIBRIME_VERSIONS_ENV_PATH) {
  return readPinnedVersions(envFilePath).librimeVersion
}

export function librimeMajorMinor(version) {
  const match = String(version || "").trim().match(/^(\d+\.\d+)/)
  if (!match) {
    throw new Error(`Invalid librime version: ${version}`)
  }
  return match[1]
}

export function computePackagingHash({
  includeLibrime = true,
  librimeVersion = null,
  envFilePath = LIBRIME_VERSIONS_ENV_PATH,
} = {}) {
  const pinned = readPinnedVersions(envFilePath)
  const effectiveLibrime = librimeVersion || pinned.librimeVersion
  const hash = crypto.createHash("sha256")
  const addFile = (label, filePath) => {
    hash.update(`file:${label}\0`)
    hash.update(fs.readFileSync(filePath))
    hash.update("\0")
  }
  addFile("prebuilt-schemes.mjs", SELF_PATH)
  addFile("mozc-BSD-3-Clause.txt", MOZC_LICENSE_PATH)
  addFile("kagiroi.patch", KAGIROI_PATCH_PATH)
  addFile("gpl-3.0.txt", GPL3_LICENSE_PATH)
  addFile("apache-2.0.txt", APACHE2_LICENSE_PATH)
  if (includeLibrime) {
    addFile("rime-deploy.c", RIME_DEPLOY_C_PATH)
    hash.update(
      `versions:librime=${effectiveLibrime};lua=${pinned.librimeLuaRef};lua3p=${pinned.librimeLuaThirdpartyRef};opencc=${pinned.openccPortableVersion}\0`
    )
  }
  return hash.digest("hex").slice(0, 12)
}

export const PINNED_SCHEME_SOURCES = {
  kagiroi: {
    id: "kagiroi",
    repo: "rimeinn/rime-kagiroi",
    commit: "2bf07dd681594dcc5f30cf218b80148f70f12e87",
    flickCommit: "c0063cdbe58305db0720e094daad8e8dca9f8602",
    license: "GPL-3.0-only",
    licenseNote:
      "GPL-3.0-only; Mozc dictionary data under BSD-3-Clause (Google Inc., IPAdic/NAIST, ICOT, Okinawa); Niconico Pedia dictionary",
    assetName: "kagiroi.zip",
    sourceAssetName: "kagiroi-source.zip",
    needsLibrime: true,
  },
  jaroomaji: {
    id: "jaroomaji",
    repo: "lazyfoxchan/rime-jaroomaji",
    commit: "dd225fbf9452f19cc6b51635388f8b563503df75",
    license: "Apache-2.0",
    licenseNote:
      "Apache-2.0; Mozc dictionary under BSD-3-Clause (Google Inc., IPAdic/NAIST, ICOT, Okinawa); JMdict / KANJIDIC2 (EDRDG) under CC BY-SA 4.0",
    assetName: "jaroomaji.zip",
    sourceAssetName: "jaroomaji-source.zip",
    needsLibrime: true,
  },
  bopomofo: {
    id: "bopomofo",
    repo: "rime/rime-bopomofo",
    commit: "03edcf12bc5bcabf79a876eefc849943e8323eda",
    terraRepo: "rime/rime-terra-pinyin",
    terraCommit: "9883eb491ee51be286767c48999a47b6749fdba6",
    license: "LGPL-3.0-only",
    licenseNote:
      "LGPL-3.0-only (rime-bopomofo + rime-terra-pinyin; includes GPL-3.0, Apache-2.0 for OpenCC/Android Pinyin IME, CC-CEDICT CC BY-SA 3.0, moedict CC0 1.0)",
    assetName: "bopomofo.zip",
    sourceAssetName: "bopomofo-source.zip",
    needsLibrime: false,
  },
}

export function buildPrebuiltSchemeSpecs({
  librimeVersion = readPinnedLibrimeVersion(),
  sources = PINNED_SCHEME_SOURCES,
  cdnBaseUrl = DEFAULT_CDN_BASE_URL,
  envFilePath = LIBRIME_VERSIONS_ENV_PATH,
} = {}) {
  const baseUrl = String(cdnBaseUrl || DEFAULT_CDN_BASE_URL).replace(/\/+$/, "")
  const majorMinor = librimeMajorMinor(librimeVersion)
  const rimePkgHash = computePackagingHash({
    includeLibrime: true,
    librimeVersion,
    envFilePath,
  })
  const plainPkgHash = computePackagingHash({
    includeLibrime: false,
    librimeVersion,
    envFilePath,
  })

  const kag = sources.kagiroi
  const kagMainShort = kag.commit.slice(0, 12)
  const kagFlickShort = kag.flickCommit.slice(0, 12)
  const kagTag = `${kagMainShort}-${kagFlickShort}-rime${librimeVersion}-${rimePkgHash}`
  const kagKey = `schemes/packages/addons/kagiroi/${kagTag}/${kag.assetName}`
  const kagSourceKey = `schemes/packages/addons/kagiroi/${kagTag}/${kag.sourceAssetName}`

  const jar = sources.jaroomaji
  const jarShort = jar.commit.slice(0, 12)
  const jarTag = `${jarShort}-rime${librimeVersion}-${rimePkgHash}`
  const jarKey = `schemes/packages/addons/jaroomaji/${jarTag}/${jar.assetName}`
  const jarSourceKey = `schemes/packages/addons/jaroomaji/${jarTag}/${jar.sourceAssetName}`

  const bop = sources.bopomofo
  const bopShort = bop.commit.slice(0, 12)
  const terraShort = bop.terraCommit.slice(0, 12)
  const bopTag = `${bopShort}-${terraShort}-${plainPkgHash}`
  const bopKey = `schemes/packages/addons/bopomofo/${bopTag}/${bop.assetName}`
  const bopSourceKey = `schemes/packages/addons/bopomofo/${bopTag}/${bop.sourceAssetName}`

  return {
    kagiroi: {
      ...kag,
      manifestId: `${kag.id}@${majorMinor}`,
      librimeVersion,
      librimeMajorMinor: majorMinor,
      packagingHash: rimePkgHash,
      version: kagTag,
      key: kagKey,
      sourceKey: kagSourceKey,
      sourceUrl: `${baseUrl}/${kagSourceKey}`,
      source: `https://github.com/${kag.repo}/commit/${kag.commit}`,
      flickSource: `https://github.com/${kag.repo}/commit/${kag.flickCommit}`,
      upstreamUrl: `https://codeload.github.com/${kag.repo}/zip/${kag.commit}`,
      flickUpstreamUrl: `https://codeload.github.com/${kag.repo}/zip/${kag.flickCommit}`,
    },
    jaroomaji: {
      ...jar,
      manifestId: `${jar.id}@${majorMinor}`,
      librimeVersion,
      librimeMajorMinor: majorMinor,
      packagingHash: rimePkgHash,
      version: jarTag,
      key: jarKey,
      sourceKey: jarSourceKey,
      sourceUrl: `${baseUrl}/${jarSourceKey}`,
      source: `https://github.com/${jar.repo}/commit/${jar.commit}`,
      upstreamUrl: `https://codeload.github.com/${jar.repo}/zip/${jar.commit}`,
    },
    bopomofo: {
      ...bop,
      manifestId: bop.id,
      packagingHash: plainPkgHash,
      version: bopTag,
      key: bopKey,
      sourceKey: bopSourceKey,
      sourceUrl: `${baseUrl}/${bopSourceKey}`,
      source: `https://github.com/${bop.repo}/commit/${bop.commit}`,
      terraSource: `https://github.com/${bop.terraRepo}/commit/${bop.terraCommit}`,
      upstreamUrl: `https://codeload.github.com/${bop.repo}/zip/${bop.commit}`,
      terraUpstreamUrl: `https://codeload.github.com/${bop.terraRepo}/zip/${bop.terraCommit}`,
    },
  }
}

export async function prebuiltPackagesNeedingLibrime({
  storage,
  previousManifest,
  librimeVersion = readPinnedLibrimeVersion(),
  sources = PINNED_SCHEME_SOURCES,
}) {
  const specs = buildPrebuiltSchemeSpecs({ librimeVersion, sources })
  const prevAddons = previousManifest?.addons || {}
  const missing = []
  for (const spec of [specs.kagiroi, specs.jaroomaji]) {
    const prev = prevAddons[spec.manifestId]
    const head = await storage.headObject(spec.key)
    const sourceHead = spec.sourceKey ? await storage.headObject(spec.sourceKey) : { size: 1 }
    const pkgReady = Boolean(
      head &&
        ((prev?.key === spec.key && prev.sha256 && prev.size > 0 && head.size === prev.size) ||
          (head.size > 0 && head.sha256) ||
          // Never rebuild to overwrite an existing immutable key
          head.size > 0)
    )
    const srcReady = Boolean(
      !spec.sourceKey ||
        (sourceHead &&
          ((prev?.correspondingSource?.key === spec.sourceKey &&
            prev.correspondingSource.sha256 &&
            prev.correspondingSource.size > 0 &&
            sourceHead.size === prev.correspondingSource.size) ||
            sourceHead.size > 0))
    )
    if (pkgReady && srcReady) continue
    missing.push(spec.manifestId)
  }
  return missing
}

// Fixed flick dictionary based on upstream rimeinn/rime-kagiroi flick branch
// (c0063cdbe583), repairing corrupted rows: に=w (was ^), せ/ぜ cycle, つ/っ/づ cycle,
// て/で cycle, う/ぅ/ゔ cycle, and な/に/ね/の/れ self-loops.
export const FIXED_KAGIROI_FLICK_DICT = `# Rime dictionary
# encoding: utf-8
# license: public domain
#
# Kagiroi Flick Dictionary (repaired by KeyTao on ${KEYTAO_MODIFICATION_DATE} from rimeinn/rime-kagiroi@c0063cdbe583)
---
name: kagiroi_flick
version: 20250801
sort: by_weight
...

あ\ta
ぁ\tあ^
あ\tぁ^
い\tb
ぃ\tい^
い\tぃ^
う\tc
ぅ\tう^
ゔ\tぅ^
う\tゔ^
え\td
ぇ\tえ^
え\tぇ^
お\te
ぉ\tお^
お\tぉ^

か\tf
が\tか^
か\tが^
き\tg
ぎ\tき^
き\tぎ^
く\ti
ぐ\tく^
く\tぐ^
け\tj
げ\tけ^
け\tげ^
こ\tk
ご\tこ^
こ\tご^

さ\tl
ざ\tさ^
さ\tざ^
し\tm
じ\tし^
し\tじ^
す\tn
ず\tす^
す\tず^
せ\to
ぜ\tせ^
せ\tぜ^
そ\tp
ぞ\tそ^
そ\tぞ^

た\tq
だ\tた^
た\tだ^
ち\tr
ぢ\tち^
ち\tぢ^
つ\ts
っ\tつ^
づ\tっ^
つ\tづ^
て\tt
で\tて^
て\tで^
と\tu
ど\tと^
と\tど^

な\tv
な\tな^
に\tw
に\tに^
ぬ\tx
ぬ\tぬ^
ね\ty
ね\tね^
の\tz
の\tの^

は\tA
ば\tは^
ぱ\tば^
は\tぱ^
ひ\tB
び\tひ^
ぴ\tび^
ひ\tぴ^
ふ\tC
ぶ\tふ^
ぷ\tぶ^
ふ\tぷ^
へ\tD
べ\tへ^
ぺ\tべ^
へ\tぺ^
ほ\tE
ぼ\tほ^
ぽ\tぼ^
ほ\tぽ^

ま\tF
ま\tま^
み\tG
み\tみ^
む\tH
む\tむ^
め\tI
め\tめ^
も\tJ
も\tも^

や\tK
ゃ\tや^
や\tゃ^
ゆ\tL
ゅ\tゆ^
ゆ\tゅ^
よ\tM
ょ\tよ^
よ\tょ^

ら\tN
ら\tら^
り\tO
り\tり^
る\tP
る\tる^
れ\tQ
れ\tれ^
ろ\tR
ろ\tろ^

わ\tS
わ\tわ^
を\tT
を\tを^
ん\tU
ん\tん^
ー\tV
ー\tー^

%\tW
^\tX
&\tY
*\tZ
`

// Shared base files that must NEVER be bundled in these packages because they
// shadow KeyTao's bundled rime-data and break deployment.
export const FORBIDDEN_SHARED_FILES = new Set([
  "default.yaml",
  "key_bindings.yaml",
  "punctuation.yaml",
  "symbols.yaml",
])

const MODIFIED_BY_KEYTAO = `# Modified by KeyTao on ${KEYTAO_MODIFICATION_DATE}`

export function patchKagiroiSchema(content) {
  const updated = content.replace(
    /(\n  dependencies:\n)(?:[ \t]+(?:- |# - )[^\n]*\n)+/,
    "$1    - kagiroi_romaji\n    - kagiroi_kanji\n"
  )
  if (updated === content) {
    throw new Error("Failed to patch schema/dependencies in kagiroi.schema.yaml")
  }
  return `${MODIFIED_BY_KEYTAO}: schema/dependencies.\n${updated}`
}

export function patchKagiroiFlickSchema(content) {
  let updated = content.replace(
    /(\n  dependencies:\n)(?:[ \t]+- [^\n]*\n)+/,
    "$1    - kagiroi_kanji\n    - kagiroi\n"
  )
  if (updated === content) {
    throw new Error("Failed to patch schema/dependencies in kagiroi_flick.schema.yaml")
  }
  const withRecognizer = updated.replace(
    /(^|\n)(recognizer:\n  import_preset: default)\n/,
    '$1$2\n  patterns:\n    uppercase: ""\n'
  )
  if (withRecognizer === updated) {
    throw new Error("Failed to patch recognizer/patterns/uppercase in kagiroi_flick.schema.yaml")
  }
  return `${MODIFIED_BY_KEYTAO}: schema/dependencies and recognizer/patterns/uppercase.\n${withRecognizer}`
}

export function patchJaroomajiSchema(content) {
  const updated = content.replace(
    /(-\s+name:\s*ascii_mode\b[\s\S]*?\n[ \t]+reset:\s*)1([^\n]*)/,
    "$10$2"
  )
  if (updated === content) {
    throw new Error("Failed to patch ascii_mode reset in jaroomaji.schema.yaml")
  }
  return `${MODIFIED_BY_KEYTAO}: ascii_mode starts at 0 (Japanese input).\n${updated}`
}

function inspectZipCentralDirectory(zipPath) {
  const buf = fs.readFileSync(zipPath)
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
    throw new Error(`Invalid ZIP archive (missing EOCD): ${zipPath}`)
  }
  const totalEntries = buf.readUInt16LE(eocd + 10)
  const cdSize = buf.readUInt32LE(eocd + 12)
  const cdOffset = buf.readUInt32LE(eocd + 16)
  if (totalEntries === 0xffff || cdSize === 0xffffffff || cdOffset === 0xffffffff) {
    throw new Error(`Unsupported ZIP64 archive: ${zipPath}`)
  }
  if (cdOffset + cdSize > buf.length) {
    throw new Error(`Invalid ZIP archive (central directory out of bounds): ${zipPath}`)
  }
  const entries = []
  let pos = cdOffset
  const end = cdOffset + cdSize
  while (pos < end) {
    if (pos + 46 > end || buf.readUInt32LE(pos) !== 0x02014b50) {
      throw new Error(`Invalid ZIP archive (corrupt central directory header): ${zipPath}`)
    }
    const versionMadeBy = buf.readUInt16LE(pos + 4)
    const hostOs = versionMadeBy >> 8
    const nameLen = buf.readUInt16LE(pos + 28)
    const extraLen = buf.readUInt16LE(pos + 30)
    const commentLen = buf.readUInt16LE(pos + 32)
    const externalAttr = buf.readUInt32LE(pos + 38)
    const nameStart = pos + 46
    const nameEnd = nameStart + nameLen
    if (nameEnd > end) {
      throw new Error(`Invalid ZIP archive (truncated entry name): ${zipPath}`)
    }
    const name = buf.subarray(nameStart, nameEnd).toString("utf8")
    const unixMode = (externalAttr >>> 16) & 0xffff
    const fileType = unixMode & 0o170000
    entries.push({ name, hostOs, unixMode, fileType })
    pos = nameEnd + extraLen + commentLen
  }
  if (entries.length !== totalEntries) {
    throw new Error(
      `Invalid ZIP archive (expected ${totalEntries} entries, read ${entries.length}): ${zipPath}`
    )
  }
  return entries
}

export async function extractGitHubZipSafely(zipPath, destDir) {
  const entries = inspectZipCentralDirectory(zipPath)
  for (const { name, fileType } of entries) {
    if (!name) continue
    if (
      name.includes("\0") ||
      name.startsWith("/") ||
      name.startsWith("\\") ||
      name.includes("\\") ||
      name.includes(":") ||
      name.split("/").includes("..")
    ) {
      throw new Error(`Unsafe archive path in ${zipPath}: ${name}`)
    }
    if (fileType === 0o120000) {
      throw new Error(`Refusing symlink in archive ${zipPath}: ${name}`)
    }
    if (fileType !== 0 && fileType !== 0o100000 && fileType !== 0o040000) {
      throw new Error(`Refusing special file in archive ${zipPath}: ${name}`)
    }
  }
  // Secondary check via zipinfo mode strings before extraction
  const { stdout } = await execFileAsync("unzip", ["-Z", zipPath], {
    maxBuffer: 16 * 1024 * 1024,
  })
  for (const line of stdout.split("\n")) {
    if (/^l[rwxstST-]{9}\s/.test(line)) {
      throw new Error(`Refusing symlink reported by unzip -Z in ${zipPath}: ${line}`)
    }
  }

  fs.mkdirSync(destDir, { recursive: true })
  await execFileAsync("unzip", ["-q", zipPath, "-d", destDir], {
    maxBuffer: 16 * 1024 * 1024,
  })
  const top = fs.readdirSync(destDir).filter(name => !name.startsWith(".") && name !== "__MACOSX")
  if (top.length === 1 && fs.statSync(path.join(destDir, top[0])).isDirectory()) {
    return path.join(destDir, top[0])
  }
  return destDir
}

function copyTreeNoSymlinks(srcDir, dstDir, filter = () => true) {
  fs.mkdirSync(dstDir, { recursive: true })
  for (const entry of fs.readdirSync(srcDir, { withFileTypes: true })) {
    const srcPath = path.join(srcDir, entry.name)
    const dstPath = path.join(dstDir, entry.name)
    if (entry.isSymbolicLink()) {
      throw new Error(`Refusing symlink from untrusted archive: ${srcPath}`)
    }
    if (!filter(entry.name, srcPath, entry.isDirectory())) continue
    if (entry.isDirectory()) {
      copyTreeNoSymlinks(srcPath, dstPath, filter)
    } else if (entry.isFile()) {
      fs.copyFileSync(srcPath, dstPath)
    }
  }
}

function copyRequiredFile(src, dst) {
  if (!fs.existsSync(src) || fs.lstatSync(src).isSymbolicLink()) {
    throw new Error(`Missing or invalid required file: ${src}`)
  }
  fs.mkdirSync(path.dirname(dst), { recursive: true })
  fs.copyFileSync(src, dst)
}

export function extractDictHeader(filePath) {
  const fd = fs.openSync(filePath, "r")
  try {
    const chunk = Buffer.alloc(65536)
    const bytesRead = fs.readSync(fd, chunk, 0, chunk.length, 0)
    const text = chunk.subarray(0, bytesRead).toString("utf8").replace(/^\uFEFF/, "")
    const lines = text.split(/\r?\n/)
    const header = []
    for (const line of lines) {
      const trimmed = line.trim()
      if (trimmed === "---") break
      if (trimmed === "" || trimmed.startsWith("#")) {
        header.push(line)
      } else {
        break
      }
    }
    while (header.length > 0 && header[header.length - 1].trim() === "") {
      header.pop()
    }
    while (header.length > 0 && header[0].trim() === "") {
      header.shift()
    }
    return header.join("\n")
  } finally {
    fs.closeSync(fd)
  }
}

function collectDictLicenseHeaders(dictEntries) {
  const sections = []
  for (const { label, filePath } of dictEntries) {
    const header = extractDictHeader(filePath)
    sections.push(
      [
        "-------------------------------------------------------------------------------",
        `Dictionary header: ${label}`,
        "-------------------------------------------------------------------------------",
        header || "(no leading header comments)",
      ].join("\n")
    )
  }
  return sections.join("\n\n")
}

function normalizeTreeTimesAndModes(rootDir, mtime = FIXED_ZIP_MTIME) {
  const walk = dir => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name)
      if (entry.isSymbolicLink()) {
        throw new Error(`Refusing symlink while normalizing archive tree: ${full}`)
      }
      if (entry.isDirectory()) {
        walk(full)
        fs.chmodSync(full, 0o755)
        fs.utimesSync(full, mtime, mtime)
      } else if (entry.isFile()) {
        fs.chmodSync(full, 0o644)
        fs.utimesSync(full, mtime, mtime)
      }
    }
  }
  walk(rootDir)
  fs.utimesSync(rootDir, mtime, mtime)
}

function collectSortedRelativeFiles(rootDir) {
  const files = []
  const walk = (dir, prefix) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const full = path.join(dir, entry.name)
      const rel = prefix ? `${prefix}/${entry.name}` : entry.name
      if (entry.isSymbolicLink()) {
        throw new Error(`Refusing symlink while archiving: ${full}`)
      }
      if (entry.isDirectory()) {
        walk(full, rel)
      } else if (entry.isFile()) {
        files.push(rel)
      }
    }
  }
  walk(rootDir, "")
  files.sort((a, b) => (a < b ? -1 : a > b ? 1 : 0))
  return files
}

export async function createZipFromDir(sourceDir, outputZipPath) {
  fs.rmSync(outputZipPath, { force: true })
  normalizeTreeTimesAndModes(sourceDir, FIXED_ZIP_MTIME)
  const files = collectSortedRelativeFiles(sourceDir)
  if (files.length === 0) {
    throw new Error(`Cannot create empty zip from ${sourceDir}`)
  }
  await new Promise((resolve, reject) => {
    const child = spawn("zip", ["-q", "-X", "-D", "-@", outputZipPath], {
      cwd: sourceDir,
      env: { ...process.env, TZ: "UTC", LC_ALL: "C" },
      stdio: ["pipe", "pipe", "pipe"],
    })
    let stderr = ""
    child.stderr.on("data", chunk => {
      stderr += chunk.toString("utf8")
    })
    child.on("error", reject)
    child.on("close", code => {
      if (code === 0) resolve()
      else reject(new Error(`zip exited with ${code}: ${stderr.trim()}`))
    })
    child.stdin.end(`${files.join("\n")}\n`)
  })
  await execFileAsync("unzip", ["-tq", outputZipPath], {
    maxBuffer: 16 * 1024 * 1024,
  })
}

async function createCorrespondingSourceZip({
  outputSourceZipPath,
  upstreamArchives,
  modifiedFiles,
  workDir,
}) {
  const srcStage = path.join(workDir, "corresponding-source")
  fs.rmSync(srcStage, { recursive: true, force: true })
  fs.mkdirSync(path.join(srcStage, "upstream"), { recursive: true })
  fs.mkdirSync(path.join(srcStage, "modified"), { recursive: true })
  fs.mkdirSync(path.join(srcStage, "build-scripts"), { recursive: true })

  for (const { name, filePath } of upstreamArchives) {
    copyRequiredFile(filePath, path.join(srcStage, "upstream", name))
  }
  for (const { name, filePath } of modifiedFiles) {
    copyRequiredFile(filePath, path.join(srcStage, "modified", name))
  }
  // Same folders as in the repository, so the script finds its files and runs from the archive.
  for (const file of BUILD_SCRIPT_FILES) {
    copyRequiredFile(path.join(REPO_ROOT, file), path.join(srcStage, "build-scripts", file))
  }
  await createZipFromDir(srcStage, outputSourceZipPath)
}

export function resolveRimeDeployEnv(env = process.env) {
  const deployBin = env.KEYTAO_RIME_DEPLOY_BIN || ""
  const rimeLib = env.KEYTAO_RIME_LIB || ""
  const luaLib = env.KEYTAO_RIME_LUA_LIB || ""
  const sharedDir = env.KEYTAO_RIME_SHARED_DIR || ""
  if (deployBin && rimeLib && sharedDir) {
    return { deployBin, rimeLib, luaLib, sharedDir }
  }
  // Local macOS developer fallback using vendor/librime/macos-universal
  const macLib = path.join(REPO_ROOT, "vendor/librime/macos-universal/lib/librime.1.dylib")
  const macLua = path.join(REPO_ROOT, "vendor/librime/macos-universal/lib/rime-plugins/librime-lua.dylib")
  const macShared = path.join(REPO_ROOT, "vendor/librime/macos-universal/rime-data")
  const macInc = path.join(REPO_ROOT, "vendor/librime/macos-universal/include")
  if (fs.existsSync(macLib) && fs.existsSync(macShared) && fs.existsSync(macInc)) {
    return {
      deployBin: deployBin || null,
      rimeLib: rimeLib || macLib,
      luaLib: luaLib || (fs.existsSync(macLua) ? macLua : ""),
      sharedDir: sharedDir || macShared,
      includeDir: macInc,
      libDir: path.dirname(macLib),
    }
  }
  throw new Error(
    "Prebuilt scheme compilation requires KEYTAO_RIME_DEPLOY_BIN, KEYTAO_RIME_LIB, and KEYTAO_RIME_SHARED_DIR"
  )
}

export async function runRimeDeploy({
  userDir,
  verify = null,
  env = process.env,
  workDir,
}) {
  const rime = resolveRimeDeployEnv(env)
  let deployBin = rime.deployBin
  if (!deployBin) {
    deployBin = path.join(workDir, "rime-deploy")
    if (!fs.existsSync(deployBin)) {
      await execFileAsync(
        "cc",
        ["-O2", "-o", deployBin, RIME_DEPLOY_C_PATH, `-I${rime.includeDir}`],
        { maxBuffer: 4 * 1024 * 1024 }
      )
    }
  }
  const logDir = path.join(workDir, `rime-log-${Date.now()}-${Math.random().toString(36).slice(2)}`)
  fs.mkdirSync(logDir, { recursive: true })
  const args = [rime.sharedDir, userDir, logDir]
  if (verify) {
    args.push(verify.schema, verify.keys, verify.expected)
  }
  // The verification runs Lua code of the upstream projects: it must not see upload keys.
  const childEnv = {
    ...Object.fromEntries(
      ["PATH", "HOME", "TMPDIR", "LANG", "LD_LIBRARY_PATH"]
        .filter(name => env[name] !== undefined)
        .map(name => [name, env[name]])
    ),
    RIME_LIB: rime.rimeLib,
    ...(rime.luaLib ? { RIME_LUA_LIB: rime.luaLib } : {}),
    DEPLOY: "1",
  }
  if (rime.libDir) {
    if (process.platform === "darwin") {
      childEnv.DYLD_FALLBACK_LIBRARY_PATH = rime.libDir
    } else {
      childEnv.LD_LIBRARY_PATH = `${rime.libDir}${childEnv.LD_LIBRARY_PATH ? `:${childEnv.LD_LIBRARY_PATH}` : ""}`
    }
  }
  try {
    await execFileAsync(deployBin, args, {
      env: childEnv,
      maxBuffer: 16 * 1024 * 1024,
    })
  } finally {
    fs.rmSync(logDir, { recursive: true, force: true })
  }
}

export async function buildKagiroiPackage({
  spec,
  outputZipPath,
  outputSourceZipPath = null,
  cdnBaseUrl = DEFAULT_CDN_BASE_URL,
  downloadImpl,
  deployImpl = runRimeDeploy,
  tempDir = null,
}) {
  const ownTemp = !tempDir
  const workDir = ownTemp ? fs.mkdtempSync(path.join(os.tmpdir(), "keytao-kagiroi-")) : tempDir
  try {
    const mainZip = path.join(workDir, "kagiroi-main.zip")
    const flickZip = path.join(workDir, "kagiroi-flick.zip")
    await downloadImpl(spec.upstreamUrl, mainZip)
    await downloadImpl(spec.flickUpstreamUrl, flickZip)

    const mainSrc = await extractGitHubZipSafely(mainZip, path.join(workDir, "src-main"))
    const flickSrc = await extractGitHubZipSafely(flickZip, path.join(workDir, "src-flick"))

    const patchedKagiroiSchema = patchKagiroiSchema(
      fs.readFileSync(path.join(mainSrc, "kagiroi.schema.yaml"), "utf8")
    )
    const patchedFlickSchema = patchKagiroiFlickSchema(
      fs.readFileSync(path.join(flickSrc, "kagiroi_flick.schema.yaml"), "utf8")
    )

    // 1. Compile full dictionaries in scratch build dir
    const buildDir = path.join(workDir, "compile")
    fs.mkdirSync(buildDir, { recursive: true })
    copyTreeNoSymlinks(path.join(mainSrc, "lua"), path.join(buildDir, "lua"))
    copyTreeNoSymlinks(path.join(mainSrc, "opencc"), path.join(buildDir, "opencc"))
    const kagiroiDictFiles = [
      "kagiroi.dict.yaml",
      "kagiroi.mozc.dict.yaml",
      "kagiroi.nico.dict.yaml",
      "kagiroi.manual.dict.yaml",
      "kagiroi_kanji.dict.yaml",
      "kagiroi_kaomoji.dict.yaml",
      "kagiroi_symbols.dict.yaml",
      "kagiroi_romaji.dict.yaml",
      "kagiroi_matrix.dict.yaml",
    ]
    for (const file of [
      "kagiroi.yaml",
      ...kagiroiDictFiles,
      "kagiroi_kanji.schema.yaml",
      "kagiroi_romaji.schema.yaml",
      "kagiroi_matrix.schema.yaml",
      "kagiroi_custom_phrases.txt",
    ]) {
      copyRequiredFile(path.join(mainSrc, file), path.join(buildDir, file))
    }
    copyRequiredFile(
      path.join(flickSrc, "lua/kagiroi/kagiroi_flick_speller.lua"),
      path.join(buildDir, "lua/kagiroi/kagiroi_flick_speller.lua")
    )
    // Lower memory while typing, and ー (typed with -) while candidates are shown.
    await execFileAsync("git", ["apply", "-p1", KAGIROI_PATCH_PATH], {
      cwd: buildDir,
      env: { ...process.env, GIT_CEILING_DIRECTORIES: path.dirname(buildDir) },
    })
    fs.writeFileSync(path.join(buildDir, "kagiroi.schema.yaml"), patchedKagiroiSchema)
    fs.writeFileSync(path.join(buildDir, "kagiroi_flick.schema.yaml"), patchedFlickSchema)
    fs.writeFileSync(path.join(buildDir, "kagiroi_flick.dict.yaml"), FIXED_KAGIROI_FLICK_DICT)
    // Include kagiroi_matrix in compile schema_list so kagiroi_matrix.reverse.bin is built,
    // while patched kagiroi.schema.yaml omits it at runtime so kagiroi_matrix.table.bin (69 MB) is not needed.
    fs.writeFileSync(
      path.join(buildDir, "default.custom.yaml"),
      `patch:\n  schema_list:\n    - schema: kagiroi\n    - schema: kagiroi_flick\n    - schema: kagiroi_matrix\n`
    )

    // Normalize build input timestamps so librime produces deterministic binaries
    normalizeTreeTimesAndModes(buildDir, FIXED_ZIP_MTIME)
    await deployImpl({ userDir: buildDir, workDir })

    // 2. Assemble clean runtime package WITHOUT *.dict.yaml, WITHOUT *.custom.yaml,
    //    WITHOUT shared base files, WITHOUT kagiroi_matrix.table/prism, and WITHOUT unused layouts.
    const pkgDir = path.join(workDir, "package")
    fs.mkdirSync(path.join(pkgDir, "build"), { recursive: true })
    copyRequiredFile(path.join(mainSrc, "LICENSE"), path.join(pkgDir, "LICENSE"))
    copyRequiredFile(MOZC_LICENSE_PATH, path.join(pkgDir, "MOZC-LICENSE.txt"))
    for (const file of [
      "kagiroi_kanji.schema.yaml",
      "kagiroi_romaji.schema.yaml",
      "kagiroi_custom_phrases.txt",
    ]) {
      copyRequiredFile(path.join(mainSrc, file), path.join(pkgDir, file))
    }
    if (fs.existsSync(path.join(mainSrc, "kagiroi.ico"))) {
      copyRequiredFile(path.join(mainSrc, "kagiroi.ico"), path.join(pkgDir, "kagiroi.ico"))
    }
    fs.writeFileSync(path.join(pkgDir, "kagiroi.schema.yaml"), patchedKagiroiSchema)
    fs.writeFileSync(path.join(pkgDir, "kagiroi_flick.schema.yaml"), patchedFlickSchema)
    copyTreeNoSymlinks(path.join(mainSrc, "lua/kagiroi"), path.join(pkgDir, "lua/kagiroi"))
    for (const file of KAGIROI_PATCHED_FILES) {
      copyRequiredFile(path.join(buildDir, file), path.join(pkgDir, file))
    }
    copyTreeNoSymlinks(
      path.join(mainSrc, "opencc"),
      path.join(pkgDir, "opencc"),
      name => name.startsWith("kagiroi_")
    )

    for (const bin of [
      "kagiroi.table.bin",
      "kagiroi.prism.bin",
      "kagiroi.reverse.bin",
      "kagiroi_kanji.table.bin",
      "kagiroi_kanji.prism.bin",
      "kagiroi_kanji.reverse.bin",
      "kagiroi_romaji.table.bin",
      "kagiroi_romaji.prism.bin",
      "kagiroi_romaji.reverse.bin",
      "kagiroi_flick.table.bin",
      "kagiroi_flick.prism.bin",
      "kagiroi_flick.reverse.bin",
      "kagiroi_matrix.reverse.bin",
    ]) {
      copyRequiredFile(path.join(buildDir, "build", bin), path.join(pkgDir, "build", bin))
    }

    const baseUrl = String(cdnBaseUrl || DEFAULT_CDN_BASE_URL).replace(/\/+$/, "")
    const correspondingSourceUrl = spec.sourceKey
      ? `${baseUrl}/${spec.sourceKey}`
      : spec.sourceUrl || ""

    const dictHeadersNotice = collectDictLicenseHeaders([
      ...kagiroiDictFiles.map(file => ({ label: file, filePath: path.join(buildDir, file) })),
      { label: "kagiroi_flick.dict.yaml (KeyTao repaired)", filePath: path.join(buildDir, "kagiroi_flick.dict.yaml") },
    ])

    fs.writeFileSync(
      path.join(pkgDir, "NOTICE.txt"),
      [
        `Package: kagiroi (${spec.version})`,
        `Modified by KeyTao on ${KEYTAO_MODIFICATION_DATE}.`,
        "",
        "License files included in this package:",
        "- LICENSE: GNU General Public License v3.0 (GPL-3.0) + IPAdic (NAIST), ICOT NO WARRANTY, and Okinawa dictionary notices (from upstream rimeinn/rime-kagiroi).",
        "- MOZC-LICENSE.txt: BSD-3-Clause license for Google Mozc dictionary data (Copyright 2010-2018, Google Inc.).",
        "",
        "Files modified, added, or omitted by KeyTao (GPL-3.0 Section 5(a) notice):",
        `- ${KEYTAO_MODIFICATION_DATE}: Repaired kagiroi_flick.dict.yaml (restored に=w and fixed dakuten/small-kana cycles) before compiling build/kagiroi_flick.*.bin.`,
        `- ${KEYTAO_MODIFICATION_DATE}: Modified ${KAGIROI_PATCHED_FILES.slice(1).join(", ")} (smaller caches, free the lattice after a commit or clear).`,
        `- ${KEYTAO_MODIFICATION_DATE}: Modified kagiroi.yaml (key_bindings: minus types ー while candidates are shown).`,
        `- ${KEYTAO_MODIFICATION_DATE}: Modified kagiroi.schema.yaml (schema/dependencies set to kagiroi_romaji, kagiroi_kanji).`,
        `- ${KEYTAO_MODIFICATION_DATE}: Modified kagiroi_flick.schema.yaml (schema/dependencies set to kagiroi_kanji, kagiroi; disabled recognizer/patterns/uppercase).`,
        `- ${KEYTAO_MODIFICATION_DATE}: Precompiled binary tables under build/*.bin with librime ${spec.librimeVersion}; omitted *.dict.yaml, unused ansikana/szromaji layouts, unused kagiroi_matrix.table.bin/prism.bin, and shared base files (default.yaml, key_bindings.yaml, punctuation.yaml, symbols.yaml).`,
        `- ${KEYTAO_MODIFICATION_DATE}: Added NOTICE.txt, SOURCE.txt, and MOZC-LICENSE.txt. No *.custom.yaml is shipped.`,
        ...(correspondingSourceUrl
          ? [`Corresponding Source archive: ${correspondingSourceUrl}`]
          : []),
        "",
        "Verbatim license and provenance headers collected from all source dictionaries compiled into build/*.bin:",
        "",
        dictHeadersNotice,
        "",
      ].join("\n")
    )

    fs.writeFileSync(
      path.join(pkgDir, "SOURCE.txt"),
      [
        `Package: kagiroi (${spec.version})`,
        `Catalog entry: ${spec.manifestId}`,
        `Upstream (main): ${spec.source}`,
        `Upstream (flick): ${spec.flickSource}`,
        ...(correspondingSourceUrl
          ? [`Corresponding Source (KeyTao CDN): ${correspondingSourceUrl}`]
          : []),
        `Compiled with: librime ${spec.librimeVersion}`,
        `Modified by KeyTao on: ${KEYTAO_MODIFICATION_DATE}`,
        `License: ${spec.licenseNote}`,
        "KeyTao packaging changes:",
        "- Precompiled binary dictionaries under build/*.bin; *.dict.yaml omitted for mobile memory limits.",
        "- Omitted default.yaml, key_bindings.yaml, punctuation.yaml, symbols.yaml to preserve shared data.",
        "- Omitted unused kagiroi_ansikana / kagiroi_szromaji layouts and unused kagiroi_matrix.table.bin/prism.bin.",
        "- Patched kagiroi.schema.yaml and kagiroi_flick.schema.yaml directly at build time; no *.custom.yaml is shipped.",
        "- Applied build-scripts/scripts/lib/patches/kagiroi.patch (memory use of the Lua files; minus types ー while candidates are shown).",
        "- Repaired kagiroi_flick.dict.yaml before compilation (restored に=w and fixed dakuten/small-kana cycles).",
        "- Collected all dictionary license headers into NOTICE.txt and included MOZC-LICENSE.txt.",
      ].join("\n") + "\n"
    )

    // 3. Verify packaged files deploy cleanly from an empty user dir and type both schemas
    const verifyDir = path.join(workDir, "verify")
    copyTreeNoSymlinks(pkgDir, verifyDir)
    fs.writeFileSync(
      path.join(verifyDir, "default.custom.yaml"),
      `patch:\n  schema_list:\n    - schema: kagiroi\n    - schema: kagiroi_flick\n`
    )
    await deployImpl({
      userDir: verifyDir,
      verify: { schema: "kagiroi", keys: "watashihagakuseidesu", expected: "私は学生です" },
      workDir,
    })
    await deployImpl({
      userDir: verifyDir,
      verify: { schema: "kagiroi_flick", keys: "SqmAfXiobtXn", expected: "私は学生です" },
      workDir,
    })
    await deployImpl({
      userDir: verifyDir,
      verify: { schema: "kagiroi", keys: "ra-men", expected: "ラーメン" },
      workDir,
    })

    await createZipFromDir(pkgDir, outputZipPath)

    if (outputSourceZipPath) {
      await createCorrespondingSourceZip({
        outputSourceZipPath,
        upstreamArchives: [
          { name: `rime-kagiroi-${spec.commit}.zip`, filePath: mainZip },
          { name: `rime-kagiroi-flick-${spec.flickCommit}.zip`, filePath: flickZip },
        ],
        modifiedFiles: [
          { name: "kagiroi_flick.dict.yaml", filePath: path.join(buildDir, "kagiroi_flick.dict.yaml") },
          ...KAGIROI_PATCHED_FILES.map(name => ({ name, filePath: path.join(buildDir, name) })),
          { name: "kagiroi.schema.yaml", filePath: path.join(pkgDir, "kagiroi.schema.yaml") },
          { name: "kagiroi_flick.schema.yaml", filePath: path.join(pkgDir, "kagiroi_flick.schema.yaml") },
          { name: "MOZC-LICENSE.txt", filePath: path.join(pkgDir, "MOZC-LICENSE.txt") },
          { name: "NOTICE.txt", filePath: path.join(pkgDir, "NOTICE.txt") },
          { name: "SOURCE.txt", filePath: path.join(pkgDir, "SOURCE.txt") },
        ],
        workDir,
      })
    }
  } finally {
    if (ownTemp) fs.rmSync(workDir, { recursive: true, force: true })
  }
}

export async function buildJaroomajiPackage({
  spec,
  outputZipPath,
  outputSourceZipPath = null,
  cdnBaseUrl = DEFAULT_CDN_BASE_URL,
  downloadImpl,
  deployImpl = runRimeDeploy,
  tempDir = null,
}) {
  const ownTemp = !tempDir
  const workDir = ownTemp ? fs.mkdtempSync(path.join(os.tmpdir(), "keytao-jaroomaji-")) : tempDir
  try {
    const srcZip = path.join(workDir, "jaroomaji-src.zip")
    await downloadImpl(spec.upstreamUrl, srcZip)
    const srcRoot = await extractGitHubZipSafely(srcZip, path.join(workDir, "src"))

    const patchedJaroomajiSchema = patchJaroomajiSchema(
      fs.readFileSync(path.join(srcRoot, "jaroomaji.schema.yaml"), "utf8")
    )

    const buildDir = path.join(workDir, "compile")
    fs.mkdirSync(buildDir, { recursive: true })
    const jaroomajiDictFiles = [
      "jaroomaji.dict.yaml",
      "jaroomaji.jmdict.dict.yaml",
      "jaroomaji.kana_kigou.dict.yaml",
      "jaroomaji.kanjidic2.dict.yaml",
      "jaroomaji.mozc.dict.yaml",
      "jaroomaji.mozcemoji.dict.yaml",
      "jaroomaji.user.dict.yaml",
    ]
    for (const file of jaroomajiDictFiles) {
      copyRequiredFile(path.join(srcRoot, file), path.join(buildDir, file))
    }
    fs.writeFileSync(path.join(buildDir, "jaroomaji.schema.yaml"), patchedJaroomajiSchema)
    fs.writeFileSync(
      path.join(buildDir, "default.custom.yaml"),
      `patch:\n  schema_list:\n    - schema: jaroomaji\n`
    )

    normalizeTreeTimesAndModes(buildDir, FIXED_ZIP_MTIME)
    await deployImpl({ userDir: buildDir, workDir })

    const pkgDir = path.join(workDir, "package")
    fs.mkdirSync(path.join(pkgDir, "build"), { recursive: true })
    copyRequiredFile(path.join(srcRoot, "LICENSE"), path.join(pkgDir, "LICENSE"))
    fs.writeFileSync(path.join(pkgDir, "jaroomaji.schema.yaml"), patchedJaroomajiSchema)
    for (const bin of [
      "jaroomaji.table.bin",
      "jaroomaji.prism.bin",
      "jaroomaji.reverse.bin",
    ]) {
      copyRequiredFile(path.join(buildDir, "build", bin), path.join(pkgDir, "build", bin))
    }

    const baseUrl = String(cdnBaseUrl || DEFAULT_CDN_BASE_URL).replace(/\/+$/, "")
    const correspondingSourceUrl = spec.sourceKey
      ? `${baseUrl}/${spec.sourceKey}`
      : spec.sourceUrl || ""

    const dictHeadersNotice = collectDictLicenseHeaders(
      jaroomajiDictFiles.map(file => ({ label: file, filePath: path.join(buildDir, file) }))
    )

    fs.writeFileSync(
      path.join(pkgDir, "NOTICE.txt"),
      [
        `Package: jaroomaji (${spec.version})`,
        `Modified by KeyTao on ${KEYTAO_MODIFICATION_DATE}.`,
        "",
        "License files and third-party attributions:",
        "- LICENSE: Apache License 2.0 (Copyright 2023 lazy fox chan).",
        "- Mozc dictionary data: BSD-3-Clause (Copyright 2010-2018, Google Inc.), IPAdic (Copyright 2000-2003 Nara Institute of Science and Technology), ICOT Free Software (Section 3 NO WARRANTY), and Okinawa dictionary (Public Domain), verbatim below from jaroomaji.mozc.dict.yaml and jaroomaji.mozcemoji.dict.yaml.",
        "- JMdict and KANJIDIC2: Copyright Electronic Dictionary Research and Development Group (EDRDG), licensed under CC BY-SA 4.0 (https://www.edrdg.org/edrdg/licence.html ; https://creativecommons.org/licenses/by-sa/4.0/), verbatim below from jaroomaji.jmdict.dict.yaml and jaroomaji.kanjidic2.dict.yaml.",
        "",
        "Files modified, added, or omitted by KeyTao (Apache-2.0 Section 4(b) & CC BY-SA 4.0 Section 3(a)(1)(B) notice):",
        `- ${KEYTAO_MODIFICATION_DATE}: Modified jaroomaji.schema.yaml (changed ascii_mode switch reset from 1 to 0 so input starts in Japanese mode; no *.custom.yaml is shipped).`,
        `- ${KEYTAO_MODIFICATION_DATE}: Precompiled binary tables under build/*.bin with librime ${spec.librimeVersion}; omitted *.dict.yaml for mobile memory limits.`,
        `- ${KEYTAO_MODIFICATION_DATE}: Added NOTICE.txt and SOURCE.txt.`,
        ...(correspondingSourceUrl
          ? [`Corresponding Source archive: ${correspondingSourceUrl}`]
          : []),
        "",
        "Verbatim license and provenance headers collected from all source dictionaries compiled into build/*.bin:",
        "",
        dictHeadersNotice,
        "",
      ].join("\n")
    )

    fs.writeFileSync(
      path.join(pkgDir, "SOURCE.txt"),
      [
        `Package: jaroomaji (${spec.version})`,
        `Catalog entry: ${spec.manifestId}`,
        `Upstream: ${spec.source}`,
        ...(correspondingSourceUrl
          ? [`Corresponding Source (KeyTao CDN): ${correspondingSourceUrl}`]
          : []),
        `Compiled with: librime ${spec.librimeVersion}`,
        `Modified by KeyTao on: ${KEYTAO_MODIFICATION_DATE}`,
        `License: ${spec.licenseNote}`,
        "KeyTao packaging changes:",
        "- Precompiled binary dictionary under build/*.bin; *.dict.yaml omitted for mobile memory limits.",
        "- Patched jaroomaji.schema.yaml directly at build time (ascii_mode reset: 0); no *.custom.yaml is shipped.",
        "- Collected all dictionary license headers (Mozc BSD-3-Clause, IPAdic/NAIST, ICOT, Okinawa, JMdict/KANJIDIC2 EDRDG CC BY-SA 4.0) into NOTICE.txt.",
      ].join("\n") + "\n"
    )

    const verifyDir = path.join(workDir, "verify")
    copyTreeNoSymlinks(pkgDir, verifyDir)
    fs.writeFileSync(
      path.join(verifyDir, "default.custom.yaml"),
      `patch:\n  schema_list:\n    - schema: jaroomaji\n`
    )
    await deployImpl({
      userDir: verifyDir,
      verify: { schema: "jaroomaji", keys: "nihon", expected: "日本" },
      workDir,
    })

    await createZipFromDir(pkgDir, outputZipPath)

    if (outputSourceZipPath) {
      await createCorrespondingSourceZip({
        outputSourceZipPath,
        upstreamArchives: [
          { name: `rime-jaroomaji-${spec.commit}.zip`, filePath: srcZip },
        ],
        modifiedFiles: [
          { name: "jaroomaji.schema.yaml", filePath: path.join(pkgDir, "jaroomaji.schema.yaml") },
          { name: "NOTICE.txt", filePath: path.join(pkgDir, "NOTICE.txt") },
          { name: "SOURCE.txt", filePath: path.join(pkgDir, "SOURCE.txt") },
        ],
        workDir,
      })
    }
  } finally {
    if (ownTemp) fs.rmSync(workDir, { recursive: true, force: true })
  }
}

export async function buildBopomofoPackage({
  spec,
  outputZipPath,
  outputSourceZipPath = null,
  cdnBaseUrl = DEFAULT_CDN_BASE_URL,
  downloadImpl,
  tempDir = null,
}) {
  const ownTemp = !tempDir
  const workDir = ownTemp ? fs.mkdtempSync(path.join(os.tmpdir(), "keytao-bopomofo-")) : tempDir
  try {
    const bopZip = path.join(workDir, "bopomofo-src.zip")
    const terraZip = path.join(workDir, "terra-src.zip")
    await downloadImpl(spec.upstreamUrl, bopZip)
    await downloadImpl(spec.terraUpstreamUrl, terraZip)

    const bopSrc = await extractGitHubZipSafely(bopZip, path.join(workDir, "src-bop"))
    const terraSrc = await extractGitHubZipSafely(terraZip, path.join(workDir, "src-terra"))

    const pkgDir = path.join(workDir, "package")
    fs.mkdirSync(pkgDir, { recursive: true })
    copyRequiredFile(path.join(bopSrc, "LICENSE"), path.join(pkgDir, "LICENSE"))
    copyRequiredFile(GPL3_LICENSE_PATH, path.join(pkgDir, "GPL-3.0.txt"))
    copyRequiredFile(APACHE2_LICENSE_PATH, path.join(pkgDir, "APACHE-2.0.txt"))
    copyRequiredFile(path.join(bopSrc, "AUTHORS"), path.join(pkgDir, "AUTHORS"))
    copyRequiredFile(path.join(terraSrc, "AUTHORS"), path.join(pkgDir, "terra_pinyin-AUTHORS"))
    for (const file of [
      "bopomofo.schema.yaml",
      "bopomofo_tw.schema.yaml",
      "bopomofo_express.schema.yaml",
      "detenele.schema.yaml",
      "zhuyin.yaml",
    ]) {
      copyRequiredFile(path.join(bopSrc, file), path.join(pkgDir, file))
    }
    for (const file of ["terra_pinyin.schema.yaml", "terra_pinyin.dict.yaml"]) {
      copyRequiredFile(path.join(terraSrc, file), path.join(pkgDir, file))
    }

    const baseUrl = String(cdnBaseUrl || DEFAULT_CDN_BASE_URL).replace(/\/+$/, "")
    const correspondingSourceUrl = spec.sourceKey
      ? `${baseUrl}/${spec.sourceKey}`
      : spec.sourceUrl || ""

    const bopAuthors = fs.readFileSync(path.join(bopSrc, "AUTHORS"), "utf8").trim()
    const terraAuthors = fs.readFileSync(path.join(terraSrc, "AUTHORS"), "utf8").trim()
    const dictHeadersNotice = collectDictLicenseHeaders([
      { label: "terra_pinyin.dict.yaml", filePath: path.join(terraSrc, "terra_pinyin.dict.yaml") },
    ])

    fs.writeFileSync(
      path.join(pkgDir, "NOTICE.txt"),
      [
        `Package: bopomofo (${spec.version})`,
        `Packaged by KeyTao on ${KEYTAO_MODIFICATION_DATE}.`,
        "",
        "License and attribution files included in this package:",
        "- LICENSE: GNU Lesser General Public License v3.0 (LGPL-3.0) from rime/rime-bopomofo and rime/rime-terra-pinyin.",
        "- GPL-3.0.txt: GNU General Public License v3.0 (incorporated by LGPL-3.0 Sections 0 and 4(d)).",
        "- APACHE-2.0.txt: Apache License 2.0 (referenced by OpenCC and Android Pinyin IME attributions in terra_pinyin-AUTHORS).",
        "- AUTHORS & terra_pinyin-AUTHORS: Upstream author and third-party data attributions.",
        "",
        "Packaging notes by KeyTao:",
        `- ${KEYTAO_MODIFICATION_DATE}: Bundled rime-bopomofo and its rime-terra-pinyin dependency into one package without modifying upstream schema/dictionary files. No *.custom.yaml is shipped.`,
        `- ${KEYTAO_MODIFICATION_DATE}: Added GPL-3.0.txt, APACHE-2.0.txt, NOTICE.txt, and SOURCE.txt.`,
        ...(correspondingSourceUrl
          ? [`Corresponding Source archive: ${correspondingSourceUrl}`]
          : []),
        "",
        "-------------------------------------------------------------------------------",
        "Upstream AUTHORS (rime-bopomofo)",
        "-------------------------------------------------------------------------------",
        bopAuthors,
        "",
        "-------------------------------------------------------------------------------",
        "Upstream AUTHORS (rime-terra-pinyin)",
        "-------------------------------------------------------------------------------",
        terraAuthors,
        "",
        "Verbatim license and provenance headers collected from dictionaries in this package:",
        "",
        dictHeadersNotice,
        "",
      ].join("\n")
    )

    fs.writeFileSync(
      path.join(pkgDir, "SOURCE.txt"),
      [
        `Package: bopomofo (${spec.version})`,
        `Catalog entry: ${spec.manifestId}`,
        `Upstream (bopomofo): ${spec.source}`,
        `Upstream (terra_pinyin): ${spec.terraSource}`,
        ...(correspondingSourceUrl
          ? [`Corresponding Source (KeyTao CDN): ${correspondingSourceUrl}`]
          : []),
        `Packaged by KeyTao on: ${KEYTAO_MODIFICATION_DATE}`,
        `License: ${spec.licenseNote}`,
        "KeyTao packaging changes:",
        "- Bundled rime-bopomofo and its terra_pinyin dependency into one package; no *.custom.yaml is shipped.",
        "- Included complete LGPL-3.0 (LICENSE), GPL-3.0.txt, APACHE-2.0.txt, AUTHORS, terra_pinyin-AUTHORS, and NOTICE.txt.",
      ].join("\n") + "\n"
    )

    await createZipFromDir(pkgDir, outputZipPath)

    if (outputSourceZipPath) {
      await createCorrespondingSourceZip({
        outputSourceZipPath,
        upstreamArchives: [
          { name: `rime-bopomofo-${spec.commit}.zip`, filePath: bopZip },
          { name: `rime-terra-pinyin-${spec.terraCommit}.zip`, filePath: terraZip },
        ],
        modifiedFiles: [
          { name: "GPL-3.0.txt", filePath: path.join(pkgDir, "GPL-3.0.txt") },
          { name: "APACHE-2.0.txt", filePath: path.join(pkgDir, "APACHE-2.0.txt") },
          { name: "NOTICE.txt", filePath: path.join(pkgDir, "NOTICE.txt") },
          { name: "SOURCE.txt", filePath: path.join(pkgDir, "SOURCE.txt") },
        ],
        workDir,
      })
    }
  } finally {
    if (ownTemp) fs.rmSync(workDir, { recursive: true, force: true })
  }
}
