# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

# KC 0.0.23: Teams sender blocklist (setting, permission, quarantine table).
# Idempotent: every step checks first.
class AddKcTeamsSenderBlocklist < ActiveRecord::Migration[7.0]
  def up
    if !table_exists?(:kc_teams_blocked_messages)
      create_table :kc_teams_blocked_messages do |t|
        t.integer  :channel_id
        t.string   :chat_id,          limit: 255, null: false
        t.string   :graph_message_id, limit: 255, null: false
        t.string   :sender_user_id,   limit: 64
        t.string   :sender_app_id,    limit: 64
        t.string   :sender_name,      limit: 255
        t.string   :sender_email,     limit: 255
        t.string   :matched_rule,     limit: 300
        t.string   :chat_type,        limit: 30
        t.text     :body
        t.datetime :message_created_at, limit: 3
        t.timestamps limit: 3

        t.index :graph_message_id, unique: true
        t.index :created_at
      end
    end

    Kc::TeamsSenderBlocklist.ensure_access!
  end

  def down
    drop_table :kc_teams_blocked_messages if table_exists?(:kc_teams_blocked_messages)
    Setting.find_by(name: Kc::TeamsSenderBlocklist::SETTING_NAME)&.destroy!
    Setting.find_by(name: Kc::TeamsSenderBlocklist::QUARANTINE_SETTING_NAME)&.destroy!
    Permission.find_by(name: Kc::TeamsSenderBlocklist::PERMISSION_NAME)&.destroy!
  end
end
