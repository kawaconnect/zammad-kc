# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

# KC: Teams senders whose chat messages never become tickets or articles
# (bots, service accounts, automated assistants). The Teams counterpart of
# Kc::SmsTicketBlocklist.
#
# One entry per line. An entry names one sender by one of:
#   id:<object id>     the sender's Entra ID (AAD) user object id
#   app:<app id>       a bot or app id (messages sent by an application)
#   upn:<address>      the sender's UPN or mail address (email: works too)
#   name:<text>        the sender's display name, exact (case and spacing ignored)
# Without a prefix: a GUID matches a user object id or an app id, text with @
# is a UPN or mail address, anything else is a display name. Lines starting
# with # are comments.
class Kc::TeamsSenderBlocklist
  SETTING_NAME            = 'kc_teams_chat_blocked_senders'.freeze
  QUARANTINE_SETTING_NAME = 'kc_teams_chat_blocked_quarantine'.freeze
  # Narrow permission for this list only. Administrators have it through
  # `admin`; an API token can be given just this one (for example kc-ops).
  PERMISSION_NAME = 'admin.kc_teams_blocklist'.freeze
  AREA            = 'Kc::TeamsChat'.freeze
  MAX_ENTRIES     = 500
  MAX_LENGTH      = 256

  DESCRIPTION = 'Teams senders whose chat messages never create tickets or articles (bots, service accounts, ' \
                'assistants). One entry per line: id:<Entra object id>, app:<bot or app id>, upn:<address> or ' \
                'name:<display name>. Without a prefix a GUID matches a user or app id, an address with @ a UPN or ' \
                'mail address, anything else an exact display name. Lines starting with # are comments. Other ' \
                'people in the same chat are unaffected; existing tickets stay. Empty means no blocked senders.'.freeze

  QUARANTINE_DESCRIPTION = 'Keep a copy of messages from blocked Teams senders for 30 days, listed under ' \
                           'KC Extensions > Teams Chat > Blocked messages. They still create no ticket.'.freeze

  GUID_RE  = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
  EMAIL_RE = /\A[^@\s]+@[^@\s]+\.[^@\s]+\z/
  KINDS    = { 'id' => :user_id, 'app' => :app_id, 'upn' => :upn, 'email' => :upn, 'mail' => :upn, 'name' => :name }.freeze

  Rule = Struct.new(:kind, :value, :entry) do
    # Canonical text, the same for every spelling of one rule.
    def to_s
      prefix = { user_id: 'id', app_id: 'app', any_id: '', upn: 'upn', name: 'name' }.fetch(kind)
      prefix.empty? ? value : "#{prefix}:#{value}"
    end
  end

  def self.entries(value)
    return [] if value.nil?
    raise ArgumentError, 'Enter Teams senders as text, one per line.' if !value.is_a?(String) || !value.valid_encoding?

    value.split(/\r\n|\r|\n/).map(&:strip).reject { |line| line.empty? || line.start_with?('#') }
  end

  def self.squish_name(text)
    text.to_s.gsub(/[[:space:]]+/, ' ').strip.downcase
  end

  # The rule one entry stands for, or nil when the entry is not valid.
  def self.rule(entry)
    text = entry.to_s.strip
    return if text.empty? || text.length > MAX_LENGTH || text.match?(/[[:cntrl:]]/)

    kind = nil
    if (m = text.match(/\A([a-z]+):\s*(.*)\z/i)) && KINDS.key?(m[1].downcase)
      kind = KINDS[m[1].downcase]
      text = m[2].strip
      return if text.empty?
    end

    case kind
    when :user_id, :app_id
      return if !text.match?(GUID_RE)

      Rule.new(kind, text.downcase, entry)
    when :upn
      return if !text.match?(EMAIL_RE)

      Rule.new(:upn, text.downcase, entry)
    when :name
      Rule.new(:name, squish_name(text), entry)
    else
      return Rule.new(:any_id, text.downcase, entry) if text.match?(GUID_RE)
      return Rule.new(:upn, text.downcase, entry) if text.match?(EMAIL_RE)
      return if text.include?('@')

      Rule.new(:name, squish_name(text), entry)
    end
  end

  def self.rules(value)
    entries(value).filter_map { |entry| rule(entry) }
  end

  def self.validate!(value)
    list = entries(value)
    raise ArgumentError, "At most #{MAX_ENTRIES} blocked Teams senders." if list.length > MAX_ENTRIES

    list.each do |entry|
      next if rule(entry)

      raise ArgumentError, "Not a Teams sender: #{entry.truncate(60)}. Use id:<Entra object id>, app:<app id>, " \
                           'upn:<address> or name:<display name>, one per line.'
    end
  end

  # The sender of one Teams message, from the message payload the jobs build.
  def self.sender_of(message_data)
    data = message_data.to_h.with_indifferent_access
    {
      user_id:  data[:from_user_id].to_s.strip.downcase.presence,
      app_id:   data[:from_app_id].to_s.strip.downcase.presence,
      upns:     [data[:from_email], data[:from_upn], data[:from_mail]].filter_map { |v| v.to_s.strip.downcase.presence }.uniq,
      names:    [data[:from_display_name], data[:from_app_display_name]].filter_map { |v| squish_name(v).presence }.uniq,
    }
  end

  # The sender of a raw Graph chatMessage (context notes read these).
  def self.sender_of_graph(message)
    msg  = message.to_h.with_indifferent_access
    user = msg.dig(:from, :user).to_h
    app  = msg.dig(:from, :application).to_h
    sender_of(
      from_user_id:          user['id'],
      from_display_name:     user['displayName'],
      from_app_id:           app['id'],
      from_app_display_name: app['displayName'],
    )
  end

  def self.rule_matches?(rule, sender)
    case rule.kind
    when :user_id then rule.value == sender[:user_id]
    when :app_id  then rule.value == sender[:app_id]
    when :any_id  then [sender[:user_id], sender[:app_id]].include?(rule.value)
    when :upn     then sender[:upns].include?(rule.value)
    when :name    then sender[:names].include?(rule.value)
    else false
    end
  end

  # The first rule matching this sender, or nil.
  def self.match(sender, value = Setting.get(SETTING_NAME))
    rules(value).find { |rule| rule_matches?(rule, sender) }
  rescue ArgumentError
    nil
  end

  def self.blocked_message(message_data)
    match(sender_of(message_data))
  end

  def self.blocked_graph_message?(message, value = Setting.get(SETTING_NAME))
    !match(sender_of_graph(message), value).nil?
  end

  def self.quarantine?
    Setting.get(QUARANTINE_SETTING_NAME) == true
  end

  # Adds and removes entries by rule (two spellings of one sender are one
  # entry) and returns the new list text plus what changed. Raises
  # ArgumentError for an invalid entry.
  def self.edit(current, add: [], remove: [])
    add    = Array(add).map(&:to_s)
    remove = Array(remove).map(&:to_s)
    (add + remove).each do |entry|
      raise ArgumentError, "Not a Teams sender: #{entry.truncate(60)}" if rule(entry).nil?
    end

    remove_keys = remove.map { |entry| rule(entry).to_s }
    lines   = current.to_s.split(/\r\n|\r|\n/)
    removed = []
    kept    = lines.reject do |line|
      r = line.strip.start_with?('#') ? nil : rule(line)
      next false if r.nil? || !remove_keys.include?(r.to_s)

      removed << r.to_s
      true
    end
    present = kept.filter_map { |line| line.strip.start_with?('#') ? nil : rule(line)&.to_s }
    added   = []
    add.each do |entry|
      key = rule(entry).to_s
      next if present.include?(key) || remove_keys.include?(key)

      kept << key
      present << key
      added << key
    end
    text = kept.join("\n").strip
    validate!(text)
    { value: text, added: added, removed: removed.uniq }
  end

  def self.ensure_permission!
    Permission.create_if_not_exists(
      name:        PERMISSION_NAME,
      label:       'Teams sender blocklist',
      description: 'Manage the Teams senders whose messages never create tickets.',
      preferences: { prio: 1222 },
    )
  end

  # frontend: false, the list never travels in the public or session config;
  # the admin page reads it from the KC endpoint.
  def self.ensure_settings!
    Setting.create_if_not_exists(
      title:       'Teams blocked senders',
      name:        SETTING_NAME,
      area:        AREA,
      description: DESCRIPTION,
      options:     { form: [{ display: 'Blocked senders', null: true, name: SETTING_NAME, tag: 'textarea' }] },
      state:       '',
      preferences: { permission: [PERMISSION_NAME], validations: ['Setting::Validation::KcTeamsSenderBlocklist'] },
      frontend:    false,
    )
    Setting.create_if_not_exists(
      title:       'Teams blocked senders: keep messages for review',
      name:        QUARANTINE_SETTING_NAME,
      area:        AREA,
      description: QUARANTINE_DESCRIPTION,
      options:     { form: [{ display: '', null: true, name: QUARANTINE_SETTING_NAME, tag: 'boolean',
                              options: { true => 'yes', false => 'no' } }] },
      state:       false,
      preferences: { permission: [PERMISSION_NAME] },
      frontend:    false,
    )
  end

  def self.ensure_access!
    ensure_permission!
    ensure_settings!
  end
end
