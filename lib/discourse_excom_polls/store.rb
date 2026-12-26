# frozen_string_literal: true

module DiscourseExcomPolls
  class Motion < ActiveRecord::Base
    self.table_name = "excom_consent_motions"
  end

  class Receipt < ActiveRecord::Base
    self.table_name = "excom_consent_receipts"
  end

  class Notice < ActiveRecord::Base
    self.table_name = "excom_consent_notices"
  end

  class Store
    class Conflict < StandardError; end

    # A separate committed transaction for admission means a failed processor
    # cannot lose the submission. The motion row is also the finalization barrier.
    def open(post_id:)
      Motion.transaction do
        record = Motion.create!(post_id: post_id)
        state = yield(record.id, clock)
        record.update!(state: state, next_run_at: state["close_at"])
        record
      end
    end

    def locked(post_id:)
      Motion.transaction do
        record = Motion.lock.find_by!(post_id: post_id)
        yield(record, clock)
      end
    end

    def receive(record, user_id:, request_id:, choice:, at:)
      receipt = Receipt.find_or_initialize_by(motion_id: record.id, request_id: request_id)
      if receipt.persisted?
        raise Conflict unless receipt.user_id == user_id && receipt.choice == choice
        return receipt
      end
      receipt.update!(user_id: user_id, choice: choice, received_at: at)
      record.update!(next_run_at: at)
      receipt
    end

    def pending(record)
      Receipt.where(motion_id: record.id, applied_at: nil).order(:id).to_a
    end

    # A local synthetic ledger is the only transport. The unique key, delivery
    # and workflow acknowledgement commit or roll back together under locked().
    def deliver(record, key:, audience:, body:, at:)
      Notice.transaction(requires_new: true) do
        Notice.find_or_create_by!(motion_id: record.id, delivery_key: key) do |notice|
          notice.audience = audience
          notice.body = body
          notice.created_at = Time.at(at).utc
        end
      end
    rescue ActiveRecord::StatementInvalid, ActiveRecord::RecordInvalid
      raise Processor::DeliveryUnavailable
    end

    def escalate(record, key:, at:)
      Notice.transaction(requires_new: true) do
        Notice.find_or_create_by!(motion_id: record.id, delivery_key: "alert:#{key}") do |notice|
          notice.audience = "secretary"
          notice.body = "Notice delivery has repeatedly failed. Check this motion before its deadline."
          notice.created_at = Time.at(at).utc
        end
      end
    rescue ActiveRecord::StatementInvalid, ActiveRecord::RecordInvalid
      false
    end

    def clock
      # PostgreSQL CURRENT_TIMESTAMP is fixed at transaction start, before a
      # possible lock wait. Read clock_timestamp() only after acquiring the row.
      Motion.uncached { Motion.connection.select_value("SELECT floor(extract(epoch FROM clock_timestamp()))::bigint").to_i }
    end
  end
end
