# frozen_string_literal: true

require_relative 'archive'
require 'securerandom'

module Central
  # Runs on a fresh runner after all platform smoke tests and scanners succeeded.
  # Its only checkout is Central. Package archives remain opaque here.
  class Publisher
    def initialize
      @repo = ENV.fetch('GITHUB_REPOSITORY')
      raise Invalid, 'Wrong registry repository' unless @repo == STORE
      @base = JSON.parse(File.binread(ENV.fetch('GITHUB_EVENT_PATH'))).fetch('repository').fetch('default_branch')
    end

    def publish
      request = Central.json(File.binread('submission/request.json'))
      c, actor, proof = request.values_at('candidate', 'actor', 'proof')
      raise Invalid, 'Wrong issue number' unless c.fetch('issue') == JSON.parse(File.binread(ENV.fetch('GITHUB_EVENT_PATH'))).dig('issue','number')
      scanned = Central.json(File.binread('verified/hashes.json'))
      raise Invalid, 'Downloaded bytes differ from the scanned files' unless Archive.hashes('packages', c) == scanned
      record = nil
      update("Accept #{c['id']} #{c['version']}") do |dir|
        registry = Registry.new(dir)
        if registry.authorize(c, actor, proof) == :resume
          record = registry.entry(c).fetch('versions').fetch(c['version'])
        else
          record = registry.reserve(c.merge('build_run'=>Integer(ENV.fetch('GITHUB_RUN_ID'))), actor, proof, scanned)
        end
      end

      Dir.mktmpdir do |tmp|
        assets = File.expand_path('packages')
        if scanned != record.fetch('assets')
          # A retry may rebuild different bytes. Recover the already accepted originals.
          assets = tmp
          c.fetch('targets').each do |t|
            Central.cmd('gh','run','download',record.fetch('build_run').to_s,'--repo',@repo,'--name',"build-#{t}",'--dir',assets)
          end
          raise Invalid, 'Accepted artifacts could not be recovered' unless Archive.hashes(assets, c) == record['assets']
        end
        urls = release(record, assets)
        platforms = c.fetch('targets').to_h { |target| [target, urls.fetch("package-#{target}.tar.gz")] }
        listing = c.fetch('listing').to_h
        image_url = ->(image) { urls.fetch(image.fetch('asset')).merge('alt' => image.fetch('alt')) }
        listing['cover'] = image_url.call(listing['cover']) if listing['cover']
        listing['screenshots'] = listing.fetch('screenshots', []).map(&image_url)
        update("Index #{c['id']} #{c['version']}") do |dir|
          registry = Registry.new(dir).entry(c).fetch('versions')
          packages = JSON.parse(File.binread(File.join(dir,'index.json'))).fetch('packages')
          existing = packages.fetch(c['id'], {}).fetch('versions', {})
          existing[c['version']] = { 'name'=>c['name'], 'min_hypr'=>c['min_hypr'], 'source'=>c['source'].merge('repository_id'=>c['repository_id']),
                                    'listing'=>listing, 'contributors'=>c['contributors'], 'platforms'=>platforms }
          # Publication retries can complete out of order. Use the latest indexed acceptance.
          accepted = registry.keys.select { |version| existing.key?(version) }
          latest = accepted.reverse.max_by { |version| Central.precedence(version) }
          packages[c['id']] = { 'name'=>existing.fetch(latest)['name'], 'latest'=>latest,
                                'contributors'=>existing.fetch(accepted.last)['contributors'], 'versions'=>existing }
          ordered = packages.sort.to_h
          revision = Digest::SHA256.hexdigest(JSON.generate(ordered))
          Central.write_json(File.join(dir,'index.json'), 'schema'=>1, 'revision'=>revision, 'packages'=>ordered)
        end
      end
    end

    def release(record, dir)
      tag = "rudiments/#{record['id']}/v#{record['version']}"
      releases = "repos/#{@repo}/releases"
      begin
        item = Central.api("#{releases}/tags/#{URI.encode_www_form_component(tag)}")
      rescue Invalid => e
        raise unless e.message.include?('404')
        # GitHub's by-tag endpoint returns published releases. Drafts are
        # visible by their release ID to the writer, including on a retry.
        pages = JSON.parse(Central.cmd('gh','api','--paginate','--slurp',"#{releases}?per_page=100"))
        item = pages.flatten(1).find { |r| r['draft'] && r['tag_name'] == tag }
        item ||= Central.api(releases, method:'POST', data:{'tag_name'=>tag,'target_commitish'=>@base,
                   'draft'=>true,'name'=>"#{record['name']} #{record['version']}",'body'=>"Source commit #{record.dig('source','commit')}"})
      end
      path = "#{releases}/#{Integer(item.fetch('id'))}"
      get = -> { Central.api(path) }
      expected = record.fetch('assets')
      check = lambda do |assets|
        assets.each do |asset|
          raise Invalid, 'Unexpected release asset or incorrect digest' unless
            expected.key?(asset['name']) && asset['digest'] == "sha256:#{expected.fetch(asset['name'])}"
        end
      end
      check.call(item.fetch('assets'))
      missing = expected.keys - item['assets'].map { |a| a.fetch('name') }
      raise Invalid, 'Published release has missing assets' unless missing.empty? || item['draft']
      missing.each do |name|
        folder = name.start_with?('package-') ? dir : 'submission/card-assets'
        Central.cmd('gh','release','upload',tag,File.join(folder,name),'--repo',@repo)
      end
      item = get.call
      check.call(item.fetch('assets'))
      raise Invalid, 'The release is missing verified files' unless item['assets'].size == expected.size
      Central.api(path,method:'PATCH',data:{'draft'=>false}) if item['draft']
      item = get.call
      raise Invalid, 'Release is still a draft' if item.fetch('draft')
      check.call(item.fetch('assets'))
      item.fetch('assets').to_h do |asset|
        name = asset.fetch('name')
        [name, { 'url'=>asset.fetch('browser_download_url'), 'sha256'=>expected.fetch(name), 'bytes'=>asset.fetch('size') }]
      end
    end

    # Re-read the current registry before every merge. The bot opens and merges
    # its own data-only PR; author code never receives this token.
    def update(title)
      8.times do |attempt|
        retry_merge = false
        Dir.mktmpdir do |dir|
          Central.cmd('git','clone','--quiet','--depth=1','--branch',@base,"https://github.com/#{@repo}.git",dir)
          yield dir
          return if Central.cmd('git','status','--porcelain',dir:dir).empty?
          Central.cmd('git','add','--all',dir:dir)
          Central.cmd('git','-c','user.name=Rudiments Central','-c','user.email=41898282+github-actions[bot]@users.noreply.github.com','commit','--quiet','-m',title,dir:dir)
          head = Central.cmd('git','rev-parse','HEAD',dir:dir).strip
          branch = "central/#{ENV.fetch('GITHUB_RUN_ID')}-#{SecureRandom.hex(5)}"
          Central.cmd('git','push','--quiet','origin',"HEAD:refs/heads/#{branch}", dir:dir)
          pr = nil
          begin
            pr = Central.api("repos/#{@repo}/pulls", method:'POST', data:{'head'=>branch,'base'=>@base,'title'=>title,'body'=>'All required Store checks passed.'})
            pr_path = "repos/#{@repo}/pulls/#{pr.fetch('number')}"
            # GitHub computes mergeability asynchronously after opening a PR.
            12.times do
              state = Central.api(pr_path)['mergeable']
              break if state == true
              raise Invalid, '409: registry changed during validation' if state == false
              sleep 1
            end
            merged = Central.api("#{pr_path}/merge",method:'PUT',data:{'sha'=>head,'merge_method'=>'squash'})
            raise Invalid, 'GitHub did not merge the registry update' unless merged['merged']
          rescue Invalid => e
            raise unless attempt < 7 && (e.message.include?('409') || e.message.include?('405'))
            retry_merge = true
          ensure
            if retry_merge && pr
              Central.api("repos/#{@repo}/pulls/#{pr['number']}",method:'PATCH',data:{'state'=>'closed'})
            end
            Central.cmd('git','push','--quiet','origin',"--delete",branch,dir:dir)
          end
        end
        return unless retry_merge
        sleep(attempt + 1)
      end
      raise Invalid, 'Could not merge the registry update'
    end
  end
end
