#!/usr/bin/env ruby
# Offline release contract check; uses Ruby stdlib and the existing Node runtime.
require 'yaml'
require 'json'
require 'open3'

Dir.chdir(File.expand_path('..', __dir__))
source = File.read('.github/workflows/release.yml')
workflow = YAML.safe_load(source)
jobs = workflow.fetch('jobs')
def check(condition, message)
  abort "FAIL: #{message}" unless condition
end

check(workflow.dig('on', 'push', 'tags') == ['v*'], 'Keep the v* tag trigger')
input = workflow.dig('on', 'workflow_dispatch', 'inputs', 'version')
check(input && input['default'] == '' && input['required'] == false, 'Dispatch defaults to the workspace version')
check(workflow['permissions'] == { 'contents' => 'read' }, 'Builds must have read-only repository access')
check(!source.match?(/tauri|pnpm|macos-15-intel/i), 'No legacy Tauri build legs')
builds = %w[build-desktop build-android build-ios]
check(jobs.keys.sort == (builds + %w[prepare build-nix create-release sync-nix-release]).sort, 'Unexpected job set')
nix = jobs.fetch('build-nix')
check(nix['if'] == "github.event_name == 'workflow_dispatch'", 'Nix must run only during dispatch pre-runs')
check(nix['runs-on'] == 'ubuntu-latest' && !nix.key?('needs'), 'Nix must independently repackage the published release')
check(!nix.key?('permissions'), 'Nix must inherit read-only permissions')
check(nix['steps'].map { |s| s['uses'] }.compact == %w[actions/checkout@v7 cachix/install-nix-action@v32], 'Nix needs checkout and installer')
check(nix['steps'].map { |s| s['run'] }.compact == [
  'nix build .#packages.x86_64-linux.default --print-build-logs',
  'nix flake check --no-build'
], 'Nix pre-run must build and check without updating or publishing')
release = jobs.fetch('create-release')
check(release['if'] == "github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')", 'Release must be tag-push-only')
check(release['needs'].sort == (builds + ['prepare']).sort, 'Release must wait for every build')
check(release['permissions'] == { 'contents' => 'write', 'id-token' => 'write', 'attestations' => 'write', 'artifact-metadata' => 'write' }, 'Release needs contents write access and the attestation permissions')
release_uses = release.fetch('steps').map { |s| s['uses'].to_s.split('@').first }
check(release_uses.index('actions/attest')&.between?(release_uses.index('actions/download-artifact'), release_uses.index('actions/github-script')), 'Attest the packages after the download and before the Release exists')
check(release['concurrency'] == { 'group' => 'sync-keytao-public-cdn', 'cancel-in-progress' => false, 'queue' => 'max' }, 'Serialize publication with every writer of the CDN index')
sync_cdn = YAML.safe_load(File.read('.github/workflows/sync-cdn.yml'))
check(sync_cdn['concurrency'] == release['concurrency'], 'The CDN sync must share the concurrency group of the release')
check(release['steps'].any? { |s| s['uses'] == 'actions/download-artifact@v8' && s.dig('with', 'merge-multiple') }, 'Release must collect all artifacts')
release_steps = release.fetch('steps')
create_index = release_steps.index { |s| s['id'] == 'create' }
upload_index = release_steps.index { |s| s['run'] == 'gh release upload "$GITHUB_REF_NAME" dist/release-upload/* --clobber' }
notes_index = release_steps.index { |s| s.fetch('run', '').include?('node scripts/release-download-table.mjs ') }
cdn_index = release_steps.index { |s| s['run'] == 'node scripts/sync-release-cdn.mjs --repo "$GITHUB_REPOSITORY" --tag "$GITHUB_REF_NAME" --assets-dir dist/release-upload --sync-index' }
publish_index = release_steps.index { |s| s['run'] == 'gh release edit "$GITHUB_REF_NAME" --draft=false' }
order = [create_index, upload_index, notes_index, cdn_index, publish_index]
check(order.all? && order == order.sort, 'Release must create a draft, upload all assets, add the download table, copy the assets to the CDN, then publish')
check(order.all? { |i| !release_steps[i].key?('if') && !release_steps[i]['continue-on-error'] }, 'Release steps must run in order and stop on failure')
check(release_steps[notes_index]['run'].start_with?("set -euo pipefail\n"), 'A failed notes fetch must not overwrite the handwritten notes')

