import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { pathToFileURL } from "node:url"
import {
  DEFAULT_CDN_BASE_URL,
  IMMUTABLE_CACHE_CONTROL,
  MANIFEST_CACHE_CONTROL,
  createAwsCliStorage,
  downloadUrlToFile,
  hashFileSha256,
  inferContentType,
  resolveR2Config,
} from "./lib/r2-storage.mjs"

export const RELEASE_INDEX_KEY = "releases/app/index.json"
const DOWNLOAD_TABLE_START = "<!-- keytao-downloads:start -->"
const MAX_RELEASE_NOTES_LENGTH = 8000

export function formatReleaseNotes(body) {
  if (typeof body !== "string" || !body) return ""
  let text = body.replace(/\r\n?/g, "\n")
  const marker = text.indexOf(DOWNLOAD_TABLE_START)
  if (marker !== -1) text = text.slice(0, marker)
  text = text
    .split("\n")
    .filter(line => {
      const trimmed = line.trimStart()
      return !trimmed.startsWith("**完整改动**") && !trimmed.startsWith("**Full Changelog**")
    })
    .join("\n")
    .trim()
  if (text.length > MAX_RELEASE_NOTES_LENGTH) {
    const cut = text.lastIndexOf("\n", MAX_RELEASE_NOTES_LENGTH)
    text = (cut > 0 ? text.slice(0, cut) : text.slice(0, MAX_RELEASE_NOTES_LENGTH)).trimEnd()
  }
  return text
}

const SUPPORTED_ASSET_SUFFIXES = [
  "-macos.dmg",
  "-macos-arm64.dmg",
  "-macos-x86_64.dmg",
  "-windows-x64-setup.exe",
  "-linux-x64.deb",
  "-linux-arm64.deb",
  "-linux-x64.rpm",
  "-linux-arm64.rpm",
  "-android-arm64-release.apk",
  "-android-arm-release.apk",
  "-android-x86_64-release.apk",
  "-ios-arm64-unsigned.ipa",
]

export function parseAppReleaseTag(tag) {
  let runtime = null
  let rawVersion = null
  if (tag.startsWith("exact-v")) {
    runtime = "exact"
    rawVersion = tag.slice("exact-v".length)
  } else if (tag.startsWith("v")) {
    runtime = "flutter"
    rawVersion = tag.slice(1)
  } else {
    return null
  }

  const match =
    /^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z.-]+)?$/.exec(
      rawVersion
    )
  if (!match) return null
  const major = Number(match[1])
  const minor = Number(match[2])
  const patch = Number(match[3])
  const prerelease = match[4] ? match[4].split(".") : []
  return {
    tag,
    runtime,
    version: rawVersion,
    prerelease: prerelease.length > 0,
    semver: { major, minor, patch, prerelease },
  }
}

export function compareSemver(a, b) {
  if (a.major !== b.major) return a.major - b.major
  if (a.minor !== b.minor) return a.minor - b.minor
  if (a.patch !== b.patch) return a.patch - b.patch
  if (a.prerelease.length === 0 && b.prerelease.length === 0) return 0
  if (a.prerelease.length === 0) return 1
  if (b.prerelease.length === 0) return -1

  const len = Math.max(a.prerelease.length, b.prerelease.length)
  for (let i = 0; i < len; i++) {
    if (i >= a.prerelease.length) return -1
    if (i >= b.prerelease.length) return 1
    const left = a.prerelease[i]
    const right = b.prerelease[i]
    if (left === right) continue
    const leftNum = /^\d+$/.test(left)
    const rightNum = /^\d+$/.test(right)
    if (leftNum && rightNum) return Number(left) - Number(right)
    if (leftNum) return -1
    if (rightNum) return 1
    return left < right ? -1 : 1
  }
  return 0
}

export function isSupportedInstallAsset(name, runtime, version) {
  const prefix = runtime === "exact" ? "keytao-exact-" : "keytao-app-"
  if (!name.startsWith(`${prefix}${version}`)) return false
  const suffix = name.slice(`${prefix}${version}`.length)
  return SUPPORTED_ASSET_SUFFIXES.includes(suffix)
}

