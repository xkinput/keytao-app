import crypto from "node:crypto"
import { execFile } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { promisify } from "node:util"

const execFileAsync = promisify(execFile)

export const DEFAULT_CDN_BASE_URL = "https://dl.keytao.rea.ink"
export const DEFAULT_R2_BUCKET_NAME = "keytao-public-cdn"
// One minute, and no stale copy first: the App and the website show a release from these files.
export const MANIFEST_CACHE_CONTROL = "public, max-age=60, s-maxage=60"
export const IMMUTABLE_CACHE_CONTROL =
  "public, max-age=31536000, s-maxage=31536000, immutable"

export function resolveR2Config(env = process.env) {
  const accountId = (env.R2_ACCOUNT_ID || "").trim()
  const accessKeyId = (env.R2_ACCESS_KEY_ID || "").trim()
  const secretAccessKey = (env.R2_SECRET_ACCESS_KEY || "").trim()
  const bucket = (env.R2_BUCKET_NAME || "").trim() || DEFAULT_R2_BUCKET_NAME
  const endpointUrl = (
    (env.R2_ENDPOINT_URL || "").trim() ||
    (accountId ? `https://${accountId}.r2.cloudflarestorage.com` : "")
  ).replace(/\/+$/, "")
  const cdnBaseUrl = (
    (env.CDN_PUBLIC_BASE_URL || "").trim() || DEFAULT_CDN_BASE_URL
  ).replace(/\/+$/, "")

  return {
    accountId,
    accessKeyId,
    secretAccessKey,
    bucket,
    endpointUrl,
    cdnBaseUrl,
    configured: Boolean(endpointUrl && accessKeyId && secretAccessKey && bucket),
  }
}

export function inferContentType(filename) {
  const lower = filename.toLowerCase()
  if (lower.endsWith(".json")) return "application/json; charset=utf-8"
  if (lower.endsWith(".md")) return "text/markdown; charset=utf-8"
  if (path.basename(lower) === "license" || lower.endsWith(".txt")) {
    return "text/plain; charset=utf-8"
  }
  if (lower.endsWith(".zip")) return "application/zip"
  if (lower.endsWith(".dmg")) return "application/x-apple-diskimage"
  if (lower.endsWith(".exe")) return "application/vnd.microsoft.portable-executable"
  if (lower.endsWith(".deb")) return "application/vnd.debian.binary-package"
  if (lower.endsWith(".rpm")) return "application/x-rpm"
  if (lower.endsWith(".apk")) return "application/vnd.android.package-archive"
  if (lower.endsWith(".ipa")) return "application/octet-stream"
  if (lower.endsWith(".7z")) return "application/x-7z-compressed"
  if (lower.endsWith(".gz") || lower.endsWith(".tgz")) return "application/gzip"
  if (lower.endsWith(".tar.xz")) return "application/x-xz"
  return "application/octet-stream"
}

export function buildPutFileArgs(config, key, localPath, options = {}) {
  if (options.contentEncoding) {
    throw new Error(`Content-Encoding must not be set on CDN object ${key}`)
  }
  const contentType = options.contentType || inferContentType(key)
  const cacheControl = options.cacheControl || IMMUTABLE_CACHE_CONTROL
  const args = [
    "s3",
    "cp",
    localPath,
    `s3://${config.bucket}/${key}`,
    "--endpoint-url",
    config.endpointUrl,
    "--content-type",
    contentType,
    "--cache-control",
    cacheControl,
    "--only-show-errors",
  ]
  if (options.sha256) {
    args.push("--metadata", `sha256=${options.sha256}`)
  }
  return args
}

export async function hashFileSha256(filePath) {
  const hash = crypto.createHash("sha256")
  let size = 0
  await new Promise((resolve, reject) => {
    const stream = fs.createReadStream(filePath)
    stream.on("data", chunk => {
      size += chunk.length
      hash.update(chunk)
    })
    stream.on("error", reject)
    stream.on("end", resolve)
  })
  return { sha256: hash.digest("hex"), size }
}

export function readZipComment(buffer) {
  // Locate the End of Central Directory (EOCD) signature 0x06054b50 within the last 65557 bytes.
  const minOffset = Math.max(0, buffer.length - 65557)
  for (let offset = buffer.length - 22; offset >= minOffset; offset--) {
    if (
      buffer[offset] === 0x50 &&
      buffer[offset + 1] === 0x4b &&
      buffer[offset + 2] === 0x05 &&
      buffer[offset + 3] === 0x06
    ) {
      const commentLength = buffer.readUInt16LE(offset + 20)
      if (offset + 22 + commentLength === buffer.length) {
        return buffer.subarray(offset + 22, offset + 22 + commentLength).toString("utf8")
      }
    }
  }
  return null
}

