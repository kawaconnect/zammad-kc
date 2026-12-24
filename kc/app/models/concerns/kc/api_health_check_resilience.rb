# frozen_string_literal: true

# KC: Retry, failure threshold and error classification for the API health
# check (Kc::ApiHealthCheckService).
#
# Why: Microsoft Graph, RingCentral, Teams and the FreePBX connector all fail
# now and then for a few seconds (HTTP 502/503/504, timeouts). Graph answers
# such a 503 with {"error":{"code":"UnknownError","message":""}}, which the
# check used to turn into a ticket saying " (UnknownError)" and "re-authenticate",
# and the next check five minutes later closed it again (ticket 1810084).
#
# Prepended to Kc::ApiHealthCheckService by
# config/initializers/kc_api_health_check_resilience.rb; the service file
# itself is unchanged.
#
# What this adds:
#   1. Each check is wrapped (with_check_retries). When it fails with a
#      transient error, create_alert raises ProbeRetry and the check runs
#      again (default 3 tries, 2 s then 4 s backoff). Authentication and
#      configuration errors are not retried.
#   2. A consecutive failed check counter per channel and service. The alert
#      ticket is opened only after kc_api_health_check_failure_threshold
#      failed checks in a row (default 3, about 15 minutes). A passing check
#      resets the counter.
#   3. health_error_kind classifies the error:
#        :auth       HTTP 401, invalid_grant, consent and similar token errors
#        :transient  no answer (timeout, connection error, HTTP 0), 5xx, 408,
#                    429, or an empty error message
#        :other      anything else (403, missing configuration, ...)
#      Only :auth tickets tell the agent to re-authenticate.
#   4. describe_health_error records the HTTP status, response body and
#      request id instead of a bare error message, so an empty Graph error
#      is never reported as just "(UnknownError)".
#
# The HTTP status and body of a Graph error are attached to the raised
# MicrosoftGraph::ApiError by Kc::MicrosoftGraphErrorStatus
# (@kc_http_status, @kc_http_body). The other clients put the status in the
# message ("... error (503): ..."), which is parsed here.
module Kc::ApiHealthCheckResilience
  DEFAULT_PROBE_ATTEMPTS    = 3
  MAX_PROBE_ATTEMPTS        = 5
  DEFAULT_PROBE_BACKOFF     = 2 # seconds, doubled per retry: 2 s, 4 s
  MAX_PROBE_BACKOFF         = 30
  DEFAULT_FAILURE_THRESHOLD = 3 # failed checks in a row, 3 x 5 min
  CHECK_INTERVAL_MINUTES    = 5
  FAILURE_COUNT_TTL         = 24.hours
  BODY_LIMIT                = 1000

  AUTH_PATTERN = Regexp.union(
    /invalid_grant/i,
    /invalid_client/i,
    /unauthorized_client/i,
    /interaction_required/i,
    /consent/i,
    /InvalidAuthenticationToken/i,
    /AADSTS(?:50173|50076|50079|65001|70000|70008|700082|700084|7000215|7000222)\b/,
    /No refresh token available/i,
    /authentication failed/i,
    /auth rejected/i,
  ).freeze

  TRANSIENT_PATTERN = Regexp.union(
    /time(?:d)? ?out/i,
    /unreachable/i,
    /connection (?:refused|reset|closed)/i,
    /getaddrinfo|name resolution|no route to host/i,
    /service ?unavailable|serviceNotAvailable|temporarily/i,
    /bad gateway|gateway timeout/i,
    /too ?many ?requests|throttl/i,
    /\bUnknownError\b/,
    /no response/i,
  ).freeze

  TRANSIENT_CLASS_PATTERN = /\A(?:Net::(?:Open|Read|Write)Timeout|Timeout::Error|Errno::(?:ECONNREFUSED|ECONNRESET|EHOSTUNREACH|ENETUNREACH|ETIMEDOUT|EPIPE)|SocketError|OpenSSL::SSL::SSLError|EOFError|IOError)\z|RateLimitError\z/

  STATUS_TEXT = {
    0   => 'no HTTP response (connection failed or timed out)',
    400 => 'Bad Request',
    401 => 'Unauthorized',
    403 => 'Forbidden',
    404 => 'Not Found',
    408 => 'Request Timeout',
    429 => 'Too Many Requests',
    500 => 'Internal Server Error',
    502 => 'Bad Gateway',
    503 => 'Service Unavailable',
    504 => 'Gateway Timeout',
  }.freeze

  CHECK_METHODS = %i[
    check_microsoft_graph_email
    check_teams_chat
    check_ringcentral_sms
    check_freepbx
  ].freeze

  # Raised from create_alert while a check may still try again. It leaves
  # the check's own rescue and is caught by with_check_retries below.
  class ProbeRetry < StandardError
    attr_reader :error, :service_name

    def initialize(error, service_name)
      @error        = error
      @service_name = service_name
      super("retry #{service_name}")
    end
  end

  # Retry inside one check

  # Every check rescues its own error and hands e.message to create_alert.
  # Wrapping the check lets create_alert ask for another try (ProbeRetry)
  # when the error is transient and tries are left.
  CHECK_METHODS.each do |name|
    define_method(name) do |channel|
      with_check_retries(channel) { super(channel) }
    end
    private name
  end

  def with_check_retries(channel)
    @kc_probe = { attempt: 1, attempts: probe_attempts }
    begin
      yield
    rescue ProbeRetry => e
      delay = probe_backoff(@kc_probe[:attempt], e.error)
      Rails.logger.warn "KC HealthCheck: #{e.service_name} channel #{channel.id}, try #{@kc_probe[:attempt]}/#{@kc_probe[:attempts]} failed (#{health_error_line(e.error)}), retrying in #{delay}s"
      probe_sleep(delay)
      @kc_probe[:attempt] += 1
      retry
    end
  ensure
    @kc_probe = nil
  end

  def probe_attempts
    value = Setting.get('kc_api_health_check_probe_attempts').to_i
    return DEFAULT_PROBE_ATTEMPTS if value <= 0

    [value, MAX_PROBE_ATTEMPTS].min
  end

  def probe_backoff(attempt, error = nil)
    base = Setting.get('kc_api_health_check_probe_backoff').to_i
    base = DEFAULT_PROBE_BACKOFF if base <= 0
    delay = base * (2**(attempt - 1))

    retry_after = error.respond_to?(:retry_after) ? error.retry_after.to_i : 0
    delay = retry_after if retry_after > delay

    [delay, MAX_PROBE_BACKOFF].min
  end

  def probe_sleep(seconds)
    sleep(seconds) if seconds.to_i.positive?
  end

  # The checks pass create_alert only e.message. Inside their rescue the
  # exception itself is still $!, which keeps the HTTP status and body.
  def health_exception(error)
    return error if error.is_a?(Exception)

    current = $!
    return current if current && !current.is_a?(ProbeRetry) && current.message == error.to_s

    RuntimeError.new(error.to_s)
  end

  # Overrides of Kc::ApiHealthCheckService

  private

  def create_alert(channel, service_name, error)
    exception = health_exception(error)
    probe     = @kc_probe
    if probe && probe[:attempt] < probe[:attempts] && health_error_kind(exception) == :transient
      raise ProbeRetry.new(exception, service_name)
    end

    exception.instance_variable_set(:@kc_probe_attempts, probe ? probe[:attempt] : 1)
    count     = record_failed_check(channel, service_name)
    threshold = failure_threshold
    if count < threshold
      Rails.logger.warn "KC HealthCheck: #{service_name} channel #{channel.id}, failed check #{count}/#{threshold} in a row, no ticket yet (#{health_error_line(exception)})"
      return
    end

    begin
      @kc_alert_error   = exception
      @kc_failed_checks = count
      super
    ensure
      @kc_alert_error   = nil
      @kc_failed_checks = nil
    end
  end

  def clear_alerts(channel, service_name)
    reset_failed_checks(channel, service_name)
    super
  end

  # RingCentral: a service that did not answer is not an auth error.
  def store_auth_error(channel, message, *rest)
    return if health_error_kind(health_exception(message)) == :transient

    super
  end

  def alert_body(channel, service_name, error)
    exception = @kc_alert_error || health_exception(error)
    checks    = @kc_failed_checks || failure_threshold
    account_name = channel.options[:name] || channel.options[:user_display_name] || channel.options.dig(:inbound, :options, :user) || channel.area

    <<~BODY
      API health check failed for #{service_name}.

      Account: #{account_name}
      Failed checks in a row: #{checks} (about #{checks * CHECK_INTERVAL_MINUTES} minutes)

      #{describe_health_error(exception)}

      #{health_advice(exception, service_name)}

      This ticket closes by itself when a check passes again.

      Channel ID: #{channel.id}
      Channel Area: #{channel.area}
      Failed At: #{Time.current.strftime('%Y-%m-%d %H:%M:%S %Z')}
    BODY
  end

  def add_failure_note(ticket, service_name, error)
    exception = @kc_alert_error || health_exception(error)
    Ticket::Article.create!(
      ticket:        ticket,
      from:          "System (#{service_name})",
      to:            alert_group&.name || 'System',
      subject:       'Health check still failing',
      body:          failure_note_body(exception, @kc_failed_checks),
      internal:      true,
      type:          Ticket::Article::Type.find_by(name: 'note') || Ticket::Article::Type.first,
      sender:        Ticket::Article::Sender.find_by(name: 'System') || Ticket::Article::Sender.first,
      updated_by_id: 1,
      created_by_id: 1,
    )
    ticket
  end

  def failure_note_body(exception, checks)
    lines = ['API health check is still failing.', '']
    lines << "Failed checks in a row: #{checks}" if checks
    lines << describe_health_error(exception)
    lines << "Time: #{Time.current.strftime('%Y-%m-%d %H:%M:%S %Z')}"
    lines << ''
    lines << case health_error_kind(exception)
             when :auth then 'Re-authenticate the channel.'
             when :transient then 'The service did not answer, retrying.'
             else 'Check the channel configuration and the service status.'
             end
    lines.join("\n")
  end

  def health_advice(exception, service_name)
    case health_error_kind(exception)
    when :auth
      "ACTION REQUIRED: the service rejected the credentials.\n" \
        "1. Go to Admin > Channels > #{service_name}\n" \
        "2. Click 'Re-authenticate' on this channel"
    when :transient
      "The service did not answer, retrying.\n" \
        'This is not an authentication problem. No action is needed unless the ticket stays open.'
    else
      "The service answered with an error that is not an authentication problem.\n" \
        'Check the channel configuration and the service status.'
    end
  end

  public

  # Consecutive failed checks

  def failure_threshold
    value = Setting.get('kc_api_health_check_failure_threshold').to_i
    value.positive? ? value : DEFAULT_FAILURE_THRESHOLD
  end

  def record_failed_check(channel, service_name)
    key   = failed_checks_key(channel, service_name)
    count = Rails.cache.read(key).to_i + 1
    Rails.cache.write(key, count, expires_in: FAILURE_COUNT_TTL)
    count
  end

  def reset_failed_checks(channel, service_name)
    Rails.cache.delete(failed_checks_key(channel, service_name))
  end

  def failed_checks_key(channel, service_name)
    "kc_api_health_check:failed_checks:#{service_name.parameterize}:#{channel.id}"
  end


  # Classification and description

  def health_error_kind(error)
    return :transient if error.nil?

    status = health_error_status(error)
    return :auth if status == 401
    return :transient if !status.nil? && (status.zero? || status == 408 || status == 429 || status >= 500)

    text = "#{error.class.name} #{error.message}"
    return :auth if AUTH_PATTERN.match?(text) || error.class.name.to_s.end_with?('::AuthError')
    return :transient if TRANSIENT_CLASS_PATTERN.match?(error.class.name.to_s)
    return :transient if TRANSIENT_PATTERN.match?(error.message.to_s)
    return :transient if health_error_message(error).blank?

    :other
  end

  def health_error_status(error)
    if error.instance_variable_defined?(:@kc_http_status)
      status = error.instance_variable_get(:@kc_http_status)
      return status.to_i unless status.nil? || status.to_s.strip.empty?
    end

    match = error.message.to_s.match(/\((?:HTTP )?(\d{1,3})\)/)
    match && match[1].to_i
  end

  def health_error_body(error)
    return nil unless error.instance_variable_defined?(:@kc_http_body)

    body = error.instance_variable_get(:@kc_http_body).to_s.strip
    body.empty? ? '(empty)' : body.truncate(BODY_LIMIT)
  end

  # The message without Graph's "Microsoft Graph API Request ID" line, and
  # without a bare "(UnknownError)" that stands for an empty message.
  def health_error_message(error)
    lines = error.message.to_s.lines.map(&:strip).reject(&:empty?)
    lines.reject! { |line| line.match?(/\A(?:Microsoft Graph API )?Request ID:/i) }
    first = lines.first.to_s
    lines[0] = '' if first.match?(/\A\(\w*\)\z/)
    lines.reject(&:empty?).join(' ')
  end

  def health_error_code(error)
    error.message.to_s[/\A\s*[^\n]*?\((\w+)\)\s*$/, 1]
  end

  def health_request_id(error)
    from_message = error.message.to_s[/Request ID:\s*([0-9a-f-]{36})/i, 1]
    from_message || health_error_body(error).to_s[/"request-id"\s*:\s*"([0-9a-f-]{36})"/i, 1]
  end

  def health_status_label(status)
    return nil if status.nil?

    text = STATUS_TEXT[status]
    return text if status.zero?

    text ? "#{status} #{text}" : status.to_s
  end

  # Multi-line description for tickets.
  def describe_health_error(error)
    message = health_error_message(error)
    code    = health_error_code(error)
    status  = health_error_status(error)
    lines   = []

    lines << if message.present?
               "Error: #{message}"
             elsif code.present?
               "Error: the service returned no error message (error code #{code})"
             else
               'Error: the service returned no error message'
             end
    lines << "HTTP status: #{health_status_label(status)}" unless status.nil?
    body = health_error_body(error)
    lines << "Response body: #{body}" unless body.nil?
    request_id = health_request_id(error)
    lines << "Request ID: #{request_id}" if request_id.present?
    lines << "Error class: #{error.class.name}"
    attempts = error.instance_variable_get(:@kc_probe_attempts) if error.instance_variable_defined?(:@kc_probe_attempts)
    lines << "Tries in this check: #{attempts}" if attempts
    lines.join("\n")
  end

  # One line for the log.
  def health_error_line(error)
    "#{health_error_kind(error)}: #{describe_health_error(error).tr("\n", ' | ')}"
  end
end