export function releaseAssetKey(tag, assetName) {
  return `releases/app/${tag}/${assetName}`
}

export function selectReleasesToMirror(githubReleases, backfillLimit = 2) {
  const parsed = []
  for (const rel of githubReleases) {
    if (!rel || rel.draft) continue
    const info = parseAppReleaseTag(String(rel.tag_name || ""))
    if (!info) continue
    parsed.push({ rel, info })
  }

  const chosenTags = new Set()
  // Always include the first N recent published releases
  for (const { info } of parsed.slice(0, Math.max(0, backfillLimit))) {
    chosenTags.add(info.tag)
  }

  // Always guarantee the top stable and alpha releases for every runtime (flutter & exact)
  for (const runtime of ["flutter", "exact"]) {
    const forRuntime = parsed.filter(item => item.info.runtime === runtime)
    const topStables = forRuntime
      .filter(item => !item.info.prerelease)
      .sort((x, y) => compareSemver(y.info.semver, x.info.semver))
      .slice(0, 2)
    for (const item of topStables) chosenTags.add(item.info.tag)

    const topAlphas = forRuntime
      .filter(item => item.info.prerelease)
      .sort((x, y) => compareSemver(y.info.semver, x.info.semver))
      .slice(0, 2)
    for (const item of topAlphas) chosenTags.add(item.info.tag)
  }

  return parsed.filter(item => chosenTags.has(item.info.tag))
}

export function selectRetainedReleaseTags(
  releases,
  { keepStablePerRuntime = 2, keepAlphaPerRuntime = 2, pinnedTag = null } = {}
) {
  const retained = new Set()
  if (pinnedTag) retained.add(pinnedTag)

  for (const runtime of ["flutter", "exact"]) {
    const parsed = releases
      .map(entry => ({ entry, info: parseAppReleaseTag(entry?.tag || "") }))
      .filter(item => item.info && item.info.runtime === runtime)

    const stables = parsed
      .filter(item => !item.info.prerelease)
      .sort((a, b) => compareSemver(b.info.semver, a.info.semver))
      .slice(0, Math.max(1, keepStablePerRuntime))
    for (const item of stables) retained.add(item.entry.tag)

    const bestStableSemver = stables[0]?.info.semver || null
    // Only retain prereleases that are newer than the highest stable (or when no stable exists)
    const alphas = parsed
      .filter(
        item =>
          item.info.prerelease &&
          (!bestStableSemver || compareSemver(item.info.semver, bestStableSemver) > 0)
      )
      .sort((a, b) => compareSemver(b.info.semver, a.info.semver))
      .slice(0, Math.max(1, keepAlphaPerRuntime))
    for (const item of alphas) retained.add(item.entry.tag)
  }

  return retained
}

export function computeLatestTrackTags(releases) {
  const tracks = {
    flutter: { stable: null, alpha: null },
    exact: { stable: null, alpha: null },
  }

  for (const runtime of ["flutter", "exact"]) {
    const valid = releases
      .map(entry => ({ entry, parsed: parseAppReleaseTag(entry.tag) }))
      .filter(item => item.parsed && item.parsed.runtime === runtime && item.entry.assets?.length > 0)

    const bestStable = valid
      .filter(item => !item.parsed.prerelease)
      .sort((a, b) => compareSemver(b.parsed.semver, a.parsed.semver))[0]
    const bestAlpha = [...valid].sort((a, b) =>
      compareSemver(b.parsed.semver, a.parsed.semver)
    )[0]

    tracks[runtime].stable = bestStable ? bestStable.entry.tag : null
    tracks[runtime].alpha = bestAlpha ? bestAlpha.entry.tag : null
  }
  return tracks
}

function parseGithubDigest(digestField) {
  if (typeof digestField !== "string") return null
  const match = /^sha256:([0-9a-f]{64})$/i.exec(digestField.trim())
  return match ? match[1].toLowerCase() : null
}

