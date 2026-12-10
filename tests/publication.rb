# frozen_string_literal: true

require_relative '../scripts/publish'

class PublicationTest < Minitest::Test
  class LocalPublisher < Central::Publisher
    attr_reader :uploads, :merged, :closed_superseded
    attr_accessor :outage

    def initialize(catalog, pr_number: 1, pr_branch: 'submissions/studio/hyprzero-rudiment-orbit/1.0.0-10')
      @catalog = catalog
      @pr_number = pr_number
      @pr_branch = pr_branch
      @uploads = []
      @merged = false
      @closed_superseded = false
    end

    def update(_title, merge: false)
      yield @catalog
      @merged = true if merge
    end

    def close_superseded_prs(_candidate)
      @closed_superseded = true
    end

    def release(record, dir)
      raise Central::Invalid, 'GitHub unavailable' if outage

      @uploads << Central::Archive.hashes(dir, record)
      @uploads.last.to_h do |name, digest|
        [name, { 'url' => "https://example.invalid/#{name}", 'sha256' => digest }]
      end
    end
  end

  def test_exact_bytes_publication_order_and_recovery
    saved = [ENV['GITHUB_EVENT_PATH'], ENV['GITHUB_RUN_ID']]
    Dir.mktmpdir do |temp|
      Dir.chdir(temp) do
        %w[submission verified packages catalog].each { |p| Dir.mkdir(p) }
        Central.write_json('catalog/index.json', 'schema' => 1, 'packages' => {})
        Central.write_json('catalog/publishers.json', 'studio' => { 'github_owners' => ['studio'], 'official' => true })
        pr_branch = 'submissions/studio/hyprzero-rudiment-orbit/1.0.0-10'
        Central.write_json(
          'event.json',
          'repository' => { 'default_branch' => 'main' },
          'pull_request' => { 'number' => 1, 'head' => { 'ref' => pr_branch } }
        )
        ENV['GITHUB_EVENT_PATH'] = File.realpath('event.json')
        ENV['GITHUB_RUN_ID'] = '10'

        cover = 'verified cover bytes'
        digest = Digest::SHA256.hexdigest(cover)
        image = { 'asset' => "#{digest}.png", 'sha256' => digest, 'alt' => 'Panel' }
        Dir.mkdir('submission/card-assets')
        media = File.join('submission/card-assets', image['asset'])
        File.binwrite(media, cover)

        source = {
          'repository' => 'studio/hyprzero-rudiment-orbit',
          'repository_id' => 111,
          'commit' => 'a' * 40,
          'manifest' => 'rudiment.template.json',
          'run_id' => 10,
          'actor_id' => 14,
          'event' => 'workflow_dispatch'
        }
        candidate = {
          'id' => 'studio/hyprzero-rudiment-orbit',
          'version' => '1.0.0',
          'name' => 'Orbit',
          'pr' => 1,
          'pr_branch' => pr_branch,
          'pr_file' => 'submissions/studio/hyprzero-rudiment-orbit/1.0.0.json',
          'contributors' => [14],
          'repository_id' => 111,
          'targets' => ['aarch64-apple-darwin'],
          'min_hypr' => '0.2.0-beta.5',
          'sdk' => { 'major' => 2, 'minor' => 0 },
          'source' => source,
          'listing' => { 'cover' => image, 'screenshots' => [image] }
        }
        proof = {
          'id' => 10,
          'event' => 'workflow_dispatch',
          'status' => 'in_progress',
          'conclusion' => nil,
          'path' => '.github/workflows/submit-to-store.yml',
          'repository' => { 'id' => 111 },
          'actor' => { 'id' => 14 },
          'head_sha' => 'a' * 40
        }
        Central.write_json('submission/request.json', 'candidate' => candidate, 'actor' => 14, 'proof' => proof)
        file = 'packages/package-aarch64-apple-darwin.tar.gz'
        File.binwrite(file, 'original verified bytes')
        signed = Central::Archive.hashes('packages', candidate)
        Central.write_json('verified/hashes.json', signed)

        publisher = LocalPublisher.new(File.realpath('catalog'), pr_number: 1, pr_branch: pr_branch)
        File.binwrite(file, 'other bytes')
        assert_raises(Central::Invalid) { publisher.publish }
        assert_empty publisher.uploads
        assert_nil Central::Registry.new('catalog').entry(candidate)

        File.binwrite(file, 'original verified bytes')
        File.binwrite(media, 'altered image')
        assert_raises(Central::Invalid) { publisher.publish }
        assert_nil Central::Registry.new('catalog').entry(candidate)

        File.binwrite(media, cover)
        publisher.outage = true
        assert_raises(Central::Invalid) { publisher.publish }
        assert_empty Central.json(File.binread('catalog/index.json')).fetch('packages')
        assert_equal signed, Central::Registry.new('catalog').entry(candidate).dig('versions', '1.0.0', 'assets')
        refute publisher.merged

        publisher.outage = false
        other = { 'name' => 'Other', 'latest' => '0.1.0', 'contributors' => [9], 'versions' => {} }
        Central.write_json('catalog/index.json', 'schema' => 1, 'packages' => { 'other/hyprzero-rudiment-x' => other })
        publisher.publish
        assert publisher.merged
        assert publisher.closed_superseded
        assert_equal [signed], publisher.uploads
        entry = Central.json(File.binread('catalog/index.json')).fetch('packages').fetch(candidate['id'])
        assert_equal '1.0.0', entry['latest']
        assert_equal true, entry['official']
        assert_equal({ 'major' => 2, 'minor' => 0 }, entry.dig('versions', '1.0.0', 'sdk'))
        packages = Central.json(File.binread('catalog/index.json')).fetch('packages')
        assert_equal false, packages.dig('other/hyprzero-rudiment-x', 'official')
        assert_equal signed.fetch(File.basename(file)), entry.dig('versions', '1.0.0', 'platforms', 'aarch64-apple-darwin', 'sha256')
        public_image = entry.dig('versions', '1.0.0', 'listing', 'cover')
        assert_equal "https://example.invalid/#{image['asset']}", public_image['url']
        assert_equal public_image, entry.dig('versions', '1.0.0', 'listing', 'screenshots', 0)
        assert_equal 'Panel', public_image['alt']
      end
    end
  ensure
    ENV['GITHUB_EVENT_PATH'], ENV['GITHUB_RUN_ID'] = saved
  end
end
