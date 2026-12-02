# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

# 0.0.23: the SMS blocklist setting was frontend: true without authentication,
# so Zammad sent the blocked numbers to signed-out visitors (/api/v1/signshow).
# It leaves the frontend config; admins and the API read it as before.
class HideKcSmsTicketBlocklistFromFrontend < ActiveRecord::Migration[7.0]
  def up
    Kc::SmsTicketBlocklist.ensure_access!
  end

  def down; end
end
