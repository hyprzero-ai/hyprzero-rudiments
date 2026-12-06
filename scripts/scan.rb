# frozen_string_literal: true
require_relative 'catalog'

module Central
  module Scan
    OSV = 'ghcr.io/google/osv-scanner-action@sha256:3fa25659351c9a5527b30d73b6f3c2ee0bcac106d6220948211d87379d08f243'
    def self.attempt(label, finding: nil)
      3.times do |n|
        code = yield
        return if code == 0
        raise Invalid, "#{label} reported a finding. See the scanner output." if finding && code == finding
        raise Invalid, "#{label} could not complete after three attempts (exit #{code})" if n == 2
        sleep(3 * (n + 1))
      end
    end

    def self.exec(*args)
      system(*args)
      $?.exitstatus || 2
    end

    def self.dependencies
      attempt('Download OSV-Scanner') { exec('docker','pull',OSV) }
      Dir.mktmpdir do |out|
        report = File.join(out, 'result.json')
        attempt('OSV-Scanner', finding: 1) do
          File.unlink(report) if File.exist?(report)
          status = exec('docker','run','--rm','--entrypoint','/root/osv-scanner','--mount',"type=bind,source=#{File.realpath('submission/Cargo.lock')},target=/input/Cargo.lock,readonly",
                        '--mount',"type=bind,source=#{out},target=/report",OSV,'scan','source','--format=json','--output=/report/result.json','--lockfile=/input/Cargo.lock')
          next 2 unless File.file?(report)
          begin
            result = JSON.parse(File.read(report))
          rescue JSON::ParserError
            next 2
          end
          findings = Array(result['results']).flat_map { |r| r.fetch('packages', []) }.flat_map { |p| p.fetch('vulnerabilities', []) }
          if findings.any?
            warn findings.map { |v| v['id'] }.compact.join(', ')
            next 1
          end
          status.zero? ? 0 : 2
        end
      end
    end

    def self.malware
      # Dell's action maps both ClamAV exit codes to 1. Run ClamAV from the
      # same action image directly so only operational failures are retried.
      attempt('Prepare Dell ClamAV') { exec('docker','build','--pull','--tag','central-clamav','scanner/malware-scanner') }
      args = ['docker','run','--rm','--network=none','--entrypoint','clamscan']
      folders = %w[packages unpacked]
      folders << 'submission/card-assets' if File.directory?('submission/card-assets')
      folders.each { |dir| args.concat(['--mount',"type=bind,source=#{File.realpath(dir)},target=/scan/#{dir},readonly"]) }
      attempt('ClamAV', finding: 1) do
        exec(*args,'central-clamav','--recursive','--infected','--alert-exceeds-max=yes','--max-filesize=600M','--max-scansize=1200M','/scan')
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    case ARGV
    when ['dependencies'] then Central::Scan.dependencies
    when ['malware'] then Central::Scan.malware
    else raise Central::Invalid, 'Expected dependencies or malware'
    end
  rescue StandardError => e
    message = e.message.to_s.gsub(/[[:cntrl:]]/, ' ').strip[0, 800]
    warn message
    if ENV['STORE_ERROR_FILE'] && !ENV['STORE_ERROR_FILE'].empty?
      FileUtils.mkdir_p(File.dirname(ENV['STORE_ERROR_FILE']))
      File.write(ENV['STORE_ERROR_FILE'], "#{message}\n")
    end
    exit 1
  end
end
