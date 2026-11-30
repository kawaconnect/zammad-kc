# Copyright (C) 2012-2026 Zammad Foundation, https://zammad-foundation.org/

# Finds the ticket an inbound text or Teams chat message belongs to. A ticket the agent is waiting on
# (pending reminder, pending action, "waiting for reply", on-site, project)
# threads however long the customer takes to answer; only plain new/open
# tickets age out of the thread window. Closed and merged tickets never match.
class Kc::ConversationTicketLookup
  PLAIN_STATE_TYPES = %w[new open].freeze
  PENDING_STATE_TYPES = ['pending reminder', 'pending action'].freeze
  EXCLUDED_STATE_TYPES = %w[closed merged].freeze

  def self.call(scope, thread_window, include_closed: false)
    merged_ids = state_ids_of_types(['merged'])
    base = scope.where.not(state_id: merged_ids).order(updated_at: :desc)
    open_scope = base.where.not(state_id: state_ids_of_types(['closed']))

    found = if thread_window.to_i.positive?
              open_scope.where(state_id: waiting_state_ids)
                        .or(open_scope.where('tickets.updated_at >= ?', thread_window.hours.ago)).first
            else
              open_scope.first
            end
    return found if found || !include_closed

    thread_window.to_i.positive? ? base.where('tickets.updated_at >= ?', thread_window.hours.ago).first : base.first
  end

  def self.state_ids_of_types(names)
    Ticket::State.joins(:state_type).where(ticket_state_types: { name: names }).select(:id)
  end

  def self.waiting_state_ids
    named = Ticket::State.where(name: Kc::ResetsWaitingForReplyState::KC_AUTO_RESET_STATES).select(:id)
    typed = Ticket::State.joins(:state_type)
                         .where.not(ticket_state_types: { name: PLAIN_STATE_TYPES + EXCLUDED_STATE_TYPES })
                         .select(:id)
    Ticket::State.where(id: named).or(Ticket::State.where(id: typed)).select(:id)
  end

  # A customer text answers the wait: put the ticket back to the follow-up
  # state so staff see it (pending types are not reset by the article hook).
  def self.reopen_if_pending(ticket)
    return ticket if ticket.nil?

    type_name = ticket.state&.state_type&.name
    return ticket if PENDING_STATE_TYPES.exclude?(type_name)

    follow_up = Ticket::State.find_by(default_follow_up: true) || Ticket::State.find_by(name: 'open')
    ticket.update!(state_id: follow_up.id, pending_time: nil) if follow_up
    ticket
  end
end
