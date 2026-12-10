# frozen_string_literal: true

require 'base64'
require 'minitest/autorun'
require 'socket'
require 'zlib'
require_relative '../scripts/store'
require_relative '../scripts/scan'
require_relative '../scripts/submit'
require_relative '../scripts/status'
require_relative 'publication'

class StoreTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @source_req = {
      'repository' => 'music/source',
      'repository_id' => 18,
      'commit' => 'a' * 40,
      'manifest' => 'rudiment.template.json',
      'run_id' => 93,
      'actor_id' => 41,
      'event' => 'workflow_dispatch'
    }
    @candidate = {
      'id' => 'music/hyprzero-rudiment-orbit',
      'version' => '1.0.0',
      'contributors' => [41, 73],
      'repository_id' => 18,
      'pr' => 3,
      'pr_branch' => 'submissions/music/hyprzero-rudiment-orbit/1.0.0-93',
      'pr_file' => 'submissions/music/hyprzero-rudiment-orbit/1.0.0.json',
      'targets' => ['aarch64-apple-darwin'],
      'source' => @source_req
    }
    @proof = {
      'id' => 93,
      'event' => 'workflow_dispatch',
      'status' => 'in_progress',
      'conclusion' => nil,
      'path' => '.github/workflows/submit-to-store.yml',
      'repository' => { 'id' => 18 },
      'actor' => { 'id' => 41 },
      'head_sha' => 'a' * 40
    }
    @registry = Central::Registry.new(@dir)
  end

  def teardown
    FileUtils.remove_entry(@dir)
  end

  def accept
    @registry.reserve(@candidate, 41, @proof, { 'archive' => 'abc' })
  end

  def with_http_server(handler)
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    running = true
    thread = Thread.new do
      while running
        begin
          sock = server.accept_nonblock
        rescue IO::WaitReadable
          IO.select([server], nil, nil, 0.02) if running && !server.closed?
          next
        rescue IOError, Errno::EBADF
          break
        end
        begin
          request_line = sock.gets
          next unless request_line

          method, full_path, = request_line.split(' ', 3)
          headers = {}
          while (line = sock.gets) && line != "\r\n"
            k, v = line.split(':', 2)
            headers[k.downcase] = v.strip if k && v
          end
          len = headers['content-length'].to_i
          body = len.positive? ? sock.read(len) : ''
          status, content_type, resp_body = handler.call(method, full_path, headers, body)
          resp_bytes = resp_body.to_s.b
          sock.write("HTTP/1.1 #{status} OK\r\nContent-Type: #{content_type}\r\nContent-Length: #{resp_bytes.bytesize}\r\nConnection: close\r\n\r\n")
          sock.write(resp_bytes)
        ensure
          sock.close unless sock.closed?
        end
      end
    end
    yield "http://127.0.0.1:#{port}"
  ensure
    running = false
    thread&.join(2)
    server&.close unless server&.closed?
  end

  def build_tar_gz(dest, entries)
    tar = File.join(@dir, "tmp-#{rand(100_000)}.tar")
    File.open(tar, 'wb') do |io|
      Gem::Package::TarWriter.new(io) do |writer|
        entries.each do |name, content, mode|
          writer.add_file_simple(name, mode || 0o644, content.bytesize) { |e| e.write(content) }
        end
      end
    end
    Zlib::GzipWriter.open(dest) { |gz| File.open(tar, 'rb') { |f| IO.copy_stream(f, gz) } }
    File.delete(tar)
  end

  def build_zip(dest, entries)
    out = String.new(encoding: Encoding::BINARY)
    cd = String.new(encoding: Encoding::BINARY)
    entries.each do |name, raw|
      data = raw.b
      crc = Zlib.crc32(data)
      deflater = Zlib::Deflate.new(Zlib::DEFAULT_COMPRESSION, -Zlib::MAX_WBITS)
      comp = deflater.deflate(data, Zlib::FINISH)
      deflater.close
      offset = out.bytesize
      name_b = name.b
      out << ["PK\x03\x04".b, 20, 0, 8, 0, 0, crc, comp.bytesize, data.bytesize, name_b.bytesize, 0].pack('a4vvvvvVVVvv')
      out << name_b << comp
      cd << ["PK\x01\x02".b, 20, 20, 0, 8, 0, 0, crc, comp.bytesize, data.bytesize, name_b.bytesize, 0, 0, 0, 0, 0, offset].pack('a4vvvvvvVVVvvvvvVV')
      cd << name_b
    end
    cd_offset = out.bytesize
    out << cd
    out << ["PK\x05\x06".b, 0, 0, entries.size, entries.size, cd.bytesize, cd_offset, 0].pack('a4vvvvVVv')
    File.binwrite(dest, out)
  end

  def test_first_submit_pins_id_and_requires_matching_in_progress_proof_and_contributor
    assert_raises(Central::Invalid) { @registry.authorize(@candidate, 73, @proof) }
    assert_raises(Central::Invalid) { @registry.authorize(@candidate, 91, @proof.merge('actor' => { 'id' => 91 })) }
    %w[event head_sha path].each do |key|
      assert_raises(Central::Invalid) { @registry.authorize(@candidate, 41, @proof.merge(key => 'wrong')) }
    end
    assert_raises(Central::Invalid) { @registry.authorize(@candidate, 41, nil) }
    accept
    assert_equal [41, 73], @registry.entry(@candidate)['contributors']
  end

  def test_tag_push_event_is_authorized_with_matching_proof
    tag_candidate = @candidate.merge('source' => @source_req.merge('event' => 'push'))
    tag_proof = @proof.merge('event' => 'push')
    assert_equal :new, @registry.authorize(tag_candidate, 41, tag_proof)
    assert_raises(Central::Invalid) { @registry.authorize(tag_candidate, 41, @proof) }
  end

  def test_current_member_can_move_to_another_repo_and_replace_the_list
    accept
    next_source = @source_req.merge('repository' => 'new/moved', 'repository_id' => 55, 'commit' => 'b' * 40, 'actor_id' => 73, 'run_id' => 94)
    next_version = @candidate.merge('version' => '1.1.0', 'pr' => 7, 'contributors' => [91], 'repository_id' => 55, 'source' => next_source)
    next_proof = @proof.merge('id' => 94, 'repository' => { 'id' => 55 }, 'actor' => { 'id' => 73 }, 'head_sha' => 'b' * 40)
    @registry.reserve(next_version, 73, next_proof, {})
    assert_equal 'music/source', @registry.entry(@candidate).dig('versions', '1.0.0', 'source', 'repository')

    future_source = next_source.merge('commit' => 'c' * 40, 'run_id' => 95)
    future = next_version.merge('version' => '1.2.0', 'pr' => 8, 'contributors' => [41], 'source' => future_source)
    future_proof_41 = next_proof.merge('id' => 95, 'actor' => { 'id' => 41 }, 'head_sha' => 'c' * 40)
    future_proof_91 = next_proof.merge('id' => 95, 'actor' => { 'id' => 91 }, 'head_sha' => 'c' * 40)
    assert_raises(Central::Invalid) { @registry.authorize(future, 41, future_proof_41) }
    assert_equal :new, @registry.authorize(future, 91, future_proof_91)
  end

  def test_racing_first_claim_and_self_authorization_fail
    rival = @candidate.merge('contributors' => [99], 'pr' => 9, 'source' => @source_req.merge('actor_id' => 99))
    rival_proof = @proof.merge('actor' => { 'id' => 99 })
    assert_equal :new, @registry.authorize(rival, 99, rival_proof)
    accept
    assert_raises(Central::Invalid) { @registry.reserve(rival, 99, rival_proof, {}) }
    assert_raises(Central::Invalid) { @registry.reserve(rival.merge('version' => '2.0.0'), 99, rival_proof, {}) }
  end

  def test_only_identical_accepted_submission_can_resume
    accept
    assert_equal :resume, @registry.authorize(@candidate, 41, @proof)
    assert_raises(Central::Invalid) { @registry.reserve(@candidate, 41, @proof, { 'archive' => 'xyz' }) }
    assert_raises(Central::Invalid) { @registry.authorize(@candidate.merge('pr' => 4), 41, @proof) }
  end

  def test_exact_source_manifest_card_image_lockfile_and_dynamic_min_hypr
    repo = File.join(@dir, 'repo')
    Central.cmd('git', 'init', '--quiet', repo)
    root = File.join(repo, 'effects', 'orbit')
    FileUtils.mkdir_p(File.join(root, 'store'))
    card = { 'summary' => 'Orbit', 'cover' => { 'alt' => 'Knob', 'path' => 'cover.png' } }
    manifest = {
      'package' => { 'publisher' => 'music', 'name' => 'hyprzero-rudiment-orbit' },
      'version' => '1.0.0-rc.2+7',
      'name' => 'Orbit',
      'program' => { 'abi' => 1 },
      'modules' => [],
      'artifacts' => {},
      'store' => { 'min_hypr' => '0.2.0-beta.5', 'contributors' => [41], 'targets' => ['aarch64-apple-darwin'] }
    }
    File.write(File.join(root, 'rudiment.template.json'), JSON.generate(manifest))
    Central.cmd('git', 'add', '.', dir: repo)
    Central.cmd('git', '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'no sdk', dir: repo)
    sha = Central.cmd('git', 'rev-parse', 'HEAD', dir: repo).strip
    req = Central.submit(@source_req.merge('commit' => sha, 'manifest' => 'effects/orbit/rudiment.template.json'))
    err = assert_raises(Central::Invalid) { Central::Source.new(req, repo).candidate(host_version: '0.2.0-beta.5') }
    assert_match(/sdk\.major and sdk\.minor/, err.message)

    manifest['sdk'] = { 'major' => 2, 'minor' => 0 }
    File.binwrite(File.join(root, 'Cargo.lock'), "version = 4\n")
    File.binwrite(File.join(root, 'store', 'cover.png'), "\x89PNG\r\n\x1a\n".b)
    File.write(File.join(root, 'store', 'listing.json'), JSON.generate(card))
    File.write(File.join(root, 'rudiment.template.json'), JSON.generate(manifest))
    Central.cmd('git', 'add', '.', dir: repo)
    Central.cmd('git', '-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'source', dir: repo)
    sha = Central.cmd('git', 'rev-parse', 'HEAD', dir: repo).strip
    req = Central.submit(@source_req.merge('commit' => sha, 'manifest' => 'effects/orbit/rudiment.template.json'))
    File.write(File.join(root, 'store', 'listing.json'), '{}')
    source = Central::Source.new(req, repo)
    scan_dir = File.join(@dir, 'card-assets')

    # Fails when release feed reports an older Hypr version.
    err = assert_raises(Central::Invalid) { source.candidate(scan_dir: scan_dir, host_version: '0.2.0-beta.4') }
    assert_match(/0\.2\.0-beta\.5.*0\.2\.0-beta\.4/, err.message)

    # Succeeds when release feed reports matching or newer Hypr version.
    got = source.candidate(scan_dir: scan_dir, host_version: '0.2.0-beta.5')
    assert_equal Digest::SHA256.file(File.join(scan_dir, Dir.children(scan_dir).fetch(0))).hexdigest,
                 got.dig('listing', 'cover', 'sha256')
    assert_equal '1.0.0-rc.2+7', got['version']
    assert_equal({ 'major' => 2, 'minor' => 0 }, got['sdk'])
    assert_equal 'Orbit', got.dig('listing', 'summary')
    assert_equal got.dig('listing', 'cover', 'sha256') + '.png', got.dig('listing', 'cover', 'asset')
    assert_equal Digest::SHA256.hexdigest("version = 4\n"), got['cargo_lock_sha256']
  end

  def test_release_manifest_and_host_tool_verify_sha256_and_version
    tar_path = File.join(@dir, 'cli.tar.gz')
    fake_cli = "#!/bin/sh\necho 'hypr 0.2.0-beta.5'\n"
    build_tar_gz(tar_path, [['Contents/MacOS/hypr', fake_cli, 0o755], ['Contents/Frameworks/libtest.dylib', 'dy', 0o644]])
    tar_bytes = File.binread(tar_path)
    tar_sha = Digest::SHA256.hexdigest(tar_bytes)

    zip_path = File.join(@dir, 'cli.zip')
    build_zip(zip_path, [['hypr.exe', fake_cli], ['avutil.dll', 'dllbytes']])
    zip_bytes = File.binread(zip_path)
    zip_sha = Digest::SHA256.hexdigest(zip_bytes)

    handler = lambda do |_method, path, _headers, _body|
      case path
      when '/cli.tar.gz' then [200, 'application/gzip', tar_bytes]
      when '/cli.zip' then [200, 'application/zip', zip_bytes]
      else [404, 'text/plain', 'not found']
      end
    end

    with_http_server(handler) do |base|
      manifest_payload = {
        'schema' => 1,
        'version' => '0.2.0-beta.5',
        'build' => 10,
        'channel' => 'beta',
        'cli' => {
          'aarch64-apple-darwin' => {
            'url' => "#{base}/cli.tar.gz",
            'sha256' => tar_sha,
            'size' => tar_bytes.bytesize,
            'binary' => 'Contents/MacOS/hypr'
          },
          'x86_64-pc-windows-msvc' => {
            'url' => "#{base}/cli.zip",
            'sha256' => zip_sha,
            'size' => zip_bytes.bytesize,
            'binary' => 'hypr.exe'
          }
        }
      }
      envelope = JSON.generate('payload' => Base64.strict_encode64(JSON.generate(manifest_payload)), 'signature' => 'sig')
      parsed = Central.parse_release_manifest(envelope)
      assert_equal '0.2.0-beta.5', Central.host_version(parsed)

      out_dir = File.join(@dir, 'runner-temp')
      bin = Central.host_tool('aarch64-apple-darwin', out_dir, manifest: parsed, verify_signature: false)
      assert_equal File.realpath(bin), File.realpath(Central.installed_host_tool(out_dir))
      assert File.file?(File.join(File.dirname(bin), '..', 'Frameworks', 'libtest.dylib'))

      # Wrong SHA-256 must fail.
      bad_manifest = JSON.parse(JSON.generate(parsed))
      bad_manifest['cli']['aarch64-apple-darwin']['sha256'] = '0' * 64
      assert_raises(Central::Invalid) { Central.host_tool('aarch64-apple-darwin', out_dir, manifest: bad_manifest, verify_signature: false) }

      # Wrong version reported by CLI must fail.
      wrong_ver = JSON.parse(JSON.generate(parsed))
      wrong_ver['version'] = '0.2.0-beta.6'
      assert_raises(Central::Invalid) { Central.host_tool('aarch64-apple-darwin', out_dir, manifest: wrong_ver, verify_signature: false) }

      # Pure-Ruby ZIP extraction works cleanly and unpacks DLLs beside hypr.exe.
      zip_out = File.join(@dir, 'win-extract')
      Dir.mkdir(zip_out)
      Central.extract_zip(zip_path, zip_out)
      assert_equal fake_cli, File.binread(File.join(zip_out, 'hypr.exe'))
      assert_equal 'dllbytes', File.binread(File.join(zip_out, 'avutil.dll'))
    end
  end

  def test_archive_checks_exact_target_members_and_recovers_same_bytes
    target = @candidate['targets'][0]
    root = File.join(@dir, 'in')
    Dir.mkdir(root)
    manifest = {
      'package' => { 'publisher' => 'music', 'name' => 'hyprzero-rudiment-orbit' },
      'version' => '1.0.0',
      'artifacts' => { target => { 'file' => 'rudiment.dylib', 'bytes' => 4 } }
    }
    File.binwrite(File.join(root, 'rudiment.dylib'), 'data')
    File.write(File.join(root, 'rudiment.json'), JSON.generate(manifest))
    native = @candidate.merge('cargo_lock_sha256' => 'digest')
    tar = File.join(@dir, 'package.tar.gz')
    Central::Archive.pack(root, tar, native, target)
    dest = File.join(@dir, 'out')
    Central::Archive.unpack(tar, dest, native, target)
    assert_equal 'data', File.binread(File.join(dest, 'rudiment.dylib'))
    assert_raises(Central::Invalid) { Central::Archive.check(dest, native, 'x86_64-pc-windows-msvc') }
    File.write(File.join(dest, 'extra'), 'data')
    assert_raises(Central::Invalid) { Central::Archive.check(dest, native, target) }
  end

  def test_input_rules
    %w[../x /x x//y x/ ./A].each { |p| assert_raises(Central::Invalid) { Central.path(p) } }
    assert_raises(Central::Invalid) { Central.json('{"a":1,"a":2}') }
    assert_raises(Central::Invalid) { Central.json('{"store":{"contributors":[1],"contributors":[2]}}') }
    %w[0.1 01.1.0 0.1.0-01].each { |v| assert_raises(Central::Invalid) { Central.semver(v) } }
    assert_raises(Central::Invalid) { Central.submit(@source_req.merge('extra' => 1)) }
    assert_raises(Central::Invalid) { Central.submit(@source_req.merge('event' => 'pull_request')) }
  end

  def test_package_id_rejects_dots_and_invalid_publishers
    assert_equal 'hyprzero/hyprzero-rudiment-dj', Central.valid_package_id!('hyprzero/hyprzero-rudiment-dj')
    assert_equal 'alice-dev/hyprzero-rudiment-my_tool-2', Central.valid_package_id!('alice-dev/hyprzero-rudiment-my_tool-2')
    %w[
      app.hyprzero/hyprzero-rudiment-dj
      com.evil/hyprzero-rudiment-foo
      music/hyprzero-rudiment-foo.bar
      music-/hyprzero-rudiment-foo
      music_dev/hyprzero-rudiment-foo
      music/hyprzero-rudiment-
      music/other-tool
    ].each do |bad|
      assert_raises(Central::Invalid, "expected rejection for #{bad}") { Central.valid_package_id!(bad) }
    end
    assert_match Central::SUBMISSION_PATH, 'submissions/hyprzero/hyprzero-rudiment-dj/0.1.0.json'
    refute_match Central::SUBMISSION_PATH, 'submissions/app.hyprzero/hyprzero-rudiment-dj/0.1.0.json'
    refute_match Central::SUBMISSION_PATH, 'submissions/hyprzero/hyprzero-rudiment-a.b/0.1.0.json'
  end

  def test_smoke_calls_hypr_rudiment_check_json_only_on_scanned_archive
    Dir.chdir(@dir) do
      %w[source packages verified submission].each { |dir| Dir.mkdir(dir) }
      target = @candidate.fetch('targets').first
      filename = "package-#{target}.tar.gz"
      archive = File.join('packages', filename)
      manifest = {
        'package' => { 'publisher' => 'music', 'name' => 'hyprzero-rudiment-orbit' },
        'version' => '1.0.0',
        'artifacts' => {},
        'modules' => []
      }
      Central.write_json('source/rudiment.json', manifest)
      Central.write_json('submission/request.json', 'candidate' => @candidate)
      Central::Archive.pack('source', archive, @candidate, target)

      fake_hypr = File.join(@dir, 'fake-hypr')
      File.write(fake_hypr, <<~RUBY)
        #!/usr/bin/env ruby
        raise "bad args \#{ARGV.inspect}" unless ARGV[0] == 'rudiment' && ARGV[1] == 'check' && ARGV[3] == '--json'
        File.binwrite('opened.json', File.binread(File.join(ARGV[2], 'rudiment.json')))
        puts '{"ok":true}'
      RUBY
      File.chmod(0o755, fake_hypr)

      hashes = Central::Archive.hashes('packages', @candidate)
      Central.write_json('verified/hashes.json', hashes)
      capture_io { Central.smoke(target, fake_hypr) }
      assert_equal manifest, Central.json(File.binread('opened.json'))
      File.delete('opened.json')

      Central.write_json('verified/hashes.json', {})
      assert_raises(Central::Invalid) { Central.smoke(target, fake_hypr) }
      Central.write_json('verified/hashes.json', hashes)
      File.open(archive, 'ab') { |f| f.write('changed after scanning') }
      error = assert_raises(Central::Invalid) { Central.smoke(target, fake_hypr) }
      assert_match(/scanned SHA-256/, error.message)
      refute File.exist?('opened.json')
    end
  end

  def test_scanner_findings_block_and_infrastructure_errors_retry
    calls = 0
    assert_raises(Central::Invalid) { Central::Scan.attempt('AV', finding: 1) { calls += 1; 1 } }
    assert_equal 1, calls
    Central::Scan.attempt('AV', finding: 1) { calls += 1; calls == 2 ? 2 : 0 }
    assert_equal 3, calls
  end

  def test_submit_script_requests_oidc_opens_pr_and_polls_until_merged_or_failed
    pr_polls = 0
    mode = :merge
    handler = lambda do |method, path, headers, body|
      if method == 'GET' && path.start_with?('/oidc?')
        return [401, 'application/json', '{}'] unless headers['authorization'] == 'Bearer req-secret'
        return [400, 'application/json', '{}'] unless path.include?('audience=https%3A%2F%2Fapi.hyprzero.app%2Frudiments')

        [200, 'application/json', JSON.generate('value' => 'signed.oidc.jwt')]
      elsif method == 'POST' && path == '/rudiments/submissions'
        parsed = JSON.parse(body)
        return [400, 'application/json', '{}'] unless parsed['token'] == 'signed.oidc.jwt' && parsed['manifest'] == 'rudiment.template.json'

        [201, 'application/json', JSON.generate('pull_request' => 'https://github.com/hyprzero-ai/hyprzero-rudiments/pull/42', 'number' => 42)]
      elsif method == 'GET' && path == '/repos/hyprzero-ai/hyprzero-rudiments/pulls/42'
        pr_polls += 1
        if mode == :merge && pr_polls >= 2
          [200, 'application/json', JSON.generate('state' => 'closed', 'merged' => true, 'head' => { 'sha' => 'a' * 40 })]
        else
          [200, 'application/json', JSON.generate('state' => 'open', 'merged' => false, 'head' => { 'sha' => 'a' * 40 })]
        end
      elsif method == 'GET' && path.start_with?('/repos/hyprzero-ai/hyprzero-rudiments/commits/')
        runs = if mode == :fail
                 [{ 'name' => 'receipt', 'status' => 'completed', 'conclusion' => 'failure' }]
               else
                 [{ 'name' => 'intake', 'status' => 'in_progress', 'conclusion' => nil }]
               end
        [200, 'application/json', JSON.generate('check_runs' => runs)]
      elsif method == 'GET' && path.start_with?('/repos/hyprzero-ai/hyprzero-rudiments/issues/42/comments')
        [200, 'application/json', JSON.generate([
          { 'user' => { 'login' => 'github-actions[bot]' }, 'body' => 'Submission failed at intake: This release needs HyprZero 9.0.0' }
        ])]
      else
        [404, 'application/json', '{}']
      end
    end

    with_http_server(handler) do |base|
      summary = File.join(@dir, 'summary.md')
      env = {
        'MANIFEST' => 'rudiment.template.json',
        'SUBMISSION_API_URL' => "#{base}/rudiments/submissions",
        'OIDC_AUDIENCE' => 'https://api.hyprzero.app/rudiments',
        'GITHUB_API_URL' => base,
        'STORE_REPOSITORY' => 'hyprzero-ai/hyprzero-rudiments',
        'ACTIONS_ID_TOKEN_REQUEST_URL' => "#{base}/oidc?version=2",
        'ACTIONS_ID_TOKEN_REQUEST_TOKEN' => 'req-secret',
        'WAIT_TIMEOUT_MINUTES' => '1',
        'POLL_INTERVAL_SECONDS' => '0.01'
      }
      saved_summary = ENV['GITHUB_STEP_SUMMARY']
      begin
        ENV['GITHUB_STEP_SUMMARY'] = summary
        capture_io { assert StoreSubmit.run(env) }
        assert_includes File.read(summary), 'https://github.com/hyprzero-ai/hyprzero-rudiments/pull/42'
        assert_includes File.read(summary), 'Published'

        mode = :fail
        pr_polls = 0
        err = assert_raises(StoreSubmit::Failed) { capture_io { StoreSubmit.run(env) } }
        assert_includes err.message, 'This release needs HyprZero 9.0.0'
      ensure
        ENV['GITHUB_STEP_SUMMARY'] = saved_summary
      end
    end
  end

  def test_package_status_delist_relist_block_and_delete_releases
    accept
    id = @candidate['id']
    original_index_entry = {
      'name' => 'Orbit',
      'latest' => '1.0.0',
      'contributors' => [41, 73],
      'versions' => {
        '1.0.0' => {
          'name' => 'Orbit',
          'min_hypr' => '0.2.0-beta.5',
          'platforms' => { 'aarch64-apple-darwin' => { 'url' => 'https://example.invalid/a.tar.gz', 'sha256' => 'a' * 64, 'bytes' => 12 } }
        }
      }
    }
    ordered = { id => original_index_entry }
    original_rev = Digest::SHA256.hexdigest(JSON.generate(ordered))
    Central.write_json(File.join(@dir, 'index.json'), 'schema' => 1, 'revision' => original_rev, 'packages' => ordered)

    # Delist removes from index.json but preserves reservation and archived entry.
    res = Central::PackageStatus.apply(@dir, package_id: id, status: 'delisted', reason: 'Author request', actor: 'admin', now: '2026-12-06T12:00:00Z')
    assert_equal 'delisted', res['status']
    refute res['in_index']
    assert_empty Central.json(File.binread(File.join(@dir, 'index.json'))).fetch('packages')
    reg = @registry.entry(@candidate)
    assert_equal 'delisted', reg['status']
    assert_equal 'Author request', reg['status_reason']
    assert_equal [41, 73], reg['contributors']
    assert_equal original_index_entry, reg['archived_index']

    # Relist restores exact entry and revision.
    res = Central::PackageStatus.apply(@dir, package_id: id, status: 'listed', actor: 'admin', now: '2026-12-06T12:05:00Z')
    assert_equal 'listed', res['status']
    assert res['in_index']
    restored_index = Central.json(File.binread(File.join(@dir, 'index.json')))
    assert_equal original_rev, restored_index['revision']
    assert_equal original_index_entry, restored_index.dig('packages', id)
    assert_nil @registry.entry(@candidate)['archived_index']

    # Block hides from Store and rejects new version submissions in preflight.
    Central::PackageStatus.apply(@dir, package_id: id, status: 'blocked', reason: 'Policy violation', actor: 'admin')
    assert_empty Central.json(File.binread(File.join(@dir, 'index.json'))).fetch('packages')
    next_ver = @candidate.merge('version' => '1.0.1', 'pr' => 4)
    err = assert_raises(Central::Invalid) { @registry.authorize(next_ver, 41, @proof) }
    assert_includes err.message, 'blocked'
    assert_includes err.message, 'Policy violation'

    # Delisted (not blocked) allows an authorized contributor to publish a newer version, which re-lists it.
    Central::PackageStatus.apply(@dir, package_id: id, status: 'delisted', reason: 'Buggy 1.0.0', actor: 'admin')
    assert_equal :new, @registry.authorize(next_ver, 41, @proof)
    @registry.reserve(next_ver, 41, @proof, { 'archive' => 'def' })
    updated = @registry.entry(@candidate)
    assert_equal 'listed', updated['status']
    assert_nil updated['archived_index']
    assert_nil updated['status_reason']

    # Block with delete_releases removes all version tags and clears archived_index.
    deleted = []
    res = Central::PackageStatus.apply(
      @dir,
      package_id: id,
      status: 'blocked',
      reason: 'Malware',
      delete_releases: true,
      release_deleter: ->(tag) { deleted << tag }
    )
    assert_equal ["rudiments/#{id}/v1.0.0", "rudiments/#{id}/v1.0.1"], deleted
    assert_equal deleted, res['releases_deleted']
    assert_nil @registry.entry(@candidate)['archived_index']
    assert @registry.entry(@candidate)['releases_deleted']

    # Listing after deleted releases unblocks submissions without failing.
    assert_raises(Central::Invalid) do
      Central::PackageStatus.apply(@dir, package_id: id, status: 'listed', delete_releases: true)
    end
    res = Central::PackageStatus.apply(@dir, package_id: id, status: 'listed')
    assert_equal 'listed', res['status']
    refute res['in_index']
    assert_equal :new, @registry.authorize(@candidate.merge('version' => '1.0.2', 'pr' => 5), 41, @proof)

    # Validation errors.
    assert_raises(Central::Invalid) { Central::PackageStatus.apply(@dir, package_id: 'bad/id', status: 'delisted') }
    assert_raises(Central::Invalid) { Central::PackageStatus.apply(@dir, package_id: 'music/hyprzero-rudiment-missing', status: 'delisted') }
    assert_raises(Central::Invalid) { Central::PackageStatus.apply(@dir, package_id: id, status: 'unknown') }
  end

  def test_publisher_must_match_repo_owner_or_reserved_list
    Central.write_json(
      File.join(@dir, 'publishers.json'),
      'hyprzero' => { 'github_owners' => ['hyprzero-ai'], 'official' => true }
    )

    spoofed = @candidate.merge(
      'id' => 'microsoft/hyprzero-rudiment-evil',
      'source' => @source_req.merge('repository' => 'attacker/hyprzero-rudiment-evil')
    )
    err = assert_raises(Central::Invalid) { @registry.authorize(spoofed, 41, @proof) }
    assert_includes err.message, 'must match the GitHub repository owner'

    reserved_spoof = @candidate.merge(
      'id' => 'hyprzero/hyprzero-rudiment-fake',
      'source' => @source_req.merge('repository' => 'hyprzero/hyprzero-rudiment-fake')
    )
    err = assert_raises(Central::Invalid) { @registry.authorize(reserved_spoof, 41, @proof) }
    assert_includes err.message, 'is reserved'

    official = @candidate.merge(
      'id' => 'hyprzero/hyprzero-rudiment-dj',
      'source' => @source_req.merge('repository' => 'HyprZero-AI/hyprzero-rudiment-dj')
    )
    assert_equal :new, @registry.authorize(official, 41, @proof)

    case_match = @candidate.merge(
      'source' => @source_req.merge('repository' => 'Music/hyprzero-rudiment-orbit')
    )
    assert_equal :new, @registry.authorize(case_match, 41, @proof)
  end

  def test_extract_tar_gz_skips_pax_extended_headers
    archive = File.join(@dir, "pax.tar.gz")
    tar = File.join(@dir, "pax.tar")
    File.open(tar, "wb") do |io|
      pax_body = "28 mtime=1765070000.123456\n"
      pax_header = Gem::Package::TarHeader.new(
        name: "././@PaxHeader", mode: 0o644, size: pax_body.bytesize, prefix: "", typeflag: "x"
      )
      io.write(pax_header.to_s)
      io.write(pax_body)
      io.write(0.chr * ((512 - (pax_body.bytesize % 512)) % 512))

      payload = "#!/bin/sh\necho hi\n"
      file_header = Gem::Package::TarHeader.new(
        name: "Contents/MacOS/hypr", mode: 0o755, size: payload.bytesize, prefix: "", typeflag: "0"
      )
      io.write(file_header.to_s)
      io.write(payload)
      io.write(0.chr * ((512 - (payload.bytesize % 512)) % 512))
      io.write(0.chr * 1024)
    end
    Zlib::GzipWriter.open(archive) { |gz| File.open(tar, "rb") { |f| IO.copy_stream(f, gz) } }

    dest = File.join(@dir, "out")
    FileUtils.mkdir_p(dest)
    Central.extract_tar_gz(archive, dest)
    extracted = File.join(dest, "Contents/MacOS/hypr")
    assert File.file?(extracted)
    assert_equal "#!/bin/sh\necho hi\n", File.binread(extracted)
    refute File.exist?(File.join(dest, "@PaxHeader"))
  end
end
