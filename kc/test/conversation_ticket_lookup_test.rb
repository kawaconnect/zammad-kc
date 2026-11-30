# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

# An inbound text or Teams message threads into the ticket the agent is waiting on, however long
# the customer took. Runs against an isolated in-memory database.
# ruby kc/test/conversation_ticket_lookup_test.rb
require 'active_record'
require 'active_support/all'
require 'active_support/testing/time_helpers'
ARGV.unshift('--options', File::NULL)
require 'rspec/autorun'

ActiveRecord::Base.establish_connection(adapter: 'sqlite3', database: ':memory:')
ActiveRecord::Schema.verbose = false
ActiveRecord::Schema.define do
  create_table(:ticket_state_types) { |t| t.string :name }
  create_table(:ticket_states) do |t|
    t.string :name
    t.integer :state_type_id
    t.boolean :default_follow_up, default: false
  end
  create_table(:tickets) do |t|
    t.integer :state_id
    t.datetime :pending_time
    t.text :preferences
    t.timestamps
  end
end

module Kc; end
class Ticket < ActiveRecord::Base
  serialize :preferences, coder: YAML
  belongs_to :state, class_name: 'Ticket::State'
  class StateType < ActiveRecord::Base; end
  class State < ActiveRecord::Base
    belongs_to :state_type, class_name: 'Ticket::StateType'
  end
end

repo = File.expand_path('../..', __dir__)
require "#{repo}/kc/app/models/concerns/kc/resets_waiting_for_reply_state"
require "#{repo}/kc/app/services/kc/conversation_ticket_lookup"
class Channel
  module Driver; end
end
require "#{repo}/kc/app/models/channel/driver/kc_microsoft_teams_chat"

RSpec.configure do |config|
  config.include ActiveSupport::Testing::TimeHelpers
  config.before do
    Time.zone = 'UTC'
    travel_to Time.zone.parse('2026-11-30 12:00:00')
    Ticket.delete_all
    Ticket::State.delete_all
    Ticket::StateType.delete_all
  end
  config.after { travel_back }
end

RSpec.describe Kc::ConversationTicketLookup do
  def state(name, type, follow_up: false)
    type_row = Ticket::StateType.find_or_create_by!(name: type)
    Ticket::State.create!(name: name, state_type: type_row, default_follow_up: follow_up)
  end

  def ticket(state, key: '+14125550100:+14125559999', idle: 3.days)
    Ticket.create!(state: state, preferences: { freepbx_sms: { conversation_key: key } },
                   created_at: idle.ago - 1.day, updated_at: idle.ago)
  end

  let!(:open_state) { state('open', 'open', follow_up: true) }
  let(:scope) { Ticket.where('preferences LIKE ?', '%conversation_key: "+14125550100:+14125559999"%') }

  def lookup(window = 24, **opts)
    described_class.call(scope, window, **opts)
  end

  it 'threads into a waiting for reply ticket idle past the thread window' do
    waiting = ticket(state('waiting for reply', 'open'))
    expect(lookup).to eq(waiting)
  end

  it 'threads into pending reminder and pending action tickets past the window' do
    reminder = ticket(state('pending reminder', 'pending reminder'))
    expect(lookup).to eq(reminder)
    reminder.destroy
    action = ticket(state('pending close', 'pending action'))
    expect(lookup).to eq(action)
  end

  it 'still lets a plain open ticket age out of the window' do
    ticket(open_state)
    expect(lookup).to be_nil
    recent = ticket(open_state, idle: 1.hour)
    expect(lookup).to eq(recent)
  end

  it 'creates a new ticket when the only match is closed or merged' do
    ticket(state('closed', 'closed'), idle: 1.hour)
    ticket(state('merged', 'merged'), idle: 1.hour)
    expect(lookup).to be_nil
    expect(lookup(0)).to be_nil
  end

  it 'does not match another number' do
    ticket(state('waiting for reply', 'open'), key: '+14125550177:+14125559999')
    expect(lookup).to be_nil
  end

  it 'prefers the most recently updated match' do
    waiting_state = state('waiting for reply', 'open')
    ticket(waiting_state, idle: 5.days)
    newer = ticket(waiting_state, idle: 2.days)
    expect(lookup).to eq(newer)
  end

  it 'returns closed tickets only for backfill' do
    closed = ticket(state('closed', 'closed'), idle: 1.hour)
    expect(lookup(0, include_closed: true)).to eq(closed)
  end

  describe '.reopen_if_pending' do
    it 'moves a pending ticket back to open and clears the pending time' do
      pending = ticket(state('pending reminder', 'pending reminder'))
      pending.update_columns(pending_time: 1.day.from_now)
      described_class.reopen_if_pending(pending)
      expect(pending.reload.state).to eq(open_state)
      expect(pending.pending_time).to be_nil
    end

    it 'leaves other states to the article hook' do
      waiting = ticket(state('waiting for reply', 'open'))
      described_class.reopen_if_pending(waiting)
      expect(waiting.reload.state.name).to eq('waiting for reply')
    end
  end

  describe 'Teams chat driver' do
    let(:driver) { Channel::Driver::KcMicrosoftTeamsChat.new }
    let(:chat) { 'tenant-1:19:alice@unq.gbl.spaces' }

    def teams_ticket(state, key: chat, idle: 3.days)
      Ticket.create!(state: state, preferences: { teams_chat: { conversation_key: key } },
                     created_at: idle.ago - 1.day, updated_at: idle.ago)
    end

    it 'threads into a waiting for reply chat ticket past the window' do
      waiting = teams_ticket(state('waiting for reply', 'open'))
      expect(driver.send(:find_existing_ticket, chat, 24)).to eq(waiting)
    end

    it 'threads into a pending reminder chat ticket past the window' do
      pending = teams_ticket(state('pending reminder', 'pending reminder'))
      expect(driver.send(:find_existing_ticket, chat, 24)).to eq(pending)
    end

    it 'does not match closed or merged chat tickets' do
      teams_ticket(state('closed', 'closed'), idle: 1.hour)
      teams_ticket(state('merged', 'merged'), idle: 1.hour)
      expect(driver.send(:find_existing_ticket, chat, 24)).to be_nil
      expect(driver.send(:find_existing_ticket, chat, 0)).to be_nil
    end

    it 'does not match another sender chat' do
      teams_ticket(state('waiting for reply', 'open'), key: 'tenant-1:19:bob@unq.gbl.spaces')
      expect(driver.send(:find_existing_ticket, chat, 24)).to be_nil
    end

    it 'lets a plain open chat ticket age out of the window' do
      teams_ticket(open_state)
      expect(driver.send(:find_existing_ticket, chat, 24)).to be_nil
      expect(driver.send(:find_existing_ticket, chat, 0)).not_to be_nil
    end
  end
end
