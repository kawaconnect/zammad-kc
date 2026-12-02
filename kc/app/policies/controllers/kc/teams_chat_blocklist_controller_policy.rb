# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

# KC: the Teams sender blocklist. Admins have it through admin; an API token
# can hold only admin.kc_teams_blocklist.
class Controllers::Kc::TeamsChatBlocklistControllerPolicy < Controllers::ApplicationControllerPolicy
  default_permit!('admin.kc_teams_blocklist')
end