export async function uploadLocalReleaseAssets({
  storage,
  repo,
  tag,
  assetsDir,
  releaseMeta = {},
  cdnBaseUrl = storage.cdnBaseUrl || DEFAULT_CDN_BASE_URL,
}) {
  const parsed = parseAppReleaseTag(tag)
  if (!parsed) {
    throw new Error(`Unsupported app release tag: ${tag}`)
  }
  const entries = fs
    .readdirSync(assetsDir, { withFileTypes: true })
    .filter(entry => entry.isFile())
    .map(entry => entry.name)
    .filter(name => isSupportedInstallAsset(name, parsed.runtime, parsed.version))
    .sort()

  if (entries.length === 0) {
    throw new Error(`No matching release assets found in ${assetsDir} for ${tag}`)
  }

  const assets = []
  for (const name of entries) {
    const filePath = path.join(assetsDir, name)
    const { sha256, size } = await hashFileSha256(filePath)
    const key = releaseAssetKey(tag, name)
    const existing = await storage.headObject(key)
    if (!existing || existing.size !== size || (existing.sha256 && existing.sha256 !== sha256)) {
      await storage.putFile(key, filePath, {
        contentType: inferContentType(name),
        cacheControl: IMMUTABLE_CACHE_CONTROL,
        sha256,
      })
    }
    assets.push({
      name,
      size,
      sha256,
      key,
      url: `${cdnBaseUrl}/${key}`,
      fallbackUrl: `https://github.com/${repo}/releases/download/${encodeURIComponent(tag)}/${encodeURIComponent(name)}`,
    })
  }

  return {
    tag,
    version: parsed.version,
    runtime: parsed.runtime,
    prerelease: parsed.prerelease,
    name: releaseMeta.name || `KeyTao (${parsed.runtime === "exact" ? "Exact" : "Flutter"}) ${tag}`,
    publishedAt: releaseMeta.publishedAt || new Date().toISOString(),
    releaseUrl: releaseMeta.releaseUrl || `https://github.com/${repo}/releases/tag/${tag}`,
    notes: typeof releaseMeta.notes === "string" ? releaseMeta.notes : "",
    assets,
  }
}

