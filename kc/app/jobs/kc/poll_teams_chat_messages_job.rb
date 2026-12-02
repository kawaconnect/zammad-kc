# KC: Polling job for Teams chat messages.
#
# Runs every 30 seconds via Scheduler. Two modes per cycle:
#   - Active chats (have any open ticket): polled every run
#   - Full discovery (list all chats via Graph API): every 5 minutes
#
# Only processes messages created after the channel was connected, so
# historical messages from before enrollment are never imported.
#
# Safety:
#   - safe_constantize on KC classes
#   - Per-channel rescue so one broken channel doesn't stop the others
#   - Skips own bot messages (Zammad-sent via communicate job)
#   - Detects agent/staff senders by email → creates internal notes
#   - Skips messages older than channel creation time
#   - Deduplicates by Graph message ID
class Kc::PollTeamsChatMessagesJob < ApplicationJob

  def perform
    Channel.where(area: 'MicrosoftTeamsChat::Account', active: true).find_each do |channel|
      poll_channel(channel)
    rescue => e
      Rails.logger.error "KC Teams Poll: Failed for channel #{channel.id}: #{e.message}"
    end
  end

  # Class method called by Scheduler
  def self.perform_now
    new.perform
  end

  private

  def poll_channel(channel)
    graph_class = 'Kc::MicrosoftTeamsGraph'.safe_constantize
    if graph_class.nil?
      Rails.logger.error 'KC Teams Poll: MicrosoftTeamsGraph class not found'
      return
    end

    begin
      graph = graph_class.with_channel_tokens(channel)
    rescue => e
      Rails.logger.error "KC Teams Poll: Token refresh failed for channel #{channel.id}: #{e.message}, " \
                         'ALL polling skipped for this channel until token is fixed. ' \
                         'Reauthenticate the channel in Admin > KC Extensions > Teams Chat.'
      return
    end

    opts = channel.options.with_indifferent_access

    # Cache user email lookups within this poll cycle to avoid rate limits
    @user_email_cache = {}

    # Initialize subscription manager for auto-creating webhooks
    manager_class = 'Kc::TeamsSubscriptionManager'.safe_constantize
    @subscription_manager = manager_class&.new(channel)
    @subscribable_chat_ids = if @subscription_manager.respond_to?(:subscribable_chat_ids)
                               @subscription_manager.subscribable_chat_ids
                             else
                               Set.new
                             end

    # Always poll chats that have open tickets, no lookback window.
    # Discovery is only needed for finding NEW chats without tickets yet.
    active_chat_ids = active_chat_ids_for(channel)
    active_chat_ids.each do |chat_id|
      poll_chat(channel, graph, chat_id, opts[:tenant_id], subscribe: true)
    rescue => e
      Rails.logger.error "KC Teams Poll: Failed for active chat #{chat_id}: #{e.message}"
    end

    # Full discovery via Graph API at configurable interval
    discovery_interval = (Setting.get('kc_teams_chat_discovery_interval_minutes')&.to_i || 5).clamp(1, 60).minutes
    last_discovery = opts[:last_poll_discovery_at]
    if last_discovery.blank? || Time.zone.parse(last_discovery.to_s) < discovery_interval.ago
      discover_and_poll(channel, graph, opts, active_chat_ids)
    end
  end

  # Returns chat_ids that have ANY open ticket, always poll these every cycle.
  # Only chats from this channel's own tenant: each channel is a different
  # Microsoft 365 tenant, and Graph answers 403 for another tenant's chat, so
  # polling every channel's tickets through every account just fails.
  def active_chat_ids_for(channel)
    closed_state_ids = Ticket::State
                         .joins(:state_type)
                         .where(ticket_state_types: { name: 'closed' })
                         .select(:id)
    tenant_id = channel.options.with_indifferent_access[:tenant_id].to_s

    Ticket.where('preferences LIKE ?', '%teams_chat%')
          .where.not(state_id: closed_state_ids)
          .select(:id, :preferences)
          .filter_map do |t|
            teams_chat = t.preferences['teams_chat'] || {}
            teams_chat['chat_id'] if self.class.same_tenant?(teams_chat, tenant_id)
          end
          .uniq
  end

  # True when a ticket's Teams chat belongs to the channel's tenant. Tickets
  # without a recorded tenant (older data) keep the previous behaviour.
  def self.same_tenant?(teams_chat, tenant_id)
    ticket_tenant = teams_chat['tenant_id'].to_s
    ticket_tenant.blank? || tenant_id.blank? || ticket_tenant.casecmp?(tenant_id)
  end

  def discover_and_poll(channel, graph, opts, already_polled_ids)
    total_discovered = 0

    begin
      graph.list_chats(top: 50) do |batch|
        total_discovered += batch.size

        batch.each do |chat|
          chat_id = chat['id'] || chat[:id]
          next if chat_id.blank?
          next if already_polled_ids.include?(chat_id)

          # Pass chat info from discovery to avoid extra API call. A webhook
          # only for chats with a recent ticket: a first message in any other
          # chat is caught by this discovery pass, and the chat gets its
          # subscription once a ticket exists. Subscribing every chat ever
          # seen (meetings included) is what exhausted Graph's quota.
          poll_chat(channel, graph, chat_id, opts[:tenant_id], chat_info: chat, subscribe: @subscribable_chat_ids.include?(chat_id))
        rescue => e
          chat_id_safe = (chat['id'] || chat[:id]) rescue 'unknown'
          Rails.logger.error "KC Teams Poll: Failed for discovered chat #{chat_id_safe}: #{e.message}"
        end
      end
    rescue => e
      Rails.logger.error "KC Teams Poll: Failed to list chats for channel #{channel.id}: #{e.message}"
      return
    end

    Rails.logger.info "KC Teams Poll: Discovery found #{total_discovered} chats for channel #{channel.id}"

    # Record discovery time (locked to avoid race with concurrent token persistence)
    channel.with_lock do
      channel.reload
      channel.options[:last_poll_discovery_at] = Time.current.iso8601
      channel.save!
    end
  rescue => e
    Rails.logger.error "KC Teams Poll: Discovery failed for channel #{channel.id}: #{e.message}"
  end

  def poll_chat(channel, graph, chat_id, tenant_id, chat_info: nil, subscribe: true)
    # Automatically create webhook subscription for this chat (if not already exists)
    if subscribe && @subscription_manager
      begin
        @subscription_manager.ensure_subscription(chat_id)
      rescue => e
        Rails.logger.debug "KC Teams Poll: Failed to ensure subscription for chat #{chat_id}: #{e.message}"
        # Non-critical: continue polling even if webhook creation fails
      end
    end

    # Fetch chat details if not already provided (needed for group chat topic)
    chat_info ||= begin
      graph.get_chat(chat_id)
    rescue => e
      Rails.logger.debug "KC Teams Poll: Could not fetch chat details for #{chat_id}: #{e.message}"
      {}
    end
    chat_type = chat_info['chatType'] || chat_info[:chatType]
    chat_topic = chat_info['topic'] || chat_info[:topic]
    chat_members = chat_info['members'] || chat_info[:members] || []

    Channel::Driver::KcMicrosoftTeamsChat.new.sync_chat_title(channel, chat_id, tenant_id, chat_info) if chat_info.present?

    result = graph.list_chat_messages(chat_id, top: 20)
    messages = result['value'] || result[:value] || []

    # Determine cutoff date
    # Use poll_cutoff_date if configured (to avoid importing messages from
    # before the addon was deployed). Otherwise use channel creation time.
    opts = channel.options.with_indifferent_access
    cutoff_date = opts[:poll_cutoff_date]
    channel_created_at = if cutoff_date.present?
                           Time.zone.parse(cutoff_date.to_s) rescue channel.created_at
                         else
                           channel.created_at
                         end

    driver = Channel::Driver::KcMicrosoftTeamsChat.new

    messages.each do |message|
      # Only process user messages (not system/event messages)
      message_type = message['messageType'] || message[:messageType]
      next if message_type != 'message'

      # Skip messages from before the channel was created
      msg_created = message['createdDateTime'] || message[:createdDateTime]
      if msg_created.present?
        msg_time = Time.zone.parse(msg_created.to_s) rescue nil
        next if msg_time && msg_time < channel_created_at
      end

      from      = message['from'] || message[:from] || {}
      from_user = from['user'] || from[:user] || {}
      from_app  = from['application'] || from[:application] || {}
      body      = message['body'] || message[:body] || {}

      sender_id = (from_user['id'] || from_user[:id]).to_s

      # Check if sender is the connected account (Zammad service user).
      # DON'T skip these messages, they might be sent directly in Teams
      # (not through Zammad). The driver's dedup check handles Zammad-sent
      # messages via message_id. If the message isn't in Zammad, it was sent
      # directly in Teams and should be captured as an internal note.
      is_connected_account = sender_id.present? && sender_id == channel.options[:user_id].to_s

      # Look up sender email and UPN via Graph API (cached per poll cycle)
      sender_email = nil
      sender_upn   = nil
      if sender_id.present?
        if @user_email_cache.key?(sender_id)
          sender_email, sender_upn = @user_email_cache[sender_id]
        else
          begin
            user_info = graph.get_user(sender_id)
            sender_upn   = user_info['userPrincipalName'] || user_info[:userPrincipalName]
            sender_email = user_info['mail'] || user_info[:mail] || sender_upn
          rescue => e
            Rails.logger.debug "KC Teams Poll: Could not fetch user #{sender_id}: #{e.message}"
          end
          @user_email_cache[sender_id] = [sender_email, sender_upn]
        end
      end

      # Detect if sender is a Zammad agent/admin by email OR is the connected account
      is_agent = false
      if is_connected_account
        # Messages from the connected account (Zammad service user) sent directly
        # in Teams should be treated as agent messages for context capture.
        is_agent = true
        Rails.logger.debug "KC Teams Poll: Detected connected account message in chat #{chat_id}, treating as agent for context capture"
      elsif sender_email.present?
        agent_user = User.find_by(email: sender_email.downcase)
        is_agent = agent_user.present? && (agent_user.role?('Agent') || agent_user.role?('Admin'))
        if is_agent
          Rails.logger.debug "KC Teams Poll: Detected agent message from #{sender_email} in chat #{chat_id}"
        end
      end

      message_data = {
        chat_id:           chat_id,
        message_id:        message['id'] || message[:id],
        from_user_id:      sender_id,
        from_display_name: from_user['displayName'] || from_user[:displayName],
        from_email:        sender_email,
        from_upn:          sender_upn,
        # Bots and apps post as an application, not a user (sender blocklist).
        from_app_id:           from_app['id'] || from_app[:id],
        from_app_display_name: from_app['displayName'] || from_app[:displayName],
        body_content:      body['content'] || body[:content],
        body_content_type: body['contentType'] || body[:contentType],
        created_at:        msg_created,
        tenant_id:         tenant_id,
        is_agent:          is_agent,
        chat_type:         chat_type,
        chat_topic:        chat_topic,
        chat_members:      chat_members,
        attachments:       message['attachments'] || message[:attachments] || [],
        hosted_contents:   message['hostedContents'] || message[:hostedContents] || [],
      }

      # process() handles dedup internally via message_id
      driver.process(channel.options, message_data, channel)
    rescue => e
      msg_id = (message['id'] || message[:id]) rescue 'unknown'
      Rails.logger.error "KC Teams Poll: Failed to process message #{msg_id}: #{e.message}"
    end
  end

end
