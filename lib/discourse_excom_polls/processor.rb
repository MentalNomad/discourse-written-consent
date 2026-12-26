# frozen_string_literal: true

require "time"

module DiscourseExcomPolls
  # Invoked inside one motion-row transaction. Only durable submission time
  # enters voting logic. No HTTP request can provide its own timestamp.
  class Processor
    RETRY_DELAYS = [60, 300, 900, 3600].freeze
    ESCALATE_AFTER = 3
    class DeliveryUnavailable < StandardError; end

    def initialize(store:, calendar:)
      @store, @calendar = store, calendar
    end

    def process(record, at:, basis:, settle:)
      @record, @now = record, at
      @workflow = Workflow.new(record.state, calendar: @calendar)
      @delivery = record.state.fetch("delivery", {})
      unless @workflow.terminal?
        if basis
          @workflow.verify_basis(eligible_user_ids: basis.fetch(:board), motion_sha256: basis.fetch(:digest), at: at)
        else
          @workflow.review!(at, "unavailable_basis")
        end
      end
      @store.pending(record).each { |receipt| apply(receipt) }
      # Drain committed receipts before settlement. A late worker never extends the window.
      @workflow.finalize_if_due(at: at) if settle || @workflow.phase == "notice_pending"
      # Notice acknowledgement can generate a topic announcement and a new deadline.
      drain
      state = @workflow.snapshot
      state["delivery"] = @delivery
      due = @delivery.values.filter_map { |entry| entry["retry_at"] }
      due << state["close_at"] unless @workflow.terminal?
      record.update!(state: state, next_run_at: due.compact.min)
    end

    private

    def apply(receipt)
      user_id, choice, received = receipt.user_id, receipt.choice, receipt.received_at
      accepted = false
      unless @workflow.terminal?
        accepted = case choice
        when "cancel"
          @workflow.ordinary_open?(received) && @workflow.cancel_pending(
            at: received, reason: "authorized_cancellation", actor_id: user_id
          )
        when "withdraw"
          @workflow.withdraw_vote(user_id: user_id, at: received)
        when "object"
          @workflow.object_option_available? &&
            @workflow.cast_vote(user_id: user_id, choice: choice, at: received)
        else
          @workflow.cast_vote(user_id: user_id, choice: choice, at: received)
        end
      end
      receipt.update!(applied_at: @now, result: accepted ? "accepted" : "closed")
    end

    def drain
      # A second pass handles only newly generated effects. Retry times prevent
      # two attempts in the same transaction.
      2.times do
        state = @workflow.snapshot
        state["effects"].each do |effect|
          key = effect.fetch("key")
          entry = @delivery[key] ||= { "attempts" => 0 }
          next if entry["completed_at"]
          if stale?(effect, state)
            complete(entry, "superseded")
          elsif !entry["retry_at"] || entry["retry_at"] <= @now
            deliver(effect, state, entry)
          end
        end
      end
    end

    def stale?(effect, state)
      case effect["kind"]
      when "create_group_pm"
        state["phase"] != "notice_pending" || effect["generation"] != state["notice_generation"]
      when "post_topic_announcement"
        # A request can drain retries at the cutoff before the closing sweep runs.
        effect["announcement"] == "notice_opened" &&
          (state["phase"] != "notice_open" || @now >= state.fetch("close_at"))
      end
    end

    def complete(entry, status)
      entry.delete("retry_at")
      entry.merge!("completed_at" => @now, "status" => status)
    end

    def deliver(effect, state, entry)
      case effect["kind"]
      when "schedule_close"
        return complete(entry, "scheduled") # next_run_at is the durable schedule
      when "refer_to_next_meeting"
        prior = @delivery.fetch(effect.fetch("notification_key"))
        return complete(entry, "referred") if prior["status"] == "simulated"
        entry["retry_at"] = prior.fetch("retry_at", @now + 60)
        return
      end
      deadline = if effect["kind"] == "create_group_pm"
        @calendar.close_after_notice(@now, days: state.fetch("notice_business_days"))
      elsif effect["announcement"] == "notice_opened"
        effect.fetch("close_at")
      end
      deadline_text = @calendar.deadline_text(deadline) if deadline
      audience, body = NoticeText.render(effect, state, @workflow.counts, @record.post_id, deadline_text)
      label = state.fetch("organization_label", "")
      body = "#{label}\n#{body}" unless label.empty?
      entry["attempts"] += 1
      post = @store.deliver(@record, key: effect["key"], audience: audience, body: body, at: @now)
      if effect["kind"] == "create_group_pm"
        # In staging, the motion's local PM ledger is its simulated thread.
        acknowledged = @workflow.notice_given(at: @now, notice_at: post.created_at.to_i,
                                               pm_topic_id: @record.id, pm_post_id: post.id)
        raise Store::Conflict unless acknowledged
      end
      entry["notice_id"] = post.id
      complete(entry, "simulated")
    rescue DeliveryUnavailable
      entry["retry_at"] = @now + RETRY_DELAYS.fetch(entry["attempts"] - 1, RETRY_DELAYS.last)
      return if entry["attempts"] < ESCALATE_AFTER || entry["escalated_at"]
      # Retain the flag independently if even the alert write fails.
      entry["escalated_at"] = @now
      entry["alert_recorded"] = !!@store.escalate(@record, key: effect["key"], at: @now)
    end
  end

  # Render only explicitly selected fields. No internal keys, motion snapshots,
  # user IDs, PM identifiers, recipient details or exception text enter the UI.
  module NoticeText
    module_function

    def render(effect, state, counts, post_id, deadline_text)
      link = "/p/#{Integer(post_id)}"
      case effect.fetch("kind")
      when "create_group_pm"
        threshold = state.fetch("required_approvals")
        status = counts["approve"] >= threshold ? "Provisionally passing" : "Approval has fallen below the threshold"
        ["pm", "#{status}. #{counts['approve']} approvals, #{threshold} required. " \
               "Review the motion at #{link}. Vote, withdraw or object #{deadline_text}.\n" \
               "#{state.fetch('motion')}"]
      when "notify_objection_pm"
        ["pm", "Objection recorded. This motion cannot pass by written consent. " \
               "Secretary, please place it on the next live meeting agenda. #{link}"]
      when "objection_review_pm"
        ["pm", "A late objection requires review. No passage has been recorded. #{link}"]
      when "notify_secretary"
        ["secretary", "Automatic processing has stopped. Review the motion and eligibility. #{link}"]
      when "post_outcome"
        ["pm", result(effect, link)]
      when "post_topic_announcement"
        text = case effect.fetch("announcement")
        when "notice_opened"
          "Notice period opened. Vote, withdraw or object #{deadline_text}. #{link}"
        when "objection_received"
          "Objection recorded. This motion requires consideration at a live meeting. #{link}"
        when "objection_review"
          "Objection pending review. No passage has been recorded. #{link}"
        when "motion_closed"
          result(effect, link)
        else
          raise ArgumentError, "Unknown topic announcement"
        end
        ["topic", text]
      else
        raise ArgumentError, "Unknown delivery type"
      end
    end

    def result(effect, link)
      outcome = { "passed" => "Passed", "failed" => "Failed", "deferred" => "Not passed. Live meeting required",
                  "cancelled" => "Cancelled without passage. Formal notice was not completed" }.fetch(effect.fetch("outcome"))
      counts = effect.fetch("counts")
      "#{outcome}. Current ballots — #{counts['approve']} approve, #{counts['disapprove']} do not approve, " \
        "#{counts['abstain']} abstain, #{counts['object']} object. " \
        "Procedural objections on record — #{effect.fetch('procedural_objections')}. #{link}"
    end
  end
end
