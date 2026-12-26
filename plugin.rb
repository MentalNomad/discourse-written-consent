# frozen_string_literal: true

# name: discourse-excom-polls
# about: Isolated synthetic staging for written consent motions
# version: 0.3.0
# authors: Discourse Written Consent contributors

enabled_site_setting :discourse_excom_polls_enabled

module ::DiscourseExcomPolls
  PLUGIN_NAME = "discourse-excom-polls"
end

require_relative "lib/discourse_excom_polls/engine"

after_initialize do
  %w[business_calendar workflow store processor site_policy access service].each do |file|
    require_relative "lib/discourse_excom_polls/#{file}"
  end
  require_relative "app/controllers/discourse_excom_polls/motions_controller"
  require_relative "jobs/scheduled/excom_consent_sweep"

  Discourse::Application.routes.append do
    mount ::DiscourseExcomPolls::Engine, at: "/written-consent"
  end

  add_to_serializer(:post, :excom_staging_available) do
    ::DiscourseExcomPolls::Access.available?(object, scope.user)
  end
end
