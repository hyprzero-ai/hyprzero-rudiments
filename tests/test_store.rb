# frozen_string_literal: true
require 'minitest/autorun'
require_relative '../scripts/store'
require_relative '../scripts/scan'
require_relative 'publication'

class StoreTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir
    @candidate = { 'id'=>'music/hyprzero-rudiment-orbit', 'version'=>'1.0.0', 'contributors'=>[41,73],
                   'repository_id'=>18, 'issue'=>3, 'targets'=>['aarch64-apple-darwin'],
                   'source'=>{'repository'=>'first/source','commit'=>'a'*40,'manifest'=>'rudiment.template.json','run_id'=>93} }
    @proof = { 'event'=>'workflow_dispatch','status'=>'completed','conclusion'=>'success',
               'repository'=>{'id'=>18},'actor'=>{'id'=>41},'head_sha'=>'a'*40 }
    @registry = Central::Registry.new(@dir)
  end
  def teardown
    FileUtils.remove_entry(@dir)
  end
  def accept
    @registry.reserve(@candidate,41,@proof,{'archive'=>'abc'})
  end
  def test_first_submit_pins_id_and_requires_source_writer_and_a_listed_account
    assert_raises(Central::Invalid) { @registry.authorize(@candidate,73,@proof) }
    assert_raises(Central::Invalid) { @registry.authorize(@candidate,91,@proof.merge('actor'=>{'id'=>91})) }
    %w[event head_sha conclusion].each { |key| assert_raises(Central::Invalid) { @registry.authorize(@candidate,41,@proof.merge(key=>'wrong')) } }
    accept
    assert_equal [41,73], @registry.entry(@candidate)['contributors']
  end
  def test_current_member_can_move_to_another_repo_and_replace_the_list
    accept
    next_version = @candidate.merge('version'=>'1.1.0','issue'=>7,'contributors'=>[91],'repository_id'=>55,
                                    'source'=>@candidate['source'].merge('repository'=>'new/moved','commit'=>'b'*40))
    @registry.reserve(next_version,73,nil,{})
    assert_equal 'first/source',@registry.entry(@candidate).dig('versions','1.0.0','source','repository')
    future = next_version.merge('version'=>'1.2.0','contributors'=>[41])
    assert_raises(Central::Invalid) { @registry.authorize(future,41,nil) }
    assert_equal :new,@registry.authorize(future,91,nil)
  end
  def test_racing_first_claim_and_self_authorization_fail
    rival = @candidate.merge('contributors'=>[99], 'issue'=>9)
    assert_equal :new,@registry.authorize(rival,99,@proof.merge('actor'=>{'id'=>99}))
    accept
    assert_raises(Central::Invalid) { @registry.reserve(rival,99,nil,{}) }
    assert_raises(Central::Invalid) { @registry.reserve(rival.merge('version'=>'2.0.0'),99,nil,{}) }
  end
  def test_only_identical_accepted_submission_can_resume
    accept
    assert_equal :resume,@registry.authorize(@candidate,41,nil)
    assert_raises(Central::Invalid) { @registry.reserve(@candidate,41,nil,{'archive'=>'xyz'}) }
    assert_raises(Central::Invalid) { @registry.authorize(@candidate.merge('issue'=>4),41,nil) }
  end
  def test_exact_source_manifest_card_image_and_lockfile
    repo = File.join(@dir,'repo')
    Central.cmd('git','init','--quiet',repo)
    root = File.join(repo,'effects','orbit')
    FileUtils.mkdir_p(File.join(root,'store'))
    card = {'summary'=>'Orbit','cover'=>{'alt'=>'Knob','path'=>'cover.png'}}
    manifest = {'package'=>{'publisher'=>'music','name'=>'hyprzero-rudiment-orbit'},'version'=>'1.0.0-rc.2+7',
                'name'=>'Orbit','program'=>{'abi'=>1},'modules'=>[],'artifacts'=>{},
                'store'=>{'min_hypr'=>'0.2.0-beta.2','contributors'=>[41],'targets'=>['aarch64-apple-darwin']}}
    File.binwrite(File.join(root,'Cargo.lock'),"version = 4\n")
    File.binwrite(File.join(root,'store','cover.png'),"\x89PNG\r\n\x1a\n".b)
    File.write(File.join(root,'store','listing.json'),JSON.generate(card))
    File.write(File.join(root,'rudiment.template.json'),JSON.generate(manifest))
    Central.cmd('git','add','.',dir:repo)
    Central.cmd('git','-c','user.name=Test','-c','user.email=test@example.invalid','commit','-qm','source',dir:repo)
    sha = Central.cmd('git','rev-parse','HEAD',dir:repo).strip
    req = Central.submit(@candidate['source'].merge('commit'=>sha,'manifest'=>'effects/orbit/rudiment.template.json'))
    File.write(File.join(root,'store','listing.json'),'{}')
    source = Central::Source.new(req,repo)
    scan_dir = File.join(@dir,'card-assets')
    got = source.candidate(scan_dir: scan_dir)
    assert_equal Digest::SHA256.file(File.join(scan_dir,Dir.children(scan_dir).fetch(0))).hexdigest,
                 got.dig('listing','cover','sha256')
    assert_equal '1.0.0-rc.2+7',got['version']
    assert_equal 'Orbit',got.dig('listing','summary')
    assert_equal got.dig('listing','cover','sha256') + '.png',got.dig('listing','cover','asset')
    assert_equal Digest::SHA256.hexdigest("version = 4\n"),got['cargo_lock_sha256']
  end
  def test_archive_checks_exact_target_members_and_recovers_same_bytes
    target = @candidate['targets'][0]
    root = File.join(@dir,'in')
    Dir.mkdir(root)
    manifest = {'package'=>{'publisher'=>'music','name'=>'hyprzero-rudiment-orbit'},'version'=>'1.0.0',
                'artifacts'=>{target=>{'file'=>'rudiment.dylib','bytes'=>4}}}
    File.binwrite(File.join(root,'rudiment.dylib'),'data')
    File.write(File.join(root,'rudiment.json'),JSON.generate(manifest))
    native = @candidate.merge('cargo_lock_sha256'=>'digest')
    tar = File.join(@dir,'package.tar.gz')
    Central::Archive.pack(root,tar,native,target)
    dest=File.join(@dir,'out')
    Central::Archive.unpack(tar,dest,native,target)
    assert_equal 'data',File.binread(File.join(dest,'rudiment.dylib'))
    assert_raises(Central::Invalid) { Central::Archive.check(dest,native,'x86_64-pc-windows-msvc') }
    File.write(File.join(dest,'extra'),'data')
    assert_raises(Central::Invalid) { Central::Archive.check(dest,native,target) }
  end
  def test_input_rules
    %w[../x /x x//y x/ ./A].each { |p| assert_raises(Central::Invalid) { Central.path(p) } }
    assert_raises(Central::Invalid) { Central.json('{"a":1,"a":2}') }
    assert_raises(Central::Invalid) { Central.json('{"store":{"contributors":[1],"contributors":[2]}}') }
    %w[0.1 01.1.0 0.1.0-01].each { |v| assert_raises(Central::Invalid) { Central.semver(v) } }
    assert_raises(Central::Invalid) { Central.submit(@candidate['source'].merge('actor'=>41)) }
  end
  def test_smoke_only_opens_the_scanned_platform_archive
    Dir.chdir(@dir) do
      %w[source packages verified submission].each { |dir| Dir.mkdir(dir) }
      target = @candidate.fetch('targets').first
      filename = "package-#{target}.tar.gz"
      archive = File.join('packages', filename)
      manifest = {'package'=>{'publisher'=>'music', 'name'=>'hyprzero-rudiment-orbit'},
                  'version'=>'1.0.0', 'artifacts'=>{}, 'modules'=>[]}
      Central.write_json('source/rudiment.json', manifest)
      Central.write_json('submission/request.json', 'candidate'=>@candidate)
      Central::Archive.pack('source', archive, @candidate, target)
      # Ruby acts as the test host and records exactly which manifest it opened.
      File.write('smoke', "File.binwrite('opened.json', File.binread(File.join(ARGV.fetch(0), 'rudiment.json')))")
      hashes = Central::Archive.hashes('packages', @candidate)
      Central.write_json('verified/hashes.json', hashes)
      capture_io { Central.smoke(target, RbConfig.ruby) }
      assert_equal manifest, Central.json(File.binread('opened.json'))
      File.delete('opened.json')

      Central.write_json('verified/hashes.json', {})
      assert_raises(Central::Invalid) { Central.smoke(target, RbConfig.ruby) }
      Central.write_json('verified/hashes.json', hashes)
      File.open(archive, 'ab') { |f| f.write('changed after scanning') }
      error = assert_raises(Central::Invalid) { Central.smoke(target, RbConfig.ruby) }
      assert_match(/scanned SHA-256/, error.message)
      refute File.exist?('opened.json')
    end
  end
  def test_scanner_findings_block_and_infrastructure_errors_retry
    calls = 0
    assert_raises(Central::Invalid) { Central::Scan.attempt('AV',finding:1) { calls += 1; 1 } }
    assert_equal 1,calls
    Central::Scan.attempt('AV',finding:1) { calls += 1; calls == 2 ? 2 : 0 }
    assert_equal 3,calls
  end
end
