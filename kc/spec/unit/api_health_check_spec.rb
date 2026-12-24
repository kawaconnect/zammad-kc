# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

require 'rspec'
require 'logger'
require 'json'
require 'active_support/all'

Time.zone = 'UTC'

module Kc; end
module Rails
  def self.logger
    @logger ||= Logger.new(nil)
  end

  def self.cache
    @cache ||= ActiveSupport::Cache::MemoryStore.new
  end
end
class Setting
  def self.get(_name); end
end
class Channel; end
class Ticket; end

# Stand-ins for the mixins the service includes; their real code talks to the
# database and is covered elsewhere.
module Kc::RingcentralAuthRecovery
  def self.stored
    @stored ||= []
  end

  def store_auth_error(_channel, message, *)
    Kc::RingcentralAuthRecovery.stored << message
  end
  def clear_auth_error(*); end
end
module Kc::FreepbxChannelStatus
  def store_freepbx_error(*); end
  def clear_freepbx_error(*); end
end

# Minimal MicrosoftGraph with the upstream error shape: ApiError#message is
# "#{message} (#{code})" plus a request id line, and the status is not kept.
class MicrosoftGraph
  class ApiError < StandardError
    attr_reader :retry_after

    def initialize(message, retry_after = nil)
      super(message)
      @retry_after = retry_after
    end
  end

  Response = Struct.new(:code, :body)

  class << self
    attr_accessor :responses, :calls
  end

  def initialize(access_token:, mailbox:)
    @access_token = access_token
    @mailbox = mailbox
  end

  def list_messages(**)
    self.class.calls += 1
    response = self.class.responses.shift
    handle_error!(response) if response
    { 'value' => [] }
  end

  private

  def handle_error!(response)
    parsed = JSON.parse(response.body)['error'] rescue {}
    raise ApiError, "#{parsed['message']} (#{parsed['code'] || 'UnknownError'})\nMicrosoft Graph API Request ID: #{parsed.dig('innerError', 'request-id')}"
  end
end

root = File.expand_path('../../..', __dir__)
require File.join(root, 'kc/app/models/concerns/kc/microsoft_graph_error_handling')
require File.join(root, 'kc/app/models/concerns/kc/microsoft_graph_error_status')
require File.join(root, 'kc/app/models/concerns/kc/api_health_check_resilience')
require File.join(root, 'kc/app/services/kc/api_health_check_service')
# Same order as kc_loader.rb and kc_api_health_check_resilience.rb.
MicrosoftGraph.prepend(Kc::MicrosoftGraphErrorHandling)
MicrosoftGraph.prepend(Kc::MicrosoftGraphErrorStatus)
Kc::ApiHealthCheckService.prepend(Kc::ApiHealthCheckResilience)

