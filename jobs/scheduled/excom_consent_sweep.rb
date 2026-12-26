# frozen_string_literal: true

module Jobs
  class ExcomConsentSweep < ::Jobs::Scheduled
    every 1.minute

    def execute(_args)
      return unless ::DiscourseExcomPolls::Access.enabled?
      store = ::DiscourseExcomPolls::Store.new
      service = ::DiscourseExcomPolls::Service.new(store: store)
      ::DiscourseExcomPolls::Motion.where("next_run_at <= ?", store.clock).find_each do |motion|
        begin
          # Always reload under the lock, including when another job ran first.
          service.process(motion.post_id)
        rescue StandardError => error
          # Rollback keeps the due marker and pending receipts available to the
          # next sweep. A broken motion must not block unrelated deadlines.
          Rails.logger.error("Written consent sweep failed for motion #{motion.id} (#{error.class})")
        end
      end
    end
  end
end
