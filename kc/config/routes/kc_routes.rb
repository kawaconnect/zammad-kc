# KC custom API routes.
# Auto-loaded by Zammad's config/routes.rb which globs config/routes/*.rb.

Zammad::Application.routes.draw do
  scope '/api/v1/kc', as: :kc do
    # Time entry CRUD (ticket sidebar)
    get    'tickets/:ticket_id/time_entries',     to: 'kc/time_management#ticket_entries'
    post   'tickets/:ticket_id/time_entries',     to: 'kc/time_management#create_entry'
    delete 'tickets/:ticket_id/time_entries/:id', to: 'kc/time_management#destroy_entry'
    get    'time_entry_options',                  to: 'kc/time_management#form_options'

    # Reporting (admin)
    get 'time_management/by_user/:year/:month',         to: 'kc/time_management#by_user'
    get 'time_management/by_organization/:year/:month',  to: 'kc/time_management#by_organization'

    # Teams Chat channel admin
    get    'teams_chat_channels',              to: 'kc/teams_chat_channels#index'
    post   'teams_chat_channels/authorize',    to: 'kc/teams_chat_channels#authorize_oauth'
    match  'teams_chat_channels/callback',     to: 'kc/teams_chat_channels#callback', via: [:get, :post]
    put    'teams_chat_channels/:id',          to: 'kc/teams_chat_channels#update'
    post   'teams_chat_channels/:id/enable',   to: 'kc/teams_chat_channels#enable'
    post   'teams_chat_channels/:id/disable',  to: 'kc/teams_chat_channels#disable'
    post   'teams_chat_channels/:id/reauthenticate', to: 'kc/teams_chat_channels#reauthenticate'
    post   'teams_chat_channels/:id/sync_directory', to: 'kc/teams_chat_channels#sync_directory'
    get    'teams_chat_channels/:id/sync_runs',  to: 'kc/teams_chat_channels#sync_runs'
    post   'teams_chat_channels/:id/sync_runs/:run_id/cancel', to: 'kc/teams_chat_channels#cancel_sync_run'
    delete 'teams_chat_channels/:id',          to: 'kc/teams_chat_channels#destroy'

    # Teams sender blocklist (admin.kc_teams_blocklist)
    get    'teams_chat_blocklist',             to: 'kc/teams_chat_blocklist#show'
    put    'teams_chat_blocklist',             to: 'kc/teams_chat_blocklist#update'
    get    'teams_chat_blocked_messages',      to: 'kc/teams_chat_blocklist#blocked_messages'

    # Teams Chat webhook (public, no auth, validated by clientState)
    post 'teams_chat_webhook', to: 'kc/teams_chat_webhook#webhook'

    # RingCentral SMS channel admin
    get    'ringcentral_sms_channels',                to: 'kc/ringcentral_sms_channels#index'
    post   'ringcentral_sms_channels/authorize',      to: 'kc/ringcentral_sms_channels#authorize_oauth'
    match  'ringcentral_sms_channels/callback',       to: 'kc/ringcentral_sms_channels#callback', via: [:get, :post]
    get    'ringcentral_sms_channels/pending_setup',  to: 'kc/ringcentral_sms_channels#pending_setup'
    post   'ringcentral_sms_channels/complete_setup', to: 'kc/ringcentral_sms_channels#complete_setup'
    put    'ringcentral_sms_channels/:id',            to: 'kc/ringcentral_sms_channels#update'
    post   'ringcentral_sms_channels/:id/reauthenticate', to: 'kc/ringcentral_sms_channels#reauthenticate'
    post   'ringcentral_sms_channels/:id/sync_contacts', to: 'kc/ringcentral_sms_channels#sync_contacts'
    post   'ringcentral_sms_channels/:id/enable',     to: 'kc/ringcentral_sms_channels#enable'
    post   'ringcentral_sms_channels/:id/disable',    to: 'kc/ringcentral_sms_channels#disable'
    delete 'ringcentral_sms_channels/:id',            to: 'kc/ringcentral_sms_channels#destroy'

    # FreePBX phone integration (the second ring layer under RingCentral)
    get    'freepbx_channels',                        to: 'kc/freepbx_channels#index'
    post   'freepbx_channels',                        to: 'kc/freepbx_channels#create'
    put    'freepbx_channels/:id',                    to: 'kc/freepbx_channels#update'
    post   'freepbx_channels/:id/test',               to: 'kc/freepbx_channels#test'
    post   'freepbx_channels/:id/enable',             to: 'kc/freepbx_channels#enable'
    post   'freepbx_channels/:id/disable',            to: 'kc/freepbx_channels#disable'
    delete 'freepbx_channels/:id',                    to: 'kc/freepbx_channels#destroy'

    # RingCentral SMS webhook (public, no auth, validated by subscription lookup)
    post 'ringcentral_sms_webhook', to: 'kc/ringcentral_sms_webhook#webhook'
    post 'freepbx_sms_webhook',     to: 'kc/freepbx_sms_webhook#webhook'

    # Scheduled articles (agent-facing)
    get    'tickets/:ticket_id/scheduled_articles',     to: 'kc/scheduled_articles#index'
    post   'tickets/:ticket_id/scheduled_articles',     to: 'kc/scheduled_articles#create'
    delete 'tickets/:ticket_id/scheduled_articles/:id', to: 'kc/scheduled_articles#destroy'

    # API Health Check (admin)
    get    'api_health_check',            to: 'kc/api_health_check#index'
    put    'api_health_check',            to: 'kc/api_health_check#update'
    post   'api_health_check/check_now',  to: 'kc/api_health_check#check_now'

    # Bulk merge (agent-facing)
    post 'bulk_merge', to: 'kc/bulk_merge#create'

    # New conversation initiation (agent-facing)
    post 'conversations/sms',            to: 'kc/new_conversations#sms'
    post 'conversations/teams',          to: 'kc/new_conversations#teams'
    get  'conversations/sms_users',      to: 'kc/new_conversations#sms_users'
    get  'conversations/sms_channels',   to: 'kc/new_conversations#sms_channels'
    post 'conversations/freepbx_sms',         to: 'kc/new_conversations#freepbx_sms'
    get  'conversations/freepbx_sms_numbers', to: 'kc/new_conversations#freepbx_sms_numbers'
    get  'conversations/teams_contacts', to: 'kc/new_conversations#teams_contacts'
    get  'conversations/teams_channels', to: 'kc/new_conversations#teams_channels'
    get  'conversations/groups',         to: 'kc/new_conversations#groups'
    get  'conversations/draft_state',    to: 'kc/new_conversations#draft_state'
  end
end
