#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative 'archive'
require 'base64'
require 'rubygems/package'
require 'shellwords'
require 'zlib'

module Central
  SUBMISSION_PATH = %r{\Asubmissions/[a-z](?:[a-z0-9-]{0,62}[a-z0-9])?/hyprzero-rudiment-[a-z0-9_-]+/[^/]+\.json\z}

  def self.write_json(file, object)
    File.write(file, JSON.pretty_generate(object) + "\n")
  end

  def self.with_source(request)
    Dir.mktmpdir do |dir|
      cmd('git', 'init', '--bare', '--quiet', dir)
      cmd('git', 'fetch', '--quiet', '--no-tags', '--depth=1', "https://github.com/#{request['repository']}.git", request['commit'], dir: dir)
      yield Source.new(request, dir)
    end
  end

  def self.preflight
    event = json(File.binread(ENV.fetch('GITHUB_EVENT_PATH')))
    pr = event.fetch('pull_request')
    raise Invalid, "Pull request author must be #{BOT_LOGIN}" unless pr.dig('user', 'login') == BOT_LOGIN

    head_ref = pr.dig('head', 'ref').to_s
    raise Invalid, 'Submission PR branch must start with submissions/' unless head_ref.start_with?('submissions/')
    raise Invalid, 'Submission PR must originate from the Store repository' unless pr.dig('head', 'repo', 'full_name') == STORE
    raise Invalid, 'Submission PR must target main' unless pr.dig('base', 'ref') == 'main'

    pr_number = Integer(pr.fetch('number'))
    files = api("repos/#{STORE}/pulls/#{pr_number}/files?per_page=100")
    raise Invalid, 'Submission PR must change exactly one file in submissions/' unless files.is_a?(Array) && files.size == 1

    entry = files.first
    pr_file = path(entry.fetch('filename'))
    raise Invalid, "Unexpected submission file path #{pr_file}" unless SUBMISSION_PATH.match?(pr_file)
    raise Invalid, 'Submission file must be added or modified' unless %w[added modified].include?(entry['status'])

    blob = api("repos/#{STORE}/git/blobs/#{entry.fetch('sha')}")
    raise Invalid, 'Submission file exceeds 8 MiB' if Integer(blob.fetch('size')) > MAX_JSON

    raw = Base64.decode64(blob.fetch('content'))
    request = submit(json(raw))
    actor = request.fetch('actor_id')

    repo = api("repos/#{request['repository']}")
    raise Invalid, 'The source must be a public repository' if repo.fetch('private')
    raise Invalid, 'Source repository ID does not match the OIDC submission' unless repo.fetch('id') == request.fetch('repository_id')

    manifest = release_manifest
    current_host = host_version(manifest)

    with_source(request) do |source|
      candidate = source.candidate(scan_dir: 'submission/card-assets', host_version: current_host).merge(
        'pr' => pr_number,
        'pr_branch' => head_ref,
        'pr_file' => pr_file,
        'repository_id' => repo.fetch('id'),
        'host_version' => current_host
      )
      expected_file = "submissions/#{candidate.fetch('id')}/#{candidate.fetch('version')}.json"
      raise Invalid, "Submission file #{pr_file} does not match manifest #{expected_file}" unless pr_file == expected_file

      state = Registry.new('.')
      proof = api("repos/#{request['repository']}/actions/runs/#{request['run_id']}")
      state.authorize(candidate, actor, proof)
      FileUtils.mkdir_p('submission')
      write_json('submission/request.json', { 'candidate' => candidate, 'actor' => actor, 'proof' => proof })
      if candidate['cargo_lock_sha256']
        File.binwrite('submission/Cargo.lock', source.read(source.sibling('Cargo.lock')))
      end
      matrix = candidate['targets'].map { |t| { 'target' => t, 'runner' => RUNNERS.fetch(t) } }
      File.open(ENV.fetch('GITHUB_OUTPUT'), 'a') do |f|
        f.puts "matrix=#{JSON.generate('include' => matrix)}", "native=#{!candidate['cargo_lock_sha256'].nil?}"
      end
    end
  end

  def self.request
    json(File.binread('submission/request.json')).fetch('candidate')
  end

  def self.extract_tar_gz(archive_path, dest_dir)
    total = 0
    Zlib::GzipReader.open(archive_path) do |gz|
      Gem::Package::TarReader.new(gz) do |reader|
        reader.each do |entry|
          next if entry.directory? || %w[x g].include?(entry.header.typeflag)

          rel = path(entry.full_name.sub(%r{\A\./}, ''))
          raise Invalid, "CLI archive contains non-regular entry #{rel}" unless entry.file?

          total += entry.size
          raise Invalid, 'Extracted CLI exceeds size limit' if total > MAX_CLI_ARCHIVE

          out = File.join(dest_dir, rel)
          FileUtils.mkdir_p(File.dirname(out))
          File.open(out, 'wbx') { |io| IO.copy_stream(entry, io) }
          mode = entry.header.mode
          File.chmod(mode & 0o755, out) if mode.is_a?(Integer) && (mode & 0o111) != 0
        end
      end
    end
  end

  def self.extract_zip(archive_path, dest_dir)
    data = File.binread(archive_path)
    eocd_offset = data.rindex("PK\x05\x06".b)
    raise Invalid, 'Invalid ZIP archive: missing end of central directory' unless eocd_offset

    entry_count, cd_size, cd_offset = data.byteslice(eocd_offset + 10, 10).unpack('vVV')
    raise Invalid, 'Invalid ZIP central directory bounds' if cd_offset + cd_size > eocd_offset

    pos = cd_offset
    total = 0
    entry_count.times do
      raise Invalid, 'Truncated ZIP central directory' unless data.byteslice(pos, 4) == "PK\x01\x02".b

      method, _time, _date, crc, comp_size, uncomp_size, name_len, extra_len, comment_len, _disk, _int_attr, ext_attr, local_offset =
        data.byteslice(pos + 10, 36).unpack('vvvVVVvvvvvVV')
      raw_name = data.byteslice(pos + 46, name_len).force_encoding(Encoding::UTF_8)
      pos += 46 + name_len + extra_len + comment_len
      next if raw_name.end_with?('/')

      unix_mode = (ext_attr >> 16) & 0o170000
      raise Invalid, "ZIP archive contains symlink #{raw_name}" if unix_mode == 0o120000

      rel = path(raw_name.sub(%r{\A\./}, ''))
      total += uncomp_size
      raise Invalid, 'Extracted CLI exceeds size limit' if total > MAX_CLI_ARCHIVE

      raise Invalid, 'Invalid ZIP local file header' unless data.byteslice(local_offset, 4) == "PK\x03\x04".b

      l_name_len, l_extra_len = data.byteslice(local_offset + 26, 4).unpack('vv')
      payload_start = local_offset + 30 + l_name_len + l_extra_len
      compressed = data.byteslice(payload_start, comp_size)
      raise Invalid, 'Truncated ZIP entry payload' unless compressed && compressed.bytesize == comp_size

      content = case method
                when 0 then compressed
                when 8
                  inflater = Zlib::Inflate.new(-Zlib::MAX_WBITS)
                  begin
                    inflater.inflate(compressed) + inflater.finish
                  ensure
                    inflater.close
                  end
                else
                  raise Invalid, "Unsupported ZIP compression method #{method}"
                end
      raise Invalid, "ZIP entry size mismatch for #{rel}" unless content.bytesize == uncomp_size
      raise Invalid, "ZIP entry CRC32 mismatch for #{rel}" unless Zlib.crc32(content) == crc

      out = File.join(dest_dir, rel)
      FileUtils.mkdir_p(File.dirname(out))
      File.open(out, 'wbx') { |io| io.write(content) }
    end
  end

  def self.verify_cli_signature(target, install_dir, binary)
    if target.include?('apple-darwin')
      cmd('/usr/bin/codesign', '--verify', '--strict', '--verbose=2', binary)
      frameworks = File.join(install_dir, 'Contents', 'Frameworks')
      if File.directory?(frameworks)
        Dir.children(frameworks).sort.each do |name|
          next unless name.end_with?('.dylib')

          cmd('/usr/bin/codesign', '--verify', '--strict', File.join(frameworks, name))
        end
      end
    elsif target.include?('windows')
      script = "$s = Get-AuthenticodeSignature -FilePath $env:HYPR_VERIFY_BIN; " \
               "if ($s.Status -ne 'Valid') { Write-Error ('Authenticode: ' + $s.Status + ' ' + $s.StatusMessage); exit 1 }"
      cmd('powershell', '-NoProfile', '-NonInteractive', '-Command', script, env: { 'HYPR_VERIFY_BIN' => binary })
    end
  end

  def self.host_tool(target, folder, manifest: nil, verify_signature: true)
    raise Invalid, 'Unsupported target' unless RUNNERS.key?(target)

    manifest ||= release_manifest
    version = host_version(manifest)
    cli = manifest.fetch('cli', {})[target]
    raise Invalid, "Release #{version} has no official CLI archive for #{target}" unless cli.is_a?(Hash)

    url = cli.fetch('url')
    expected_sha = cli.fetch('sha256')
    expected_size = cli['size']
    binary_rel = path(cli.fetch('binary'))

    suffix = if url.end_with?('.tar.gz')
               '.tar.gz'
             elsif url.end_with?('.zip')
               '.zip'
             else
               raise Invalid, "Unsupported CLI archive format in #{url}"
             end

    FileUtils.mkdir_p(folder)
    archive = File.expand_path(File.join(folder, "hypr-cli-#{target}#{suffix}"))
    http_download(url, archive, limit: MAX_CLI_ARCHIVE)
    raise Invalid, 'Official Hypr CLI size mismatch' if expected_size && File.size(archive) != expected_size
    raise Invalid, 'Official Hypr CLI digest mismatch' unless Digest::SHA256.file(archive).hexdigest == expected_sha

    install_dir = File.expand_path(File.join(folder, "hypr-cli-#{target}"))
    FileUtils.rm_rf(install_dir)
    FileUtils.mkdir_p(install_dir)
    if suffix == '.tar.gz'
      extract_tar_gz(archive, install_dir)
    else
      extract_zip(archive, install_dir)
    end
    File.delete(archive)

    binary = File.expand_path(File.join(install_dir, binary_rel))
    raise Invalid, "Extracted CLI archive is missing #{binary_rel}" unless File.file?(binary)

    File.chmod(0o755, binary) unless target.include?('windows')
    verify_cli_signature(target, install_dir, binary) if verify_signature

    reported = cmd(binary, '--version').strip
    expected_version = "hypr #{version}"
    raise Invalid, "Incorrect Hypr CLI version: expected #{expected_version.inspect}, got #{reported.inspect}" unless
      reported == expected_version

    File.write(File.join(folder, 'hypr-cli-path.txt'), binary)
    binary
  end

  def self.installed_host_tool(folder)
    path_file = File.join(folder, 'hypr-cli-path.txt')
    raise Invalid, 'Official Hypr CLI was not prepared before build/check' unless File.file?(path_file)

    binary = File.read(path_file).strip
    raise Invalid, 'Official Hypr CLI binary is missing' unless File.file?(binary)

    binary
  end

  def self.build(target, host)
    candidate = request
    source = candidate.fetch('source')
    Dir.mktmpdir do |dir|
      repo = File.join(dir, 'source')
      cmd('git', 'init', '--quiet', repo)
      cmd('git', 'config', 'core.autocrlf', 'false', dir: repo)
      cmd('git', 'config', 'core.eol', 'lf', dir: repo)
      cmd('git', 'fetch', '--quiet', '--no-tags', '--depth=1', "https://github.com/#{source['repository']}.git", source['commit'], dir: repo)
      cmd('git', 'checkout', '--quiet', '--detach', 'FETCH_HEAD', dir: repo)
      root = File.dirname(File.join(repo, source['manifest']))
      dest = File.join(dir, 'package')
      if source['manifest'].end_with?('/rudiment.json') || source['manifest'] == 'rudiment.json'
        raise Invalid, 'Native releases require a source template' if candidate['cargo_lock_sha256']

        FileUtils.cp(File.join(repo, source['manifest']), File.join(root, 'rudiment.template.json'))
      end
      if candidate['cargo_lock_sha256']
        lock = File.join(root, 'Cargo.lock')
        raise Invalid, 'Cargo.lock differs from the scanned source' unless Digest::SHA256.file(lock).hexdigest == candidate['cargo_lock_sha256']

        cmd('cargo', 'fetch', '--locked', dir: root)
      end
      # The release Hypr CLI tests and compiles the package with the lockfile pre-fetched.
      build_args = [host, 'rudiment', 'build', '--source', root]
      build_args << '--locked' if candidate['cargo_lock_sha256']
      build_args << dest
      cmd(*build_args, env: { 'CARGO_NET_OFFLINE' => 'true' })
      if candidate['cargo_lock_sha256']
        raise Invalid, 'Build changed the scanned Cargo.lock' unless Digest::SHA256.file(File.join(root, 'Cargo.lock')).hexdigest == candidate['cargo_lock_sha256']
      end
      FileUtils.mkdir_p('packages')
      Archive.pack(dest, "packages/package-#{target}.tar.gz", candidate, target)
    end
  end

  def self.smoke(target, host)
    filename = "package-#{target}.tar.gz"
    archive = File.join('packages', filename)
    scanned = json(File.binread('verified/hashes.json'))
    unless scanned[filename] == Digest::SHA256.file(archive).hexdigest
      raise Invalid, "The #{target} package does not match the scanned SHA-256"
    end

    Dir.mktmpdir do |dir|
      root = File.join(dir, 'package')
      Archive.unpack(archive, root, request, target)
      out = cmd(host, 'rudiment', 'check', root, '--json')
      report = json(out)
      raise Invalid, 'Hypr CLI check did not report ok=true' unless report['ok'] == true

      puts out
    end
  end

  def self.main(args)
    case args
    when ['preflight'] then preflight
    when ['publish']
      require_relative 'publish'
      Central::Publisher.new.publish
    when ['scan-files']
      candidate = request
      hashes = Archive.hashes('packages', candidate)
      FileUtils.mkdir_p('unpacked')
      candidate['targets'].each { |t| Archive.unpack("packages/package-#{t}.tar.gz", "unpacked/#{t}", candidate, t) }
      write_json('hashes.json', hashes)
    else
      command, target = args
      raise Invalid, 'Unknown command or target' unless args.size == 2 && RUNNERS.key?(target)

      if command == 'tool'
        host_tool(target, ENV.fetch('RUNNER_TEMP'))
        return
      end
      tool = installed_host_tool(ENV.fetch('RUNNER_TEMP'))
      case command
      when 'build' then build(target, tool)
      when 'smoke' then smoke(target, tool)
      else raise Invalid, 'Unknown command'
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    Central.main(ARGV)
  rescue StandardError => e
    message = e.message.to_s.gsub(/[[:cntrl:]]/, ' ').strip[0, 800]
    warn message
    if ENV['STORE_ERROR_FILE'] && !ENV['STORE_ERROR_FILE'].empty?
      FileUtils.mkdir_p(File.dirname(ENV['STORE_ERROR_FILE']))
      File.write(ENV['STORE_ERROR_FILE'], "#{message}\n")
    end
    if ENV['GITHUB_STEP_SUMMARY']
      File.open(ENV['GITHUB_STEP_SUMMARY'], 'a') { |f| f.puts "Submission failed. #{message.gsub('<', '&lt;').gsub('>', '&gt;')}" }
    end
    exit 1
  end
end
