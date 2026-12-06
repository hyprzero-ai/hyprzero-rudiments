#!/usr/bin/env ruby
# frozen_string_literal: true

require 'digest'
require 'json'
require 'time'
require 'uri'
require_relative 'catalog'

module Central
  module PackageStatus
    def self.delete_github_release(repo, tag)
      encoded = URI.encode_www_form_component(tag)
      begin
        rel = Central.api("repos/#{repo}/releases/tags/#{encoded}")
        Central.api("repos/#{repo}/releases/#{Integer(rel.fetch('id'))}", method: 'DELETE')
      rescue Invalid => e
        raise unless e.message.include?('404')
      end
      tag_path = tag.split('/').map { |seg| URI.encode_www_form_component(seg) }.join('/')
      begin
        Central.api("repos/#{repo}/git/refs/tags/#{tag_path}", method: 'DELETE')
      rescue Invalid => e
        raise unless e.message.include?('404') || e.message.include?('422')
      end
    end

    def self.apply(root, package_id:, status:, reason: nil, actor: nil, now: Time.now.utc.iso8601, delete_releases: false,
                   repo: STORE, release_deleter: nil)
      id = Central.valid_package_id!(package_id.to_s.strip)
      target_status = status.to_s.strip
      unless PACKAGE_STATUSES.include?(target_status)
        raise Invalid, "Expected status to be one of #{PACKAGE_STATUSES.join(', ')}, got #{target_status.inspect}"
      end
      raise Invalid, 'Cannot delete releases when setting status to listed' if delete_releases && target_status == 'listed'

      registry_path = File.join(root, 'registry', "#{id}.json")
      raise Invalid, "Package #{id} is not registered in registry/" unless File.file?(registry_path)

      index_path = File.join(root, 'index.json')
      raise Invalid, 'Missing index.json' unless File.file?(index_path)

      entry = {}.merge(Central.json(File.binread(registry_path)))
      index_data = Central.json(File.binread(index_path))
      raw_packages = index_data.fetch('packages')
      raise Invalid, 'index.json packages must be an object' unless raw_packages.is_a?(Hash)

      packages = {}.merge(raw_packages)

      trimmed_reason = reason.to_s.strip
      trimmed_actor = actor.to_s.strip
      deleted_tags = []

      case target_status
      when 'delisted', 'blocked'
        if delete_releases
          deleter = release_deleter || ->(tag) { delete_github_release(repo, tag) }
          entry.fetch('versions', {}).keys.sort.each do |version|
            tag = "rudiments/#{id}/v#{version}"
            deleter.call(tag)
            deleted_tags << tag
          end
          entry.delete('archived_index')
          entry['releases_deleted'] = true
        elsif packages.key?(id)
          entry['archived_index'] = packages[id]
        end
        packages.delete(id)
        entry['status'] = target_status
        entry['status_updated_at'] = now
        trimmed_actor.empty? ? entry.delete('status_updated_by') : entry['status_updated_by'] = trimmed_actor
        trimmed_reason.empty? ? entry.delete('status_reason') : entry['status_reason'] = trimmed_reason
      when 'listed'
        entry['status'] = 'listed'
        entry['status_updated_at'] = now
        trimmed_actor.empty? ? entry.delete('status_updated_by') : entry['status_updated_by'] = trimmed_actor
        trimmed_reason.empty? ? entry.delete('status_reason') : entry['status_reason'] = trimmed_reason
        if !packages.key?(id) && entry['archived_index'].is_a?(Hash)
          packages[id] = entry.delete('archived_index')
          entry.delete('releases_deleted')
        end
      end

      ordered = packages.sort.to_h
      revision = Digest::SHA256.hexdigest(JSON.generate(ordered))
      File.write(registry_path, "#{JSON.pretty_generate(entry)}\n")
      File.write(index_path, "#{JSON.pretty_generate('schema' => 1, 'revision' => revision, 'packages' => ordered)}\n")

      {
        'package' => id,
        'status' => target_status,
        'in_index' => ordered.key?(id),
        'releases_deleted' => deleted_tags
      }
    end

    def self.run_env(env = ENV, root = '.')
      delete_releases = %w[1 true yes].include?(env['DELETE_RELEASES'].to_s.strip.downcase)
      result = apply(
        root,
        package_id: env.fetch('PACKAGE'),
        status: env.fetch('STATUS'),
        reason: env['REASON'],
        actor: env['GITHUB_ACTOR'],
        delete_releases: delete_releases,
        repo: env.fetch('GITHUB_REPOSITORY', STORE)
      )
      puts JSON.pretty_generate(result)
      if result['status'] == 'listed' && !result['in_index']
        warn "Marked #{result['package']} as listed (unblocked). No archived release remains in index.json; the next accepted submission will appear in the Store."
      end
      result
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    Central::PackageStatus.run_env
  rescue Central::Invalid, KeyError => e
    warn e.message
    exit 1
  end
end