sync_nix = jobs.fetch('sync-nix-release')
check(sync_nix['if'] == "github.event_name == 'push' && startsWith(github.ref, 'refs/tags/v')", 'Nix release sync must be tag-push-only')
check(sync_nix['needs'].sort == %w[prepare create-release].sort, 'Nix release sync must wait for uploaded Release assets')
check(sync_nix['runs-on'] == 'ubuntu-latest', 'Nix release sync needs the Linux Nix runner')
check(sync_nix['permissions'] == { 'contents' => 'write' }, 'Nix release sync needs only contents write access')
check(sync_nix['concurrency'] == { 'group' => 'sync-nix-release-pin', 'cancel-in-progress' => false }, 'Serialize Nix release pin updates without cancellation')
check(sync_nix.dig('env', 'VERSION') == '${{ needs.prepare.outputs.version }}', 'Nix release sync must use the prepared version')
sync_steps = sync_nix.fetch('steps')
check(sync_steps.map { |s| s['uses'] }.compact == %w[actions/checkout@v7 cachix/install-nix-action@v32], 'Nix release sync needs checkout and Nix installer')
check(sync_steps.find { |s| s['uses'] == 'actions/checkout@v7' }.dig('with', 'ref') == 'main', 'Nix release sync must update main')
check(sync_steps.any? { |s| !s.key?('if') && s['run'] == 'scripts/update-nix-release.sh "$VERSION"' }, 'Nix release sync must update both published deb hashes')
sync_commit = sync_steps.find { |s| s.fetch('run', '').include?('git push origin HEAD:main') }
check(sync_commit && !sync_commit.key?('if'), 'Nix release sync must push the checked pin update to main')
[
  'nix flake check --no-build',
  'git diff --quiet -- flake.nix',
  'git add flake.nix',
  'git commit -m "build(nix): pin KeyTao release $VERSION"'
].each do |command|
  check(sync_commit['run'].include?(command), "Missing Nix sync check/commit command: #{command}")
end

paths = source.scan(%r{(?:[\w.-]+/)*scripts/[\w.-]+\.(?:sh|ps1|mjs)\b}).uniq
paths.each { |path| check(File.file?(path), "Missing referenced script: #{path}") }
version = '${{ needs.prepare.outputs.version }}'
rust = '${{ needs.prepare.outputs.rust-toolchain }}'
check(File.read('rust-toolchain.toml').include?('channel = "1.98.1"'), 'Unexpected Rust toolchain pin')
docker = File.read('scripts/Dockerfile.linux-builder')
check(docker.include?('ARG FLUTTER_VERSION=3.50.4') && docker.include?('COPY rust-toolchain.toml'), 'Linux must use pinned Flutter and workspace Rust')

builds.each do |name|
  job = jobs.fetch(name)
  check(job['needs'] == 'prepare' && !job.key?('if'), "#{name}: dispatch must run without a skipped Release dependency")
  check(!job.key?('permissions'), "#{name}: must inherit read-only permissions")
  check(job.dig('env', 'VERSION') == version && job.dig('env', 'RUSTUP_TOOLCHAIN') == rust, "#{name}: metadata must be shared")
  steps = job.fetch('steps')
  sync = steps.find { |s| s.fetch('run', '').include?('node scripts/sync-version.mjs --set "$VERSION"') }
  check(sync && !sync.key?('if') && sync['run'].include?('cargo update --workspace'), "#{name}: sync version and workspace lock for --locked builds")
  flutter = steps.find { |s| s['uses'] == 'subosito/flutter-action@v2' }
  check(flutter && flutter.dig('with', 'flutter-version') == '3.50.4', "#{name}: wrong Flutter pin")
  toolchain = steps.find { |s| s['uses'] == 'dtolnay/rust-toolchain@master' }
  check(toolchain && toolchain.dig('with', 'toolchain') == rust, "#{name}: wrong Rust toolchain")
  upload = steps.find { |s| s['uses'] == 'actions/upload-artifact@v7' }
  check(upload && !upload.key?('if') && upload.dig('with', 'if-no-files-found') == 'error', "#{name}: upload required in both modes")
  check(!steps.to_json.match?(/createRelease|gh release/), "#{name}: must never mutate Releases")
end

desktop = jobs.fetch('build-desktop')
matrix = desktop.dig('strategy', 'matrix', 'include')
expected = {
  ['linux', 'x64'] => ['ubuntu-22.04', %w[deb rpm].map { |ext| "dist/keytao-app-#{version}-linux-x64.#{ext}" }],
  ['linux', 'arm64'] => ['ubuntu-24.04-arm', %w[deb rpm].map { |ext| "dist/keytao-app-#{version}-linux-arm64.#{ext}" }],
  ['macos', 'universal'] => ['macos-26', ['', '-arm64', '-x86_64'].map { |suffix| "target/keytao-macos-pkg/keytao-app-#{version}-macos#{suffix}.dmg" }],
  ['windows', 'x64'] => ['windows-latest', ["target/release/bundle/nsis/keytao-app-#{version}-windows-x64-setup.exe"]]
}
check(matrix.map { |m| [m['os_name'], m['package_arch']] }.sort == expected.keys.sort, 'Expected exactly four desktop legs')
matrix.each do |leg|
  runner, artifacts = expected.fetch([leg['os_name'], leg['package_arch']])
  check(leg['platform'] == runner && leg['artifacts'].lines.map(&:strip) == artifacts, "Wrong desktop runner/artifacts: #{leg['os_name']} #{leg['package_arch']}")
