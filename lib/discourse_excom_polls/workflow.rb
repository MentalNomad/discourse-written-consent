# frozen_string_literal: true

require "digest"
require "json"

module DiscourseExcomPolls
  # Pure transitions. Store serializes receipts, job decisions and effect delivery.
  class Workflow
    class InvalidCommand < StandardError; end
    CHOICES = {
      "approve" => "I approve", "disapprove" => "I do not approve",
      "abstain" => "I abstain", "object" => "I object",
    }.freeze
    TERMINAL = %w[passed failed deferred cancelled needs_review].freeze
    TIMING = { "cutoff" => "deadline", "clock" => "full_day", "notice_timeout" => "original_expiry" }.freeze

    def self.open(id:, topic_id:, motion:, eligible_user_ids:, secretary_user_ids:,
                  excom_group_id:, secretary_group_id:, opened_at:, calendar:,
                  minimum_approvals: 0, notice_business_days: 10, early_object_option: false,
                  voting_months: 2, organization_label: "")
      roster = eligible_user_ids.sort
      unless roster.any? && roster.uniq == roster && roster.all? { |v| v.is_a?(Integer) && v.positive? }
        raise InvalidCommand, "A nonempty, unique electorate is required"
      end
      unless secretary_user_ids.is_a?(Array) && secretary_user_ids.any? &&
             secretary_user_ids.all? { |v| v.is_a?(Integer) && v.positive? } &&
             secretary_user_ids.uniq == secretary_user_ids
        raise InvalidCommand, "At least one unique secretary recipient is required"
      end
      unless [excom_group_id, secretary_group_id].all? { |v| v.is_a?(Integer) && v.positive? } &&
             excom_group_id != secretary_group_id
        raise InvalidCommand, "Distinct board and secretary group IDs are required"
      end
      raise InvalidCommand, "Motion text is required" unless motion.is_a?(String) && !motion.strip.empty?
      unless minimum_approvals.is_a?(Integer) && minimum_approvals.between?(0, roster.length)
        raise InvalidCommand, "Invalid approval requirement"
      end
      unless notice_business_days.is_a?(Integer) && BusinessCalendar::NOTICE_DAYS.cover?(notice_business_days)
        raise InvalidCommand, "Invalid notice period"
      end
      expiry = calendar.initial_close_at(opened_at, months: voting_months)
      new({
        "id" => id, "topic_id" => topic_id, "motion" => motion,
        "motion_sha256" => Digest::SHA256.hexdigest(motion), "eligible_user_ids" => roster,
        "secretary_user_ids" => secretary_user_ids.sort,
        "excom_group_id" => excom_group_id, "secretary_group_id" => secretary_group_id,
        "notice_policy" => "discourse_pm_and_generated_email_v1",
        "required_approvals" => [roster.length / 2 + 1, minimum_approvals].max,
        "notice_business_days" => notice_business_days, "calendar_id" => calendar.id,
        "calendar" => calendar.snapshot, "organization_label" => organization_label,
        "voting_months" => voting_months,
        "early_object_option" => early_object_option, "phase" => "voting",
        **TIMING,
        "notice_generation" => 0,
        "opened_at" => opened_at, "initial_close_at" => expiry,
        "close_at" => expiry, "last_event_at" => opened_at,
        "votes" => {}, "objections" => {}, "events" => [], "effects" => [],
      }, calendar: calendar)
    end

    def initialize(state, calendar:)
      @state = JSON.parse(JSON.generate(state))
      @calendar = calendar
      legacy_clock = @state["clock"] == "same_time" && @state["calendar_id"] == calendar.legacy_same_time_id
      unless legacy_clock || @state["calendar_id"] == calendar.id
        raise InvalidCommand, "Calendar changed; review the existing deadline"
      end
      # Preserve any deadline already announced in a previous staging exercise.
      # A pending notice has no announced window and uses the original expiry.
      unless terminal?
        if legacy_clock && phase == "notice_open"
          @state["cutoff"] = "deadline"
        else
          @state.merge!(TIMING)
          @state["calendar_id"] = calendar.id
        end
        @state["close_at"] = @state["notice_due_at"] = @state.fetch("initial_close_at") if phase == "notice_pending"
      end
    end

    def snapshot
      JSON.parse(JSON.generate(@state))
    end

    def phase
      @state["phase"]
    end

    def counts
      CHOICES.keys.to_h { |key| [key, @state["votes"].values.count(key)] }
    end

    def terminal?
      TERMINAL.include?(phase)
    end

    def procedural_summary
      { "procedural_objections" => @state["objections"].length,
        "live_meeting_required" => @state["objections"].values.any? { |o| !o["pending_review"] } }
    end

    def ordinary_open?(at)
      !terminal? && at < @state.fetch("close_at")
    end

    def object_option_available?
      !TERMINAL.include?(phase) && (phase == "notice_open" || @state["early_object_option"])
    end

    def cast_vote(user_id:, choice:, at:)
      check_actor!(user_id)
      check_time!(at)
      raise InvalidCommand, "Unknown choice" unless CHOICES.key?(choice)
      if choice == "object"
        raise InvalidCommand, "The poll's objection option is not available yet" unless object_option_available?
        return record_objection(user_id: user_id, at: at, source: "poll")
      end
      return false unless ordinary_open?(at)
      return true unless replace_vote(user_id, choice, at)
      reconsider_majority(at)
      if phase == "voting" && @state["objections"].empty? && counts["approve"] >= @state["required_approvals"]
        @state["phase"] = "notice_pending"
        @state["majority_at"] = at
        @state["notice_generation"] += 1
        @state["notice_due_at"] = @state.fetch("initial_close_at")
        effect("passing_notice_#{@state['notice_generation']}", "create_group_pm",
               "generation" => @state["notice_generation"], "approval_count" => counts["approve"])
      end
      true
    end

    # An authenticated withdrawal revokes the current ballot. An independently
    # recorded procedural objection remains effective after its selection clears.
    def withdraw_vote(user_id:, at:)
      check_actor!(user_id)
      check_time!(at)
      return false unless ordinary_open?(at)
      old = @state["votes"].delete(user_id.to_s)
      return true unless old
      revoke_approval(user_id, old, at, "withdrawal")
      event("vote_withdrawn", at, "user_id" => user_id, "previous" => old)
      reconsider_majority(at)
      true
    end

    # Trusted adapter only: notice_at is the persisted majority-notice Post's
    # created_at, after commit with access for all directors and both groups.
    # PM/email is the agreed channel; a read receipt or SMTP timestamp is not
    # the clock anchor. Email generation/delivery monitoring is adapter work.
    def notice_given(at:, pm_topic_id:, pm_post_id:, notice_at:)
      return false unless phase == "notice_pending"
      check_time!(at)
      unless notice_at.is_a?(Integer) && notice_at.between?(@state["majority_at"], at)
        raise InvalidCommand, "Invalid effective notice timestamp"
      end
      return false if notice_at >= @state.fetch("notice_due_at") || @state["objections"].any?
      raise InvalidCommand, "A real PM thread identifier is required" unless pm_topic_id.is_a?(Integer) && pm_topic_id.positive?
      raise InvalidCommand, "A real notice post identifier is required" unless pm_post_id.is_a?(Integer) && pm_post_id.positive?
      @state["phase"] = "notice_open"
      @state["notice_at"] = notice_at
      @state["pm_topic_id"] = pm_topic_id
      @state["notice_post_id"] = pm_post_id
      @state["close_at"] = @calendar.close_after_notice(notice_at, days: @state["notice_business_days"])
      event("notice_given", at, "pm_topic_id" => pm_topic_id, "pm_post_id" => pm_post_id,
            "notice_at" => notice_at, "timestamp_source" => "pm_post_created_at",
            "close_at" => @state["close_at"])
      effect("schedule_notice_close", "schedule_close", "run_at" => @state["close_at"])
      topic_announcement("topic_notice_open", "notice_opened", "notice_at" => notice_at,
                         "close_at" => @state["close_at"], "counts" => counts,
                         "required_approvals" => @state["required_approvals"])
      true
    end

    # Only server-admitted receipts determine timeliness. Independent objections
    # are separate from changes to the current ballot.
    # A later substantive vote never erases an objection already received.
    def record_objection(user_id:, at:, source:)
      check_actor!(user_id)
      check_time!(at)
      return false if TERMINAL.include?(phase)
      raise InvalidCommand, "Objection source is required" if source.to_s.strip.empty?
      return false unless ordinary_open?(at)
      if source == "poll"
        raise InvalidCommand, "The objection option is unavailable" unless object_option_available?
        replace_vote(user_id, "object", at)
      end
      return true if @state["objections"].key?(user_id.to_s)
      @state["objections"][user_id.to_s] = { "at" => at, "source" => source }
      event("objection_received", at, "user_id" => user_id, "source" => source)
      serial = @state["objections"].length
      # A pending passing notice can no longer be issued once a meeting is required.
      resume_voting(at) if phase == "notice_pending"
      recipients = (@state["eligible_user_ids"] + @state["secretary_user_ids"]).uniq.sort
      effect("objection_notice_#{serial}", "notify_objection_pm", procedural_summary, recipients)
      effect("agenda_referral", "refer_to_next_meeting", {
        "method" => "secretary_pm",
        "notification_key" => "excom:#{@state['id']}:objection_notice_#{serial}",
      }, recipients)
      topic_announcement("topic_objection_#{serial}", "objection_received",
                         procedural_summary.merge("received_at" => at))
      true
    end

    # Adapter calls before every mutation. Changed membership/wording needs a
    # fresh decision; never silently change the approval denominator or motion.
    def verify_basis(eligible_user_ids:, motion_sha256:, at:)
      check_time!(at)
      return false if TERMINAL.include?(phase)
      if eligible_user_ids.sort != @state["eligible_user_ids"] || motion_sha256 != @state["motion_sha256"]
        review!(at, "basis_changed")
        return false
      end
      true
    end

    def review!(at, reason)
      check_time!(at)
      return false if terminal?
      @state["phase"] = "needs_review"
      @state["close_at"] = nil
      event(reason, at)
      effect("basis_review", "notify_secretary", {}, @state["secretary_user_ids"], [@state["secretary_group_id"]])
      true
    end

    def failed_notice?
      return false unless phase == "notice_pending"
      key = "excom:#{@state['id']}:passing_notice_#{@state['notice_generation']}"
      delivery = @state.fetch("delivery", {})[key]
      !!(delivery && delivery["attempts"].positive? && delivery["retry_at"] && !delivery["completed_at"])
    end

    def cancel_pending(at:, reason:, actor_id: nil)
      check_time!(at)
      return false unless phase == "notice_pending"
      return false if reason == "authorized_cancellation" && !failed_notice?
      @state["phase"] = "cancelled"
      event("notice_cancelled", at, "reason" => reason, "actor_id" => actor_id)
      finish(at)
    end

    def finalize_if_due(at:)
      check_time!(at)
      return false if TERMINAL.include?(phase) || !@state["close_at"] || at < @state["close_at"]
      return cancel_pending(at: at, reason: "notice_timeout") if phase == "notice_pending"
      @state["phase"] = if @state["objections"].any?
        "deferred"
      elsif phase == "notice_open" && counts["approve"] >= @state["required_approvals"]
        "passed"
      else
        "failed"
      end
      finish(at)
    end

    private

    def finish(at)
      @state["finalized_at"] = at
      result = procedural_summary.merge("outcome" => phase, "counts" => counts,
                                        "finalized_at" => at, "deadline_at" => @state["close_at"])
      event("finalized", at, result)
      effect("final_result", "post_outcome", result)
      topic_announcement("topic_final_result", "motion_closed",
                         result.merge("notice_period_started" => !@state["notice_at"].nil?))
      true
    end

    def reconsider_majority(at)
      return unless phase == "notice_pending" && counts["approve"] < @state["required_approvals"]
      resume_voting(at)
    end

    def resume_voting(at)
      @state["phase"] = "voting"
      @state["close_at"] = @state["initial_close_at"]
      @state.delete("notice_due_at")
      event("notice_superseded", at)
    end

    def replace_vote(user_id, choice, at)
      old = @state["votes"][user_id.to_s]
      return false if old == choice
      revoke_approval(user_id, old, at, "changed_vote")
      @state["votes"][user_id.to_s] = choice
      event("vote_recorded", at, "user_id" => user_id, "previous" => old, "choice" => choice)
      true
    end

    def revoke_approval(user_id, old, at, reason)
      return unless old == "approve"
      event("consent_revoked", at, "user_id" => user_id, "reason" => reason,
            "motion_sha256" => @state["motion_sha256"])
    end

    def check_actor!(user_id)
      raise InvalidCommand, "Only eligible board members may vote or object" unless @state["eligible_user_ids"].include?(user_id)
    end

    def check_time!(at)
      raise InvalidCommand, "Server timestamps must be monotonic integers" unless at.is_a?(Integer) && at >= @state["last_event_at"]
    end

    def event(kind, at, payload = {})
      @state["last_event_at"] = at
      @state["events"] << payload.merge("kind" => kind, "at" => at, "sequence" => @state["events"].length + 1)
    end

    def effect(key, kind, payload = {}, recipients = nil, groups = nil)
      recipient_groups = (groups || [@state["excom_group_id"], @state["secretary_group_id"]]).uniq.sort
      enqueue_effect(key, payload.merge(
        "kind" => kind, "topic_id" => @state["topic_id"],
        "pm_topic_id" => @state["pm_topic_id"],
        "recipient_user_ids" => (recipients || (@state["eligible_user_ids"] + @state["secretary_user_ids"])).uniq.sort,
        "recipient_group_ids" => recipient_groups,
        "direct_recipient_user_ids" => recipient_groups.include?(@state["excom_group_id"]) ? @state["eligible_user_ids"].dup : [],
        "notice_policy" => @state["notice_policy"],
        "motion" => @state["motion"], "motion_sha256" => @state["motion_sha256"],
      ))
    end

    # Topic announcements intentionally omit PM identifiers and recipient data.
    # The adapter uses a dedicated public template, never the private PM body.
    def topic_announcement(key, announcement, payload = {})
      enqueue_effect(key, payload.merge(
        "kind" => "post_topic_announcement", "announcement" => announcement,
        "topic_id" => @state["topic_id"], "motion_id" => @state["id"],
      ))
    end

    def enqueue_effect(key, payload)
      stable_key = "excom:#{@state['id']}:#{key}"
      return if @state["effects"].any? { |e| e["key"] == stable_key }
      @state["effects"] << payload.merge("key" => stable_key)
    end
  end
end