export async function syncAppReleaseCdn({
  storage,
  repo = "xkinput/keytao-app",
  tag = null,
  assetsDir = null,
  syncIndex = true,
  backfillFromGithub = false,
  backfillLimit = 2,
  keepStablePerRuntime = 2,
  keepAlphaPerRuntime = 2,
  pruneOldReleases = true,
  githubToken = process.env.GITHUB_TOKEN || "",
  fetchImpl = globalThis.fetch,
  now = () => new Date().toISOString(),
}) {
  const cdnBaseUrl = (storage.cdnBaseUrl || DEFAULT_CDN_BASE_URL).replace(/\/+$/, "")
  const existingIndex = (await storage.getJson(RELEASE_INDEX_KEY)) || { releases: [] }
  const previousKeys = new Set()
  const byTag = new Map()
  if (Array.isArray(existingIndex.releases)) {
    for (const rel of existingIndex.releases) {
      for (const asset of rel?.assets || []) {
        if (asset?.key) previousKeys.add(asset.key)
      }
      if (rel?.tag && parseAppReleaseTag(rel.tag)) {
        byTag.set(rel.tag, {
          ...rel,
          notes: typeof rel.notes === "string" ? rel.notes : "",
        })
      }
    }
  }

  let githubReleases = []
  if (syncIndex || backfillFromGithub) {
    const headers = {
      Accept: "application/vnd.github+json",
      "User-Agent": "KeyTao-CDN-Sync/1.0",
    }
    if (githubToken) {
      headers.Authorization = `Bearer ${githubToken}`
    }
    const res = await fetchImpl(
      `https://api.github.com/repos/${repo}/releases?per_page=50`,
      { headers }
    )
    if (!res.ok) {
      throw new Error(`Failed to fetch GitHub releases for ${repo}: HTTP ${res.status}`)
    }
    githubReleases = await res.json()
  }

  const githubByTag = new Map(
    githubReleases
      .filter(rel => rel && !rel.draft && typeof rel.tag_name === "string")
      .map(rel => [rel.tag_name, rel])
  )

  // 1. Upload local release artifacts if provided (release.yml flow)
  if (tag && assetsDir) {
    const ghMeta = githubByTag.get(tag)
    const ghForNotes =
      ghMeta || githubReleases.find(rel => rel && rel.draft && rel.tag_name === tag)
    const uploaded = await uploadLocalReleaseAssets({
      storage,
      repo,
      tag,
      assetsDir,
      cdnBaseUrl,
      releaseMeta: {
        name: ghMeta?.name,
        publishedAt: ghMeta?.published_at || ghMeta?.created_at,
        releaseUrl: ghMeta?.html_url,
        notes: formatReleaseNotes(ghForNotes?.body),
      },
    })
    byTag.set(tag, uploaded)
  }

  // 2. Backfill published GitHub releases missing from R2 when requested
  if (backfillFromGithub && githubReleases.length > 0) {
    const targets = selectReleasesToMirror(githubReleases, backfillLimit)
    const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-release-backfill-"))
    try {
      for (const { rel, info } of targets) {
        if (tag && info.tag === tag) continue
        const previous = byTag.get(info.tag)
        const previousAssets = new Map(
          (previous?.assets || []).map(asset => [asset.name, asset])
        )
        const ghAssets = (rel.assets || []).filter(asset =>
          isSupportedInstallAsset(asset.name, info.runtime, info.version)
        )
        if (ghAssets.length === 0) continue

        const assets = []
        for (const ghAsset of ghAssets) {
          const key = releaseAssetKey(info.tag, ghAsset.name)
          const known = previousAssets.get(ghAsset.name)
          const head = await storage.headObject(key)
          const ghDigest = parseGithubDigest(ghAsset.digest)
          const existingSha = head?.sha256 || known?.sha256 || ghDigest

          if (head && head.size === Number(ghAsset.size) && existingSha) {
            assets.push({
              name: ghAsset.name,
              size: head.size,
              sha256: existingSha,
              key,
              url: `${cdnBaseUrl}/${key}`,
              fallbackUrl: ghAsset.browser_download_url,
            })
            continue
          }

          const localFile = path.join(tempDir, `${info.tag}-${ghAsset.name}`)
          const dlHeaders = githubToken ? { Authorization: `Bearer ${githubToken}` } : {}
          await downloadUrlToFile(ghAsset.browser_download_url, localFile, dlHeaders)
          try {
            const { sha256, size } = await hashFileSha256(localFile)
            if (ghDigest && sha256 !== ghDigest) {
              throw new Error(
                `SHA-256 mismatch for ${info.tag}/${ghAsset.name}: expected ${ghDigest}, got ${sha256}`
              )
            }
            await storage.putFile(key, localFile, {
              contentType: inferContentType(ghAsset.name),
              cacheControl: IMMUTABLE_CACHE_CONTROL,
              sha256,
            })
            assets.push({
              name: ghAsset.name,
              size,
              sha256,
              key,
              url: `${cdnBaseUrl}/${key}`,
              fallbackUrl: ghAsset.browser_download_url,
            })
          } finally {
            fs.rmSync(localFile, { force: true })
          }
        }

        assets.sort((a, b) => a.name.localeCompare(b.name))
        byTag.set(info.tag, {
          tag: info.tag,
          version: info.version,
          runtime: info.runtime,
          prerelease: info.prerelease,
          name: rel.name || info.tag,
          publishedAt: rel.published_at || rel.created_at || now(),
          releaseUrl: rel.html_url || `https://github.com/${repo}/releases/tag/${info.tag}`,
          notes: formatReleaseNotes(rel.body),
          assets,
        })
      }
    } finally {
      fs.rmSync(tempDir, { recursive: true, force: true })
    }
  }

  // Prune any unpublished/deleted tags if GitHub returned a release list, keeping tags still published (plus just-uploaded tag)
  if (githubByTag.size > 0) {
    for (const [existingTag, existingEntry] of [...byTag.entries()]) {
      const gh = githubByTag.get(existingTag)
      if (gh) {
        existingEntry.name = gh.name || existingEntry.name
        existingEntry.publishedAt = gh.published_at || gh.created_at || existingEntry.publishedAt
        existingEntry.releaseUrl = gh.html_url || existingEntry.releaseUrl
        existingEntry.notes = formatReleaseNotes(gh.body)
      }
    }
  }

  const allCandidates = [...byTag.values()]
  const retainedTags = pruneOldReleases
    ? selectRetainedReleaseTags(allCandidates, {
        keepStablePerRuntime,
        keepAlphaPerRuntime,
        pinnedTag: tag,
      })
    : new Set(allCandidates.map(r => r.tag))

  const orderedReleases = allCandidates
    .filter(rel => retainedTags.has(rel.tag))
    .sort((a, b) => {
      const pa = parseAppReleaseTag(a.tag)
      const pb = parseAppReleaseTag(b.tag)
      if (pa && pb && pa.runtime === pb.runtime) {
        const cmp = compareSemver(pb.semver, pa.semver)
        if (cmp !== 0) return cmp
      }
      return String(b.publishedAt || "").localeCompare(String(a.publishedAt || ""))
    })

  const indexPayload = {
    schemaVersion: 1,
    generatedAt: now(),
    cdnBaseUrl,
    repo,
    latest: computeLatestTrackTags(orderedReleases),
    releases: orderedReleases,
  }

  if (syncIndex || backfillFromGithub || (tag && assetsDir)) {
    // Write updated index.json FIRST so clients never see references to pruned assets
    await storage.putJson(RELEASE_INDEX_KEY, indexPayload, {
      cacheControl: MANIFEST_CACHE_CONTROL,
    })

    if (pruneOldReleases && typeof storage.deleteObject === "function") {
      const activeKeys = new Set([RELEASE_INDEX_KEY])
      for (const rel of orderedReleases) {
        for (const asset of rel.assets || []) {
          if (asset?.key) activeKeys.add(asset.key)
        }
      }
      const candidateKeys = new Set(previousKeys)
      if (typeof storage.listKeys === "function") {
        for (const key of await storage.listKeys("releases/app/")) {
          candidateKeys.add(key)
        }
      }
      for (const candidate of candidateKeys) {
        if (!activeKeys.has(candidate) && candidate.startsWith("releases/app/")) {
          await storage.deleteObject(candidate)
        }
      }
    }
  }

  return indexPayload
}

function parseCliArgs(argv) {
  const options = {
    repo: process.env.GITHUB_REPOSITORY || "xkinput/keytao-app",
    tag: null,
    assetsDir: null,
    syncIndex: false,
    backfillFromGithub: false,
    backfillLimit: 2,
  }
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]
    if (arg === "--repo") options.repo = argv[++i]
    else if (arg === "--tag") options.tag = argv[++i]
    else if (arg === "--assets-dir") options.assetsDir = argv[++i]
    else if (arg === "--sync-index") options.syncIndex = true
    else if (arg === "--backfill-from-github") options.backfillFromGithub = true
    else if (arg === "--backfill-limit") options.backfillLimit = Number(argv[++i] || 2)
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
  const index = await syncAppReleaseCdn({
    storage,
    repo: args.repo,
    tag: args.tag,
    assetsDir: args.assetsDir,
    syncIndex: args.syncIndex,
    backfillFromGithub: args.backfillFromGithub,
    backfillLimit: args.backfillLimit,
  })
  console.log(
    `Synced ${index.releases.length} release(s) to ${config.cdnBaseUrl}/${RELEASE_INDEX_KEY}`
  )
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(error => {
    console.error(error.message || error)
    process.exitCode = 1
  })
}
