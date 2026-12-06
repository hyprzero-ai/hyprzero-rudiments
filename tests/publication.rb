# frozen_string_literal: true
require_relative '../scripts/publish'

class PublicationTest < Minitest::Test
  class LocalPublisher < Central::Publisher
    attr_reader :uploads
    attr_accessor :outage
    def initialize(catalog)
      @catalog = catalog
      @uploads = []
    end
    def update(_title)
      yield @catalog
    end
    def release(record, dir)
      raise Central::Invalid, 'GitHub unavailable' if outage
      @uploads << Central::Archive.hashes(dir, record)
      @uploads.last.to_h do |name, digest|
        [name, {'url'=>"https://example.invalid/#{name}", 'sha256'=>digest}]
      end
    end
  end

  def test_exact_bytes_publication_order_and_recovery
    saved = ENV['GITHUB_EVENT_PATH'], ENV['GITHUB_RUN_ID']
    Dir.mktmpdir do |temp|
      Dir.chdir(temp) do
        %w[submission verified packages catalog].each { |p| Dir.mkdir(p) }
        Central.write_json('catalog/index.json', 'schema'=>1,'packages'=>{})
        Central.write_json('event.json', 'issue'=>{'number'=>1})
        ENV['GITHUB_EVENT_PATH'], ENV['GITHUB_RUN_ID'] = File.realpath('event.json'), '10'
        cover = 'verified cover bytes'
        digest = Digest::SHA256.hexdigest(cover)
        image = {'asset'=>"#{digest}.png", 'sha256'=>digest, 'alt'=>'Panel'}
        Dir.mkdir('submission/card-assets')
        media = File.join('submission/card-assets',image['asset'])
        File.binwrite(media, cover)
        candidate = {'id'=>'studio/hyprzero-rudiment-orbit','version'=>'1.0.0','name'=>'Orbit','issue'=>1,'contributors'=>[14],
                     'repository_id'=>111, 'targets'=>['aarch64-apple-darwin'],'min_hypr'=>'0.2.0-beta.2',
                     'source'=>{'commit'=>'a'*40}, 'listing'=>{'cover'=>image,'screenshots'=>[image]}}
        proof = {'event'=>'workflow_dispatch','status'=>'completed','conclusion'=>'success','repository'=>{'id'=>111},
                 'actor'=>{'id'=>14},'head_sha'=>'a'*40}
        Central.write_json('submission/request.json','candidate'=>candidate,'actor'=>14,'proof'=>proof)
        file = 'packages/package-aarch64-apple-darwin.tar.gz'
        File.binwrite(file,'original verified bytes')
        signed = Central::Archive.hashes('packages',candidate)
        Central.write_json('verified/hashes.json',signed)
        publisher = LocalPublisher.new(File.realpath('catalog'))
        File.binwrite(file,'other bytes')
        assert_raises(Central::Invalid) { publisher.publish }
        assert_empty publisher.uploads
        assert_nil Central::Registry.new('catalog').entry(candidate)
        File.binwrite(file,'original verified bytes')
        File.binwrite(media,'altered image')
        assert_raises(Central::Invalid) { publisher.publish }
        assert_nil Central::Registry.new('catalog').entry(candidate)
        File.binwrite(media, cover)
        publisher.outage = true
        assert_raises(Central::Invalid) { publisher.publish }
        assert_empty Central.json(File.binread('catalog/index.json')).fetch('packages')
        assert_equal signed,Central::Registry.new('catalog').entry(candidate).dig('versions','1.0.0','assets')
        publisher.outage = false
        publisher.publish
        assert_equal [signed],publisher.uploads
        entry = Central.json(File.binread('catalog/index.json')).fetch('packages').fetch(candidate['id'])
        assert_equal '1.0.0',entry['latest']
        assert_equal signed.fetch(File.basename(file)),entry.dig('versions','1.0.0','platforms','aarch64-apple-darwin','sha256')
        public_image = entry.dig('versions','1.0.0','listing','cover')
        assert_equal "https://example.invalid/#{image['asset']}",public_image['url']
        assert_equal public_image,entry.dig('versions','1.0.0','listing','screenshots',0)
        assert_equal 'Panel',public_image['alt']
      end
    end
  ensure
    ENV['GITHUB_EVENT_PATH'], ENV['GITHUB_RUN_ID'] = saved
  end
end
