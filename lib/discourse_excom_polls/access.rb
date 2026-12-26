# frozen_string_literal: true

module DiscourseExcomPolls
  class Unavailable < StandardError; end

  module Access
    module_function

    def enabled?
      ENV["DISCOURSE_EXCOM_SYNTHETIC"] == "1" &&
        SiteSetting.discourse_excom_polls_enabled &&
        SiteSetting.discourse_excom_polls_synthetic_category_id.to_i.positive?
    end

    def safe_post?(post)
      enabled? && post && !post.hidden && !post.deleted_at && post.topic &&
        !post.topic.private_message? && !post.topic.deleted_at && !post.topic.archived &&
        post.topic.category_id == SiteSetting.discourse_excom_polls_synthetic_category_id.to_i
    end

    def group_members(id)
      group = Group.find_by(id: id.to_i, automatic: false)
      raise Unavailable unless group
      users = group.users.to_a
      raise Unavailable if users.empty? || users.any? { |u| !fixture?(u) }
      users
    end

    def fixture?(user)
      user && user.id.positive? && user.username.start_with?("excom_test_") && user.active &&
        !user.staged && !user.suspended?
    end

    def roster(post, state = nil)
      raise Unavailable unless safe_post?(post)
      board_id = state ? state.fetch("excom_group_id") : SiteSetting.discourse_excom_polls_board_group.to_i
      secretary_id = state ? state.fetch("secretary_group_id") : SiteSetting.discourse_excom_polls_secretary_group.to_i
      raise Unavailable unless board_id.positive? && secretary_id.positive? && board_id != secretary_id
      board = group_members(board_id)
      secretary = group_members(secretary_id)
      policy = SitePolicy.for_opening(board.length) unless state
      (board + secretary).uniq.each do |member|
        viewer = Guardian.new(member)
        raise Unavailable unless viewer.can_see?(post.topic) && viewer.can_see?(post)
      end
      { policy: policy, board_id: board_id, secretary_id: secretary_id, board: board.map(&:id).sort,
        secretary: secretary.map(&:id).sort, digest: Digest::SHA256.hexdigest(post.raw) }
    end

    def authorize(post, actor, state = nil)
      raise Unavailable unless enabled? && fixture?(actor)
      roles = roster(post, state)
      board = roles[:board].include?(actor.id)
      secretary = roles[:secretary].include?(actor.id)
      raise Unavailable unless board || secretary
      # A replacement director cannot open the old roster's PM ledger.
      raise Unavailable if state && !secretary && !state["eligible_user_ids"].include?(actor.id)
      roles.merge(board_member: board, secretary_member: secretary,
                  opener: board, cancellation: secretary)
    end

    def available?(post, actor)
      return false unless enabled? && fixture?(actor) && safe_post?(post)
      state = Motion.find_by(post_id: post.id)&.state
      roles = authorize(post, actor, state)
      !!state || roles[:opener]
    rescue Unavailable
      false
    end
  end
end