end
check(desktop.dig('strategy', 'fail-fast') == false, 'Run all desktop legs even if one fails')
check(desktop['steps'].find { |s| s['uses'] == 'actions/upload-artifact@v7' }.dig('with', 'path') == '${{ matrix.artifacts }}', 'Desktop upload must use declared paths')
{
  'linux' => %w[build-linux.sh],
  'macos' => %w[build-macos.sh verify-macos-pkg.sh verify-macos-dmg.sh],
  'windows' => %w[build-windows-flutter.ps1]
}.each do |os, scripts|
  scripts.each do |script|
    check(desktop['steps'].any? { |s| s['if'] == "matrix.os_name == '#{os}'" && s.fetch('run', '').include?("scripts/#{script}") }, "Missing #{os} entrypoint: #{script}")
  end
end
check(File.read('scripts/container-build.sh').include?('bash scripts/verify-linux-bundles.sh "$WORK_DIR/packages/bundle" "$VERSION" --inside-container'), 'Linux container entrypoint must verify its bundles')
check(File.read('scripts/build-windows-flutter.ps1').include?('"verify-windows-bundle.ps1") -ReleaseDir $bundleDir -InstallerPath $installer'), 'Windows entrypoint must verify its installer')
check(desktop['steps'].any? { |s| s['if'] == "matrix.os_name == 'macos'" && s['run'] == 'bash crates/keytao-macos-ime/test-input-context.sh' }, 'macOS must run input-context regressions before packaging')
macos_steps = desktop['steps'].select { |s| s['if'] == "matrix.os_name == 'macos'" }
check(macos_steps.any? { |s| s.fetch('run', '').lines.map(&:strip).include?('scripts/build-macos.sh --all-archs') }, 'Build all three macOS installer variants')
macos_verify = macos_steps.find { |s| s.fetch('run', '').include?('scripts/verify-macos-pkg.sh') }.fetch('run')
[
  "for suffix in '' -arm64 -x86_64; do",
  'arch="${suffix#-}"',
  'package="target/keytao-macos-pkg/keytao-app-${VERSION}-macos${suffix}"',
  'scripts/verify-macos-pkg.sh "$package.pkg" "${arch:-universal}"',
  'scripts/verify-macos-dmg.sh "$package.dmg" "$package.pkg"'
].each do |command|
  check(macos_verify.lines.map(&:strip).include?(command), "Missing macOS verification command: #{command}")
end

android = jobs.fetch('build-android')
ios = jobs.fetch('build-ios')
check(ios['steps'].any? { |s| s['run'] == 'bash crates/keytao-ios-ime/test-interaction-policy.sh' }, 'iOS must run keyboard interaction regressions before packaging')
check(ios['steps'].any? { |s| s['run'] == 'bash flutter_app/ios/scripts/test-voice-service.sh' }, 'iOS must run voice service regressions before packaging')
check(ios['steps'].any? { |s| s['run'] == 'bash flutter_app/ios/scripts/test-voice-cross.sh' }, 'iOS must run cross-side voice regressions before packaging')
check(ios['steps'].any? { |s| s['run'] == 'bash crates/keytao-ios-ime/check-swift-sdk.sh' }, 'iOS must typecheck production keyboard sources with the device SDK before packaging')
check(android['runs-on'] == 'ubuntu-latest' && ios['runs-on'] == 'macos-26', 'Wrong mobile runners')
android_run = android['steps'].map { |s| s.fetch('run', '') }.join("\n")
check(android_run.include?('for abi in armeabi-v7a arm64-v8a x86_64; do') && !android_run.include?('sync --all'), 'Android must import only three ABIs; Gradle syncs assets')
check(android_run.include?('cd flutter_app/android') && android_run.include?('ndk;27.0.12077973'), 'Wrong Android signing directory or NDK')
check(android_run.include?('apksigner" verify --verbose --print-certs'), 'Verify every APK signature before upload')
check(android['steps'].any? { |s| s['working-directory'] == 'flutter_app' && s.fetch('run', '').include?('flutter build apk --release --split-per-abi --target-platform android-arm,android-arm64,android-x64') }, 'Wrong Flutter APK build')
mobile_paths = {
  android => %w[arm arm64 x86_64].map { |arch| "dist/release-upload/keytao-app-#{version}-android-#{arch}-release.apk" },
  ios => ["flutter_app/build/ios/ipa/keytao-app-#{version}-ios-arm64-unsigned.ipa"]
}
mobile_paths.each do |job, artifacts|
  actual = job['steps'].find { |s| s['uses'] == 'actions/upload-artifact@v7' }.dig('with', 'path')
  check(actual.lines.map(&:strip) == artifacts, 'Wrong mobile artifact names')
