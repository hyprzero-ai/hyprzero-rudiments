# frozen_string_literal: true

require 'base64'
require 'digest'
require 'fileutils'
require 'json'
require 'net/http'
require 'open3'
require 'tmpdir'
require 'uri'

module Central
  STORE = 'hyprzero-ai/hyprzero-rudiments'
  BOT_LOGIN = 'hyprzero-rudiment-bot[bot]'
  DEFAULT_FEED_URL = 'https://dl.hyprzero.app/updates/beta.json'
  SUBMIT_WORKFLOW_PATH = '.github/workflows/submit-to-store.yml'
  RUNNERS = {
    'aarch64-apple-darwin' => 'macos-15',
    'x86_64-pc-windows-msvc' => 'windows-2025',
    'x86_64-unknown-linux-gnu' => 'ubuntu-24.04',
    'aarch64-unknown-linux-gnu' => 'ubuntu-24.04-arm',
    'x86_64-apple-darwin' => 'macos-15-intel',
    'aarch64-pc-windows-msvc' => 'windows-11-arm'
  }.freeze
  PUBLISHER_KEY = /\A[a-z](?:[a-z0-9-]{0,62}[a-z0-9])?\z/
  KEY = /\A[a-z][a-z0-9_-]{0,127}\z/
  NUMBER = '(?:0|[1-9][0-9]*)'
  PRE = '(?:0|[1-9][0-9]*|[0-9]*[A-Za-z-][0-9A-Za-z-]*)'
  SEMVER = /\A#{NUMBER}\.#{NUMBER}\.#{NUMBER}(?:-#{PRE}(?:\.#{PRE})*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z/
  SHA256_HEX = /\A[0-9a-f]{64}\z/
  MAX_JSON = 8 * 1024 * 1024
  MAX_CLI_ARCHIVE = 512 * 1024 * 1024
  PACKAGE_STATUSES = %w[listed delisted blocked].freeze

  class Invalid < StandardError; end

  # Reject duplicate keys. The validator, packager and consumer must see one declaration.
  class ObjectFields < Hash
    def []=(key, value)
      raise Invalid, "Duplicate JSON field #{key}" if key?(key)

      super
    end
  end

  def self.feed_url
    ENV.fetch('HYPR_UPDATE_FEED_URL', DEFAULT_FEED_URL)
  end

  def self.json(bytes)
    raise Invalid, 'JSON exceeds 8 MiB' if bytes.bytesize > MAX_JSON

    value = JSON.parse(bytes, object_class: ObjectFields, allow_duplicate_key: false)
    raise Invalid, 'Expected a JSON object' unless value.is_a?(Hash)

    value
  rescue JSON::ParserError => e
    raise Invalid, e.message
  end

  def self.valid_package_id!(value)
    keys = value.is_a?(String) ? value.split('/', -1) : []
    valid = keys.size == 2 &&
            PUBLISHER_KEY.match?(keys.first) &&
            KEY.match?(keys.last) &&
            keys.last.start_with?('hyprzero-rudiment-') && keys.last.size > 'hyprzero-rudiment-'.size
    raise Invalid, "Invalid Rudiment identity #{value.inspect}" unless valid

    value
  end

  def self.path(value)
    good = value.is_a?(String) && value.bytesize.between?(1, 512) &&
           value.split('/', -1).all? { |s| !['', '.', '..'].include?(s) && !s.match?(/[\\:\x00-\x1f\x7f]/) }
    raise Invalid, "Invalid relative path #{value.inspect}" unless good

    value
  end

  def self.safe_url(value)
    uri = URI.parse(value.to_s)
    local = %w[127.0.0.1 ::1 localhost].include?(uri.host)
    valid = (uri.scheme == 'https' || (uri.scheme == 'http' && local)) && !uri.host.to_s.empty?
    raise Invalid, "Expected an HTTPS URL, got #{value.inspect}" unless valid

    uri
  rescue URI::InvalidURIError => e
    raise Invalid, e.message
  end

  def self.http_download(url, dest_path = nil, limit: MAX_JSON, redirects: 5)
    uri = safe_url(url)
    raise Invalid, 'Too many HTTP redirects' if redirects.negative?

    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 15, read_timeout: 120) do |http|
      req = Net::HTTP::Get.new(uri)
      req['User-Agent'] = 'hyprzero-rudiments'
      http.request(req) do |resp|
        if resp.is_a?(Net::HTTPRedirection) && resp['location']
          next_url = URI.join(uri.to_s, resp['location']).to_s
          return http_download(next_url, dest_path, limit: limit, redirects: redirects - 1)
        end
        unless resp.is_a?(Net::HTTPSuccess)
          raise Invalid, "HTTP #{resp.code} fetching #{uri.host}#{uri.path}"
        end

        total = 0
        if dest_path
          File.open(dest_path, 'wb') do |io|
            resp.read_body do |chunk|
              total += chunk.bytesize
              raise Invalid, "Download exceeds #{limit} bytes" if total > limit

              io.write(chunk)
            end
          end
          return dest_path
        else
          buf = String.new(encoding: Encoding::BINARY)
          resp.read_body do |chunk|
            total += chunk.bytesize
            raise Invalid, "Download exceeds #{limit} bytes" if total > limit

            buf << chunk
          end
          return buf
        end
      end
    end
  end

  def self.parse_release_manifest(bytes)
    envelope = json(bytes)
    payload_b64 = envelope['payload']
    raise Invalid, 'Update manifest envelope is missing payload' unless payload_b64.is_a?(String) && !payload_b64.empty?

    payload = Base64.decode64(payload_b64)
    manifest = json(payload)
    semver(manifest.fetch('version'))
    cli = manifest['cli']
    unless cli.nil?
      raise Invalid, 'Update manifest cli must be an object' unless cli.is_a?(Hash)

      cli.each do |target, entry|
        raise Invalid, "Invalid CLI entry for #{target}" unless entry.is_a?(Hash)

        safe_url(entry.fetch('url'))
        sha = entry.fetch('sha256')
        raise Invalid, "Invalid CLI sha256 for #{target}" unless sha.is_a?(String) && SHA256_HEX.match?(sha)

        size = entry['size']
        unless size.nil? || (size.is_a?(Integer) && size.positive? && size <= MAX_CLI_ARCHIVE)
          raise Invalid, "Invalid CLI size for #{target}"
        end

        path(entry.fetch('binary'))
      end
    end
    manifest
  rescue KeyError => e
    raise Invalid, "Update manifest is missing field: #{e.message}"
  end

  def self.release_manifest(url = feed_url)
    parse_release_manifest(http_download(url, limit: MAX_JSON))
  end

  def self.host_version(manifest = release_manifest)
    semver(manifest.fetch('version'))
  end

  def self.submit(fields)
    expected = %w[actor_id commit event manifest repository repository_id run_id]
    raise Invalid, "Expected #{expected.join(', ')}" unless fields.is_a?(Hash) && fields.keys.sort == expected

    repo = fields['repository']
    raise Invalid, 'Expected a public GitHub owner/repository' unless
      repo.is_a?(String) && repo.match?(%r{\A[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+\z}) &&
      !%w[. ..].include?(repo.split('/').last)
    raise Invalid, 'Expected the full 40-character commit SHA' unless /\A[0-9a-f]{40}\z/.match?(fields['commit'].to_s)
    unless %w[rudiment.template.json rudiment.json].include?(File.basename(path(fields['manifest'])))
      raise Invalid, 'Choose a Rudiment manifest'
    end
    %w[repository_id run_id actor_id].each do |key|
      raise Invalid, "Expected a positive numeric #{key}" unless fields[key].is_a?(Integer) && fields[key].positive?
    end
    raise Invalid, 'Submission event must be workflow_dispatch or push' unless
      %w[workflow_dispatch push].include?(fields['event'])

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
    [release.split('.').map(&:to_i), pre ? 0 : 1, (pre || '').split('.').map { |s| s.match?(/\A\d+\z/) ? [0, s.to_i] : [1, s] }]
  end

  def self.cmd(*args, dir: nil, input: '', env: {})
    options = { stdin_data: input, binmode: true }
    options[:chdir] = dir if dir
    out, err, status = Open3.capture3(env, *args, **options)
    unless status.success?
      message = err.scrub.strip
      message = out.scrub.strip if message.empty?
      raise Invalid, "#{args.first} #{args[1]}: #{message[-1800..] || message}"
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
      @request = request
      @repository = repository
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
      asset = digest + File.extname(path).downcase
      if scan_dir
        FileUtils.mkdir_p(scan_dir)
        File.binwrite(File.join(scan_dir, asset), data)
      end
      { 'asset' => asset, 'alt' => entry['alt'], 'sha256' => digest }
    end

    def candidate(scan_dir: nil, host_version:)
      current_host = Central.semver(host_version)
      manifest = Central.json(read(@request.fetch('manifest')))
      package = manifest.fetch('package')
      keys = [package.fetch('publisher'), package.fetch('name')]
      raise Invalid, 'Invalid Rudiment identity' unless keys.all? { |k| k.is_a?(String) }

      id = Central.valid_package_id!(keys.join('/'))
      raise Invalid, 'Give this Starter your own package ID before submitting it' if id == 'your-github-username/hyprzero-rudiment-template'

      name = manifest.fetch('name')
      raise Invalid, 'Give the Rudiment a display name' unless name.is_a?(String) && !name.strip.empty?

      sdk = manifest['sdk']
      raise Invalid, 'Declare the SDK version as sdk.major and sdk.minor in the manifest' unless
        sdk.is_a?(Hash) && %w[major minor].all? { |k| sdk[k].is_a?(Integer) && !sdk[k].negative? }
      raise Invalid, 'Submit native source, with an empty artifacts object' unless manifest['artifacts'] == {}

      store = manifest.fetch('store')
      ids = store.fetch('contributors')
      raise Invalid, 'List unique positive numeric GitHub user IDs under store.contributors' unless
        ids.is_a?(Array) && !ids.empty? && ids.uniq == ids && ids.all? { |v| v.is_a?(Integer) && v.positive? }

      minimum = Central.semver(store.fetch('min_hypr'))
      if (Central.precedence(minimum) <=> Central.precedence(current_host)).positive?
        raise Invalid, "This release needs HyprZero #{minimum}; Central is running #{current_host}"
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
        'min_hypr' => minimum, 'sdk' => { 'major' => sdk['major'], 'minor' => sdk['minor'] },
        'contributors' => ids, 'targets' => targets,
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

    def publishers
      path = File.join(@root, 'publishers.json')
      File.file?(path) ? Central.json(File.binread(path)) : {}
    end

    # The index's `official` mark: the publisher is reserved and marked official.
    def official?(package_id)
      publishers.dig(package_id.split('/', 2).first, 'official') == true
    end

    def verify_publisher!(candidate, previous)
      publisher = candidate.fetch('id').split('/', 2).first
      repo = candidate.dig('source', 'repository').to_s
      repo_owner = repo.split('/', 2).first.to_s.downcase
      reserved = publishers[publisher]
      if reserved
        owners = Array(reserved['github_owners']).map { |o| o.to_s.downcase }
        return if owners.include?(repo_owner)

        raise Invalid, "Publisher #{publisher} is reserved; repository owner #{repo_owner} is not authorized to publish under it"
      end
      return if previous
      return if publisher == repo_owner

      raise Invalid, "Publisher #{publisher} must match the GitHub repository owner #{repo_owner}"
    end

    def verify_proof(candidate, actor, proof)
      source = candidate.fetch('source')
      expected_event = source.fetch('event')
      valid = proof.is_a?(Hash) &&
              %w[workflow_dispatch push].include?(proof['event']) &&
              proof['event'] == expected_event &&
              proof.dig('actor', 'id') == actor &&
              proof['head_sha'] == source.fetch('commit') &&
              proof.dig('repository', 'id') == candidate.fetch('repository_id') &&
              (proof['id'].nil? || proof['id'] == source.fetch('run_id')) &&
              (proof['path'].nil? || proof['path'] == SUBMIT_WORKFLOW_PATH)
      return if valid

      raise Invalid, 'Submission workflow run does not match the submitted commit, actor, repository or event'
    end

    def authorize(candidate, actor, proof)
      previous = entry(candidate)
      verify_publisher!(candidate, previous)
      if previous
        if previous['status'] == 'blocked'
          reason = previous['status_reason'].to_s.strip
          suffix = reason.empty? ? '' : ": #{reason}"
          raise Invalid, "This package is blocked in the Rudiments Store#{suffix}"
        end
        found = previous.fetch('versions')[candidate.fetch('version')]
        if found
          return :resume if found['pr'] == candidate['pr'] && found['source'] == candidate['source'] && found['actor'] == actor

          raise Invalid, 'This version has already been accepted. Increase the version in your manifest.'
        end
        raise Invalid, 'Your GitHub account is absent from the last accepted contributor list' unless previous.fetch('contributors').include?(actor)
      else
        raise Invalid, 'Include your numeric GitHub account ID under store.contributors' unless candidate.fetch('contributors').include?(actor)
      end
      verify_proof(candidate, actor, proof)
      :new
    end

    def reserve(candidate, actor, proof, assets)
      result = authorize(candidate, actor, proof)
      previous = entry(candidate) || { 'versions' => {} }
      if result == :resume
        stored = previous['versions'].fetch(candidate['version'])
        return stored if stored['assets'] == assets

        raise Invalid, 'A previous run accepted different bytes for this version. Use its original artifacts.'
      end
      record = candidate.merge('actor' => actor, 'assets' => assets)
      previous = previous.merge(
        'status' => 'listed',
        'accepted_version' => candidate.fetch('version'),
        'versions' => previous.fetch('versions').merge(candidate.fetch('version') => record),
        'contributors' => candidate.fetch('contributors')
      )
      %w[archived_index status_reason status_updated_at status_updated_by releases_deleted].each { |k| previous.delete(k) }
      path = File.join(@root, 'registry', "#{candidate.fetch('id')}.json")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.pretty_generate(previous) + "\n")
      record
    end
  end
end
