# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

require 'rspec'
require 'logger'
require 'active_support/all'

Time.zone = 'UTC'

module Kc; end
module Rails
  def self.logger
    @logger ||= Logger.new(nil)
  end
end
class Setting
  module Validation; end
end
class Channel
  module Driver; end
end
class Ticket
  class Article; end
end
class Permission; end

root = File.expand_path('../../..', __dir__)
require File.join(root, 'kc/lib/kc/teams_sender_blocklist')
require File.join(root, 'app/models/setting/validation/base')
require File.join(root, 'kc/app/models/setting/validation/kc_teams_sender_blocklist')
require File.join(root, 'kc/app/models/channel/driver/kc_microsoft_teams_chat')

RSpec.describe Kc::TeamsSenderBlocklist do
  let(:user_oid) { '0f1e2d3c-4b5a-6978-8a9b-acbdcedf0011' }
  let(:app_id)    { 'aa11bb22-cc33-dd44-ee55-ff6677889900' }
  let(:list) do
    <<~LIST
      # bots that must never open tickets
      upn:Assistant@Example.com
      id:#{user_oid}
      app:#{app_id}
      name:  Build   Notifier
    LIST
  end

  before do
    allow(Setting).to receive(:get).with(Kc::TeamsSenderBlocklist::SETTING_NAME).and_return(list)
    allow(Setting).to receive(:get).with(Kc::TeamsSenderBlocklist::QUARANTINE_SETTING_NAME).and_return(false)
  end

  describe '.rule' do
    it 'reads prefixed entries' do
      expect(described_class.rule("id:#{user_oid.upcase}").to_s).to eq("id:#{user_oid}")
      expect(described_class.rule("app:#{app_id}").kind).to eq(:app_id)
      expect(described_class.rule('upn:Bot@Example.com').to_s).to eq('upn:bot@example.com')
      expect(described_class.rule('email:bot@example.com').to_s).to eq('upn:bot@example.com')
      expect(described_class.rule('name: Ascension   Bot ').to_s).to eq('name:ascension bot')
    end

    it 'guesses the kind of an entry without a prefix' do
      expect(described_class.rule(user_oid).kind).to eq(:any_id)
      expect(described_class.rule('bot@example.com').kind).to eq(:upn)
      expect(described_class.rule('Build Notifier').kind).to eq(:name)
    end

    it 'refuses entries that cannot name one sender' do
      expect(described_class.rule('id:not-a-guid')).to be_nil
      expect(described_class.rule('upn:nobody')).to be_nil
      expect(described_class.rule('broken@')).to be_nil
      expect(described_class.rule('name:')).to be_nil
      expect(described_class.rule("bad\u0007name")).to be_nil
      expect(described_class.rule('x' * 300)).to be_nil
    end

    it 'keeps display names with commas whole (entries are one per line)' do
      expect(described_class.entries("Smith, John\nupn:a@example.com")).to eq(['Smith, John', 'upn:a@example.com'])
    end
  end

  describe '.validate!' do
    it 'accepts the list with comments and blank lines' do
      expect { described_class.validate!(list) }.not_to raise_error
      expect { described_class.validate!('') }.not_to raise_error
      expect { described_class.validate!(nil) }.not_to raise_error
    end

    it 'names the bad entry' do
      expect { described_class.validate!("upn:ok@example.com\nid:1234") }.to raise_error(ArgumentError, /id:1234/)
      expect { described_class.validate!(['x']) }.to raise_error(ArgumentError)
    end

    it 'caps the list length' do
      many = Array.new(described_class::MAX_ENTRIES + 1) { |i| "upn:u#{i}@example.com" }.join("\n")
      expect { described_class.validate!(many) }.to raise_error(ArgumentError, /At most/)
    end

    it 'fails setting writes through the validator' do
      record = Struct.new(:state_current).new({ 'value' => 'id:nope' })
      expect(Setting::Validation::KcTeamsSenderBlocklist.new(record).run[:success]).to be(false)
    end
  end

  describe '.blocked_message' do
    def data(**over)
      { message_id: 'm1', chat_id: '19:chat', from_user_id: 'aaaaaaaa-0000-0000-0000-000000000000',
        from_display_name: 'Someone Else', from_email: 'someone@example.com' }.merge(over)
    end

    it 'matches the UPN or mail address, ignoring case' do
      expect(described_class.blocked_message(data(from_email: 'ASSISTANT@example.com')).to_s).to eq('upn:assistant@example.com')
      expect(described_class.blocked_message(data(from_email: 'mail@example.com', from_upn: 'assistant@example.com'))).not_to be_nil
    end

    it 'matches the Entra object id' do
      expect(described_class.blocked_message(data(from_user_id: user_oid.upcase)).to_s).to eq("id:#{user_oid}")
    end

    it 'matches an app (bot) sender by app id' do
      expect(described_class.blocked_message(data(from_user_id: nil, from_app_id: app_id, from_app_display_name: 'Bot'))).not_to be_nil
    end

    it 'matches a display name exactly, ignoring case and spacing' do
      expect(described_class.blocked_message(data(from_display_name: 'build notifier'))).not_to be_nil
      expect(described_class.blocked_message(data(from_display_name: 'Build Notifier 2'))).to be_nil
    end

    it 'does not confuse an object id rule with an app id' do
      expect(described_class.blocked_message(data(from_user_id: nil, from_app_id: user_oid))).to be_nil
    end

    it 'leaves everyone else alone' do
      expect(described_class.blocked_message(data)).to be_nil
    end

    it 'blocks nobody when the list is empty' do
      allow(Setting).to receive(:get).with(described_class::SETTING_NAME).and_return('')
      expect(described_class.blocked_message(data(from_email: 'assistant@example.com'))).to be_nil
    end
  end

  describe '.blocked_graph_message?' do
    it 'reads the sender of a raw Graph message (user or application)' do
      user_msg = { 'from' => { 'user' => { 'id' => user_oid, 'displayName' => 'X' } } }
      app_msg  = { 'from' => { 'application' => { 'id' => app_id, 'displayName' => 'Bot' } } }
      other    = { 'from' => { 'user' => { 'id' => 'bbbbbbbb-0000-0000-0000-000000000000', 'displayName' => 'Ann' } } }
      expect(described_class.blocked_graph_message?(user_msg, list)).to be(true)
      expect(described_class.blocked_graph_message?(app_msg, list)).to be(true)
      expect(described_class.blocked_graph_message?(other, list)).to be(false)
    end
  end

  describe '.edit' do
    it 'adds new senders once and removes any spelling of a listed one' do
      result = described_class.edit(list, add: ['UPN:new@example.com', 'assistant@example.com'], remove: [user_oid.upcase.prepend('id:')])
      expect(result[:added]).to eq(['upn:new@example.com'])
      expect(result[:removed]).to eq(["id:#{user_oid}"])
      expect(result[:value]).to include('# bots that must never open tickets')
      expect(result[:value]).not_to include(user_oid)
      expect(result[:value].lines.last.strip).to eq('upn:new@example.com')
    end

    it 'refuses an invalid entry' do
      expect { described_class.edit(list, add: ['id:zzz']) }.to raise_error(ArgumentError)
    end
  end

  describe '.ensure_settings!' do
    it 'keeps both settings out of the frontend config, under the narrow permission' do
      allow(Setting).to receive(:create_if_not_exists)
      described_class.ensure_settings!
      expect(Setting).to have_received(:create_if_not_exists)
        .with(hash_including(name: described_class::SETTING_NAME, frontend: false,
                             preferences: hash_including(permission: ['admin.kc_teams_blocklist'])))
      expect(Setting).to have_received(:create_if_not_exists)
        .with(hash_including(name: described_class::QUARANTINE_SETTING_NAME, frontend: false, state: false))
    end
  end

  describe Channel::Driver::KcMicrosoftTeamsChat do
    subject(:driver) { described_class.new }

    let(:recorder) { class_double('Kc::TeamsBlockedMessage', record: true) }
    let(:message) do
      { message_id: 'graph-1', chat_id: '19:chat', from_user_id: user_oid, from_display_name: 'Assistant',
        from_email: 'assistant@example.com', body_content: 'Daily report', created_at: '2026-12-01T15:00:00Z' }
    end

    before do
      stub_const('Kc::TeamsBlockedMessage', recorder)
      allow(Ticket::Article).to receive(:exists?).and_return(false)
    end

    it 'drops a blocked sender before any user, ticket or article is made' do
      expect(driver).not_to receive(:process_message)
      expect(driver).not_to receive(:find_or_create_user)
      expect(driver.process({}, message, double('channel'))).to be_nil
      expect(recorder).to have_received(:record).with(anything, hash_including('message_id' => 'graph-1'), anything, keep: false)
    end

    it 'drops blocked agent-side captures as well' do
      expect(driver).not_to receive(:process_message)
      expect(driver.process({}, message.merge(is_agent: true), double('channel'))).to be_nil
    end

    it 'passes the quarantine flag to the recorder' do
      allow(Setting).to receive(:get).with(Kc::TeamsSenderBlocklist::QUARANTINE_SETTING_NAME).and_return(true)
      driver.process({}, message, double('channel'))
      expect(recorder).to have_received(:record).with(anything, anything, anything, keep: true)
    end

    it 'logs the first sighting only, without the message text' do
      logger = Rails.logger
      allow(logger).to receive(:info)
      driver.process({}, message, double('channel'))
      expect(logger).to have_received(:info).with(/Blocked message graph-1 .* \(blocklist entry .*\); no ticket or article/).once
      expect(logger).not_to have_received(:info).with(/Daily report/)

      allow(recorder).to receive(:record).and_return(false)
      driver.process({}, message, double('channel'))
      expect(logger).to have_received(:info).once
    end

    it 'processes everyone else normally' do
      allow(Rails.logger).to receive(:error)
      other = message.merge(from_user_id: 'bbbbbbbb-0000-0000-0000-000000000000', from_email: 'ann@example.com', from_display_name: 'Ann')
      driver.process({}, other, double('channel'))
      # Past the blocklist the driver looks up Zammad's Transaction class (absent in this unit test).
      expect(Rails.logger).to have_received(:error).with('KC Teams Chat: Transaction class not found')
      expect(recorder).not_to have_received(:record)
    end

    it 'never lets a broken blocklist stop ticket creation' do
      allow(Kc::TeamsSenderBlocklist).to receive(:blocked_message).and_raise(StandardError, 'boom')
      allow(Rails.logger).to receive(:error)
      driver.process({}, message, double('channel'))
      expect(Rails.logger).to have_received(:error).with(/sender blocklist check failed/)
      expect(Rails.logger).to have_received(:error).with('KC Teams Chat: Transaction class not found')
    end

    it 'keeps blocked senders out of the earlier-conversation note' do
      allow(driver).to receive(:context_message_count).and_return(5)
      graph = double('graph')
      allow(driver).to receive(:build_graph_client).and_return(graph)
      allow(graph).to receive(:list_chat_messages).and_return(
        'value' => [{ 'id' => 'old-1', 'messageType' => 'message', 'createdDateTime' => '2026-12-01T14:00:00Z',
                      'from' => { 'user' => { 'id' => user_oid, 'displayName' => 'Assistant' } },
                      'body' => { 'content' => 'private report' } }],
      )
      expect(Ticket::Article).not_to receive(:new)
      driver.send(:add_context_note, double('ticket', id: 1), double('channel'), message.merge(message_id: 'new').with_indifferent_access)
    end
  end
end
