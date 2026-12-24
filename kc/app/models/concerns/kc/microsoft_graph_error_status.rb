# frozen_string_literal: true

# KC: Keep the HTTP status and response body on the error MicrosoftGraph
# raises.
#
# MicrosoftGraph::ApiError keeps neither, and Graph answers a transient 503
# with an empty message, so the error read " (UnknownError)" (ticket 1810084).
# Kc::ApiHealthCheckResilience reads @kc_http_status and @kc_http_body to tell
# an outage from an authentication failure and to report what Graph returned.
#
# Prepended to MicrosoftGraph by
# config/initializers/kc_api_health_check_resilience.rb.
module Kc::MicrosoftGraphErrorStatus
  BODY_LIMIT = 2000

  private

  def handle_error!(response)
    super
  rescue StandardError => e
    e.instance_variable_set(:@kc_http_status, response.code.to_i)
    e.instance_variable_set(:@kc_http_body, response.body.to_s.truncate(BODY_LIMIT))
    raise
  end
end
