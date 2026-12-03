#!/usr/bin/env ruby
# frozen_string_literal: true
require_relative 'archive'
require 'base64'
require 'shellwords'

module Central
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

  def self.prepare
    fields = submit('repository'=>ENV.fetch('GITHUB_REPOSITORY'), 'commit'=>ENV.fetch('GITHUB_SHA'),
                    'manifest'=>ENV.fetch('MANIFEST'), 'run_id'=>Integer(ENV.fetch('GITHUB_RUN_ID')))
    url = "https://github.com/#{STORE}/issues/new?" + URI.encode_www_form(
      'title'=>'Submit Rudiment', 'body'=>JSON.pretty_generate(fields))
    File.open(ENV.fetch('GITHUB_STEP_SUMMARY'), 'a') { |f| f.puts "[**Submit to Rudiments Store**](#{url})" }
  end

  def self.preflight
    event = json(File.binread(ENV.fetch('GITHUB_EVENT_PATH')))
    issue = event.fetch('issue')
    request = submit(json(issue.fetch('body')))
    actor = issue.fetch('user').fetch('id')
    repo = api("repos/#{request['repository']}")
    raise Invalid, 'The source must be a public repository' if repo.fetch('private')
    with_source(request) do |source|
      candidate = source.candidate(scan_dir: 'submission/card-assets').merge('issue'=>issue.fetch('number'), 'repository_id'=>repo.fetch('id'))
      state = Registry.new('.')
      proof = api("repos/#{request['repository']}/actions/runs/#{request['run_id']}") unless state.entry(candidate)
      state.authorize(candidate, actor, proof)
      FileUtils.mkdir_p('submission')
      write_json('submission/request.json', { 'candidate'=>candidate, 'actor'=>actor, 'proof'=>proof })
      if candidate['cargo_lock_sha256']
        File.binwrite('submission/Cargo.lock', source.read(source.sibling('Cargo.lock')))
      end
      matrix = candidate['targets'].map { |t| { 'target'=>t, 'runner'=>RUNNERS.fetch(t) } }
      File.open(ENV.fetch('GITHUB_OUTPUT'), 'a') do |f|
        f.puts "matrix=#{JSON.generate('include'=>matrix)}", "native=#{!candidate['cargo_lock_sha256'].nil?}"
      end
    end
  end

  def self.request
    json(File.binread('submission/request.json')).fetch('candidate')
  end

  def self.host_tool(target, folder)
    raise Invalid, 'Unsupported target' unless RUNNERS.key?(target)
    exe = "hypr-rudiment-ci#{target.include?('windows') ? '.exe' : ''}"
    name = "#{exe}.#{target}"
    tag = "host-tools-v#{HOST_VERSION}"
    release = api("repos/#{STORE}/releases/tags/#{tag}")
    asset = release.fetch('assets').find { |v| v['name'] == name } || (raise Invalid, "Missing official host tool #{name} in #{tag}")
    cmd('gh', 'release', 'download', tag, '--repo', STORE, '--pattern', name, '--dir', folder)
    path = File.expand_path(File.join(folder, name))
    raise Invalid, 'Official host tool digest mismatch' unless asset.fetch('digest') == "sha256:#{Digest::SHA256.file(path).hexdigest}"
    final = File.expand_path(File.join(folder, exe))
    File.rename(path, final)
    File.chmod(0o755, final)
    raise Invalid, 'Incorrect host tool version' unless cmd(final, '--version').strip == HOST_VERSION
    final
  end

  def self.build(target, host)
    candidate = request
    source = candidate.fetch('source')
    Dir.mktmpdir do |dir|
      repo = File.join(dir, 'source')
      cmd('git', 'init', '--quiet', repo)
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
      # The public host tests and compiles the package with the lockfile pre-fetched.
      cmd(host, 'build', root, dest, env: { 'CARGO_NET_OFFLINE'=>'true' })
      if candidate['cargo_lock_sha256']
        raise Invalid, 'Build changed the scanned Cargo.lock' unless Digest::SHA256.file(File.join(root,'Cargo.lock')).hexdigest == candidate['cargo_lock_sha256']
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
      puts cmd(host, 'smoke', root)
    end
  end

  def self.main(args)
    case args
    when ['prepare'] then prepare
    when ['preflight'] then preflight
    when ['publish'] then require_relative 'publish'; Central::Publisher.new.publish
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
      tool = File.join(ENV.fetch('RUNNER_TEMP'), "hypr-rudiment-ci#{target.include?('windows') ? '.exe' : ''}")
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
    warn e.message
    if ENV['GITHUB_STEP_SUMMARY']
      message = e.message.to_s.gsub(/[[:cntrl:]]/, ' ')[0, 800]
      File.open(ENV['GITHUB_STEP_SUMMARY'], 'a') { |f| f.puts "Submission failed. #{message.gsub('<', '&lt;').gsub('>', '&gt;')}" }
    end
    exit 1
  end
end
