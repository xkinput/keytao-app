// Pinned Japanese (kagiroi, jaroomaji) and Bopomofo (bopomofo + terra_pinyin)
// scheme package definitions and repacking/precompilation builders for sync-schemes-cdn.mjs.

import { execFile } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { promisify } from "node:util"

const execFileAsync = promisify(execFile)
const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url))
const REPO_ROOT = path.resolve(SCRIPT_DIR, "../..")

export const PREBUILT_SCHEMES_REPACK_REVISION = "app1"

export function readPinnedLibrimeVersion(envFilePath = path.join(REPO_ROOT, "scripts/librime-versions.env")) {
  const content = fs.readFileSync(envFilePath, "utf8")
  const match = content.match(/^LIBRIME_VERSION=([^\s#]+)/m)
  if (!match || !/^\d+\.\d+\.\d+/.test(match[1])) {
    throw new Error(`Unable to parse LIBRIME_VERSION from ${envFilePath}`)
  }
  return match[1].trim()
}

export const PINNED_SCHEME_SOURCES = {
  kagiroi: {
    id: "kagiroi",
    repo: "rimeinn/rime-kagiroi",
    commit: "2bf07dd681594dcc5f30cf218b80148f70f12e87",
    flickCommit: "c0063cdbe58305db0720e094daad8e8dca9f8602",
    revision: PREBUILT_SCHEMES_REPACK_REVISION,
    license: "GPL-3.0-only",
    licenseNote: "GPL-3.0-only; Mozc dictionary data under BSD-3-Clause",
    assetName: "kagiroi.zip",
    needsLibrime: true,
  },
  jaroomaji: {
    id: "jaroomaji",
    repo: "lazyfoxchan/rime-jaroomaji",
    commit: "dd225fbf9452f19cc6b51635388f8b563503df75",
    revision: PREBUILT_SCHEMES_REPACK_REVISION,
    license: "Apache-2.0",
    licenseNote: "Apache-2.0; Mozc dictionary under BSD-3-Clause; JMdict / KANJIDIC2 under CC BY-SA 4.0",
    assetName: "jaroomaji.zip",
    needsLibrime: true,
  },
  bopomofo: {
    id: "bopomofo",
    repo: "rime/rime-bopomofo",
    commit: "03edcf12bc5bcabf79a876eefc849943e8323eda",
    terraRepo: "rime/rime-terra-pinyin",
    terraCommit: "9883eb491ee51be286767c48999a47b6749fdba6",
    revision: PREBUILT_SCHEMES_REPACK_REVISION,
    license: "LGPL-3.0-only",
    licenseNote: "LGPL-3.0-only (rime-bopomofo + rime-terra-pinyin)",
    assetName: "bopomofo.zip",
    needsLibrime: false,
  },
}

export function buildPrebuiltSchemeSpecs({
  librimeVersion = readPinnedLibrimeVersion(),
  sources = PINNED_SCHEME_SOURCES,
} = {}) {
  const kag = sources.kagiroi
  const kagMainShort = kag.commit.slice(0, 12)
  const kagFlickShort = kag.flickCommit.slice(0, 12)
  const kagTag = `${kagMainShort}-${kagFlickShort}-rime${librimeVersion}-${kag.revision}`

  const jar = sources.jaroomaji
  const jarShort = jar.commit.slice(0, 12)
  const jarTag = `${jarShort}-rime${librimeVersion}-${jar.revision}`

  const bop = sources.bopomofo
  const bopShort = bop.commit.slice(0, 12)
  const terraShort = bop.terraCommit.slice(0, 12)
  const bopTag = `${bopShort}-${terraShort}-${bop.revision}`

  return {
    kagiroi: {
      ...kag,
      librimeVersion,
      version: kagTag,
      key: `schemes/packages/addons/kagiroi/${kagTag}/${kag.assetName}`,
      source: `https://github.com/${kag.repo}/commit/${kag.commit}`,
      flickSource: `https://github.com/${kag.repo}/commit/${kag.flickCommit}`,
      upstreamUrl: `https://codeload.github.com/${kag.repo}/zip/${kag.commit}`,
      flickUpstreamUrl: `https://codeload.github.com/${kag.repo}/zip/${kag.flickCommit}`,
    },
    jaroomaji: {
      ...jar,
      librimeVersion,
      version: jarTag,
      key: `schemes/packages/addons/jaroomaji/${jarTag}/${jar.assetName}`,
      source: `https://github.com/${jar.repo}/commit/${jar.commit}`,
      upstreamUrl: `https://codeload.github.com/${jar.repo}/zip/${jar.commit}`,
    },
    bopomofo: {
      ...bop,
      version: bopTag,
      key: `schemes/packages/addons/bopomofo/${bopTag}/${bop.assetName}`,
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
    const prev = prevAddons[spec.id]
    if (prev?.key === spec.key && prev.sha256 && prev.size > 0) {
      const head = await storage.headObject(spec.key)
      if (head && head.size === prev.size) continue
    }
    const head = await storage.headObject(spec.key)
    if (head && head.size > 0 && head.sha256) continue
    missing.push(spec.id)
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
# Kagiroi Flick Dictionary (repaired by KeyTao from rimeinn/rime-kagiroi@c0063cdbe583)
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

export const KAGIROI_CUSTOM_YAML = `patch:
  schema/dependencies:
    - kagiroi_romaji
    - kagiroi_kanji
`

export const KAGIROI_FLICK_CUSTOM_YAML = `patch:
  recognizer/patterns/uppercase: ""
  schema/dependencies:
    - kagiroi_kanji
    - kagiroi
`

export const KAGIROI_DEFAULT_CUSTOM_YAML = `patch:
  schema_list:
    - schema: kagiroi
    - schema: kagiroi_flick
`

export const JAROOMAJI_CUSTOM_YAML = `patch:
  switches/@0/reset: 0
`

export const BOPOMOFO_DEFAULT_CUSTOM_YAML = `patch:
  schema_list:
    - schema: bopomofo
    - schema: bopomofo_tw
`

// Shared base files that must NEVER be bundled in these packages because they
// shadow KeyTao's bundled rime-data and break deployment.
export const FORBIDDEN_SHARED_FILES = new Set([
  "default.yaml",
  "key_bindings.yaml",
  "punctuation.yaml",
  "symbols.yaml",
])

async function extractGitHubZipSafely(zipPath, destDir) {
  fs.mkdirSync(destDir, { recursive: true })
  const { stdout } = await execFileAsync("unzip", ["-Z1", zipPath], {
    maxBuffer: 16 * 1024 * 1024,
  })
  for (const rawLine of stdout.split("\n")) {
    const entry = rawLine.trim()
    if (!entry) continue
    if (entry.startsWith("/") || entry.split("/").includes("..")) {
      throw new Error(`Unsafe archive path in ${zipPath}: ${entry}`)
    }
  }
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

async function createZipFromDir(sourceDir, outputZipPath) {
  fs.rmSync(outputZipPath, { force: true })
  await execFileAsync("zip", ["-q", "-r", "-X", outputZipPath, "."], {
    cwd: sourceDir,
    maxBuffer: 16 * 1024 * 1024,
  })
  await execFileAsync("unzip", ["-tq", outputZipPath], {
    maxBuffer: 16 * 1024 * 1024,
  })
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
        ["-O2", "-o", deployBin, path.join(REPO_ROOT, "scripts/rime-deploy.c"), `-I${rime.includeDir}`],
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
  const childEnv = {
    ...env,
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

    // 1. Compile full dictionaries in scratch build dir
    const buildDir = path.join(workDir, "compile")
    fs.mkdirSync(buildDir, { recursive: true })
    copyTreeNoSymlinks(path.join(mainSrc, "lua"), path.join(buildDir, "lua"))
    copyTreeNoSymlinks(path.join(mainSrc, "opencc"), path.join(buildDir, "opencc"))
    for (const file of [
      "kagiroi.yaml",
      "kagiroi.schema.yaml",
      "kagiroi.dict.yaml",
      "kagiroi.mozc.dict.yaml",
      "kagiroi.nico.dict.yaml",
      "kagiroi.manual.dict.yaml",
      "kagiroi_kanji.schema.yaml",
      "kagiroi_kanji.dict.yaml",
      "kagiroi_kaomoji.dict.yaml",
      "kagiroi_symbols.dict.yaml",
      "kagiroi_romaji.schema.yaml",
      "kagiroi_romaji.dict.yaml",
      "kagiroi_matrix.schema.yaml",
      "kagiroi_matrix.dict.yaml",
      "kagiroi_custom_phrases.txt",
    ]) {
      copyRequiredFile(path.join(mainSrc, file), path.join(buildDir, file))
    }
    copyRequiredFile(
      path.join(flickSrc, "kagiroi_flick.schema.yaml"),
      path.join(buildDir, "kagiroi_flick.schema.yaml")
    )
    copyRequiredFile(
      path.join(flickSrc, "kagiroi_flick_speller.lua"),
      path.join(buildDir, "lua/kagiroi/kagiroi_flick_speller.lua")
    )
    fs.writeFileSync(path.join(buildDir, "kagiroi_flick.dict.yaml"), FIXED_KAGIROI_FLICK_DICT)
    fs.writeFileSync(path.join(buildDir, "kagiroi.custom.yaml"), KAGIROI_CUSTOM_YAML)
    fs.writeFileSync(path.join(buildDir, "kagiroi_flick.custom.yaml"), KAGIROI_FLICK_CUSTOM_YAML)
    // Include kagiroi_matrix in build schema_list so kagiroi_matrix.reverse.bin is compiled,
    // while kagiroi.custom.yaml omits it at runtime so kagiroi_matrix.table.bin (69 MB) is not needed.
    fs.writeFileSync(
      path.join(buildDir, "default.custom.yaml"),
      `patch:\n  schema_list:\n    - schema: kagiroi\n    - schema: kagiroi_flick\n    - schema: kagiroi_matrix\n`
    )

    await deployImpl({ userDir: buildDir, workDir })

    // 2. Assemble clean runtime package WITHOUT *.dict.yaml, WITHOUT shared base files,
    //    WITHOUT kagiroi_matrix.table/prism, and WITHOUT unused ansikana/szromaji layouts.
    const pkgDir = path.join(workDir, "package")
    fs.mkdirSync(path.join(pkgDir, "build"), { recursive: true })
    copyRequiredFile(path.join(mainSrc, "LICENSE"), path.join(pkgDir, "LICENSE"))
    for (const file of [
      "kagiroi.yaml",
      "kagiroi.schema.yaml",
      "kagiroi_kanji.schema.yaml",
      "kagiroi_romaji.schema.yaml",
      "kagiroi_custom_phrases.txt",
    ]) {
      copyRequiredFile(path.join(mainSrc, file), path.join(pkgDir, file))
    }
    if (fs.existsSync(path.join(mainSrc, "kagiroi.ico"))) {
      copyRequiredFile(path.join(mainSrc, "kagiroi.ico"), path.join(pkgDir, "kagiroi.ico"))
    }
    copyRequiredFile(
      path.join(flickSrc, "kagiroi_flick.schema.yaml"),
      path.join(pkgDir, "kagiroi_flick.schema.yaml")
    )
    copyTreeNoSymlinks(path.join(mainSrc, "lua/kagiroi"), path.join(pkgDir, "lua/kagiroi"))
    copyRequiredFile(
      path.join(flickSrc, "kagiroi_flick_speller.lua"),
      path.join(pkgDir, "lua/kagiroi/kagiroi_flick_speller.lua")
    )
    copyTreeNoSymlinks(
      path.join(mainSrc, "opencc"),
      path.join(pkgDir, "opencc"),
      name => name.startsWith("kagiroi_")
    )
    fs.writeFileSync(path.join(pkgDir, "kagiroi.custom.yaml"), KAGIROI_CUSTOM_YAML)
    fs.writeFileSync(path.join(pkgDir, "kagiroi_flick.custom.yaml"), KAGIROI_FLICK_CUSTOM_YAML)
    fs.writeFileSync(path.join(pkgDir, "default.custom.yaml"), KAGIROI_DEFAULT_CUSTOM_YAML)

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

    fs.writeFileSync(
      path.join(pkgDir, "SOURCE.txt"),
      [
        `Package: kagiroi (${spec.version})`,
        `Upstream (main): ${spec.source}`,
        `Upstream (flick): ${spec.flickSource}`,
        `Compiled with: librime ${spec.librimeVersion}`,
        `Revision: ${spec.revision}`,
        `License: ${spec.licenseNote}`,
        "KeyTao packaging changes:",
        "- Precompiled binary dictionaries under build/*.bin; *.dict.yaml omitted for mobile memory limits.",
        "- Omitted default.yaml, key_bindings.yaml, punctuation.yaml, symbols.yaml to preserve shared data.",
        "- Omitted unused kagiroi_ansikana / kagiroi_szromaji layouts and unused kagiroi_matrix.table.bin/prism.bin.",
        "- Added kagiroi.custom.yaml and kagiroi_flick.custom.yaml (disables recognizer/patterns/uppercase and declares dependencies).",
        "- Repaired kagiroi_flick.dict.yaml before compilation (restored に=w and fixed dakuten/small-kana cycles).",
      ].join("\n") + "\n"
    )

    // 3. Verify packaged files deploy cleanly from an empty user dir and type both schemas
    const verifyDir = path.join(workDir, "verify")
    copyTreeNoSymlinks(pkgDir, verifyDir)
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

    await createZipFromDir(pkgDir, outputZipPath)
  } finally {
    if (ownTemp) fs.rmSync(workDir, { recursive: true, force: true })
  }
}

export async function buildJaroomajiPackage({
  spec,
  outputZipPath,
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

    const buildDir = path.join(workDir, "compile")
    fs.mkdirSync(buildDir, { recursive: true })
    for (const file of [
      "jaroomaji.schema.yaml",
      "jaroomaji.dict.yaml",
      "jaroomaji.jmdict.dict.yaml",
      "jaroomaji.kana_kigou.dict.yaml",
      "jaroomaji.kanjidic2.dict.yaml",
      "jaroomaji.mozc.dict.yaml",
      "jaroomaji.mozcemoji.dict.yaml",
      "jaroomaji.user.dict.yaml",
    ]) {
      copyRequiredFile(path.join(srcRoot, file), path.join(buildDir, file))
    }
    fs.writeFileSync(path.join(buildDir, "jaroomaji.custom.yaml"), JAROOMAJI_CUSTOM_YAML)
    fs.writeFileSync(
      path.join(buildDir, "default.custom.yaml"),
      `patch:\n  schema_list:\n    - schema: jaroomaji\n`
    )

    await deployImpl({ userDir: buildDir, workDir })

    const pkgDir = path.join(workDir, "package")
    fs.mkdirSync(path.join(pkgDir, "build"), { recursive: true })
    copyRequiredFile(path.join(srcRoot, "LICENSE"), path.join(pkgDir, "LICENSE"))
    copyRequiredFile(
      path.join(srcRoot, "jaroomaji.schema.yaml"),
      path.join(pkgDir, "jaroomaji.schema.yaml")
    )
    fs.writeFileSync(path.join(pkgDir, "jaroomaji.custom.yaml"), JAROOMAJI_CUSTOM_YAML)
    for (const bin of [
      "jaroomaji.table.bin",
      "jaroomaji.prism.bin",
      "jaroomaji.reverse.bin",
    ]) {
      copyRequiredFile(path.join(buildDir, "build", bin), path.join(pkgDir, "build", bin))
    }
    fs.writeFileSync(
      path.join(pkgDir, "SOURCE.txt"),
      [
        `Package: jaroomaji (${spec.version})`,
        `Upstream: ${spec.source}`,
        `Compiled with: librime ${spec.librimeVersion}`,
        `Revision: ${spec.revision}`,
        `License: ${spec.licenseNote}`,
        "KeyTao packaging changes:",
        "- Precompiled binary dictionary under build/*.bin; *.dict.yaml omitted for mobile memory limits.",
        "- Added jaroomaji.custom.yaml (switches/@0/reset: 0) so input starts in Japanese mode without modifying jaroomaji.schema.yaml.",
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
  } finally {
    if (ownTemp) fs.rmSync(workDir, { recursive: true, force: true })
  }
}

export async function buildBopomofoPackage({
  spec,
  outputZipPath,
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
    copyRequiredFile(path.join(terraSrc, "LICENSE"), path.join(pkgDir, "terra_pinyin-LICENSE"))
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
    fs.writeFileSync(path.join(pkgDir, "default.custom.yaml"), BOPOMOFO_DEFAULT_CUSTOM_YAML)
    fs.writeFileSync(
      path.join(pkgDir, "SOURCE.txt"),
      [
        `Package: bopomofo (${spec.version})`,
        `Upstream (bopomofo): ${spec.source}`,
        `Upstream (terra_pinyin): ${spec.terraSource}`,
        `Revision: ${spec.revision}`,
        `License: ${spec.licenseNote}`,
        "KeyTao packaging changes:",
        "- Bundled rime-bopomofo and its terra_pinyin dependency into one package.",
        "- Added default.custom.yaml selecting bopomofo and bopomofo_tw.",
      ].join("\n") + "\n"
    )

    await createZipFromDir(pkgDir, outputZipPath)
  } finally {
    if (ownTemp) fs.rmSync(workDir, { recursive: true, force: true })
  }
}
