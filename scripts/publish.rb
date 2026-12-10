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

      event = JSON.parse(File.binread(ENV.fetch('GITHUB_EVENT_PATH')))
      @base = event.fetch('repository').fetch('default_branch')
      pr = event.fetch('pull_request')
      @pr_number = Integer(pr.fetch('number'))
      @pr_branch = pr.dig('head', 'ref').to_s
      @pr_node_id = pr['node_id']
    end

    def publish
      request = Central.json(File.binread('submission/request.json'))
      c, actor, proof = request.values_at('candidate', 'actor', 'proof')
      raise Invalid, 'Wrong pull request number' unless c.fetch('pr') == @pr_number
      raise Invalid, 'Wrong pull request branch' unless c.fetch('pr_branch') == @pr_branch

      scanned = Central.json(File.binread('verified/hashes.json'))
      raise Invalid, 'Downloaded bytes differ from the scanned files' unless Archive.hashes('packages', c) == scanned

      record = nil
      update("Accept #{c['id']} #{c['version']}", merge: false) do |dir|
        registry = Registry.new(dir)
        if registry.authorize(c, actor, proof) == :resume
          record = registry.entry(c).fetch('versions').fetch(c['version'])
        else
          record = registry.reserve(c.merge('build_run' => Integer(ENV.fetch('GITHUB_RUN_ID'))), actor, proof, scanned)
        end
      end

      Dir.mktmpdir do |tmp|
        assets = File.expand_path('packages')
        if scanned != record.fetch('assets')
          # A retry may rebuild different bytes. Recover the already accepted originals.
          assets = tmp
          c.fetch('targets').each do |t|
            Central.cmd('gh', 'run', 'download', record.fetch('build_run').to_s, '--repo', @repo, '--name', "build-#{t}", '--dir', assets)
          end
          raise Invalid, 'Accepted artifacts could not be recovered' unless Archive.hashes(assets, c) == record['assets']
        end
        urls = release(record, assets)
        platforms = c.fetch('targets').to_h { |target| [target, urls.fetch("package-#{target}.tar.gz")] }
        listing = c.fetch('listing').to_h
        image_url = ->(image) { urls.fetch(image.fetch('asset')).merge('alt' => image.fetch('alt')) }
        listing['cover'] = image_url.call(listing['cover']) if listing['cover']
        listing['screenshots'] = listing.fetch('screenshots', []).map(&image_url)

        update("Publish #{c['id']} #{c['version']}", merge: true) do |dir|
          registry = Registry.new(dir)
          if registry.authorize(c, actor, proof) != :resume
            registry.reserve(record, actor, proof, record.fetch('assets'))
          end
          versions_map = registry.entry(c).fetch('versions')
          packages = JSON.parse(File.binread(File.join(dir, 'index.json'))).fetch('packages')
          existing = packages.fetch(c['id'], {}).fetch('versions', {})
          existing[c['version']] = {
            'name' => c['name'],
            'min_hypr' => c['min_hypr'],
            'sdk' => c['sdk'],
            'source' => c['source'].merge('repository_id' => c['repository_id']),
            'listing' => listing,
            'contributors' => c['contributors'],
            'platforms' => platforms
          }
          # Publication retries can complete out of order. Use the latest indexed acceptance.
          accepted = versions_map.keys.select { |version| existing.key?(version) }
          latest = accepted.reverse.max_by { |version| Central.precedence(version) }
          packages[c['id']] = {
            'name' => existing.fetch(latest)['name'],
            'latest' => latest,
            'contributors' => existing.fetch(accepted.last)['contributors'],
            'versions' => existing
          }
          # The official mark follows publishers.json on every publication.
          packages.each { |id, package| package['official'] = registry.official?(id) }
          ordered = packages.sort.to_h
          revision = Digest::SHA256.hexdigest(JSON.generate(ordered))
          Central.write_json(File.join(dir, 'index.json'), 'schema' => 1, 'revision' => revision, 'packages' => ordered)
        end
      end
      close_superseded_prs(c)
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
        pages = JSON.parse(Central.cmd('gh', 'api', '--paginate', '--slurp', "#{releases}?per_page=100"))
        item = pages.flatten(1).find { |r| r['draft'] && r['tag_name'] == tag }
        item ||= Central.api(releases, method: 'POST', data: {
          'tag_name' => tag,
          'target_commitish' => @base,
          'draft' => true,
          'name' => "#{record['name']} #{record['version']}",
          'body' => "Source commit #{record.dig('source', 'commit')}"
        })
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
        Central.cmd('gh', 'release', 'upload', tag, File.join(folder, name), '--repo', @repo)
      end
      item = get.call
      check.call(item.fetch('assets'))
      raise Invalid, 'The release is missing verified files' unless item['assets'].size == expected.size

      Central.api(path, method: 'PATCH', data: { 'draft' => false }) if item['draft']
      item = get.call
      raise Invalid, 'Release is still a draft' if item.fetch('draft')

      check.call(item.fetch('assets'))
      item.fetch('assets').to_h do |asset|
        name = asset.fetch('name')
        [name, { 'url' => asset.fetch('browser_download_url'), 'sha256' => expected.fetch(name), 'bytes' => asset.fetch('size') }]
      end
    end

    # Re-read the current main branch and write the registry/index update on the
    # submission PR branch itself, then merge (or enable auto-merge on) the PR.
    def update(title, merge: false)
      request = Central.json(File.binread('submission/request.json')).fetch('candidate')
      pr_file = Central.path(request.fetch('pr_file'))
      registry_rel = "registry/#{request.fetch('id')}.json"

      8.times do |attempt|
        retry_merge = false
        Dir.mktmpdir do |dir|
          Central.cmd('git', 'clone', '--quiet', '--depth=1', '--branch', @base, "https://github.com/#{@repo}.git", dir)
          Central.cmd('git', 'fetch', '--quiet', '--depth=1', 'origin', @pr_branch, dir: dir)
          pr_head = Central.cmd('git', 'rev-parse', 'FETCH_HEAD', dir: dir).strip

          # Carry the PR's submission file onto the latest main snapshot.
          submission_blob = Central.cmd('git', 'cat-file', 'blob', "#{pr_head}:#{pr_file}", dir: dir)
          submission_dest = File.join(dir, pr_file)
          FileUtils.mkdir_p(File.dirname(submission_dest))
          File.binwrite(submission_dest, submission_blob)

          # If a prior run already reserved this version on the PR branch before a release retry,
          # preserve that reservation so Registry#authorize can resume with its original hashes.
          unless File.file?(File.join(dir, registry_rel)) &&
                 Central.json(File.binread(File.join(dir, registry_rel))).dig('versions', request.fetch('version'))
            begin
              branch_reg = Central.cmd('git', 'cat-file', 'blob', "#{pr_head}:#{registry_rel}", dir: dir)
              parsed = Central.json(branch_reg)
              if parsed.dig('versions', request.fetch('version'), 'pr') == @pr_number
                dest_reg = File.join(dir, registry_rel)
                FileUtils.mkdir_p(File.dirname(dest_reg))
                if File.file?(dest_reg)
                  main_reg = Central.json(File.binread(dest_reg))
                  version = request.fetch('version')
                  unless main_reg.fetch('versions').key?(version)
                    main_reg['versions'][version] = parsed['versions'][version]
                    File.write(dest_reg, JSON.pretty_generate(main_reg) + "\n")
                  end
                else
                  File.binwrite(dest_reg, branch_reg)
                end
              end
            rescue Invalid
              # PR branch has no prior reservation yet.
            end
          end

          yield dir

          Central.cmd('git', 'add', '--all', dir: dir)
          unless Central.cmd('git', 'status', '--porcelain', dir: dir).empty?
            Central.cmd(
              'git',
              '-c', 'user.name=Rudiments Central',
              '-c', 'user.email=41898282+github-actions[bot]@users.noreply.github.com',
              'commit', '--quiet', '-m', title,
              dir: dir
            )
          end
          head = Central.cmd('git', 'rev-parse', 'HEAD', dir: dir).strip
          Central.cmd('git', 'push', '--quiet', "--force-with-lease=refs/heads/#{@pr_branch}:#{pr_head}", 'origin', "HEAD:refs/heads/#{@pr_branch}", dir: dir)
          return unless merge

          begin
            merge_pr(head)
            begin
              Central.cmd('git', 'push', '--quiet', 'origin', '--delete', @pr_branch, dir: dir)
            rescue Invalid
              # Branch may already be auto-deleted on merge.
            end
          rescue Invalid => e
            raise unless attempt < 7 && (e.message.include?('409') || e.message.include?('405'))

            retry_merge = true
          end
        end
        return unless retry_merge

        sleep(attempt + 1)
      end
      raise Invalid, 'Could not merge the submission pull request'
    end

    def merge_pr(head)
      pr_path = "repos/#{@repo}/pulls/#{@pr_number}"
      last_state = nil
      20.times do
        info = Central.api(pr_path)
        return if info['merged']

        if info.dig('head', 'sha') == head
          state = info['mergeable']
          last_state = info['mergeable_state']
          break if state == true && last_state != 'unknown'
          raise Invalid, '409: main changed during validation' if state == false
        end

        sleep 1
      end
      4.times do |i|
        begin
          merged = Central.api("#{pr_path}/merge", method: 'PUT', data: { 'sha' => head, 'merge_method' => 'squash' })
          return if merged['merged']
        rescue Invalid => e
          if e.message.include?('auto-merge') || e.message.include?('Required status check')
            enable_auto_merge
            return
          end
          if e.message.include?('405') && i < 3
            sleep 2
            next
          end
          raise Invalid, "#{e.message} (mergeable_state=#{last_state})"
        end
      end
      raise Invalid, 'GitHub did not merge the submission pull request'
    end

    def enable_auto_merge
      Central.cmd('gh', 'pr', 'merge', @pr_number.to_s, '--repo', @repo, '--auto', '--squash')
    end

    def close_superseded_prs(candidate)
      prefix = "submissions/#{candidate.fetch('id')}/#{candidate.fetch('version')}-"
      open_prs = Central.api("repos/#{@repo}/pulls?state=open&base=#{@base}&per_page=100")
      return unless open_prs.is_a?(Array)

      open_prs.each do |pr|
        number = pr['number']
        next if number == @pr_number || !pr.dig('head', 'ref').to_s.start_with?(prefix)

        Central.api("repos/#{@repo}/issues/#{number}/comments", method: 'POST', data: { 'body' => "Superseded by ##{@pr_number}." })
        Central.api("repos/#{@repo}/pulls/#{number}", method: 'PATCH', data: { 'state' => 'closed' })
      end
    end
  end
end
