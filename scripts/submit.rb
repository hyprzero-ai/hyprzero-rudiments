#!/usr/bin/env ruby
# frozen_string_literal: true

require 'json'
require 'net/http'
require 'uri'

module StoreSubmit
  DEFAULT_API_URL = 'https://api.hyprzero.app/rudiments/submissions'
  DEFAULT_AUDIENCE = 'https://api.hyprzero.app/rudiments'
  DEFAULT_GITHUB_API = 'https://api.github.com'
  DEFAULT_STORE_REPO = 'hyprzero-ai/hyprzero-rudiments'
  DEFAULT_TIMEOUT_MINUTES = 60
  DEFAULT_POLL_SECONDS = 15

  class Failed < StandardError; end

  def self.http_json(uri, method: 'GET', headers: {}, body: nil)
    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 15, read_timeout: 30) do |http|
      req = case method
            when 'GET' then Net::HTTP::Get.new(uri)
            when 'POST' then Net::HTTP::Post.new(uri)
            else raise ArgumentError, "Unsupported method #{method}"
            end
      req['User-Agent'] = 'hyprzero-rudiments-submit'
      req['Accept'] = 'application/json'
      headers.each { |k, v| req[k] = v }
      if body
        req['Content-Type'] = 'application/json'
        req.body = JSON.generate(body)
      end
      resp = http.request(req)
      parsed = begin
        resp.body && !resp.body.empty? ? JSON.parse(resp.body) : {}
      rescue JSON::ParserError
        { 'raw' => resp.body.to_s[0, 500] }
      end
      [resp.code.to_i, parsed]
    end
  end

  def self.request_oidc_token(request_url:, request_token:, audience:)
    if request_url.to_s.empty? || request_token.to_s.empty?
      raise Failed, "GitHub Actions OIDC is unavailable. Add 'permissions: { id-token: write }' to .github/workflows/submit-to-store.yml."
    end

    uri = URI.parse(request_url)
    sep = uri.query.to_s.empty? ? '' : '&'
    uri.query = "#{uri.query}#{sep}audience=#{URI.encode_www_form_component(audience)}"
    status, data = http_json(uri, headers: { 'Authorization' => "Bearer #{request_token}" })
    unless status == 200 && data['value'].is_a?(String) && !data['value'].empty?
      raise Failed, "Could not obtain GitHub Actions OIDC token (HTTP #{status})."
    end

    data['value']
  end

  def self.submit_to_api(api_url:, oidc_token:, manifest:)
    uri = URI.parse(api_url)
    status, data = http_json(uri, method: 'POST', body: { 'token' => oidc_token, 'manifest' => manifest })
    unless (200..299).cover?(status) && data['pull_request'].is_a?(String)
      message = data.dig('error', 'message') || data['message'] || data['raw'] || "HTTP #{status}"
      raise Failed, "Submission API rejected request (HTTP #{status}): #{message}"
    end

    { 'pull_request' => data['pull_request'], 'number' => Integer(data['number']) }
  end

  def self.github_headers(token)
    headers = {
      'Accept' => 'application/vnd.github+json',
      'X-GitHub-Api-Version' => '2022-11-28'
    }
    headers['Authorization'] = "Bearer #{token}" unless token.to_s.empty?
    headers
  end

  def self.latest_bot_comment(github_api:, store_repo:, pr_number:, headers:)
    uri = URI.parse("#{github_api.chomp('/')}/repos/#{store_repo}/issues/#{pr_number}/comments?per_page=50")
    status, comments = http_json(uri, headers: headers)
    return nil unless status == 200 && comments.is_a?(Array)

    bot = comments.reverse.find do |comment|
      login = comment.dig('user', 'login').to_s
      login.end_with?('[bot]') && !comment['body'].to_s.strip.empty?
    end
    bot && bot['body'].to_s.strip
  end

  def self.poll_pr(github_api:, store_repo:, pr_number:, pr_url:, timeout_seconds:, poll_seconds:, github_token: nil)
    headers = github_headers(github_token)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout_seconds
    seen_failure_at = nil

    loop do
      pr_uri = URI.parse("#{github_api.chomp('/')}/repos/#{store_repo}/pulls/#{pr_number}")
      status, pr = http_json(pr_uri, headers: headers)
      if status == 200 && pr.is_a?(Hash)
        if pr['merged'] == true
          return { status: :merged, message: "Published to Rudiments Store (#{pr_url})." }
        end

        if pr['state'] == 'closed'
          comment = latest_bot_comment(github_api: github_api, store_repo: store_repo, pr_number: pr_number, headers: headers)
          reason = comment || "Submission PR ##{pr_number} was closed without merging."
          return { status: :failed, message: reason }
        end

        head_sha = pr.dig('head', 'sha')
        if head_sha.is_a?(String) && !head_sha.empty?
          checks_uri = URI.parse("#{github_api.chomp('/')}/repos/#{store_repo}/commits/#{head_sha}/check-runs?per_page=100")
          c_status, checks = http_json(checks_uri, headers: headers)
          if c_status == 200 && checks.is_a?(Hash)
            runs = checks['check_runs'] || []
            receipt = runs.find { |r| r['name'] == 'receipt' && r['status'] == 'completed' }
            if receipt && receipt['conclusion'] != 'success'
              comment = latest_bot_comment(github_api: github_api, store_repo: store_repo, pr_number: pr_number, headers: headers)
              reason = comment || "Store checks failed (#{receipt['conclusion']}). See #{pr_url}"
              return { status: :failed, message: reason }
            end
            failed_run = runs.find do |r|
              r['status'] == 'completed' && %w[failure cancelled timed_out action_required].include?(r['conclusion'])
            end
            if failed_run
              seen_failure_at ||= Process.clock_gettime(Process::CLOCK_MONOTONIC)
              if Process.clock_gettime(Process::CLOCK_MONOTONIC) - seen_failure_at >= [poll_seconds * 2, 30].min
                comment = latest_bot_comment(github_api: github_api, store_repo: store_repo, pr_number: pr_number, headers: headers)
                reason = comment || "Store check '#{failed_run['name']}' finished with #{failed_run['conclusion']}. See #{pr_url}"
                return { status: :failed, message: reason }
              end
            end
          end
        end
      end

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if now >= deadline
        return { status: :failed, message: "Timed out waiting for Store checks on #{pr_url}." }
      end

      sleep([poll_seconds, deadline - now].min)
    end
  end

  def self.write_summary(text)
    path = ENV['GITHUB_STEP_SUMMARY']
    return if path.to_s.empty?

    File.open(path, 'a') { |f| f.puts(text) }
  end

  def self.run(env = ENV)
    manifest = env.fetch('MANIFEST', 'rudiment.template.json')
    api_url = env.fetch('SUBMISSION_API_URL', DEFAULT_API_URL)
    audience = env.fetch('OIDC_AUDIENCE', DEFAULT_AUDIENCE)
    github_api = env.fetch('GITHUB_API_URL', DEFAULT_GITHUB_API)
    store_repo = env.fetch('STORE_REPOSITORY', DEFAULT_STORE_REPO)
    timeout_seconds = Float(env.fetch('WAIT_TIMEOUT_MINUTES', DEFAULT_TIMEOUT_MINUTES)) * 60.0
    poll_seconds = Float(env.fetch('POLL_INTERVAL_SECONDS', DEFAULT_POLL_SECONDS))

    oidc_token = request_oidc_token(
      request_url: env['ACTIONS_ID_TOKEN_REQUEST_URL'],
      request_token: env['ACTIONS_ID_TOKEN_REQUEST_TOKEN'],
      audience: audience
    )
    created = submit_to_api(api_url: api_url, oidc_token: oidc_token, manifest: manifest)
    pr_url = created.fetch('pull_request')
    pr_number = created.fetch('number')

    puts "Rudiments Store submission PR opened: #{pr_url}"
    write_summary("### Rudiments Store submission\n\n- Pull request: [##{pr_number}](#{pr_url})")

    outcome = poll_pr(
      github_api: github_api,
      store_repo: store_repo,
      pr_number: pr_number,
      pr_url: pr_url,
      timeout_seconds: timeout_seconds,
      poll_seconds: poll_seconds,
      github_token: env['GITHUB_TOKEN']
    )
    if outcome[:status] == :merged
      puts outcome[:message]
      write_summary("- Result: Published")
      return true
    end

    write_summary("- Result: Failed — #{outcome[:message].gsub(/[[:cntrl:]]/, ' ')[0, 800]}")
    raise Failed, outcome[:message]
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    StoreSubmit.run
  rescue StandardError => e
    warn e.message
    exit 1
  end
end
