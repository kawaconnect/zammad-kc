# KC: Channel driver for Microsoft Teams Chat integration.
#
# This driver handles both inbound (process) and outbound (deliver) message
# flows for Teams chat conversations.
#
# Inbound flow:
#   Webhook/Poll → Job → driver.process(adapter_options, message_data, channel)
#   - Deduplicates by Graph message ID
#   - Creates or finds User from Teams user info
#   - Threads messages into tickets by conversation_key + time window
#   - Customer messages: creates Ticket::Article with type 'teams_chat_message'
#   - Agent messages (sent from Teams app, not Zammad): creates internal note
#     labeled "Sent via Teams" for conversation context
#
# Outbound flow:
#   Agent article → Job → driver.deliver(options, article_attributes)
#   - Sends message via Graph API POST /chats/{id}/messages
#
# Hardening:
#   - safe_constantize on all KC/upstream classes that could be renamed
#   - Defensive nil checks throughout
#   - SQL LIKE properly sanitized
#   - Conforms to Zammad's Channel#process call convention:
#       driver.process(adapter_options, params, channel)
#
class Channel::Driver::KcMicrosoftTeamsChat

  def fetchable?(_channel = nil)
    false
  end

  # Process an inbound Teams chat message.
  #
  # Conforms to Zammad's Channel#process call convention:
  #   driver.process(adapter_options, params, channel)
  #
  # The jobs also call this method directly with the same signature.
  #
  # @param _adapter_options [Hash] channel options (unused, we read from channel directly)
  # @param message_data [Hash] parsed Graph message payload with keys:
  #   :chat_id, :message_id, :from_user_id, :from_display_name,
  #   :from_email, :body_content, :body_content_type, :created_at,
  #   :tenant_id
  # @param channel [Channel] the Teams Chat channel
  # @return [Hash, nil] { ticket:, article: } or nil if duplicate
  def process(_adapter_options, message_data, channel)
    message_data = message_data.with_indifferent_access

    # Dedup: skip if we already have an article with this Graph message ID.
    message_id = "teams_chat:#{message_data[:message_id]}"
    return nil if Ticket::Article.exists?(message_id: message_id)

    # Blocked senders (bots, service accounts): no user, ticket or article.
    return nil if blocked_sender?(message_data, channel)

    transaction_class = 'Transaction'.safe_constantize
    if transaction_class.nil?
      Rails.logger.error 'KC Teams Chat: Transaction class not found'
      return nil
    end

    # The webhook job and the 30-second poll can pick up the same message at
    # the same moment; both passed the check above and filed it twice (and on
    # a chat's first message, opened two tickets). One chat is processed at a
    # time, and the dedup check is repeated once the lock is held.
    ActiveRecord::Base.transaction do
      lock_chat!(message_data[:chat_id])
      next nil if Ticket::Article.exists?(message_id: message_id)

      process_message(message_data, channel, transaction_class, message_id)
    end
  end

  # Deliver an outbound message to a Teams chat.
  #
  # @param options [Hash] channel options containing OAuth credentials
  # @param attr [Hash] article attributes (:body, :chat_id, etc.)
  # @param _notification [Boolean] ignored
  # @return [Hash] Graph API response with created message data
  def deliver(options, attr, _notification = false, channel: nil)
    return if Setting.get('import_mode')

    attr = attr.with_indifferent_access

    graph_class = 'Kc::MicrosoftTeamsGraph'.safe_constantize
    raise 'KC Teams Chat: MicrosoftTeamsGraph class not found' if graph_class.nil?

    # Look up channel if not passed (e.g. when called from Zammad's Channel#deliver)
    if channel.nil?
      channel = Channel.find_by(area: 'MicrosoftTeamsChat::Account', active: true)
      raise 'KC Teams Chat: No Teams Chat channel found' if channel.nil?
    end

    graph = graph_class.with_channel_tokens(channel)

    chat_id = attr[:chat_id]
    raise 'Missing chat_id for Teams Chat delivery' if chat_id.blank?

    body_content = attr[:body] || ''
    content_type = attr[:content_type].to_s.include?('html') ? 'html' : 'text'

    graph.send_chat_message(chat_id, body_content, content_type: content_type)
  end

  private

  # True when the sender is on the Teams sender blocklist. The message is
  # logged once (the poller re-reads recent messages every cycle) and, with
  # quarantine on, kept in kc_teams_blocked_messages. Never raises: a broken
  # blocklist must not stop ticket creation for everyone else.
  def blocked_sender?(message_data, channel)
    blocklist = 'Kc::TeamsSenderBlocklist'.safe_constantize
    return false if blocklist.nil?

    rule = blocklist.blocked_message(message_data)
    return false if rule.nil?

    recorder = 'Kc::TeamsBlockedMessage'.safe_constantize
    first    = recorder.nil? || recorder.record(channel, message_data, rule, keep: blocklist.quarantine?)
    if first
      sender = message_data[:from_display_name].presence || message_data[:from_app_display_name].presence || 'unknown sender'
      Rails.logger.info "KC Teams Chat: Blocked message #{message_data[:message_id]} in chat #{message_data[:chat_id]} " \
                        "from #{sender} (blocklist entry #{rule}); no ticket or article"
    end
    true
  rescue => e
    Rails.logger.error "KC Teams Chat: sender blocklist check failed, message processed normally: #{e.message}"
    false
  end

  def process_message(message_data, channel, transaction_class, message_id)
    # Agent messages (sent from the Teams app, not Zammad): file on the chat's
    # open ticket however long it has been idle, the thread window decides
    # when a *customer* message starts a new ticket, not where an agent's
    # own text belongs.
    if message_data[:is_agent]
      # The poller re-reads each chat's last 20 messages every cycle, so an
      # agent message from weeks ago that was never filed would otherwise be
      # filed now, bumping a long-idle ticket (and its Discord trigger) with
      # history nobody asked for. Live capture is for recent messages only;
      # Kc::BackfillRingcentralSmsJob-style explicit backfills own the past.
      if stale_agent_message?(message_data)
        Rails.logger.debug { "KC Teams Chat: Skipping agent message #{message_data[:message_id]}, older than #{AGENT_CAPTURE_MAX_AGE_HOURS}h" }
        return nil
      end

      # Only an INCOMING message opens a ticket; an agent's message with no
      # ticket to land on is skipped and will appear in the context note of
      # the ticket the other side's reply opens.
      ticket = nil
      conversation_key = build_conversation_key(channel, message_data)
      ticket = find_existing_ticket(conversation_key, 0) if conversation_key.present?

      if ticket.nil?
        Rails.logger.info "KC Teams Chat: Skipping agent message #{message_data[:message_id]}, no open ticket for conversation_key #{conversation_key}"
        return nil
      end

      # Image messages sent by Kc::CommunicateTeamsChatJob carry no
      # article.message_id (only the text message does), so match them via
      # the ids the job stored on the originating article.
      if sent_by_kc_image?(ticket, message_data[:message_id])
        Rails.logger.info "KC Teams Chat: Skipping agent message #{message_data[:message_id]}, image sent from Zammad"
        return nil
      end

      Rails.logger.info "KC Teams Chat: Creating agent note for message #{message_data[:message_id]} in ticket #{ticket.id} from #{message_data[:from_email]}"

      # Update group chat ticket title if needed
      maybe_update_group_chat_title(ticket, message_data, channel)
      remember_chat_audience(ticket, channel, message_data)

      transaction_class.execute(reset_user_id: true, context: 'teams_chat') do
        user = find_or_create_user(message_data)
        UserInfo.current_user_id = user.id
        article = create_agent_article(ticket, channel, message_data, user, message_id)
        download_and_attach_files(article, channel, message_data)
        { ticket: ticket, article: article }
      end
    else
      transaction_class.execute(reset_user_id: true, context: 'teams_chat') do
        user   = find_or_create_user(message_data)
        ticket = find_or_create_ticket(channel, message_data, user)
        UserInfo.current_user_id = user.id

        # Update group chat ticket title if needed (for existing tickets)
        maybe_update_group_chat_title(ticket, message_data, channel)
        remember_chat_audience(ticket, channel, message_data)

        article = create_article(ticket, channel, message_data, user, message_id)
        download_and_attach_files(article, channel, message_data)
        { ticket: ticket, article: article }
      end
    end
  end

  # Keeps ticket.preferences[:teams_chat][:audience] (chat type, topic and
  # member names) current, so Kc::ArticleRecipients can say who an article
  # went to. Written with update_columns: it is bookkeeping and must not
  # fire ticket triggers. Skipped when Graph returned no chat details.
  def remember_chat_audience(ticket, channel, message_data)
    service = 'Kc::ArticleRecipients'.safe_constantize
    return if service.nil? || ticket.nil?
    return if message_data[:chat_type].blank? && Array(message_data[:chat_members]).empty?

    audience = service.audience_for(
      chat_type:       message_data[:chat_type],
      topic:           message_data[:chat_topic],
      members:         message_data[:chat_members],
      account_user_id: channel.options.with_indifferent_access[:user_id],
    )
    prefs = (ticket.preferences || {}).deep_dup
    chat  = (prefs[:teams_chat] || prefs['teams_chat'] || {}).to_h.with_indifferent_access
    return if chat[:audience].to_h.with_indifferent_access == audience.with_indifferent_access

    chat[:audience] = audience
    prefs.delete('teams_chat')
    prefs[:teams_chat] = chat.to_h.deep_symbolize_keys
    ticket.preferences = prefs
    ticket.update_columns(preferences: ticket.preferences) # rubocop:disable Rails/SkipsModelValidations
  rescue => e
    Rails.logger.warn "KC Teams Chat: could not store the chat audience on ticket #{ticket&.id}: #{e.message}"
  end

  # Transaction-scoped Postgres advisory lock on the chat; released on
  # commit or rollback.
  def lock_chat!(chat_id)
    sql = ActiveRecord::Base.sanitize_sql_array(['SELECT pg_advisory_xact_lock(hashtext(?))', "kc_teams_chat:#{chat_id}"])
    ActiveRecord::Base.connection.execute(sql)
  end

  # Agent messages older than this are not captured by the live poll/webhook.
  AGENT_CAPTURE_MAX_AGE_HOURS = 24

  def stale_agent_message?(message_data)
    raw = message_data[:created_at]
    return false if raw.blank? # unknown age: keep upstream behaviour (capture)

    Time.zone.parse(raw.to_s) < AGENT_CAPTURE_MAX_AGE_HOURS.hours.ago
  rescue ArgumentError, TypeError
    false
  end

  # True when the Graph message id belongs to an image the Teams communicate
  # job sent for one of this ticket's agent articles.
  def sent_by_kc_image?(ticket, graph_message_id)
    return false if graph_message_id.blank?

    agent_sender = Ticket::Article::Sender.lookup(name: 'Agent')
    return false if agent_sender.nil?

    ticket.articles
          .where(sender_id: agent_sender.id)
          .order(created_at: :desc)
          .limit(25)
          .any? do |art|
      Array(art.preferences&.dig(:teams_chat, :image_message_ids)).map(&:to_s).include?(graph_message_id.to_s)
    end
  rescue StandardError => e
    Rails.logger.warn "KC Teams Chat: image dedup lookup failed: #{e.message}"
    false
  end

  def find_or_create_user(message_data)
    email        = message_data[:from_email].to_s.downcase.presence
    display_name = message_data[:from_display_name] || 'Teams User'
    teams_uid    = message_data[:from_user_id]

    # Try to find by Teams authorization first
    if teams_uid.present?
      auth = Authorization.find_by(provider: 'microsoft_teams', uid: teams_uid)
      if auth&.user
        # If we now have a real email and user still has a placeholder, update it
        if email.present? && auth.user.email.to_s.end_with?('@teams.local')
          begin
            auth.user.update!(email: email) unless User.where(email: email).where.not(id: auth.user.id).exists?
          rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => e
            Rails.logger.debug { "KC: Teams user email update skipped (#{e.message})" }
          end
        end
        return auth.user
      end
    end

    # Try to find by email
    user = email.present? ? User.find_by(email: email) : nil

    if user.nil?
      name_parts = display_name.split(' ', 2)
      user = User.create!(
        firstname:     name_parts[0] || display_name,
        lastname:      name_parts[1] || '',
        email:         email || "teams-#{teams_uid}@teams.local",
        active:        true,
        role_ids:      Role.signup_role_ids,
        updated_by_id: 1,
        created_by_id: 1,
      )
    end

    # Create authorization link if none exists for this Teams user.
    # find_or_create_by block only runs on create (not find), which is the
    # correct behavior: we don't want to re-link an existing authorization
    # to a different user.
    if teams_uid.present?
      Authorization.find_or_create_by(
        provider: 'microsoft_teams',
        uid:      teams_uid,
      ) do |auth|
        auth.user_id  = user.id
        auth.username = display_name
      end
    end

    user
  end

  def find_or_create_ticket(channel, message_data, user)
    conversation_key = build_conversation_key(channel, message_data)
    thread_window    = thread_window_hours(channel)

    # Look for an existing open ticket matching this conversation
    if conversation_key.present?
      existing = find_existing_ticket(conversation_key, thread_window)
      return Kc::ConversationTicketLookup.reopen_if_pending(existing) if existing

      recent = Kc::RecentConversationReopen.call(
        preferences_key: :teams_chat, conversation_key: conversation_key,
        message_time: message_data[:created_at], user_id: user.id,
      )
      return recent if recent
    end

    # Create new ticket
    group = Group.find_by(id: channel.group_id) || Group.first
    title = build_ticket_title(message_data, user, channel)

    ticket = Ticket.new(
      title:         title,
      group_id:      group.id,
      customer_id:   user.id,
      state_id:      Ticket::State.find_by(default_create: true)&.id || Ticket::State.find_by(name: 'new')&.id,
      priority_id:   Ticket::Priority.find_by(default_create: true)&.id || Ticket::Priority.first&.id,
      preferences:   {
        teams_chat: {
          conversation_key: conversation_key,
          chat_id:          message_data[:chat_id],
          tenant_id:        message_data[:tenant_id],
          auto_title:       title,
        },
      },
      updated_by_id: user.id,
      created_by_id: user.id,
    )
    ticket.save!

    # Backdate ticket to original message time so it reflects when the conversation started
    original_time = message_data[:created_at].present? ? Time.zone.parse(message_data[:created_at].to_s) : nil
    if original_time
      ticket.update_columns(created_at: original_time)
    end

    add_context_note(ticket, channel, message_data)
    ticket
  end

  # ------------------------------------------------------------------
  # Conversation context on new tickets
  # ------------------------------------------------------------------

  def context_message_count
    Setting.get('kc_teams_chat_context_messages').to_i.clamp(0, 50)
  rescue StandardError
    5
  end

  # One internal note with the last N chat messages from before the message
  # that opened the ticket. Never raises.
  def add_context_note(ticket, channel, message_data)
    count = context_message_count
    return if count.zero?

    graph = build_graph_client(channel)
    return if graph.nil?

    chat_id    = message_data[:chat_id]
    trigger_id = message_data[:message_id].to_s
    before_at  = message_data[:created_at].present? ? (Time.zone.parse(message_data[:created_at].to_s) rescue nil) : nil

    blocklist = 'Kc::TeamsSenderBlocklist'.safe_constantize
    blocked   = blocklist ? Setting.get(blocklist::SETTING_NAME).to_s : ''

    result   = graph.list_chat_messages(chat_id, top: [count + 5, 50].min)
    messages = (result['value'] || result[:value] || []).map { |m| m.with_indifferent_access }.select do |m|
      next false if m[:messageType].to_s != 'message'
      next false if m[:id].to_s == trigger_id
      # Blocked senders stay out of the context note too (matched by id, app
      # id and display name; a UPN entry needs a Graph lookup per message).
      next false if blocked.present? && blocklist.blocked_graph_message?(m, blocked)

      created = Time.zone.parse(m[:createdDateTime].to_s) rescue nil
      before_at.nil? || created.nil? || created < before_at
    end

    messages = messages.sort_by { |m| m[:createdDateTime].to_s }.last(count)
    return if messages.empty?

    connected = channel.options.with_indifferent_access[:user_id].to_s
    lines = messages.map do |m|
      time   = (Time.zone.parse(m[:createdDateTime].to_s).strftime('%Y-%m-%d %H:%M') rescue '?')
      name   = m.dig(:from, :user, :displayName).presence || m.dig(:from, :application, :displayName).presence || 'Unknown'
      name   = "#{name} (us)" if m.dig(:from, :user, :id).to_s == connected
      text   = ActionController::Base.helpers.strip_tags(m.dig(:body, :content).to_s.gsub(%r{<br\s*/?>}i, ' '))
      text   = CGI.unescapeHTML(text.gsub('&nbsp;', ' ')).gsub(/[[:space:]]+/, ' ').strip
      text   = "#{text} [attachment]" if Array(m[:attachments]).any? || text.include?('hostedContents')
      "[#{time}] #{name}: #{text.presence || '-'}"
    end

    body = "Earlier conversation (last #{messages.size} message#{'s' if messages.size != 1} before this ticket):\n\n#{lines.join("\n")}"
    article_type = Ticket::Article::Type.find_by(name: 'note') || Ticket::Article::Type.first
    sender       = Ticket::Article::Sender.find_by(name: 'System') || Ticket::Article::Sender.find_by(name: 'Agent')

    article = Ticket::Article.new(
      ticket_id:     ticket.id,
      type_id:       article_type&.id,
      sender_id:     sender&.id,
      from:          'Microsoft Teams',
      subject:       'Conversation context',
      body:          body,
      content_type:  'text/plain',
      internal:      true,
      preferences:   { teams_chat: { context_note: true, chat_id: chat_id } },
      updated_by_id: 1,
      created_by_id: 1,
    )
    article.save!
    first = Time.zone.parse(messages.first[:createdDateTime].to_s) rescue nil
    article.update_columns(created_at: (first || ticket.created_at) - 1.second, updated_at: (first || ticket.created_at) - 1.second) # rubocop:disable Rails/SkipsModelValidations
  rescue => e
    Rails.logger.warn "KC Teams Chat: could not add context note to ticket #{ticket.id}: #{e.message}"
  end

  def create_article(ticket, channel, message_data, user, message_id)
    article_type = Ticket::Article::Type.find_by(name: 'teams_chat_message')
    sender       = Ticket::Article::Sender.find_by(name: 'Customer') || Ticket::Article::Sender.first

    # Fallback: if the article type migration hasn't run yet, use 'note'
    if article_type.nil?
      Rails.logger.warn 'KC Teams Chat: teams_chat_message article type not found, falling back to note'
      article_type = Ticket::Article::Type.find_by(name: 'note') || Ticket::Article::Type.first
    end

    content_type = message_data[:body_content_type] == 'html' ? 'text/html' : 'text/plain'

    # Use the original Teams message timestamp, not the poll time
    original_time = message_data[:created_at].present? ? Time.zone.parse(message_data[:created_at].to_s) : nil

    article = Ticket::Article.new(
      ticket_id:     ticket.id,
      type_id:       article_type&.id,
      sender_id:     sender&.id,
      from:          message_data[:from_display_name],
      subject:       nil,
      body:          sanitize_teams_body(message_data[:body_content], message_data[:attachments]),
      content_type:  content_type,
      message_id:    message_id,
      internal:      false,
      preferences:   {
        teams_chat: {
          chat_id:    message_data[:chat_id],
          message_id: message_data[:message_id],
          channel_id: channel.id,
        },
      },
      updated_by_id: user.id,
      created_by_id: user.id,
    )
    article.save!

    # Backdate to original message time so ticket timeline is accurate
    if original_time
      article.update_columns(created_at: original_time, updated_at: original_time)
    end
    article
  end

  def create_agent_article(ticket, channel, message_data, user, message_id)
    article_type = Ticket::Article::Type.find_by(name: 'note') || Ticket::Article::Type.first
    sender       = Ticket::Article::Sender.find_by(name: 'Agent') || Ticket::Article::Sender.first

    content_type = message_data[:body_content_type] == 'html' ? 'text/html' : 'text/plain'
    body_content = message_data[:body_content] || ''

    # Append label for plain text; for HTML, wrap in a div
    if content_type == 'text/html'
      body_content = "#{body_content}<br><br><em>- Sent via Teams (not through Zammad)</em>"
    else
      body_content = "#{body_content}\n\n- Sent via Teams (not through Zammad)"
    end

    article = Ticket::Article.new(
      ticket_id:     ticket.id,
      type_id:       article_type&.id,
      sender_id:     sender&.id,
      from:          message_data[:from_display_name],
      subject:       nil,
      body:          body_content,
      content_type:  content_type,
      message_id:    message_id,
      internal:      true,
      preferences:   {
        teams_chat: {
          chat_id:          message_data[:chat_id],
          message_id:       message_data[:message_id],
          channel_id:       channel.id,
          outbound_capture: true,
        },
      },
      updated_by_id: user.id,
      created_by_id: user.id,
    )
    article.save!

    # Backdate to original message time
    original_time = message_data[:created_at].present? ? Time.zone.parse(message_data[:created_at].to_s) : nil
    if original_time
      article.update_columns(created_at: original_time, updated_at: original_time)
    end

    article
  end

  IMAGE_MIME_TYPES = %w[image/png image/jpeg image/gif image/webp image/bmp image/pjpeg].freeze
  DEFAULT_ATTACHMENT_MAX_MB = 5 # Fallback when setting is nil/invalid

  # Reads the configurable attachment size limit from Settings, falling back
  # to DEFAULT_ATTACHMENT_MAX_MB. Returns bytes.
  def max_attachment_bytes
    mb = Setting.get('kc_teams_attachment_max_mb')
    mb = mb.to_i if mb.is_a?(String) || mb.is_a?(Float)
    mb = DEFAULT_ATTACHMENT_MAX_MB if !mb.is_a?(Integer) || mb <= 0
    mb * 1024 * 1024
  end

  # Downloads inline images (hostedContents) and file attachments from a
  # Teams message and stores them on the Zammad article.
  def download_and_attach_files(article, channel, message_data)
    graph = build_graph_client(channel)
    return if graph.nil?

    chat_id    = message_data[:chat_id]
    message_id = message_data[:message_id]

    # 1. Inline images, extract hostedContents IDs from the HTML body
    body_html = message_data[:body_content].to_s
    hosted_ids = body_html.scan(%r{hostedContents/([^/]+)/\$value}i).flatten.uniq
    hosted_ids.each_with_index do |hc_id, idx|
      data = graph.get_hosted_content(chat_id, message_id, hc_id)
      next if data.blank?
      if data.bytesize > max_attachment_bytes
        Rails.logger.warn "KC Teams Chat: Skipping oversized hosted content #{hc_id} (#{data.bytesize} bytes)"
        next
      end

      # Determine content type from the body img tag or default to png
      content_type = detect_hosted_content_type(body_html, hc_id) || 'image/png'
      ext = content_type.split('/').last.sub('jpeg', 'jpg')
      filename = "teams_image_#{idx + 1}.#{ext}"

      Store.create!(
        object:      'Ticket::Article',
        o_id:        article.id,
        data:        data,
        filename:    filename,
        preferences: { 'Content-Type' => content_type },
      )
    rescue => e
      Rails.logger.error "KC Teams Chat: Failed to download hosted content #{hc_id}: #{e.message}"
    end

    # 2. File attachments, referenced in message['attachments']
    #    Teams file uploads have contentType "reference" with a SharePoint contentUrl.
    #    Files over the configured max size are NOT downloaded, a link to the file
    #    is appended to the article body instead to prevent memory issues.
    attachments = Array(message_data[:attachments])
    linked_files = []

    attachments.each do |att|
      att = att.with_indifferent_access
      content_url = att[:contentUrl]
      next if content_url.blank?

      filename = att[:name].presence || "attachment_#{att[:id]}"
      content_type_att = att[:contentType].to_s

      begin
        if content_type_att.include?('reference')
          # SharePoint file upload, check size via driveItem metadata before downloading
          meta = sharepoint_driveitem_metadata(graph, content_url)
          file_size = meta[:size]
          if file_size && file_size > max_attachment_bytes
            size_mb = (file_size.to_f / 1024 / 1024).round(1)
            Rails.logger.info "KC Teams Chat: Linking large SharePoint file #{filename} (#{size_mb} MB) instead of downloading"
            linked_files << { name: filename, size_mb: size_mb, url: meta[:web_url] || content_url }
            next
          end

          data = download_sharepoint_file(graph, content_url)
          next if data.blank?

          mime = mime_from_filename(filename)
        else
          next if content_type_att.blank?

          # contentUrl comes from the message, so the sender controls it. Only
          # Graph itself gets the account's bearer token; any other host is
          # linked instead of fetched (no token leak, no request to internal
          # addresses from the Zammad server).
          if !graph_url?(content_url)
            Rails.logger.info "KC Teams Chat: Linking attachment #{filename} on non-Graph host instead of downloading"
            linked_files << { name: filename, size_mb: nil, url: content_url }
            next
          end

          response = UserAgent.get(
            content_url,
            {},
            {
              headers:       { 'Authorization' => "Bearer #{graph.access_token}" },
              open_timeout:  10,
              read_timeout:  30,
              total_timeout: 60,
              log:           { facility: 'kc_teams_graph' },
            },
          )
          next unless response.success?

          data = response.body
          mime = content_type_att
        end

        if data.bytesize > max_attachment_bytes
          size_mb = (data.bytesize.to_f / 1024 / 1024).round(1)
          Rails.logger.info "KC Teams Chat: Linking oversized attachment #{filename} (#{size_mb} MB)"
          linked_files << { name: filename, size_mb: size_mb, url: content_url }
          next
        end

        Store.create!(
          object:      'Ticket::Article',
          o_id:        article.id,
          data:        data,
          filename:    filename,
          preferences: { 'Content-Type' => mime },
        )
      rescue => e
        Rails.logger.error "KC Teams Chat: Failed to download attachment #{filename}: #{e.message}"
      end
    end

    # Append links for large files to the article body
    if linked_files.any?
      links_html = linked_files.map do |f|
        escaped_url  = ERB::Util.html_escape(f[:url])
        escaped_name = ERB::Util.html_escape(f[:name])
        "<li><a href=\"#{escaped_url}\" target=\"_blank\" rel=\"noopener noreferrer\">#{escaped_name}</a>#{" (#{f[:size_mb]} MB)" if f[:size_mb]}</li>"
      end.join
      suffix = "<br><br><strong>Large attachments (view in Teams/SharePoint):</strong><ul>#{links_html}</ul>"
      article.update!(body: article.body.to_s + suffix)
    end
  end

  def graph_url?(url)
    uri = URI.parse(url.to_s)
    uri.is_a?(URI::HTTPS) && uri.host.to_s.casecmp?('graph.microsoft.com')
  rescue URI::InvalidURIError
    false
  end

  def build_graph_client(channel)
    graph_class = 'Kc::MicrosoftTeamsGraph'.safe_constantize
    return nil if graph_class.nil?

    # Use atomic token refresh, tokens are already fresh from the caller's
    # with_channel_tokens call, so this will typically skip the refresh.
    graph_class.with_channel_tokens(channel)
  rescue => e
    Rails.logger.error "KC Teams Chat: Failed to build graph client for attachment download: #{e.message}"
    nil
  end

  # Downloads a file from SharePoint via the Graph sharing API.
  # Encodes the SharePoint URL as a sharing token and fetches the file content.
  def download_sharepoint_file(graph, sharepoint_url)
    # Encode URL as a Graph sharing token: "u!" + base64url(url)
    encoded = 'u!' + Base64.urlsafe_encode64(sharepoint_url).chomp('=')
    download_url = "https://graph.microsoft.com/v1.0/shares/#{encoded}/driveItem/content"

    response = UserAgent.get(
      download_url,
      {},
      {
        headers:       { 'Authorization' => "Bearer #{graph.access_token}" },
        open_timeout:  10,
        read_timeout:  60,
        total_timeout: 120,
        log:           { facility: 'kc_teams_graph' },
      },
    )

    unless response.success?
      Rails.logger.error "KC Teams Chat: SharePoint download failed (#{response.code}) for #{sharepoint_url}"
      return nil
    end

    response.body
  end

  # Fetches driveItem metadata (size and webUrl) from SharePoint without
  # downloading the file content.  Returns { size: Integer, web_url: String }
  # or an empty hash on failure.
  def sharepoint_driveitem_metadata(graph, sharepoint_url)
    encoded = 'u!' + Base64.urlsafe_encode64(sharepoint_url).chomp('=')
    metadata_url = "https://graph.microsoft.com/v1.0/shares/#{encoded}/driveItem?$select=size,webUrl"

    response = UserAgent.get(
      metadata_url,
      {},
      {
        headers:       { 'Authorization' => "Bearer #{graph.access_token}" },
        open_timeout:  5,
        read_timeout:  10,
        total_timeout: 15,
        log:           { facility: 'kc_teams_graph' },
      },
    )
    return {} unless response.success?

    data = JSON.parse(response.body)
    { size: data['size'], web_url: data['webUrl'] }
  rescue => e
    Rails.logger.debug "KC Teams Chat: Could not fetch SharePoint driveItem metadata: #{e.message}"
    {}
  end

  MIME_EXTENSIONS = {
    'png' => 'image/png', 'jpg' => 'image/jpeg', 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif', 'webp' => 'image/webp', 'bmp' => 'image/bmp',
    'svg' => 'image/svg+xml', 'pdf' => 'application/pdf',
    'doc' => 'application/msword', 'docx' => 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xls' => 'application/vnd.ms-excel', 'xlsx' => 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'ppt' => 'application/vnd.ms-powerpoint', 'pptx' => 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
    'txt' => 'text/plain', 'csv' => 'text/csv', 'zip' => 'application/zip',
    'mp4' => 'video/mp4', 'mp3' => 'audio/mpeg',
  }.freeze

  def mime_from_filename(filename)
    ext = File.extname(filename.to_s).delete('.').downcase
    MIME_EXTENSIONS[ext] || 'application/octet-stream'
  end

  def detect_hosted_content_type(body_html, hc_id)
    # Try to find a data-content-type or similar attribute near the hostedContents reference
    # Graph typically uses image/png or image/jpeg for inline images
    if body_html.include?("#{hc_id}")
      return 'image/gif' if body_html =~ /#{Regexp.escape(hc_id)}[^>]*\.gif/i
      return 'image/jpeg' if body_html =~ /#{Regexp.escape(hc_id)}[^>]*\.jpe?g/i
      return 'image/webp' if body_html =~ /#{Regexp.escape(hc_id)}[^>]*\.webp/i
    end
    nil # default handled by caller
  end

  def build_ticket_title(message_data, user, channel = nil)
    name = group_chat_display_name(message_data, channel)
    return Kc::TeamsChatTitle.group_title(name, template: group_title_template) if name

    display_name = message_data[:from_display_name].to_s.presence ||
                   user.fullname.presence ||
                   'Unknown'
    Kc::TeamsChatTitle.person_title(display_name, template: person_title_template)
  end

  def person_title_template
    Setting.get('kc_teams_chat_ticket_title_template').to_s.presence
  end

  def group_title_template
    Setting.get('kc_teams_chat_group_ticket_title_template').to_s.presence
  end

  # The chat's topic, else its members' names; nil for 1:1 chats.
  def group_chat_display_name(message_data, channel = nil)
    Kc::TeamsChatTitle.chat_name(
      chat_type:       message_data[:chat_type],
      topic:           message_data[:chat_topic],
      members:         message_data[:chat_members],
      account_user_id: channel&.options&.with_indifferent_access&.dig(:user_id),
    )
  end

  # Keeps a group chat ticket's title on the chat's current name (topic
  # renamed, members added). Only titles this integration generated are
  # replaced; a title an agent typed stays.
  def maybe_update_group_chat_title(ticket, message_data, channel = nil)
    return if ticket.nil?
    return unless Kc::TeamsChatTitle.group?(message_data[:chat_type])

    name = group_chat_display_name(message_data, channel)
    return if name.blank?

    expected_title = Kc::TeamsChatTitle.group_title(name, template: group_title_template)
    chat           = (ticket.preferences || {}).to_h.with_indifferent_access[:teams_chat].to_h.with_indifferent_access
    auto_title     = chat[:auto_title]
    current_title  = ticket.title.to_s
    return if current_title == expected_title && auto_title == expected_title
    return unless Kc::TeamsChatTitle.replaceable?(current_title, auto_title: auto_title, template: person_title_template)

    prefs = (ticket.preferences || {}).deep_dup
    teams = (prefs.delete(:teams_chat) || prefs.delete('teams_chat') || {}).to_h.deep_symbolize_keys
    prefs[:teams_chat] = teams.merge(auto_title: expected_title)
    ticket.preferences = prefs

    if current_title == expected_title
      ticket.update_columns(preferences: ticket.preferences) # rubocop:disable Rails/SkipsModelValidations
    else
      ticket.title = expected_title
      ticket.save!
      Rails.logger.info "KC Teams Chat: Renamed ticket #{ticket.id} after its group chat"
    end
  rescue => e
    Rails.logger.warn "KC Teams Chat: Failed to update ticket #{ticket&.id} title: #{e.message}"
  end

  # Called by the poller with fresh chat details even when no new message
  # arrived, so a renamed chat renames its open ticket.
  def sync_chat_title(channel, chat_id, tenant_id, chat_info)
    info = (chat_info || {}).to_h.with_indifferent_access
    return unless Kc::TeamsChatTitle.group?(info[:chatType])

    message_data = { chat_id: chat_id, tenant_id: tenant_id, chat_type: info[:chatType],
                     chat_topic: info[:topic], chat_members: Array(info[:members]) }.with_indifferent_access
    key    = build_conversation_key(channel, message_data)
    ticket = find_existing_ticket(key, 0)
    return if ticket.nil?

    maybe_update_group_chat_title(ticket, message_data, channel)
    remember_chat_audience(ticket, channel, message_data) if info[:members].present?
  rescue => e
    Rails.logger.warn "KC Teams Chat: chat title sync failed for #{chat_id}: #{e.message}"
  end
  public :sync_chat_title

  def build_conversation_key(channel, message_data)
    tenant_id = message_data[:tenant_id] || channel.options&.dig(:tenant_id)
    chat_id   = message_data[:chat_id]
    "#{tenant_id}:#{chat_id}"
  end

  def find_existing_ticket(conversation_key, thread_window)
    # Sanitize the conversation key for SQL LIKE to prevent wildcard injection
    sanitized_key = ActiveRecord::Base.sanitize_sql_like(conversation_key)

    scope = Ticket.where('preferences LIKE ?', "%#{sanitized_key}%")

    Kc::ConversationTicketLookup.call(scope, thread_window)
  end

  def thread_window_hours(channel)
    # Per-channel override takes precedence over global setting
    channel_window = channel.options&.dig(:thread_window_hours)
    return channel_window.to_i if channel_window.present?

    Setting.get('kc_teams_chat_thread_window_hours')&.to_i || 24
  end

  # Strips HTML attachment tags from the body and ensures a non-empty body
  # for Zammad's article validation. When a Teams user sends only an image/file,
  # the body is just an <attachment> tag which has no visible text.
  def sanitize_teams_body(body_content, attachments)
    text = body_content.to_s
    # Remove <attachment> placeholder tags that Teams uses for file references
    cleaned = text.gsub(/<attachment[^>]*>.*?<\/attachment>/mi, '').strip
    return cleaned if cleaned.present?

    # Body was empty or only contained attachment tags, use a placeholder
    has_attachments = Array(attachments).any? { |a| a.is_a?(Hash) }
    has_attachments ? '(attachment)' : '-'
  end

end