end
names = (expected.values.flat_map(&:last) + mobile_paths.values.flatten).map { |path| File.basename(path).sub(version, '2.3.4') }
output, status = Open3.capture2e('node', '--input-type=module', '-e', <<~'JS', *names)
  import { isSupportedInstallAsset } from './scripts/sync-release-cdn.mjs'
  const missing = process.argv.slice(1).filter(name => !isSupportedInstallAsset(name, 'flutter', '2.3.4'))
  if (missing.length) throw new Error(`Not copied to the CDN: ${missing}`)
JS
check(status.success?, "Every release asset must have a CDN copy: #{output}")
%w[build-ios-librime.sh build-ios-speech.sh build-flutter-ios.sh].each do |script|
  check(ios['steps'].any? { |s| s.fetch('run', '').include?("scripts/#{script}") }, "Missing iOS entrypoint: #{script}")
end

# Execute the actual metadata code with read-only local inputs, never the API.
metadata = jobs.fetch('prepare')['steps'].find { |s| s['id'] == 'metadata' }.dig('with', 'script')
release_code = release_steps[create_index].dig('with', 'script')
output, status = Open3.capture2e('node', '-e', <<~'JS', metadata, release_code)
  const assert = require('node:assert/strict')
  const resolve = new Function('context', 'core', 'require', process.argv[1])
  function run(eventName, ref, requested = '') {
    process.env.REQUESTED_VERSION = requested
    const output = {}
    resolve({eventName, ref}, {setOutput: (key, value) => output[key] = value}, require)
    return output
  }
  const workspace = require('node:fs').readFileSync('Cargo.toml', 'utf8').match(/^\[workspace\.package\]\s*\nversion\s*=\s*"([^"]+)"/m)[1]
  assert.equal(run('workflow_dispatch', 'refs/heads/main').version, workspace)
  assert.equal(run('workflow_dispatch', 'refs/tags/v0.0.0', ' 2.3.4-alpha.9 ').version, '2.3.4-alpha.9')
  assert.equal(run('push', 'refs/tags/v1.2.1-alpha.89').version, '1.2.1-alpha.89')
  assert.equal(run('push', 'refs/tags/v2.3.4')['rust-toolchain'], '1.98.1')
  for (const value of ['v1.2.3', '../bad', '1.2.3\nBAD=value', '1.2.3;exit 0']) {
    assert.throws(() => run('workflow_dispatch', 'refs/heads/main', value))
  }
  const create = new (Object.getPrototypeOf(async function() {}).constructor)('context', 'github', process.argv[2])
  async function createForTag(tag, releases = []) {
    let payload
    const id = await create({ref: `refs/tags/${tag}`, repo: {owner: 'test', repo: 'test'}}, {
      paginate: async () => releases,
      rest: {repos: {createRelease: async value => { payload = value; return {data: {id: 1}} }}}
    })
    return {id, payload}
  }
  ;(async () => {
    for (const [tag, prerelease] of [['v1.2.1-alpha.89', true], ['v2.3.4-beta.1', true], ['v2.3.4-rc.1', true], ['v2.3.4', false]]) {
      const {payload} = await createForTag(tag, [{tag_name: 'v1.0.0', draft: false, id: 2}])
      assert.equal(payload.prerelease, prerelease)
      assert.equal(payload.tag_name, tag)
      assert.equal(payload.name, `KeyTao (Flutter) ${tag}`)
      assert.equal(payload.draft, true)
      assert.equal(payload.generate_release_notes, true)
    }
    const draft = {tag_name: 'v2.3.4', draft: true, id: 3}
    assert.deepEqual(await createForTag(draft.tag_name, [draft]), {id: 3, payload: undefined})
    await assert.rejects(createForTag(draft.tag_name, [{...draft, draft: false}]), /Cannot publish/)
    await assert.rejects(createForTag(draft.tag_name, [draft, {...draft, id: 4}]), /Cannot publish/)
  })().catch(error => { console.error(error); process.exitCode = 1 })
JS
check(status.success?, "Metadata/release decision checks: #{output}")
asset_count = expected.values.sum { |_, artifacts| artifacts.length } + mobile_paths.values.sum(&:length)
puts "PASS: YAML, #{paths.length} script paths, 6 release build legs + Nix pre-run and release pin sync, #{asset_count} asset names, SDK pins, dispatch isolation, version input, prerelease detection and draft publication order"
