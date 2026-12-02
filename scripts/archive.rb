# frozen_string_literal: true

require_relative 'catalog'
require 'rubygems/package'
require 'zlib'

module Central
  # Hypr installs a manifest and the native file named for this target.
  # Read archives in a new directory without invoking tar on submitted paths.
  module Archive
    LIMIT = 512 * 1024 * 1024
    def self.filename(name)
      raise Invalid, "Unexpected package filename #{name.inspect}" unless
        name.is_a?(String) && name.match?(/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,200}\z/) && !name.include?('..')
      name
    end

    def self.check(root, candidate, target)
      manifest = Central.json(File.binread(File.join(root, 'rudiment.json')))
      actual_id = [manifest.dig('package', 'publisher'), manifest.dig('package', 'name')].join('/')
      raise Invalid, 'Built package identity or version differs from the submission' unless
        [actual_id, manifest['version']] == [candidate['id'], candidate['version']]
      files = ['rudiment.json']
      artifacts = manifest.fetch('artifacts')
      if candidate['cargo_lock_sha256']
        raise Invalid, "Expected exactly one artifact for #{target}" unless artifacts.keys == [target]
        artifact = artifacts.fetch(target)
        file = filename(artifact.fetch('file'))
        raise Invalid, 'Invalid native artifact size' unless file != 'rudiment.json' &&
          File.size(File.join(root, file)) == artifact['bytes'] && artifact['bytes'].between?(1, LIMIT)
        files << file
      else
        raise Invalid, 'Data-only package contains a binary' unless artifacts.empty? && !manifest['program'] && manifest['modules'] == []
      end
      raise Invalid, 'Unexpected files in the package' unless Dir.children(root).sort == files.sort &&
        files.all? { |file| File.lstat(File.join(root, file)).file? }
      files
    end

    def self.pack(root, dest, candidate, target)
      names = check(root, candidate, target)
      # TarWriter seeks on its underlying stream. Use an ordinary temporary file.
      Dir.mktmpdir do |dir|
        tar = File.join(dir, 'package.tar')
        File.open(tar, 'wb') do |io|
          Gem::Package::TarWriter.new(io) do |writer|
            names.sort.each do |name|
              file = File.join(root, name)
              writer.add_file_simple(name, 0o644, File.size(file)) { |entry| File.open(file, 'rb') { |src| IO.copy_stream(src, entry) } }
            end
          end
        end
        Zlib::GzipWriter.open(dest) { |gz| File.open(tar, 'rb') { |f| IO.copy_stream(f, gz) } }
      end
    end

    def self.unpack(archive, dest, candidate, target)
      Dir.mkdir(dest)
      total = 0
      Zlib::GzipReader.open(archive) do |gz|
        Gem::Package::TarReader.new(gz) do |reader|
          reader.each do |entry|
            name = filename(entry.full_name)
            total += entry.size
            raise Invalid, 'Unexpected archive member or package too large' unless entry.file? && total <= LIMIT &&
              (name != 'rudiment.json' || entry.size <= MAX_JSON) && Dir.children(dest).size < 2
            File.open(File.join(dest, name), 'wbx') { |f| IO.copy_stream(entry, f) }
          end
        end
      end
      check(dest, candidate, target)
    end

    def self.hashes(dir, candidate)
      wanted = candidate.fetch('targets').map { |t| "package-#{t}.tar.gz" }.sort
      raise Invalid, 'Missing or unexpected platform packages' unless Dir.children(dir).sort == wanted
      packages = wanted.to_h { |name| [name, Digest::SHA256.file(File.join(dir, name)).hexdigest] }
      listing = candidate.fetch('listing', {})
      images = [listing['cover'], *listing.fetch('screenshots', [])].compact
      media = 'submission/card-assets'
      files = File.directory?(media) ? Dir.children(media).sort : []
      raise Invalid, 'Missing or unexpected Store images' unless files == images.map { |i| i.fetch('asset') }.uniq.sort
      images.each do |image|
        name, digest = image.values_at('asset', 'sha256')
        unless name.match?(/\A[0-9a-f]{64}\.(?:png|jpe?g|webp)\z/) && name.split('.').first == digest &&
               File.lstat(File.join(media, name)).file? && Digest::SHA256.file(File.join(media, name)).hexdigest == digest
          raise Invalid, 'Store image differs from the submitted commit'
        end
        packages[name] = digest
      end
      packages
    end
  end
end