export function createAwsCliStorage(config) {
  if (!config.configured) {
    throw new Error(
      "Missing R2 credentials (expected R2_ACCOUNT_ID, R2_ACCESS_KEY_ID, R2_SECRET_ACCESS_KEY)"
    )
  }

  const awsEnv = {
    ...process.env,
    AWS_ACCESS_KEY_ID: config.accessKeyId,
    AWS_SECRET_ACCESS_KEY: config.secretAccessKey,
    AWS_DEFAULT_REGION: "auto",
    AWS_EC2_METADATA_DISABLED: "true",
    // Cloudflare R2 S3 compatibility with AWS CLI v2 >= 2.23 default checksum trailers
    AWS_REQUEST_CHECKSUM_CALCULATION: "when_required",
    AWS_RESPONSE_CHECKSUM_VALIDATION: "when_required",
  }

  return {
    cdnBaseUrl: config.cdnBaseUrl,
    bucket: config.bucket,

    async headObject(key) {
      try {
        const { stdout } = await execFileAsync(
          "aws",
          [
            "s3api",
            "head-object",
            "--bucket",
            config.bucket,
            "--key",
            key,
            "--endpoint-url",
            config.endpointUrl,
            "--output",
            "json",
          ],
          { env: awsEnv, maxBuffer: 4 * 1024 * 1024 }
        )
        const parsed = JSON.parse(stdout)
        return {
          size: Number(parsed.ContentLength ?? 0),
          etag: parsed.ETag ?? null,
          sha256: parsed.Metadata?.sha256 ?? null,
        }
      } catch (error) {
        const stderr = String(error?.stderr || error?.message || "")
        if (
          stderr.includes("404") ||
          stderr.includes("Not Found") ||
          stderr.includes("NoSuchKey")
        ) {
          return null
        }
        throw new Error(`R2 headObject(${key}) failed: ${stderr.trim()}`)
      }
    },

    async getJson(key) {
      const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-r2-json-"))
      const dest = path.join(tempDir, "object.json")
      try {
        await execFileAsync(
          "aws",
          [
            "s3",
            "cp",
            `s3://${config.bucket}/${key}`,
            dest,
            "--endpoint-url",
            config.endpointUrl,
            "--only-show-errors",
          ],
          { env: awsEnv, maxBuffer: 4 * 1024 * 1024 }
        )
        return JSON.parse(fs.readFileSync(dest, "utf8"))
      } catch (error) {
        const stderr = String(error?.stderr || error?.message || "")
        if (
          stderr.includes("404") ||
          stderr.includes("Not Found") ||
          stderr.includes("NoSuchKey") ||
          stderr.includes("does not exist")
        ) {
          return null
        }
        throw new Error(`R2 getJson(${key}) failed: ${stderr.trim()}`)
      } finally {
        fs.rmSync(tempDir, { recursive: true, force: true })
      }
    },

    async putFile(key, localPath, options = {}) {
      const args = buildPutFileArgs(config, key, localPath, options)
      await execFileAsync("aws", args, {
        env: awsEnv,
        maxBuffer: 16 * 1024 * 1024,
      })
    },

    async putJson(key, data, options = {}) {
      const tempDir = fs.mkdtempSync(path.join(os.tmpdir(), "keytao-r2-put-"))
      const filePath = path.join(tempDir, "payload.json")
      try {
        const serialized = `${JSON.stringify(data, null, 2)}\n`
        fs.writeFileSync(filePath, serialized, "utf8")
        const sha256 = crypto.createHash("sha256").update(serialized).digest("hex")
        await this.putFile(key, filePath, {
          contentType: "application/json; charset=utf-8",
          cacheControl: options.cacheControl || MANIFEST_CACHE_CONTROL,
          sha256,
        })
      } finally {
        fs.rmSync(tempDir, { recursive: true, force: true })
      }
    },

    async listKeys(prefix) {
      const keys = []
      let continuationToken = null
      do {
        const args = [
          "s3api",
          "list-objects-v2",
          "--bucket",
          config.bucket,
          "--prefix",
          prefix,
          "--endpoint-url",
          config.endpointUrl,
          "--output",
          "json",
        ]
        if (continuationToken) {
          args.push("--continuation-token", continuationToken)
        }
        const { stdout } = await execFileAsync("aws", args, {
          env: awsEnv,
          maxBuffer: 16 * 1024 * 1024,
        })
        const parsed = stdout.trim() ? JSON.parse(stdout) : {}
        for (const item of parsed.Contents || []) {
          if (typeof item?.Key === "string" && item.Key) {
            keys.push(item.Key)
          }
        }
        continuationToken = parsed.IsTruncated ? parsed.NextContinuationToken : null
      } while (continuationToken)
      return keys
    },

    async deleteObject(key) {
      await execFileAsync(
        "aws",
        [
          "s3",
          "rm",
          `s3://${config.bucket}/${key}`,
          "--endpoint-url",
          config.endpointUrl,
          "--only-show-errors",
        ],
        { env: awsEnv, maxBuffer: 4 * 1024 * 1024 }
      )
    },
  }
}

