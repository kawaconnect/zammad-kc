# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

# KC: a Teams chat message dropped because its sender is on the Teams sender
# blocklist (Kc::TeamsSenderBlocklist). Rows exist only while the quarantine
# setting is on; they are kept RETENTION_DAYS and at most MAX_ROWS.
#
# Safety: table_exists? guard so the app boots before the migration runs.
class Kc::TeamsBlockedMessage < ApplicationModel
  self.table_name = 'kc_teams_blocked_messages'

  RETENTION_DAYS = 30
  MAX_ROWS       = 2000
  BODY_MAX       = 4000

  # Records one blocked message. Returns true the first time a message is seen
  # (the poller re-reads every chat's last messages every cycle), false after.
  def self.record(channel, message_data, rule, keep:)
    data = message_data.to_h.with_indifferent_access
    graph_id = data[:message_id].to_s
    return false if graph_id.blank?

    return first_sighting?(graph_id) if !keep || !table_exists?

    now = Time.current
    row = {
      channel_id:         channel&.id,
      chat_id:            data[:chat_id].to_s.truncate(255),
      graph_message_id:   graph_id.truncate(255),
      sender_user_id:     data[:from_user_id].to_s.truncate(64).presence,
      sender_app_id:      data[:from_app_id].to_s.truncate(64).presence,
      sender_name:        (data[:from_display_name].presence || data[:from_app_display_name]).to_s.truncate(255).presence,
      sender_email:       (data[:from_upn].presence || data[:from_email]).to_s.truncate(255).presence,
      matched_rule:       rule.to_s.truncate(300),
      chat_type:          data[:chat_type].to_s.truncate(30).presence,
      body:               plain_body(data[:body_content]),
      message_created_at: (Time.zone.parse(data[:created_at].to_s) rescue nil),
      created_at:         now,
      updated_at:         now,
    }
    inserted = insert_all([row], unique_by: :graph_message_id, returning: %w[id])
    return false if inserted.rows.empty?

    prune
    true
  rescue => e
    Rails.logger.warn "KC Teams Chat: could not keep blocked message #{graph_id}: #{e.message}"
    first_sighting?(graph_id)
  end

  # Without quarantine rows, the cache remembers which messages were logged.
  def self.first_sighting?(graph_id)
    Rails.cache.write("kc_teams_blocked:#{graph_id}", true, expires_in: 3.days, unless_exist: true) ? true : false
  rescue
    true
  end

  def self.plain_body(html)
    text = html.to_s.gsub(%r{<br\s*/?>|</p>|</div>|</li>}i, "\n")
    text = ActionController::Base.helpers.strip_tags(text)
    text = CGI.unescapeHTML(text.gsub('&nbsp;', ' ')).gsub(/[ \t]+/, ' ').gsub(/\n{3,}/, "\n\n").strip
    text.truncate(BODY_MAX).presence
  end

  def self.prune
    where(created_at: ...RETENTION_DAYS.days.ago).delete_all
    excess = count - MAX_ROWS
    where(id: order(:id).limit(excess).select(:id)).delete_all if excess.positive?
  end

  def self.recent(limit = 100)
    order(id: :desc).limit(limit.to_i.clamp(1, 500))
  end

  def to_api_hash
    {
      id:                 id,
      channel_id:         channel_id,
      chat_id:            chat_id,
      message_id:         graph_message_id,
      sender_user_id:     sender_user_id,
      sender_app_id:      sender_app_id,
      sender_name:        sender_name,
      sender_email:       sender_email,
      matched_rule:       matched_rule,
      chat_type:          chat_type,
      body:               body,
      message_created_at: message_created_at&.iso8601,
      created_at:         created_at&.iso8601,
    }
  end
rescue => e
  Rails.logger.warn "KC: TeamsBlockedMessage class body failed: #{e.message}"
end