RSpec.describe Kc::ApiHealthCheckService do
  subject(:service) { described_class.new }

  let(:request_id) { '480cdd34-0181-4d63-83fb-4ddc2d7245bf' }
  let(:graph_503_body) do
    %({"error":{"code":"UnknownError","message":"","innerError":{"date":"2026-12-24T01:39:10","request-id":"#{request_id}","client-request-id":"#{request_id}"}}})
  end
  let(:channel) do
    Struct.new(:id, :area, :options).new(
      42, 'MicrosoftGraph::Account',
      ActiveSupport::HashWithIndifferentAccess.new(
        inbound:  { options: { user: 'support@example.com', password: 'tok', access_token: 'tok' } },
        outbound: { options: { user: 'support@example.com', password: 'tok' } },
      )
    )
  end
  let(:settings) { {} }

  def graph_error(code, body)
    MicrosoftGraph.responses = [MicrosoftGraph::Response.new(code, body)]
    MicrosoftGraph.calls = 0
    MicrosoftGraph.new(access_token: 'x', mailbox: 'y').list_messages
  rescue MicrosoftGraph::ApiError => e
    e
  end

  before do
    Rails.cache.clear
    allow(Setting).to receive(:get) { |name| settings[name] }
    allow(service).to receive(:probe_sleep)
    MicrosoftGraph.responses = []
    MicrosoftGraph.calls = 0
  end

  describe 'Kc::MicrosoftGraphErrorStatus' do
    it 'keeps the HTTP status and body on the raised ApiError' do
      error = graph_error(503, graph_503_body)
      expect(error.instance_variable_get(:@kc_http_status)).to eq(503)
      expect(error.instance_variable_get(:@kc_http_body)).to include('"code":"UnknownError"')
    end
  end

  describe '#health_error_kind' do
    it 'calls the empty Graph 503 transient' do
      expect(service.health_error_kind(graph_error(503, graph_503_body))).to eq(:transient)
    end

    it 'calls 5xx, 429, timeouts and connection failures transient' do
      expect(service.health_error_kind(graph_error(502, '<html>Bad Gateway</html>'))).to eq(:transient)
      expect(service.health_error_kind(graph_error(429, '{"error":{"code":"TooManyRequests","message":"slow down"}}'))).to eq(:transient)
      expect(service.health_error_kind(RuntimeError.new('Graph API error (0): HTTP 0'))).to eq(:transient)
      expect(service.health_error_kind(RuntimeError.new('RingCentral API error (503): Service Unavailable'))).to eq(:transient)
      expect(service.health_error_kind(RuntimeError.new('Token request failed (HTTP 0)'))).to eq(:transient)
      expect(service.health_error_kind(RuntimeError.new('FreePBX connector unreachable at https://pbx: Net::ReadTimeout: x'))).to eq(:transient)
      expect(service.health_error_kind(Net::ReadTimeout.new)).to eq(:transient) if defined?(Net::ReadTimeout)
      expect(service.health_error_kind(Errno::ECONNREFUSED.new)).to eq(:transient)
      expect(service.health_error_kind(RuntimeError.new(''))).to eq(:transient)
    end

    it 'calls 401, invalid_grant and consent errors auth' do
      expect(service.health_error_kind(graph_error(401, '{"error":{"code":"InvalidAuthenticationToken","message":"Lifetime validation failed"}}'))).to eq(:auth)
      expect(service.health_error_kind(RuntimeError.new('Token request failed: invalid_grant (AADSTS700082: The refresh token has expired)'))).to eq(:auth)
      expect(service.health_error_kind(RuntimeError.new('Token request failed: invalid_grant (AADSTS65001: The user or administrator has not consented)'))).to eq(:auth)
      expect(service.health_error_kind(RuntimeError.new('RingCentral API error (401): Token expired'))).to eq(:auth)
      expect(service.health_error_kind(RuntimeError.new('No refresh token available'))).to eq(:auth)
    end

    it 'calls the rest other' do
      expect(service.health_error_kind(RuntimeError.new('Graph API error (403): Forbidden'))).to eq(:other)
      expect(service.health_error_kind(RuntimeError.new('No mailbox or access token configured'))).to eq(:other)
      expect(service.health_error_kind(RuntimeError.new('FreePBX base_url is not configured'))).to eq(:other)
    end
  end

  describe '#describe_health_error' do
    it 'records status, body and request id instead of a bare (UnknownError)' do
      text = service.describe_health_error(graph_error(503, graph_503_body))
      expect(text).to include('HTTP status: 503 Service Unavailable')
      expect(text).to include('Response body: {"error":{"code":"UnknownError","message":""')
      expect(text).to include("Request ID: #{request_id}")
      expect(text).to include('the service returned no error message (error code UnknownError)')
      expect(text).not_to match(/^Error: \(UnknownError\)/)
    end

    it 'names a connection failure' do
      expect(service.describe_health_error(RuntimeError.new('Graph API error (0): HTTP 0')))
        .to include('HTTP status: no HTTP response (connection failed or timed out)')
    end
  end

  describe '#probe_backoff' do
    it 'doubles from the configured base' do
      expect(service.probe_backoff(1)).to eq(2)
      expect(service.probe_backoff(2)).to eq(4)
      settings['kc_api_health_check_probe_backoff'] = 5
      expect(service.probe_backoff(2)).to eq(10)
    end

    it 'honours Retry-After up to the cap' do
      error = MicrosoftGraph::ApiError.new('slow (TooManyRequests)', 120)
      expect(service.probe_backoff(1, error)).to eq(Kc::ApiHealthCheckResilience::MAX_PROBE_BACKOFF)
      expect(service.probe_backoff(1, MicrosoftGraph::ApiError.new('x', 7))).to eq(7)
    end
  end

  describe 'Microsoft Graph check' do
    before do
      allow(service).to receive(:create_alert_ticket)
      allow(service).to receive(:find_open_alert_ticket).and_return(nil)
      allow(service).to receive(:clear_alerts).and_call_original
    end

    def run_check(*responses, body: graph_503_body)
      MicrosoftGraph.responses = responses.map { |code| code && MicrosoftGraph::Response.new(code, body) }
      MicrosoftGraph.calls = 0
      service.send(:check_microsoft_graph_email, channel)
    end

    it 'passes when a retry inside the check answers' do
      run_check(503, nil)
      expect(MicrosoftGraph.calls).to eq(2)
      expect(service).to have_received(:probe_sleep).with(2).once
      expect(service).to have_received(:clear_alerts)
      expect(service).not_to have_received(:create_alert_ticket)
    end

    it 'tries 3 times with backoff before the check counts as failed' do
      run_check(503, 503, 503)
      expect(MicrosoftGraph.calls).to eq(3)
      expect(service).to have_received(:probe_sleep).with(2).once
      expect(service).to have_received(:probe_sleep).with(4).once
    end

    it 'opens a ticket only after 3 failed checks in a row, with status and body' do
      bodies = []
      allow(service).to receive(:create_alert_ticket) do |ch, name, error, title|
        bodies << service.send(:alert_body, ch, name, error)
        expect(title).to match(/API Health Check Failed/)
      end

      2.times { run_check(503, 503, 503) }
      expect(service).not_to have_received(:create_alert_ticket)

      run_check(503, 503, 503)
      expect(service).to have_received(:create_alert_ticket).once
      expect(bodies.first).to include('HTTP status: 503 Service Unavailable')
      expect(bodies.first).to include("Request ID: #{request_id}")
      expect(bodies.first).to include('Tries in this check: 3')
      expect(bodies.first).to include('Failed checks in a row: 3 (about 15 minutes)')
      expect(bodies.first).to include('The service did not answer, retrying.')
      expect(bodies.first).not_to match(/re-authenticate/i)
    end

    it 'starts counting again after a passing check' do
      2.times { run_check(503, 503, 503) }
      run_check(nil)
      2.times { run_check(503, 503, 503) }
      expect(service).not_to have_received(:create_alert_ticket)
    end

    it 'follows the configured threshold and tries' do
      settings['kc_api_health_check_failure_threshold'] = 1
      settings['kc_api_health_check_probe_attempts'] = 1
      run_check(503)
      expect(MicrosoftGraph.calls).to eq(1)
      expect(service).not_to have_received(:probe_sleep)
      expect(service).to have_received(:create_alert_ticket).once
    end

    it 'does not retry an authentication error' do
      settings['kc_api_health_check_failure_threshold'] = 1
      run_check(401, body: '{"error":{"code":"InvalidAuthenticationToken","message":"Lifetime validation failed"}}')
      expect(MicrosoftGraph.calls).to eq(1)
      expect(service).not_to have_received(:probe_sleep)
      expect(service).to have_received(:create_alert_ticket).once
    end
  end

  describe 'RingCentral auth error' do
    before { Kc::RingcentralAuthRecovery.stored.clear }

    it 'is not stored for a service that did not answer' do
      service.send(:store_auth_error, channel, 'RingCentral API error (503): Service Unavailable')
      expect(Kc::RingcentralAuthRecovery.stored).to be_empty
    end

    it 'is stored for a rejected token' do
      service.send(:store_auth_error, channel, 'RingCentral API error (401): Token expired')
      expect(Kc::RingcentralAuthRecovery.stored).to eq(['RingCentral API error (401): Token expired'])
    end
  end

  describe '#alert_body' do
    it 'says the service did not answer, without re-authenticate, for transient errors' do
      body = service.send(:alert_body, channel, 'Microsoft Graph Email', graph_error(503, graph_503_body))
      expect(body).to include('The service did not answer, retrying.')
      expect(body).to include('HTTP status: 503')
      expect(body).to include('about 15 minutes')
      expect(body).not_to include(' (UnknownError)')
      expect(body).not_to match(/re-authenticate/i)
    end

    it 'asks to re-authenticate for auth errors' do
      body = service.send(:alert_body, channel, 'Microsoft Graph Email', 'Token request failed: invalid_grant (AADSTS700082)')
      expect(body).to include("Click 'Re-authenticate'")
    end

    it 'does not ask to re-authenticate for other errors' do
      body = service.send(:alert_body, channel, 'Teams Chat', 'Graph API error (403): Forbidden')
      expect(body).not_to match(/re-authenticate/i)
      expect(body).to include('HTTP status: 403 Forbidden')
    end

    it 'never contains an em dash' do
      body = service.send(:alert_body, channel, 'Microsoft Graph Email', graph_error(503, graph_503_body))
      expect(body).not_to include([0x2014].pack('U'))
      expect(service.send(:failure_note_body, RuntimeError.new('x (0)'), 4)).not_to include([0x2014].pack('U'))
    end
  end

  describe '#failure_note_body' do
    it 'is classified the same way' do
      expect(service.send(:failure_note_body, graph_error(503, graph_503_body), 4)).to include('The service did not answer, retrying.')
      expect(service.send(:failure_note_body, RuntimeError.new('RingCentral API error (401): x'), 4)).to include('Re-authenticate the channel.')
    end
  end
end
