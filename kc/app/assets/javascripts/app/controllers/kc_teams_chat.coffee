# KC: Admin page for Microsoft Teams Chat channel management.
# Registered under KC Extensions > Teams Chat.
#
# Provides:
#   - List of connected Teams Chat accounts
#   - Add account via OAuth flow (client_id, secret, tenant, group)
#   - Edit account (group, thread window)
#   - Enable / Disable / Delete accounts

class KcTeamsChat extends App.ControllerSubContent
  @requiredPermission: 'admin'
  header: __('Teams Chat')

  events:
    'click .js-new':            'addAccount'
    'click .js-editAccount':    'editAccount'
    'click .js-deleteAccount':  'deleteAccount'
    'click .js-enableAccount':  'enableAccount'
    'click .js-disableAccount': 'disableAccount'
    'click .js-syncDirectory':      'syncDirectory'
    'click .js-viewSyncJobs':       'viewSyncJobs'
    'click .js-reauthenticate':     'reauthenticateAccount'
    'click .js-saveSettings':   'saveSettings'
    'click .js-saveBlocklist':  'saveBlocklist'
    'click .js-viewBlocked':    'viewBlocked'

  constructor: ->
    super
    @load()

  load: =>
    @startLoading()
    @ajax(
      id:   'kc_teams_chat_channels'
      type: 'GET'
      url:  "#{@apiPath}/kc/teams_chat_channels"
      success: (data) =>
        @stopLoading()
        App.Collection.loadAssets(data.assets)
        @channelIds = data.channel_ids || []
        @render()
      error: (xhr) =>
        @stopLoading()
        @html '<div class="alert alert--danger">' + App.i18n.translateInline('Failed to load Teams Chat channels.') + '</div>'
    )

  # App.Setting.get throws when a setting is not in the Spine collection;
  # one missing setting must not blank the whole page.
  setting: (name, fallback) ->
    try
      value = App.Setting.get(name)
      return fallback if !value?
      value
    catch
      fallback

  render: =>
    channels = []
    for id in @channelIds
      channel = App.Channel.find(id)
      if channel
        channels.push(channel)

    @html App.view('kc_teams_chat/index')(
      channels: channels
      settings:
        ticket_title_template:      @setting('kc_teams_chat_ticket_title_template', 'Teams Message from {user_name}')
        thread_window_hours:        @setting('kc_teams_chat_thread_window_hours', 24)
        context_messages:           @setting('kc_teams_chat_context_messages', 5)
        active_lookback_hours:      @setting('kc_teams_chat_active_lookback_hours', 2)
        discovery_interval_minutes: @setting('kc_teams_chat_discovery_interval_minutes', 2)
        deactivate_stale:           @setting('kc_teams_directory_deactivate_stale', false)
        sync_phone:                 @setting('kc_teams_directory_sync_phone', false)
        sync_job_title:             @setting('kc_teams_directory_sync_job_title', false)
        default_channel_id:         String(@setting('kc_teams_default_channel_id', '') || '')
        blocked_senders:            @setting('kc_teams_chat_blocked_senders', '')
        blocked_quarantine:         @setting('kc_teams_chat_blocked_quarantine', false) is true
    )

  addAccount: (e) =>
    e.preventDefault()
    new KcTeamsChatAccountAdd(
      container: @el.closest('.content')
      callback:  @load
    )

  editAccount: (e) =>
    e.preventDefault()
    id = $(e.currentTarget).closest('[data-id]').data('id')
    channel = App.Channel.find(id)
    return if !channel

    new KcTeamsChatAccountEdit(
      container:     @el.closest('.content')
      channel:       channel
      organizations: App.Organization.all()
      callback:      @load
    )

  deleteAccount: (e) =>
    e.preventDefault()
    id = $(e.currentTarget).closest('[data-id]').data('id')

    new App.ControllerConfirm(
      message: __('Are you sure you want to delete this Teams Chat account?')
      callback: =>
        @ajax(
          id:   "kc_teams_chat_delete_#{id}"
          type: 'DELETE'
          url:  "#{@apiPath}/kc/teams_chat_channels/#{id}"
          success: =>
            @load()
          error: (xhr) =>
            @notify(
              type: 'error'
              msg:  __('Failed to delete account.')
            )
        )
      container: @el.closest('.content')
    )

  enableAccount: (e) =>
    e.preventDefault()
    id = $(e.currentTarget).closest('[data-id]').data('id')
    @ajax(
      id:   "kc_teams_chat_enable_#{id}"
      type: 'POST'
      url:  "#{@apiPath}/kc/teams_chat_channels/#{id}/enable"
      success: =>
        @load()
      error: =>
        @notify(type: 'error', msg: __('Failed to enable account.'))
    )

  disableAccount: (e) =>
    e.preventDefault()
    id = $(e.currentTarget).closest('[data-id]').data('id')
    @ajax(
      id:   "kc_teams_chat_disable_#{id}"
      type: 'POST'
      url:  "#{@apiPath}/kc/teams_chat_channels/#{id}/disable"
      success: =>
        @load()
      error: =>
        @notify(type: 'error', msg: __('Failed to disable account.'))
    )

  syncDirectory: (e) =>
    e.preventDefault()
    id = $(e.currentTarget).closest('[data-id]').data('id')
    btn = $(e.currentTarget)
    btn.prop('disabled', true).text(App.i18n.translateInline('Syncing…'))
    @ajax(
      id:   "kc_teams_chat_sync_#{id}"
      type: 'POST'
      url:  "#{@apiPath}/kc/teams_chat_channels/#{id}/sync_directory"
      success: =>
        @notify(type: 'success', msg: __('Directory sync started. Refresh to see results.'))
        btn.prop('disabled', false).text(App.i18n.translateInline('Sync Now'))
      error: =>
        @notify(type: 'error', msg: __('Failed to start directory sync.'))
        btn.prop('disabled', false).text(App.i18n.translateInline('Sync Now'))
    )

  viewSyncJobs: (e) =>
    e.preventDefault()
    id = $(e.currentTarget).closest('[data-id]').data('id')
    channel = App.Channel.find(id)
    return if !channel

    # Standard (body-level) modal, NOT a container modal, so Bootstrap's
    # shown/hidden lifecycle events fire reliably. The viewer starts/stops its
    # polling timer in onShown/onClose, which depend on those events.
    new KcTeamsChatSyncJobs(
      channel: channel
    )

  reauthenticateAccount: (e) =>
    e.preventDefault()
    id = $(e.currentTarget).closest('[data-id]').data('id')
    @ajax(
      id:   "kc_teams_chat_reauth_#{id}"
      type: 'POST'
      url:  "#{@apiPath}/kc/teams_chat_channels/#{id}/reauthenticate"
      success: (data) =>
        if data.authorize_url && data.authorize_url.match(/^https:\/\//)
          window.location.href = data.authorize_url
        else
          @notify(type: 'error', msg: __('Invalid authorization URL received.'))
      error: (xhr) =>
        data = xhr.responseJSON || {}
        @notify(type: 'error', msg: data.error || __('Failed to start reauthentication.'))
    )

  saveSettings: (e) =>
    e.preventDefault()
    form = $(e.currentTarget).closest('.kc-teams-settings')

    settings =
      kc_teams_chat_ticket_title_template:      form.find('[name=ticket_title_template]').val() || 'Teams Message from {user_name}'
      kc_teams_chat_thread_window_hours:        parseInt(form.find('[name=thread_window_hours]').val()) || 24
      kc_teams_chat_context_messages:           Math.max(0, parseInt(form.find('[name=context_messages]').val()) || 0)
      kc_teams_chat_active_lookback_hours:      parseInt(form.find('[name=active_lookback_hours]').val()) || 2
      kc_teams_chat_discovery_interval_minutes: parseInt(form.find('[name=discovery_interval_minutes]').val()) || 2
      kc_teams_directory_deactivate_stale:      form.find('[name=deactivate_stale]').is(':checked')
      kc_teams_directory_sync_phone:            form.find('[name=sync_phone]').is(':checked')
      kc_teams_directory_sync_job_title:        form.find('[name=sync_job_title]').is(':checked')
      kc_teams_default_channel_id:              form.find('[name=default_channel_id]').val() || ''

    pending = Object.keys(settings).length
    failed  = false

    for name, value of settings
      do (name, value) =>
        App.Setting.set(name, value,
          done: =>
            pending -= 1
            if pending is 0 && !failed
              @notify(type: 'success', msg: __('Settings saved.'))
          fail: =>
            failed = true
            @notify(type: 'error', msg: __('Failed to save settings.'))
        )

  # The blocklist goes through its own endpoint, which validates every entry
  # and answers with a readable error.
  saveBlocklist: (e) =>
    e.preventDefault()
    form = $(e.currentTarget).closest('.kc-teams-blocklist')
    @ajax(
      id:          'kc_teams_chat_blocklist_save'
      type:        'PUT'
      url:         "#{@apiPath}/kc/teams_chat_blocklist"
      data:        JSON.stringify(
        blocked_senders: form.find('[name=blocked_senders]').val() || ''
        quarantine:      form.find('[name=blocked_quarantine]').is(':checked')
      )
      processData: true
      success: =>
        @notify(type: 'success', msg: __('Blocked senders saved.'))
        @load()
      error: (xhr) =>
        data = xhr.responseJSON || {}
        @notify(type: 'error', msg: data.error || __('Failed to save blocked senders.'), timeout: 8000)
    )

  viewBlocked: (e) =>
    e.preventDefault()
    new KcTeamsChatBlockedMessages()


# ---------------------------------------------------------------------------
# Blocked messages, kept while "Keep Blocked Messages" is on
# ---------------------------------------------------------------------------
class KcTeamsChatBlockedMessages extends App.ControllerModal
  head: __('Blocked Teams Messages')
  buttonSubmit: false
  buttonCancel: __('Close')
  large: true

  constructor: ->
    super
    @rows = null
    @ajax(
      id:   'kc_teams_chat_blocked_messages'
      type: 'GET'
      url:  "#{@apiPath}/kc/teams_chat_blocked_messages?limit=200"
      success: (data) =>
        @rows       = data.messages || []
        @quarantine = data.quarantine
        @update()
      error: =>
        @rows = []
        @update()
    )

  content: ->
    return App.i18n.translateContent('Loading...') if !@rows
    App.view('kc_teams_chat/blocked_messages')(
      rows:       @rows
      quarantine: @quarantine
    )


# ---------------------------------------------------------------------------
# Add account modal, collects Azure app credentials and initiates OAuth
# ---------------------------------------------------------------------------
class KcTeamsChatAccountAdd extends App.ControllerModal
  head: __('Add Teams Chat Account')
  buttonSubmit: __('Connect')
  buttonCancel: true

  content: ->
    groups = App.Group.all()
    App.view('kc_teams_chat/account_add')(
      groups: groups
    )

  onSubmit: (e) =>
    @formDisable(e)

    params = @formParams()

    if !params.client_id || !params.client_secret || !params.tenant_id
      @formEnable(e)
      @showAlert(__('Please fill in all required fields.'))
      return

    # POST credentials to server (never in URL/query string).
    # Server stores them in session and returns the Microsoft login URL.
    # Then we do a full-page GET redirect to that URL.
    @ajax(
      id:          'kc_teams_chat_authorize'
      type:        'POST'
      url:         "#{@apiPath}/kc/teams_chat_channels/authorize"
      data:        JSON.stringify(params)
      contentType: 'application/json'
      success: (data) =>
        if data.authorize_url && data.authorize_url.match(/^https:\/\//)
          window.location.href = data.authorize_url
        else
          @formEnable(e)
          @showAlert(__('Invalid authorization URL received.'))
      error: (xhr) =>
        @formEnable(e)
        data = xhr.responseJSON || {}
        @showAlert(App.Utils.htmlEscape(data.error) || __('Failed to start authorization.'))
    )


# ---------------------------------------------------------------------------
# Edit account modal, update group and thread window
# ---------------------------------------------------------------------------
class KcTeamsChatAccountEdit extends App.ControllerModal
  head: __('Edit Teams Chat Account')
  buttonSubmit: __('Save')
  buttonCancel: true

  content: ->
    groups = App.Group.all()
    organizations = @organizations || App.Organization.all()
    options = @channel.options || {}
    App.view('kc_teams_chat/account_edit')(
      channel:       @channel
      options:       options
      groups:        groups
      organizations: organizations
    )

  onSubmit: (e) =>
    @formDisable(e)

    params = @formParams()
    # Checkbox not included in formParams when unchecked, set explicitly
    params.directory_sync = @el.find('[name=directory_sync]').is(':checked')

    @ajax(
      id:   "kc_teams_chat_update_#{@channel.id}"
      type: 'PUT'
      url:  "#{@apiPath}/kc/teams_chat_channels/#{@channel.id}"
      data: JSON.stringify(params)
      contentType: 'application/json'
      success: =>
        @close()
        @callback() if @callback
      error: (xhr) =>
        @formEnable(e)
        data = xhr.responseJSON || {}
        @showAlert(App.Utils.htmlEscape(data.error) || __('Failed to save.'))
    )


# ---------------------------------------------------------------------------
# Sync Jobs modal, live view of directory-sync runs for a channel.
#
# Polls GET …/sync_runs every few seconds while open, shows queued / running /
# completed / failed / canceled runs, and offers Cancel for active runs.
# ---------------------------------------------------------------------------
class KcTeamsChatSyncJobs extends App.ControllerModal
  head: __('Directory Sync Jobs')
  buttonClose: true
  buttonCancel: false
  buttonSubmit: false
  large: true

  POLL_INTERVAL_MS: 3000

  statusMeta:
    queued:    { label: __('Queued'),    color: '#999999' }
    running:   { label: __('Running'),   color: '#1f8ceb' }
    completed: { label: __('Completed'), color: '#38ad69' }
    failed:    { label: __('Failed'),    color: '#e5450b' }
    canceled:  { label: __('Canceled'),  color: '#b8860b' }

  events:
    'click .js-cancelRun': 'cancelRun'

  content: ->
    '<div class="js-syncJobsBody"><div class="text-muted">' +
      App.i18n.translateInline('Loading…') + '</div></div>'

  onShown: (e) =>
    super
    @fetch()
    @pollTimer = setInterval(@fetch, @POLL_INTERVAL_MS)

  onClose: =>
    @stopPolling()

  release: =>
    @stopPolling()
    super

  stopPolling: =>
    if @pollTimer
      clearInterval(@pollTimer)
      @pollTimer = null

  fetch: =>
    @ajax(
      id:   "kc_teams_chat_sync_runs_#{@channel.id}"
      type: 'GET'
      url:  "#{@apiPath}/kc/teams_chat_channels/#{@channel.id}/sync_runs"
      success: (data) =>
        return if !@el or !@el.is(':visible')
        rows = (@formatRun(r) for r in (data.runs || []))
        @el.find('.js-syncJobsBody').html(
          App.view('kc_teams_chat/sync_jobs')(
            rows:  rows
            queue: data.queue || {}
          )
        )
      error: =>
        @el.find('.js-syncJobsBody').html(
          '<div class="alert alert--danger">' +
          App.i18n.translateInline('Failed to load sync jobs.') + '</div>'
        )
    )

  cancelRun: (e) =>
    e.preventDefault()
    runId = $(e.currentTarget).closest('[data-run-id]').data('run-id')
    return if !runId
    btn = $(e.currentTarget)
    btn.prop('disabled', true).text(App.i18n.translateInline('Canceling…'))
    @ajax(
      id:   "kc_teams_chat_cancel_run_#{runId}"
      type: 'POST'
      url:  "#{@apiPath}/kc/teams_chat_channels/#{@channel.id}/sync_runs/#{runId}/cancel"
      success: =>
        @fetch()
      error: =>
        @notify(type: 'error', msg: __('Failed to cancel sync job.'))
        @fetch()
    )

  formatRun: (r) =>
    meta = @statusMeta[r.status] || { label: r.status, color: '#999999' }
    active = r.status is 'queued' or r.status is 'running'
    {
      id:          r.id
      label:       App.i18n.translateInline(meta.label)
      color:       meta.color
      active:      active
      started:     @formatTime(r.started_at || r.created_at)
      duration:    @formatDuration(r)
      processed:   r.users_processed || 0
      created:     r.users_created || 0
      updated:     r.users_updated || 0
      deactivated: r.users_deactivated || 0
      error:       r.error
    }

  formatTime: (iso) =>
    return '-' if !iso
    try
      new Date(iso).toLocaleString()
    catch
      iso

  formatDuration: (r) =>
    secs = r.duration_seconds
    if !secs?
      return if r.status is 'running' then App.i18n.translateInline('running…') else '-'
    secs = Math.max(0, Math.round(secs))
    if secs < 60
      "#{secs}s"
    else
      "#{Math.floor(secs / 60)}m #{secs % 60}s"


# ---------------------------------------------------------------------------
# Register in admin navigation under KC Extensions
# ---------------------------------------------------------------------------
App.Config.set('KcTeamsChat', {
  prio:       2000
  name:       __('Teams Chat')
  parent:     '#kc_extensions'
  target:     '#kc_extensions/kc_teams_chat'
  controller: KcTeamsChat
  permission: ['admin']
}, 'NavBarAdmin')
