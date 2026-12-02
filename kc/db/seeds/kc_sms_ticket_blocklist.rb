# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

Kc::SmsTicketBlocklist.ensure_permission!
Kc::SmsTicketBlocklist.ensure_setting!

# The Teams sender blocklist rides on the same seed hook (patch
# sms-ticket-blocklist-seed.patch loads this file from db/seeds/settings.rb).
Kc::TeamsSenderBlocklist.ensure_access!
