# frozen_string_literal: true

module DiscourseExcomPolls
  class Service
    UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

    def initialize(store: Store.new)
      @store = store
    end

    def open(post_id:, actor:)
      @store.open(post_id: post_id) do |id, now|
        post = Post.lock("FOR SHARE").find_by(id: post_id)
        roles = Access.authorize(post, actor)
        raise Unavailable unless roles[:opener]
        Workflow.open(
          id: id, topic_id: post.topic_id, motion: post.raw, opened_at: now, **roles.fetch(:policy),
          eligible_user_ids: roles[:board], secretary_user_ids: roles[:secretary],
          excom_group_id: roles[:board_id], secretary_group_id: roles[:secretary_id],
        ).snapshot
      end
    rescue ActiveRecord::RecordNotUnique
      # An open retry never creates another motion. Reauthorize before returning.
      existing = Motion.find_by!(post_id: post_id)
      roles = Access.authorize(Post.find_by(id: post_id), actor, existing.state)
      raise Unavailable unless roles[:opener]
    end

    def submit(post_id:, actor:, request_id:, choice:)
      raise Workflow::InvalidCommand unless request_id.is_a?(String) && UUID.match?(request_id)
      raise Workflow::InvalidCommand unless Workflow::CHOICES.key?(choice) || %w[withdraw cancel].include?(choice)
      receipt = @store.locked(post_id: post_id) do |record, now|
        post = Post.lock("FOR SHARE").find_by(id: post_id)
        state = record.state
        roles = Access.authorize(post, actor, state)
        raise Unavailable unless choice == "cancel" ? roles[:cancellation] : roles[:board_member]
        raise Unavailable unless roles[:board] == state["eligible_user_ids"] &&
          roles[:digest] == state["motion_sha256"] && post.topic_id == state["topic_id"]
        @store.receive(record, user_id: actor.id, request_id: request_id, choice: choice, at: now)
      end
      # Commit the receipt before doing any work that could fail. The periodic
      # sweep also drains these rows if the request terminates between calls.
      process(post_id, settle: false)
      raise Store::Conflict unless receipt.reload.result == "accepted"
    end

    def process(post_id, settle: true)
      return unless Access.enabled?
      @store.locked(post_id: post_id) do |record, now|
        post = Post.lock("FOR SHARE").find_by(id: post_id)
        basis = begin
          Access.roster(post, record.state) if post && post.topic_id == record.state["topic_id"]
        rescue Unavailable
          nil
        end
        calendar = BusinessCalendar.for_motion(record.state)
        Processor.new(store: @store, calendar: calendar).process(record, at: now, basis: basis, settle: settle)
      end
    end

    def show(post_id:, actor:)
      post = Post.find_by(id: post_id)
      record = Motion.find_by(post_id: post_id)
      state = record&.state
      roles = Access.authorize(post, actor, state)
      return { can_open: roles[:opener], motion: nil } unless record
      calendar = BusinessCalendar.for_motion(state)
      workflow = Workflow.new(state, calendar: calendar)
      state = workflow.snapshot
      now = @store.clock
      unchanged = roles[:board] == state["eligible_user_ids"] &&
        roles[:digest] == state["motion_sha256"] && post.topic_id == state["topic_id"]
      can_vote = unchanged && roles[:board_member] && workflow.ordinary_open?(now)
      can_object = can_vote && workflow.object_option_available?
      audiences = %w[topic pm]
      audiences << "secretary" if roles[:secretary_member]
      notices = Notice.where(motion_id: record.id, audience: audiences).order(:id).map do |n|
        { audience: n.audience, body: n.body, created_at: n.created_at.to_i }
      end
      if roles[:secretary_member]
        state.fetch("delivery", {}).each_value do |entry|
          next unless entry["escalated_at"] && entry["alert_recorded"] == false
          notices << { audience: "secretary", body: "Delivery failed. Review this motion.",
                       created_at: entry["escalated_at"] }
        end
      end
      # Only this allowlist may reach the controller. Never serialize snapshot,
      # effects, internal delivery keys, receipts or the identities of objectors.
      view = workflow.procedural_summary.merge(
        phase: unchanged ? workflow.phase : "needs_review", close_at: state["close_at"],
        time_zone: calendar.zone_id, organization_label: state.fetch("organization_label", ""),
        required_approvals: state["required_approvals"], counts: workflow.counts,
        my_vote: state["votes"][actor.id.to_s], can_vote: can_vote, can_object: can_object,
        can_cancel: unchanged && roles[:cancellation] && workflow.failed_notice? &&
                    workflow.ordinary_open?(now), notices: notices
      )
      { can_open: false, motion: view }
    end
  end
end
