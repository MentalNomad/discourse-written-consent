# frozen_string_literal: true

require "active_record"
require "securerandom"
require "timeout"
require_relative "../../db/migrate/20261113000000_create_excom_consent_tables"
require_relative "../../lib/discourse_excom_polls/store"
require_relative "../../lib/discourse_excom_polls/processor"

# Deliberately avoid DATABASE_URL and any forum credentials.
module StorageChecks
  include DiscourseExcomPolls
  extend self

  def connect
    ActiveRecord::Base.establish_connection(
      adapter: "postgresql", host: "db", database: "consent_synthetic",
      username: "postgres", password: ENV.fetch("POSTGRES_PASSWORD"), pool: 12,
      variables: { statement_timeout: 10_000, lock_timeout: 5_000 }
    )
  end

  def assert(condition)
    raise "Storage assertion failed" unless condition
  end

  def check(name)
    Timeout.timeout(20) { yield }
    puts "PASS #{name}"
  end

  def race(number = 6)
    waiting = Queue.new
    start = Queue.new
    workers = Array.new(number) do |i|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          waiting << i
          start.pop
          yield i
        end
      end
    end
    number.times { waiting.pop }
    number.times { start << true }
    workers.map(&:value)
  end

  def run
    connect
    ActiveRecord::Migration.verbose = false
    CreateExcomConsentTables.migrate(:up)
    store = Store.new
    post_id = 9001
    check("concurrent opens leave exactly one motion per source post") do
      outcomes = race do
        store.open(post_id: post_id) do |id, now|
          { "id" => id, "close_at" => now + 86400, "updates" => 0 }
        end.id
      rescue ActiveRecord::RecordNotUnique
        :duplicate
      end
      assert(outcomes.count(:duplicate) == 5 && Motion.count == 1)
    end

    check("locked transactions preserve all concurrent JSONB changes") do
      race do
        store.locked(post_id: post_id) do |motion, _|
          motion.state["updates"] += 1
          motion.save!
        end
      end
      assert(Motion.first.state.fetch("updates") == 6)
    end

    request_id = SecureRandom.uuid
    check("racing duplicate submissions commit a single immutable receipt") do
      ids = race do
        store.locked(post_id: post_id) do |motion, now|
          store.receive(motion, user_id: 1, request_id: request_id, choice: "approve", at: now).id
        end
      end
      assert(ids.uniq.size == 1 && Receipt.count == 1)
      assert(Motion.first.next_run_at == Receipt.first.received_at)
    end

    check("a different actor or choice cannot reuse an existing request ID") do
      [[2, "approve"], [1, "withdraw"]].each do |user_id, choice|
        begin
          store.locked(post_id: post_id) do |motion, now|
            store.receive(motion, user_id: user_id, request_id: request_id, choice: choice, at: now)
          end
          raise "Conflicting replay accepted"
        rescue Store::Conflict
          assert(Receipt.count == 1 && Receipt.first.choice == "approve")
        end
      end
    end

    check("a reconnect retains admission order and unapplied receipts") do
      store.locked(post_id: post_id) do |motion, now|
        %w[withdraw abstain].each do |choice|
          store.receive(motion, user_id: 1, request_id: SecureRandom.uuid, choice: choice, at: now)
        end
      end
      ActiveRecord::Base.connection_pool.disconnect!
      connect
      store.locked(post_id: post_id) do |motion, _|
        queue = store.pending(motion)
        assert(queue.map(&:choice) == %w[approve withdraw abstain])
        assert(queue.all? { |entry| entry.received_at.is_a?(Integer) && entry.applied_at.nil? })
      end
    end

    check("failed processing rolls back state, delivery and acknowledgement together") do
      store.locked(post_id: post_id) do |motion, now|
        store.pending(motion).first.update!(applied_at: now)
        motion.update!(state: { "updates" => -1 })
        store.deliver(motion, key: "notice", audience: "board", body: "test", at: now)
        raise ActiveRecord::Rollback
      end
      assert(Notice.count.zero? && store.pending(Motion.first).length == 3)
      assert(Motion.first.state.fetch("updates") == 6)
    end

    check("concurrent delivery retries preserve the first body, ID and timestamp") do
      results = race do |i|
        store.locked(post_id: post_id) do |motion, now|
          notice = store.deliver(motion, key: "notice", audience: "board", body: "copy #{i}", at: now + i)
          [notice.id, notice.created_at.to_i, notice.body]
        end
      end
      assert(Notice.count == 1 && results.uniq.size == 1)
    end

    check("admission time is sampled after waiting for the finalization lock") do
      ready = Queue.new
      worker = nil
      cutoff = nil
      store.locked(post_id: post_id) do |motion, _|
        worker = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |connection|
            ready << connection.select_value("SELECT pg_backend_pid()").to_i
            store.locked(post_id: post_id) do |record, now|
              store.receive(record, user_id: 2, request_id: SecureRandom.uuid, choice: "approve", at: now)
            end
          end
        end
        pid = ready.pop
        until Motion.connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid})) > 0")
          sleep 0.01
        end
        cutoff = store.clock + 1
        motion.update!(state: motion.state.merge("close_at" => cutoff))
        sleep 0.02 while store.clock < cutoff
      end
      assert(worker.value.received_at >= cutoff)
    end

    check("a failed notice insert leaves the transaction able to persist retry and escalation") do
      store.locked(post_id: post_id) do |motion, now|
        begin
          store.deliver(motion, key: "retry", audience: "pm", body: nil, at: now)
          raise "Expected a missing-body database constraint failure"
        rescue Processor::DeliveryUnavailable
          motion.update!(state: motion.state.merge("retry_at" => now + 60))
          2.times { store.escalate(motion, key: "retry", at: now) }
        end
      end
      assert(Motion.first.state.key?("retry_at"))
      assert(Notice.where(delivery_key: "retry").empty?)
      assert(Notice.where(delivery_key: "alert:retry", audience: "secretary").count == 1)
    end

    check("reversing the migration removes the synthetic tables") do
      CreateExcomConsentTables.migrate(:down)
      assert([Motion, Receipt, Notice].none? { |model| model.connection.table_exists?(model.table_name) })
    end

    check("a long request cannot reuse a cached database timestamp") do
      ActiveRecord::Base.cache do
        first = store.clock
        sleep 1.05
        assert(store.clock > first)
      end
    end
  end
end

StorageChecks.run
if ARGV.delete("--integration")
  CreateExcomConsentTables.migrate(:up)
  load File.expand_path("../../tests/integration_entry.rb", __dir__)
end
