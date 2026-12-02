# frozen_string_literal: true

require 'json'
require 'open3'
require 'digest'
require 'uri'
require 'fileutils'
require 'tmpdir'

module Central
  STORE = 'hyprzero-ai/hyprzero-rudiments'
  HOST_VERSION = '0.2.0-beta.2'
  RUNNERS = {
    'aarch64-apple-darwin' => 'macos-15',
    'x86_64-pc-windows-msvc' => 'windows-2025',
    'x86_64-unknown-linux-gnu' => 'ubuntu-24.04',
    'aarch64-unknown-linux-gnu' => 'ubuntu-24.04-arm',
    'x86_64-apple-darwin' => 'macos-15-intel',
    'aarch64-pc-windows-msvc' => 'windows-11-arm'
  }.freeze
  KEY = /\A[a-z][a-z0-9._-]{0,127}\z/
  NUMBER = '(?:0|[1-9][0-9]*)'
  PRE = '(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)'
  SEMVER = /\A#{NUMBER}\.#{NUMBER}\.#{NUMBER}(?:-#{PRE}(?:\.#{PRE})*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z/
  MAX_JSON = 8 * 1024 * 1024
  class Invalid < StandardError; end

  # Reject duplicate keys. The validator, packager and consumer must see one declaration.
  class ObjectFields < Hash
    def []=(key, value)
      raise Invalid, "Duplicate JSON field #{key}" if key?(key)
      super
    end
  end

  def self.json(bytes)
    raise Invalid, 'JSON exceeds 8 MiB' if bytes.bytesize > MAX_JSON
    value = JSON.parse(bytes, object_class: ObjectFields, allow_duplicate_key: false)
    raise Invalid, 'Expected a JSON object' unless value.is_a?(Hash)
    value
  rescue JSON::ParserError => e
    raise Invalid, e.message
  end

  def self.path(value)
    good = value.is_a?(String) && value.bytesize.between?(1, 512) &&
           value.split('/', -1).all? { |s| !['', '.', '..'].include?(s) && !s.match?(/[\\:\x00-\x1f\x7f]/) }
    raise Invalid, "Invalid relative path #{value.inspect}" unless good
    value
  end

  def self.submit(fields)
    raise Invalid, 'Expected repository, commit, manifest and run_id' unless
      fields.is_a?(Hash) && fields.keys.sort == %w[commit manifest repository run_id]
    repo = fields['repository']
    raise Invalid, 'Expected a public GitHub owner/repository' unless
      repo.is_a?(String) && repo.match?(%r{\A[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+\z}) &&
      !%w[. ..].include?(repo.split('/').last)
    raise Invalid, 'Expected the full 40-character commit SHA' unless /\A[0-9a-f]{40}\z/.match?(fields['commit'].to_s)
    unless %w[rudiment.template.json rudiment.json].include?(File.basename(path(fields['manifest'])))
      raise Invalid, 'Choose a Rudiment manifest'
    end
    raise Invalid, 'Expected a numeric GitHub Actions run ID' unless fields['run_id'].is_a?(Integer) && fields['run_id'].positive?
    fields
  end

  def self.semver(value)
    raise Invalid, "Expected an exact SemVer version, got #{value.inspect}" unless
      value.is_a?(String) && value.bytesize <= 128 && SEMVER.match?(value)
    value
  end

  def self.precedence(value)
    release, pre = semver(value).split('+', 2).first.split('-', 2)
    # Numeric prerelease fields precede text, and a final release follows every prerelease.
    [release.split('.').map(&:to_i), pre ? 0 : 1, (pre || '').split('.').map { |s| s.match?(/\A\d+\z/) ? [0,s.to_i] : [1,s] }]
  end

  def self.cmd(*args, dir: nil, input: '', env: {})
    options = { stdin_data: input, binmode: true }
    options[:chdir] = dir if dir
    out, err, status = Open3.capture3(env, *args, **options)
    unless status.success?
      message = err.scrub.strip
      raise Invalid, "#{args.first} #{args[1]}: #{message[-1800..-1] || message}"
    end
    out
  end

  def self.api(path, method: 'GET', data: nil)
    args = ['gh', 'api', '--method', method, path]
    args.concat(['--input', '-']) if data
    body = cmd(*args, input: data ? JSON.generate(data) : '')
    body.empty? ? {} : JSON.parse(body)
  end

  # Read Git blobs, never load or execute source code in a permissioned job.
  class Source
    def initialize(request, repository)
      @request, @repository = request, repository
    end

    def read(path, limit = MAX_JSON)
      object = "#{@request.fetch('commit')}:#{Central.path(path)}"
      raise Invalid, "Missing file #{path} at the submitted commit" unless
        Central.cmd('git', 'cat-file', '-t', object, dir: @repository).strip == 'blob'
      size = Integer(Central.cmd('git', 'cat-file', '-s', object, dir: @repository))
      raise Invalid, "#{path} exceeds #{limit} bytes" if size > limit
      Central.cmd('git', 'cat-file', 'blob', object, dir: @repository)
    end

    def sibling(name)
      dir = File.dirname(@request.fetch('manifest'))
      dir == '.' ? name : "#{dir}/#{name}"
    end

    def url(path)
      parts = path.split('/').map { |p| URI.encode_www_form_component(p).gsub('+', '%20') }
      "https://raw.githubusercontent.com/#{@request['repository']}/#{@request['commit']}/#{parts.join('/')}"
    end

    def image(entry, scan_dir)
      raise Invalid, 'Images need path and alt text' unless entry.is_a?(Hash) &&
        entry.keys.sort == %w[alt path] && entry['alt'].is_a?(String) && !entry['alt'].strip.empty?
      path = sibling("store/#{Central.path(entry['path'])}")
      data = read(path, 16 * 1024 * 1024)
      valid = case File.extname(path).downcase
              when '.png' then data.start_with?("\x89PNG\r\n\x1a\n".b)
              when '.jpg', '.jpeg' then data.start_with?("\xff\xd8\xff".b)
              when '.webp' then data.start_with?('RIFF') && data[8, 4] == 'WEBP'
              end
      raise Invalid, "Expected a PNG, JPEG or WebP image at #{path}" unless valid
      digest = Digest::SHA256.hexdigest(data)
      if scan_dir
        FileUtils.mkdir_p(scan_dir)
        File.binwrite(File.join(scan_dir, digest + File.extname(path).downcase), data)
      end
      { 'url' => url(path), 'alt' => entry['alt'], 'sha256' => digest }
    end

    def candidate(scan_dir: nil)
      manifest = Central.json(read(@request.fetch('manifest')))
      package = manifest.fetch('package')
      keys = [package.fetch('publisher'), package.fetch('name')]
      raise Invalid, 'Invalid Rudiment identity' unless keys.all? { |k| k.is_a?(String) && KEY.match?(k) && !k.include?('..') && !k.end_with?('.') && !k.end_with?('.lock') } &&
        keys.last.start_with?('ferment-rudiment-') && keys.last.size > 'ferment-rudiment-'.size
      raise Invalid, 'Give this Starter your own package ID before submitting it' if keys == ['org.example', 'ferment-rudiment-template']
      name = manifest.fetch('name')
      raise Invalid, 'Give the Rudiment a display name' unless name.is_a?(String) && !name.strip.empty?
      raise Invalid, 'Submit native source, with an empty artifacts object' unless manifest['artifacts'] == {}
      store = manifest.fetch('store')
      ids = store.fetch('contributors')
      raise Invalid, 'List unique positive numeric GitHub user IDs under store.contributors' unless
        ids.is_a?(Array) && !ids.empty? && ids.uniq == ids && ids.all? { |v| v.is_a?(Integer) && v.positive? }
      minimum = Central.semver(store.fetch('min_hypr'))
      if (Central.precedence(minimum) <=> Central.precedence(HOST_VERSION)).positive?
        raise Invalid, "This release needs HyprZero #{minimum}; Central is running #{HOST_VERSION}"
      end
      targets = store.fetch('targets')
      raise Invalid, "Choose supported targets: #{RUNNERS.keys.join(', ')}" unless
        targets.is_a?(Array) && !targets.empty? && targets == targets.uniq && targets.all? { |v| RUNNERS.key?(v) }
      card = Central.json(read(sibling('store/listing.json')))
      raise Invalid, 'Add a summary to store/listing.json' unless card['summary'].is_a?(String) && !card['summary'].strip.empty?
      raise Invalid, 'Unknown field in store/listing.json' unless (card.keys - %w[summary cover screenshots]).empty?
      screenshots = card.fetch('screenshots', [])
      raise Invalid, 'screenshots must be an array' unless screenshots.is_a?(Array)
      listing = { 'summary' => card['summary'], 'screenshots' => screenshots.map { |entry| image(entry, scan_dir) } }
      listing['cover'] = image(card['cover'], scan_dir) if card['cover']
      native = !manifest['program'].nil? || !manifest.fetch('modules').empty?
      lock = read(sibling('Cargo.lock')) if native
      { 'id' => keys.join('/'), 'name' => name, 'version' => Central.semver(manifest.fetch('version')),
        'min_hypr' => Central.semver(store.fetch('min_hypr')), 'contributors' => ids, 'targets' => targets,
        'listing' => listing, 'source' => @request, 'cargo_lock_sha256' => lock && Digest::SHA256.hexdigest(lock) }
    end
  end

  class Registry
    def initialize(root)
      @root = root
    end

    def entry(candidate)
      path = File.join(@root, 'registry', "#{candidate.fetch('id')}.json")
      File.file?(path) ? Central.json(File.binread(path)) : nil
    end

    def authorize(candidate, actor, first_run)
      previous = entry(candidate)
      if previous
        found = previous.fetch('versions')[candidate.fetch('version')]
        if found
          return :resume if found['issue'] == candidate['issue'] && found['source'] == candidate['source'] && found['actor'] == actor
          raise Invalid, 'This version has already been accepted. Increase the version in your manifest.'
        end
        raise Invalid, 'Your GitHub account is absent from the last accepted contributor list' unless previous.fetch('contributors').include?(actor)
      else
        raise Invalid, 'Include your numeric GitHub account ID under store.contributors' unless candidate.fetch('contributors').include?(actor)
        source = candidate.fetch('source')
        raise Invalid, 'First submission needs your own manual Actions run at this exact source commit' unless
          first_run && first_run['event'] == 'workflow_dispatch' && first_run.dig('actor', 'id') == actor &&
          first_run['head_sha'] == source['commit'] && first_run.dig('repository', 'id') == candidate['repository_id'] &&
          first_run['status'] == 'completed' && first_run['conclusion'] == 'success'
      end
      :new
    end

    def reserve(candidate, actor, run, assets)
      result = authorize(candidate, actor, run)
      previous = entry(candidate) || { 'versions' => {} }
      if result == :resume
        stored = previous['versions'].fetch(candidate['version'])
        return stored if stored['assets'] == assets
        raise Invalid, 'A previous run accepted different bytes for this version. Use its original artifacts.'
      end
      record = candidate.merge('actor' => actor, 'assets' => assets)
      previous = previous.merge('accepted_version'=>candidate.fetch('version'), 'versions'=>previous.fetch('versions').merge(candidate.fetch('version')=>record),
                                'contributors'=>candidate.fetch('contributors'))
      path = File.join(@root, 'registry', "#{candidate.fetch('id')}.json")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.pretty_generate(previous) + "\n")
      record
    end
  end
end
