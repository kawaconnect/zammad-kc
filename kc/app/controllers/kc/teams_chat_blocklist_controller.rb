# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

# KC: the Teams sender blocklist for admins and API tokens holding
# admin.kc_teams_blocklist (kc-ops). The list itself is the setting
# kc_teams_chat_blocked_senders; this endpoint adds entry-level edits and
# the quarantine of blocked messages.
#
#   GET /api/v1/kc/teams_chat_blocklist           list, parsed entries, quarantine flag
#   PUT /api/v1/kc/teams_chat_blocklist           { add: [], remove: [] } or { blocked_senders: "<text>" },
#                                                 optional { quarantine: true|false }
#   GET /api/v1/kc/teams_chat_blocked_messages    quarantined messages, newest first (?limit=)
class Kc::TeamsChatBlocklistController < ApplicationController
  prepend_before_action :authenticate_and_authorize!

  def show
    render json: state
  end

  def update
    blocklist = Kc::TeamsSenderBlocklist
    current   = Setting.get(blocklist::SETTING_NAME).to_s
    result    = { added: [], removed: [] }

    if params.key?(:blocked_senders)
      text = params[:blocked_senders].to_s
      blocklist.validate!(text)
      Setting.set(blocklist::SETTING_NAME, text.strip) if text.strip != current
    elsif params.key?(:add) || params.key?(:remove)
      result = blocklist.edit(current, add: Array(params[:add]), remove: Array(params[:remove]))
      Setting.set(blocklist::SETTING_NAME, result[:value]) if result[:value] != current
    end

    if params.key?(:quarantine)
      Setting.set(blocklist::QUARANTINE_SETTING_NAME, ActiveModel::Type::Boolean.new.cast(params[:quarantine]) == true)
    end

    render json: state.merge(added: result[:added], removed: result[:removed])
  rescue ArgumentError, ActiveRecord::RecordInvalid => e
    render json: { error: e.message }, status: :unprocessable_content
  end

  def blocked_messages
    model = Kc::TeamsBlockedMessage
    rows  = model.table_exists? ? model.recent(params[:limit] || 100).map(&:to_api_hash) : []
    render json: { messages: rows, quarantine: Kc::TeamsSenderBlocklist.quarantine?,
                   retention_days: model::RETENTION_DAYS }
  end

  private

  def state
    blocklist = Kc::TeamsSenderBlocklist
    value     = Setting.get(blocklist::SETTING_NAME).to_s
    entries   = blocklist.entries(value).map do |entry|
      rule = blocklist.rule(entry)
      { entry: entry, rule: rule&.to_s, kind: rule&.kind, valid: !rule.nil? }
    end
    count = Kc::TeamsBlockedMessage.table_exists? ? Kc::TeamsBlockedMessage.count : 0
    { blocked_senders: value, entries: entries, quarantine: blocklist.quarantine?, blocked_messages: count }
  end
end
