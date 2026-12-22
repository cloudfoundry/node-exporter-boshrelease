#!/usr/bin/env ruby

# Prepares a node_exporter blob bump from the latest upstream release.
# Adapted from prometheus-boshrelease's ci/scripts/bump-binary.rb.
#
# It downloads and verifies the release asset, adds it as a blob, and updates
# the package spec and packaging. It does NOT upload the blob: that needs the
# blobstore credentials and is done by a maintainer (see the PR body).

require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'pathname'
require 'rubygems/version'
require 'yaml'

class NodeExporterBump
  REPOSITORY = 'prometheus/node_exporter'.freeze
  PACKAGE = 'node_exporter'.freeze
  BLOB_PREFIX = 'node_exporter/node_exporter'.freeze
  PLATFORM = '.linux-amd64'.freeze
  VERSION = /\Av(\d+\.\d+\.\d+)\z/

  def initialize(artifact_dir)
    @artifact_dir = File.expand_path(artifact_dir)
    root = Pathname.new(Dir.pwd)
    if Pathname.new(@artifact_dir).ascend.any? { |path| path == root }
      raise ArgumentError, 'Artifacts must be stored outside the repository'
    end
  end

  def current_blob
    spec = YAML.safe_load_file("packages/#{PACKAGE}/spec")
    blobs = spec.fetch('files').select { |file| file.start_with?(BLOB_PREFIX) }
    raise "Expected exactly one active blob for #{PACKAGE}, found #{blobs.length}" unless blobs.length == 1

    blob = blobs.first
    match = /\A#{Regexp.escape(BLOB_PREFIX)}-(\d+\.\d+\.\d+)#{Regexp.escape(PLATFORM)}\.tar\.gz\z/.match(blob)
    raise "Unsupported blob filename: #{blob}" unless match
    raise "Active blob missing from config/blobs.yml: #{blob}" unless YAML.safe_load_file('config/blobs.yml').key?(blob)

    [blob, match[1]]
  end

  def plan(release)
    old_blob, old_version = current_blob
    raise 'Expected a published, stable release' if release.fetch('draft') || release.fetch('prerelease')

    match = VERSION.match(release.fetch('tag_name'))
    raise "Unsupported release tag: #{release.fetch('tag_name')}" unless match

    version = match[1]
    comparison = Gem::Version.new(version) <=> Gem::Version.new(old_version)
    raise "Refusing downgrade from #{old_version} to #{version}" if comparison.negative?
    return nil if comparison.zero?

    filename = "node_exporter-#{version}#{PLATFORM}.tar.gz"
    assets = release.fetch('assets').select { |asset| asset.fetch('name') == filename }
    raise "Expected one matching asset for #{REPOSITORY} #{version}, found #{assets.length}" unless assets.length == 1

    asset = assets.first
    url = asset.fetch('browser_download_url')
    prefix = "https://github.com/#{REPOSITORY}/releases/download/"
    raise "Unexpected release asset URL: #{url}" unless url.start_with?(prefix)

    {
      'old_version' => old_version,
      'version' => version,
      'old_blob' => old_blob,
      'blob' => old_blob.sub(old_version, version),
      'url' => url,
      'size' => asset.fetch('size'),
      'upstream_digest' => asset['digest']
    }
  end

  def run
    release = JSON.parse(command('gh', 'api', "repos/#{REPOSITORY}/releases/latest"))
    update = plan(release)
    unless update
      puts "#{PACKAGE} is already up to date"
      output('changed', 'false')
      return
    end

    spec_path = "packages/#{PACKAGE}/spec"
    packaging_path = "packages/#{PACKAGE}/packaging"
    spec = File.read(spec_path)
    packaging = File.read(packaging_path)

    # Replaces both the archive name and the directory it extracts to.
    old_name = "node_exporter-#{update.fetch('old_version')}#{PLATFORM}"
    updated_packaging = packaging.gsub(old_name, "node_exporter-#{update.fetch('version')}#{PLATFORM}")
    raise "Packaging does not reference the active version: #{packaging_path}" if updated_packaging == packaging

    updated_spec = spec.gsub(update.fetch('old_blob'), update.fetch('blob'))
    raise "Active blob not found in #{spec_path}" if updated_spec == spec

    FileUtils.mkdir_p(@artifact_dir)
    binary = File.join(@artifact_dir, File.basename(update.fetch('blob')))
    command('curl', '--fail', '--location', '--silent', '--show-error', '--retry', '3',
            '--proto', '=https', '--proto-redir', '=https', update.fetch('url'), '--output', binary)
    raise 'Downloaded asset size differs from release metadata' unless File.size(binary) == update.fetch('size')

    update['sha256'] = Digest::SHA256.file(binary).hexdigest
    digest = update.fetch('upstream_digest')
    if digest && digest != "sha256:#{update.fetch('sha256')}"
      raise "Upstream digest does not match downloaded asset: #{digest}"
    end
    command('tar', '-tzf', binary)

    command('bosh', '--non-interactive', '--sha2', 'add-blob', binary, update.fetch('blob'))
    command('bosh', '--non-interactive', 'remove-blob', update.fetch('old_blob'))
    File.write(spec_path, updated_spec)
    File.write(packaging_path, updated_packaging)
    File.write(File.join(@artifact_dir, 'metadata.json'), "#{JSON.pretty_generate(update)}\n")
    File.write(File.join(@artifact_dir, 'pr-body.md'), pr_body(update))

    output('artifact_dir', @artifact_dir)
    output('version', update.fetch('version'))
    output('changed', 'true')
    puts "#{PACKAGE}: #{update.fetch('old_version')} -> #{update.fetch('version')} (upload required)"
  end

  private

  def command(*args)
    stdout, stderr, status = Open3.capture3(*args)
    raise "#{args.first} failed (#{status.exitstatus}): #{stderr}\n#{stdout}" unless status.success?

    stdout
  end

  def output(key, value)
    File.open(ENV.fetch('GITHUB_OUTPUT'), 'a') { |file| file.puts("#{key}=#{value}") }
  end

  def pr_body(update)
    run_url = "#{ENV.fetch('GITHUB_SERVER_URL')}/#{ENV.fetch('GITHUB_REPOSITORY')}/actions/runs/#{ENV.fetch('GITHUB_RUN_ID')}"
    <<~BODY
      Bumps node_exporter from #{update.fetch('old_version')} to #{update.fetch('version')}.

      **DO NOT MERGE: the new blob has NOT been uploaded to the BOSH blobstore.**

      Source: #{update.fetch('url')}
      SHA256: `#{update.fetch('sha256')}`
      Upstream digest: #{update.fetch('upstream_digest') || 'not supplied; SHA256 above is computed locally'}
      Binary and metadata: [workflow run](#{run_url}), artifact `node_exporter-#{update.fetch('version')}` (retained for 30 days).

      Before marking this PR ready:
      - [ ] Disable the "Bump node_exporter" workflow and wait for active runs to finish.
      - [ ] Check out this PR branch and download/extract the artifact.
      - [ ] Verify the binary against its SHA256 above.
      - [ ] Run `bosh --sha2 add-blob <downloaded-binary> #{update.fetch('blob')}`.
      - [ ] Run `bosh --sha2 upload-blobs` with the release blobstore credentials.
      - [ ] Commit and push the resulting `config/blobs.yml` with the new `object_id`.
      - [ ] Validate the release/package before merging.
      - [ ] Re-enable the workflow after merging.

      Keep the workflow disabled throughout the handoff: scheduled or manual runs regenerate the draft branch from the default branch and can overwrite manual edits.
    BODY
  end
end

if $PROGRAM_NAME == __FILE__
  raise ArgumentError, 'Usage: ruby ci/scripts/bump-node-exporter.rb ARTIFACT_DIR' unless ARGV.length == 1

  NodeExporterBump.new(*ARGV).run
end