export const DEFAULT_DOWNLOAD_TOTAL_TIMEOUT_MS = 15 * 60 * 1000
export const DEFAULT_DOWNLOAD_IDLE_TIMEOUT_MS = 60 * 1000

async function closeWriteStream(stream) {
  if (!stream || stream.closed) return
  await new Promise(resolve => {
    stream.once("close", resolve)
    stream.once("error", () => {})
    stream.destroy()
  })
}

export async function downloadUrlToFile(
  url,
  destPath,
  headers = {},
  {
    totalTimeoutMs = DEFAULT_DOWNLOAD_TOTAL_TIMEOUT_MS,
    idleTimeoutMs = DEFAULT_DOWNLOAD_IDLE_TIMEOUT_MS,
    fetchImpl = globalThis.fetch,
  } = {}
) {
  const controller = new AbortController()
  let abortError = null
  let reader = null
  let totalTimer = null
  let idleTimer = null

  const triggerAbort = error => {
    if (abortError) return
    abortError = error
    controller.abort(error)
    reader?.cancel?.(error).catch(() => {})
  }

  const resetIdleTimer = () => {
    clearTimeout(idleTimer)
    if (idleTimeoutMs > 0 && Number.isFinite(idleTimeoutMs)) {
      idleTimer = setTimeout(() => {
        triggerAbort(
          new Error(`Idle timeout after ${idleTimeoutMs}ms without data downloading ${url}`)
        )
      }, idleTimeoutMs)
    }
  }

  if (totalTimeoutMs > 0 && Number.isFinite(totalTimeoutMs)) {
    totalTimer = setTimeout(() => {
      triggerAbort(new Error(`Timed out after ${totalTimeoutMs}ms downloading ${url}`))
    }, totalTimeoutMs)
  }
  resetIdleTimer()

  let fileStream = null
  try {
    const response = await fetchImpl(url, {
      headers: {
        "User-Agent": "KeyTao-CDN-Sync/1.0",
        ...headers,
      },
      redirect: "follow",
      signal: controller.signal,
    })
    if (!response.ok || !response.body) {
      await response.body?.cancel?.().catch(() => {})
      throw new Error(`HTTP ${response.status} downloading ${url}`)
    }
    resetIdleTimer()
    await fs.promises.mkdir(path.dirname(destPath), { recursive: true })
    fileStream = fs.createWriteStream(destPath)
    let streamError = null
    fileStream.on("error", err => {
      streamError = err
      triggerAbort(err)
    })
    reader = response.body.getReader()
    while (true) {
      const { done, value } = await reader.read()
      if (abortError) throw abortError
      if (streamError) throw streamError
      if (done) break
      if (value && value.byteLength > 0) {
        resetIdleTimer()
        if (!fileStream.write(value)) {
          await new Promise((resolve, reject) => {
            const cleanup = () => {
              fileStream.off("drain", onDrain)
              fileStream.off("error", onError)
              controller.signal.removeEventListener("abort", onAbort)
            }
            const onDrain = () => {
              cleanup()
              resolve()
            }
            const onError = err => {
              cleanup()
              reject(err)
            }
            const onAbort = () => {
              cleanup()
              reject(abortError || new Error(`Aborted downloading ${url}`))
            }
            if (controller.signal.aborted) {
              onAbort()
              return
            }
            fileStream.once("drain", onDrain)
            fileStream.once("error", onError)
            controller.signal.addEventListener("abort", onAbort, { once: true })
          })
        }
      }
    }
    await new Promise((resolve, reject) => {
      if (fileStream.closed) {
        resolve()
        return
      }
      const onClose = () => {
        fileStream.off("error", onError)
        resolve()
      }
      const onError = err => {
        fileStream.off("close", onClose)
        reject(err)
      }
      fileStream.once("close", onClose)
      fileStream.once("error", onError)
      fileStream.end()
    })
  } catch (error) {
    await reader?.cancel?.(abortError || error).catch(() => {})
    await closeWriteStream(fileStream)
    throw abortError || error
  } finally {
    clearTimeout(totalTimer)
    clearTimeout(idleTimer)
  }
}
