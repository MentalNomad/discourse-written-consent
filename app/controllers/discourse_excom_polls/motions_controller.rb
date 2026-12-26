# frozen_string_literal: true

module DiscourseExcomPolls
  class MotionsController < ::ApplicationController
    requires_plugin PLUGIN_NAME
    before_action :ensure_logged_in
    before_action :prepare

    rescue_from Unavailable, ActiveRecord::RecordNotFound do
      head :not_found
    end
    rescue_from Workflow::InvalidCommand, ActionController::ParameterMissing do
      head :bad_request
    end
    rescue_from Store::Conflict do
      head :conflict
    end

    def show
      render json: @service.show(post_id: @post_id, actor: current_user)
    end

    def create
      @service.open(post_id: @post_id, actor: current_user)
      show
    end

    def ballot
      choice = params.require(:choice)
      raise Workflow::InvalidCommand unless Workflow::CHOICES.key?(choice) || choice == "withdraw"
      submit(choice)
    end

    def cancel
      submit("cancel")
    end

    private

    def submit(choice)
      @service.submit(post_id: @post_id, actor: current_user, request_id: params.require(:request_id),
                      choice: choice)
      show
    end

    def prepare
      response.headers["Cache-Control"] = "private, no-store"
      raise Unavailable unless Access.enabled?
      @service = Service.new
      @post_id = params.require(:post_id).to_i
    end
  end
end
