# frozen_string_literal: true

# KC: Settings for retries and the failure threshold of the API health check.
#
# Creates 3 Settings (area: Kc::ApiHealthCheck):
#   - kc_api_health_check_failure_threshold, integer, default 3: failed checks
#     in a row before an alert ticket is opened (3 x 5 min = about 15 min)
#   - kc_api_health_check_probe_attempts, integer, default 3: tries per check
#     for a transient error (timeout, 5xx, 429, empty error)
#   - kc_api_health_check_probe_backoff, integer (seconds), default 2: wait
#     before the first retry, doubled for each further retry
#
# Safety:
#   - Idempotent via create_if_not_exists
#   - Kc::ApiHealthCheckResilience falls back to the same defaults when a
#     setting is missing
class AddKcApiHealthCheckRetrySettings < ActiveRecord::Migration[7.0]
  def up
    return if !Setting.exists?(name: 'system_init_done')

    Setting.create_if_not_exists(
      title:       'KC API Health Check, Failure Threshold',
      name:        'kc_api_health_check_failure_threshold',
      area:        'Kc::ApiHealthCheck',
      description: 'Number of failed checks in a row before an alert ticket is opened.',
      options:     {},
      state:       3,
      preferences: { permission: ['admin'] },
      frontend:    true,
    )

    Setting.create_if_not_exists(
      title:       'KC API Health Check, Probe Attempts',
      name:        'kc_api_health_check_probe_attempts',
      area:        'Kc::ApiHealthCheck',
      description: 'Tries per check when the service does not answer (timeout, 5xx, 429, empty error).',
      options:     {},
      state:       3,
      preferences: { permission: ['admin'] },
      frontend:    true,
    )

    Setting.create_if_not_exists(
      title:       'KC API Health Check, Probe Backoff',
      name:        'kc_api_health_check_probe_backoff',
      area:        'Kc::ApiHealthCheck',
      description: 'Seconds to wait before the first retry, doubled for each further retry.',
      options:     {},
      state:       2,
      preferences: { permission: ['admin'] },
      frontend:    true,
    )
  end

  def down
    Setting.where(name: %w[
                    kc_api_health_check_failure_threshold
                    kc_api_health_check_probe_attempts
                    kc_api_health_check_probe_backoff
                  ]).destroy_all
  end
end
