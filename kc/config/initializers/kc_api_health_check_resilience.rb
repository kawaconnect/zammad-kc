# frozen_string_literal: true

# KC: Retries, failure threshold and error classification for the API health
# check. See Kc::ApiHealthCheckResilience and Kc::MicrosoftGraphErrorStatus.
Rails.application.config.to_prepare do
  {
    'Kc::ApiHealthCheckService' => 'Kc::ApiHealthCheckResilience',
    'MicrosoftGraph'            => 'Kc::MicrosoftGraphErrorStatus',
  }.each do |target_name, concern_name|
    target  = target_name.safe_constantize
    concern = concern_name.safe_constantize
    if target.nil? || concern.nil?
      Rails.logger.warn "KC: #{concern_name} not prepended, #{target.nil? ? target_name : concern_name} is missing"
      next
    end

    target.prepend(concern) if !target.ancestors.include?(concern)
  rescue => e
    Rails.logger.error "KC: Failed to prepend #{concern_name} into #{target_name}: #{e.message}"
  end
end
