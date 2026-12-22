require 'rspec'
require 'tmpdir'
require_relative '../ci/scripts/bump-node-exporter'

describe NodeExporterBump do
  def blob_for(version)
    "node_exporter/node_exporter-#{version}.linux-amd64.tar.gz"
  end

  def with_fixture
    Dir.mktmpdir('node-exporter-bump-test-') do |tmp|
      release_dir = File.join(tmp, 'release')
      FileUtils.mkdir_p(File.join(release_dir, 'packages/node_exporter'))
      FileUtils.mkdir_p(File.join(release_dir, 'config'))
      File.write(File.join(release_dir, 'packages/node_exporter/spec'),
                 YAML.dump('name' => 'node_exporter', 'files' => ['common/utils.sh', blob_for('1.2.0')]))
      File.write(File.join(release_dir, 'packages/node_exporter/packaging'), <<~PACKAGING)
        tar xzvf ${BOSH_COMPILE_TARGET}/node_exporter/node_exporter-1.2.0.linux-amd64.tar.gz
        cp -a ${BOSH_COMPILE_TARGET}/node_exporter-1.2.0.linux-amd64/* ${BOSH_INSTALL_TARGET}/bin
      PACKAGING
      blob_metadata = { 'size' => 1, 'object_id' => 'fixture-object', 'sha' => "sha256:#{'0' * 64}" }
      File.write(File.join(release_dir, 'config/blobs.yml'), YAML.dump(blob_for('1.2.0') => blob_metadata))
      blobstore = { 'provider' => 'local', 'options' => { 'blobstore_path' => File.join(tmp, 'blobstore') } }
      File.write(File.join(release_dir, 'config/final.yml'), YAML.dump('final_name' => 'fixture', 'blobstore' => blobstore))
      File.write(File.join(tmp, 'binary'), 'fixture binary')
      archive = File.join(tmp, 'binary.tar.gz')
      stdout, stderr, status = Open3.capture3('tar', '-czf', archive, '-C', tmp, 'binary')
      raise "Fixture tar failed: #{stdout} #{stderr}" unless status.success?

      variables = {
        'GITHUB_OUTPUT' => File.join(tmp, 'output'),
        'GITHUB_SERVER_URL' => 'https://github.com',
        'GITHUB_REPOSITORY' => 'cloudfoundry/node-exporter-boshrelease',
        'GITHUB_RUN_ID' => '123',
        'BOSH_CONFIG' => File.join(tmp, 'bosh-config')
      }
      original = variables.to_h { |key, _| [key, ENV[key]] }
      begin
        ENV.update(variables)
        Dir.chdir(release_dir) do
          yield described_class.new(File.join(tmp, 'artifact')), tmp, archive
        end
      ensure
        original.each { |key, value| ENV[key] = value }
      end
    end
  end

  def release_for(version, archive)
    filename = "node_exporter-#{version}.linux-amd64.tar.gz"
    {
      'tag_name' => "v#{version}",
      'draft' => false,
      'prerelease' => false,
      'assets' => [{
        'name' => filename,
        'browser_download_url' => "https://github.com/prometheus/node_exporter/releases/download/v#{version}/#{filename}",
        'size' => File.size(archive),
        'digest' => "sha256:#{Digest::SHA256.file(archive).hexdigest}"
      }]
    }
  end

  def stub_release(bump, release, archive)
    allow(bump).to receive(:command).and_wrap_original do |original, *args|
      case args.first
      when 'gh'
        JSON.generate(release)
      when 'curl'
        FileUtils.cp(archive, args.last)
        ''
      else
        raise 'Updater must not upload blobs' if args.first == 'bosh' && args.include?('upload-blobs')

        original.call(*args)
      end
    end
  end

  def tracked_contents
    %w[config/blobs.yml packages/node_exporter/spec packages/node_exporter/packaging].to_h do |file|
      [file, File.read(file)]
    end
  end

  it 'reads the active blob and its version' do
    with_fixture do |bump|
      expect(bump.current_blob).to eq([blob_for('1.2.0'), '1.2.0'])
    end
  end

  it 'updates the blob, spec and packaging with BOSH and does not upload' do
    with_fixture do |bump, tmp, archive|
      stub_release(bump, release_for('1.3.0', archive), archive)
      expect { bump.run }.to output(/1\.2\.0 -> 1\.3\.0 \(upload required\)/).to_stdout

      blobs = YAML.safe_load_file('config/blobs.yml')
      expect(blobs.keys).to eq([blob_for('1.3.0')])
      expect(blobs.fetch(blob_for('1.3.0'))).to include('size' => File.size(archive),
                                                         'sha' => "sha256:#{Digest::SHA256.file(archive).hexdigest}")
      expect(blobs.fetch(blob_for('1.3.0'))).not_to have_key('object_id')
      expect(YAML.safe_load_file('packages/node_exporter/spec').fetch('files')).to eq(['common/utils.sh', blob_for('1.3.0')])
      packaging = File.read('packages/node_exporter/packaging')
      expect(packaging).to include('node_exporter/node_exporter-1.3.0.linux-amd64.tar.gz',
                                   '${BOSH_COMPILE_TARGET}/node_exporter-1.3.0.linux-amd64/*')
      expect(packaging).not_to include('1.2.0')

      expect(File.read(ENV.fetch('GITHUB_OUTPUT'))).to include("changed=true\n", "version=1.3.0\n",
                                                                "artifact_dir=#{tmp}/artifact\n")
      metadata = JSON.parse(File.read(File.join(tmp, 'artifact/metadata.json')))
      expect(metadata).to include('blob' => blob_for('1.3.0'), 'sha256' => Digest::SHA256.file(archive).hexdigest)
      expect(File.binread(File.join(tmp, 'artifact', File.basename(blob_for('1.3.0'))))).to eq(File.binread(archive))
      expect(File.read(File.join(tmp, 'artifact/pr-body.md'))).to include('DO NOT MERGE', 'Disable', '1.2.0 to 1.3.0')
      expect(bump).to have_received(:command).with('gh', 'api', 'repos/prometheus/node_exporter/releases/latest').once
    end
  end

  it 'does not download or change files when already up to date' do
    with_fixture do |bump, tmp, archive|
      before = tracked_contents
      stub_release(bump, release_for('1.2.0', archive), archive)
      expect { bump.run }.to output(/already up to date/).to_stdout
      before.each { |path, contents| expect(File.read(path)).to eq(contents), path }
      expect(bump).not_to have_received(:command).with('curl', any_args)
      expect(bump).not_to have_received(:command).with('bosh', any_args)
      expect(File.read(ENV.fetch('GITHUB_OUTPUT'))).to eq("changed=false\n")
      expect(Dir.exist?(File.join(tmp, 'artifact'))).to be(false)
    end
  end

  it 'rejects downgrades, missing or ambiguous assets, invalid tags, drafts, prereleases and unexpected URLs' do
    with_fixture do |bump, _, archive|
      expect { bump.plan(release_for('1.1.0', archive)) }.to raise_error(RuntimeError, /downgrade/)

      release = release_for('1.3.0', archive)
      expect { bump.plan(release.merge('assets' => [])) }.to raise_error(RuntimeError, /found 0/)
      expect { bump.plan(release.merge('assets' => release.fetch('assets') * 2)) }.to raise_error(RuntimeError, /found 2/)
      ['null', 'v1.3.0-rc.0', '1.3.0', "v1.3.0\nchanged=true"].each do |tag|
        expect { bump.plan(release.merge('tag_name' => tag)) }.to raise_error(RuntimeError, /Unsupported release tag/)
      end
      %w[draft prerelease].each do |key|
        expect { bump.plan(release.merge(key => true)) }.to raise_error(RuntimeError, /published, stable/)
      end
      asset = release.fetch('assets').first.merge('browser_download_url' => 'https://example.com/node_exporter.tar.gz')
      expect { bump.plan(release.merge('assets' => [asset])) }.to raise_error(RuntimeError, /Unexpected release asset URL/)
    end
  end

  it 'rejects a download whose digest differs from the release metadata' do
    with_fixture do |bump, _, archive|
      before = tracked_contents
      release = release_for('1.3.0', archive)
      release.fetch('assets').first['digest'] = "sha256:#{'f' * 64}"
      stub_release(bump, release, archive)
      expect { bump.run }.to raise_error(RuntimeError, /Upstream digest does not match/)
      before.each { |path, contents| expect(File.read(path)).to eq(contents), path }
    end
  end

  it 'refuses to store artifacts inside the repository' do
    with_fixture do
      expect { described_class.new('tmp/artifacts') }.to raise_error(ArgumentError, /outside the repository/)
    end
  end
end
