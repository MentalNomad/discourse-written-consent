# frozen_string_literal: true

# The disposable harness supplies real Rails routing, request parsing, controllers,
# transactions and PostgreSQL. Only the Discourse host boundary and time are fakes.
require "action_controller/railtie"
require "rack/mock"
require "json"
require "yaml"
require "logger"

ENV["DISCOURSE_EXCOM_SYNTHETIC"] = "1"
module Discourse
  class Application < Rails::Application
    config.root = "/tmp"
    config.eager_load = false
    config.log_level = :warn
    config.logger = Logger.new($stderr, level: Logger::WARN)
    config.secret_key_base = SecureRandom.hex(64)
    config.hosts.clear
    config.action_dispatch.show_exceptions = :none
    config.action_controller.allow_forgery_protection = false
  end
end

module Jobs
  class Scheduled
    def self.every(_period); end
  end
end

module Fixtures
  Person = Struct.new(:id, :username, :staff) do
    def active = true
    def staged = false
    def suspended? = false
    def admin? = staff
  end
  USERS = (1..12).to_h { |id| [id, Person.new(id, "excom_test_#{id}", id == 10)] }
  GROUPS = { 101 => (1..8).to_a, 102 => [8, 10], 103 => [11], 104 => (1..4).to_a }
  SITE_A_RULES = {
    board_group: "101", secretary_group: "102", board_size: 8, minimum_approvals: 0,
    voting_months: 2, notice_business_days: 10, early_object_option: false,
    time_zone: "America/New_York", holiday_calendar: "virginia", extra_holidays: "",
    organization_label: "",
  }.freeze
  SITE_B_RULES = {
    board_group: "104", secretary_group: "103", board_size: 4, minimum_approvals: 4,
    voting_months: 3, notice_business_days: 12, early_object_option: true,
    time_zone: "Europe/Paris", holiday_calendar: "weekdays", extra_holidays: "2030-11-19,2030-11-25",
    organization_label: "Synthetic Board B",
  }.freeze
  TOPIC = Struct.new(:category_id, :archived, :deleted_at).new(77, false, nil)
  def TOPIC.private_message? = false
  class << self
    attr_accessor :now, :fail_pm, :fail_topic_for, :interrupt, :denied, :visible
  end
  self.now = Time.utc(2026, 11, 13, 17).to_i
  self.visible = true
end

class Group
  def self.find_by(id:, automatic:)
    ids = Fixtures::GROUPS[id]
    Struct.new(:users).new(ids.map { |i| Fixtures::USERS.fetch(i) }) if ids && !automatic
  end
end

class Guardian
  attr_reader :user
  def initialize(user) = @user = user
  def can_see?(_object) = Fixtures.denied != @user.id
end

class Post
  def self.lock(_mode) = self
  def self.find_by(id:)
    return unless (40..99).cover?(id)
    @posts ||= {}
    @posts[id] ||= new(id)
  end
  attr_reader :id
  attr_accessor :raw
  def initialize(id)
    @id = id
    @raw = "Synthetic motion #{id} to adopt a sample policy."
  end
  def hidden = !Fixtures.visible
  def topic = Fixtures::TOPIC
  def topic_id = 99
  def deleted_at = nil
end

module SiteSetting
  DEFAULTS = YAML.safe_load(File.read("config/settings.yml")).fetch("plugins")
    .transform_values { |attributes| attributes.fetch("default") }.freeze
  DEFAULTS.each do |name, value|
    singleton_class.attr_accessor(name)
    public_send("#{name}=", value)
  end
  self.discourse_excom_polls_enabled = true
  Fixtures::SITE_A_RULES.each { |key, value| public_send("discourse_excom_polls_#{key}=", value) }
  self.discourse_excom_polls_synthetic_category_id = 77
end

class ApplicationController < ActionController::Base
  def self.requires_plugin(_name); end
  def current_user = Fixtures::USERS[request.headers["HTTP_X_FIXTURE_USER"].to_i]
  def ensure_logged_in
    head :unauthorized unless current_user
  end
end

module Host
  class << self
    attr_accessor :boot, :serializer
  end
end
def enabled_site_setting(_key); end
def after_initialize(&block) = Host.boot = block
def add_to_serializer(_type, _field, &block) = Host.serializer = block
require_relative "../plugin"
Discourse::Application.initialize!
Host.boot.call
require_relative "../config/routes"
Discourse::Application.routes.finalize!
Discourse::Application.routes.draw {}
# Service boundary only. This test never changes database time or opens a socket.
module SyntheticControls
  def clock = Fixtures.now
  def deliver(record, **args)
    if (Fixtures.fail_pm && args[:audience] == "pm") ||
       (Fixtures.fail_topic_for == record.post_id && args[:audience] == "topic")
      raise DiscourseExcomPolls::Processor::DeliveryUnavailable
    end
    super
  end
end
DiscourseExcomPolls::Store.prepend(SyntheticControls)
module StopBetweenTransactions
  def process(post_id, **options)
    if Fixtures.interrupt
      Fixtures.interrupt = false
      raise "synthetic interruption after receipt commit"
    end
    super
  end
end
DiscourseExcomPolls::Service.prepend(StopBetweenTransactions)

module Requests
  include DiscourseExcomPolls
  extend self

  def assert(value, message = "Acceptance check failed")
    raise message unless value
  end

  def check(name)
    yield
    puts "PASS request — #{name}"
  end

  def call(id, user, action = nil, status: 200, **data)
    path = "/written-consent/posts/#{id}#{action ? '/' + action : ''}.json"
    response = Rack::MockRequest.new(Discourse::Application).request(
      action ? "POST" : "GET", path, "HTTP_X_FIXTURE_USER" => user.to_s,
      "CONTENT_TYPE" => "application/json", input: JSON.generate(data)
    )
    assert(response.status == status, "#{path} expected #{status}, got #{response.status} #{response.body[0, 120]}")
    return unless status == 200
    assert(response["Cache-Control"].include?("no-store"))
    JSON.parse(response.body)
  end

  def vote(id, user, choice = "approve", **options)
    call(id, user, "ballot", **{ request_id: SecureRandom.uuid, choice: choice }.merge(options))
  end

  def open_window(id)
    call(id, 1, "open")
    (1..5).each { |user| vote(id, user) }
    call(id, 1).fetch("motion")
  end

  def open_with_failed_announcement(id)
    Fixtures.fail_topic_for = id
    motion = open_window(id)
    assert(motion["phase"] == "notice_open")
    assert(motion["notices"].map { |n| n["audience"] } == ["pm"])
    motion
  ensure
    Fixtures.fail_topic_for = nil
  end

  def sweep
    Jobs::ExcomConsentSweep.new.execute({})
  end

  def with_rules(settings)
    previous = settings.keys.to_h { |key| [key, SiteSetting.public_send("discourse_excom_polls_#{key}")] }
    settings.each { |key, value| SiteSetting.public_send("discourse_excom_polls_#{key}=", value) }
    yield
  ensure
    previous.each { |key, value| SiteSetting.public_send("discourse_excom_polls_#{key}=", value) }
  end

  def with_other_site(&block)
    old_now, old_failure = Fixtures.now, Fixtures.fail_pm
    Fixtures.now = Time.utc(2030, 11, 15, 11).to_i
    Fixtures.fail_pm = false
    with_rules(Fixtures::SITE_B_RULES, &block)
  ensure
    Fixtures.now, Fixtures.fail_pm = old_now, old_failure
  end

  def run
    check("disabled, unauthenticated, ineligible or hidden requests cannot open a motion") do
      call(40, 0, status: 401)
      call(40, 11, "open", status: 404)
      call(40, 10, "open", status: 404)
      Fixtures.visible = false
      call(40, 1, "open", status: 404)
      Fixtures.visible = true
      ENV["DISCOURSE_EXCOM_SYNTHETIC"] = "0"
      call(40, 1, "open", status: 404)
      ENV["DISCOURSE_EXCOM_SYNTHETIC"] = "1"
      assert(Motion.none?)
    end

    check("the entry button and routes share access, group and visibility rules") do
      view = Struct.new(:object, :scope).new(Post.find_by(id: 41), Guardian.new(Fixtures::USERS[1]))
      assert(view.instance_exec(&Host.serializer))
      view.scope = Guardian.new(Fixtures::USERS[11])
      assert(!view.instance_exec(&Host.serializer))
      Fixtures.denied = 8
      call(41, 1, "open", status: 404)
      Fixtures.denied = nil
      SiteSetting.discourse_excom_polls_secretary_group = "101"
      call(41, 1, "open", status: 404)
      SiteSetting.discourse_excom_polls_secretary_group = "102"
      assert(Motion.none?)
    end

    check("opening uses site settings and the immutable source post") do
      call(41, 1, "open", excom_group_id: 103, secretary_group_id: 101, motion: "ignore", at: 1)
      call(41, 1, "open")
      s = Motion.find_by!(post_id: 41).state
      assert(Motion.count == 1 && s["excom_group_id"] == 101 && s["secretary_group_id"] == 102)
      assert(s["motion"] == Post.find_by(id: 41).raw && s["opened_at"] == Fixtures.now)
      vote(41, 10, "approve", status: 404)
      vote(41, 12, "approve", status: 404)
      vote(41, 1, "cancel", status: 400)
      vote(41, 1, "object", status: 409)
      assert(call(41, 1)["motion"]["required_approvals"] == 5)
    end

    check("a retry cannot overwrite a subsequent ballot or impersonate someone") do
      key = SecureRandom.uuid
      vote(41, 1, request_id: key, user_id: 8)
      vote(41, 1, "abstain")
      vote(41, 1, request_id: key)
      vote(41, 2, request_id: key, status: 409)
      assert(call(41, 1)["motion"]["my_vote"] == "abstain")
      assert(call(41, 8)["motion"]["my_vote"].nil?)
    end

    check("the fifth approval creates one timestamped local PM and one topic opening") do
      m = open_window(42)
      assert(m["phase"] == "notice_open" && m["notices"].map { |n| n["audience"] } == %w[pm topic])
      assert(m["close_at"] == Time.utc(2026, 12, 2, 5).to_i)
      assert(m["time_zone"] == "America/New_York" && m["organization_label"] == "")
      assert(m["notices"].all? { |n| n["body"].include?("through December 1, 2026 (before midnight America/New_York at the start of December 2, 2026)") })
      assert(m["notices"].first["created_at"] == Fixtures.now)
      assert(!call(42, 10)["motion"]["can_vote"])
      assert(call(42, 10)["motion"]["notices"] == m["notices"])
    end

    check("recorded objections survive withdrawal and all output is allowlisted") do
      repeat = SecureRandom.uuid
      vote(42, 8, "object", request_id: repeat)
      vote(42, 8, "object", request_id: repeat)
      vote(42, 8, "withdraw")
      Fixtures.now = call(42, 1)["motion"]["close_at"]
      2.times { sweep }
      m = call(42, 1)["motion"]
      assert(m["phase"] == "deferred" && m["live_meeting_required"] && m["procedural_objections"] == 1)
      assert(m["counts"]["object"].zero? && m["notices"].length == 6)
      assert(m["notices"].last(2).all? { |n| n["body"].include?("Procedural objections on record — 1") })
      assert(m.keys.sort == %w[phase close_at required_approvals counts my_vote can_vote can_object can_cancel
                                procedural_objections live_meeting_required notices time_zone organization_label].sort)
      assert(m["notices"].all? { |n| n.keys.sort == %w[audience body created_at] })
      assert(!JSON.generate(m).match?(/excom:|excom_test_|recipient_|objector_id|motion_sha256|notification_key/))
    end

    check("receipt committed before cutoff survives interruption and counts after the deadline") do
      m = open_window(43)
      Fixtures.now = m.fetch("close_at") - 1
      Fixtures.interrupt = true
      begin
        vote(43, 2, "withdraw")
        raise "Expected a simulated worker interruption"
      rescue RuntimeError => e
        raise unless e.message.include?("synthetic interruption")
      end
      assert(Receipt.where(applied_at: nil).count == 1)
      Fixtures.now += 20
      sweep
      assert(call(43, 1)["motion"]["phase"] == "failed")
      assert(Receipt.where(applied_at: nil).none?)
    end

    check("a post-cutoff request cannot backdate an objection or withdraw an approval") do
      m = open_window(44)
      Fixtures.now = m["close_at"]
      vote(44, 8, "object", status: 409, received_at: Fixtures.now - 10)
      vote(44, 3, "withdraw", status: 409)
      sweep
      assert(call(44, 1)["motion"]["phase"] == "passed")
    end

    check("the menu and all action routes close at midnight before a delayed sweep") do
      m = open_window(50)
      Fixtures.now = m["close_at"] - 1
      m = call(50, 1)["motion"]
      assert(m["can_object"] && m["can_vote"])
      Fixtures.now += 1
      m = call(50, 1)["motion"]
      assert(!m["can_object"] && !m["can_vote"])
      vote(50, 1, "withdraw", status: 409)
      vote(50, 2, "object", status: 409)
      vote(50, 3, "disapprove", status: 409)
      Fixtures.now += 7200
      vote(50, 4, "object", status: 409)
      sweep
      m = call(50, 1)["motion"]
      assert(m["phase"] == "passed" && m["counts"]["approve"] == 5 && m["counts"]["object"].zero?)
      assert(m["procedural_objections"].zero? && !m["live_meeting_required"])
      assert(m["notices"].length == 4)
    end

    check("a timely objection survives an interrupted worker and late ordinary vote") do
      m = open_window(51)
      Fixtures.now = m["close_at"] - 1
      Fixtures.interrupt = true
      begin
        vote(51, 6, "object")
        raise "Expected a simulated worker interruption"
      rescue RuntimeError => e
        raise unless e.message.include?("synthetic interruption")
      end
      Fixtures.now += 20
      vote(51, 3, "withdraw", status: 409)
      sweep
      m = call(51, 1)["motion"]
      assert(m["phase"] == "deferred" && m["procedural_objections"] == 1)
    end

    check("a notice posted a second before expiry opens a complete new window") do
      call(52, 1, "open")
      expiry = call(52, 1)["motion"]["close_at"]
      Fixtures.now = expiry - 1
      (1..5).each { |user| vote(52, user) }
      m = call(52, 1)["motion"]
      assert(m["phase"] == "notice_open" && m["close_at"] > expiry + 10 * 86_400)
      Fixtures.now = expiry
      sweep
      assert(call(52, 1)["motion"]["can_object"])
    end

    check("pending majority loss invalidates the stale notice and permits a new generation") do
      Fixtures.fail_pm = true
      open_window(53)
      vote(53, 3, "withdraw")
      Fixtures.fail_pm = false
      Fixtures.now += 90
      sweep
      m = call(53, 1)["motion"]
      assert(m["phase"] == "voting" && m["notices"].empty?)
      vote(53, 6)
      assert(call(53, 1)["motion"]["notices"].size == 2)
    end

    check("persistent PM failure retries, alerts the secretary once and cancels without passage") do
      Fixtures.fail_pm = true
      m = open_window(45)
      assert(m["phase"] == "notice_pending" && m["notices"].empty?)
      [60, 300, 900].each { |delay| Fixtures.now += delay; 2.times { sweep } }
      assert(call(45, 10)["motion"]["notices"].count { |n| n["audience"] == "secretary" } == 1)
      assert(call(45, 1)["motion"]["notices"].empty?)
      record = Motion.find_by!(post_id: 45)
      expiry = record.state.fetch("initial_close_at")
      assert(m["close_at"] == expiry)
      Fixtures.now = record.state.fetch("majority_at") + 86_401
      sweep
      assert(call(45, 1)["motion"]["phase"] == "notice_pending")
      Fixtures.now = expiry - 1
      sweep
      assert(record.reload.next_run_at == expiry)
      Fixtures.now = expiry
      sweep
      assert(call(45, 1)["motion"]["phase"] == "cancelled")
      Fixtures.fail_pm = false
      Fixtures.now += 60
      2.times { sweep }
      assert(call(45, 1)["motion"]["notices"].map { |n| n["audience"] } == %w[topic pm])
    end

    check("a recovered notice starts the clock at actual delivery and never posts twice") do
      Fixtures.fail_pm = true
      open_window(46)
      Fixtures.fail_pm = false
      Fixtures.now += 60
      2.times { sweep }
      m = call(46, 1)["motion"]
      assert(m["phase"] == "notice_open" && m["notices"].size == 2)
      assert(m["notices"].first["created_at"] == Fixtures.now)
    end

    check("only the selected secretary role can cancel a pending motion") do
      Fixtures.fail_pm = true
      open_window(47)
      call(47, 1, "cancel", request_id: SecureRandom.uuid, status: 404)
      call(47, 10, "cancel", request_id: SecureRandom.uuid)
      Fixtures.fail_pm = false
      assert(call(47, 1)["motion"]["phase"] == "cancelled")
    end

    check("group substitution cannot silently redirect an existing motion") do
      SiteSetting.discourse_excom_polls_secretary_group = "103"
      call(42, 11, status: 404)
      assert(call(42, 10)["motion"]["phase"] == "deferred")
      SiteSetting.discourse_excom_polls_secretary_group = "102"
    end

    check("secretary succession updates access without granting votes or replacing the board") do
      Fixtures::GROUPS[102] = [11]
      call(42, 10, status: 404)
      m = call(42, 11)["motion"]
      assert(!m["can_vote"] && m["notices"].any? { |n| n["audience"] == "pm" })
      Fixtures::GROUPS[102] = [8, 10]
    end

    check("non-fixture accounts, an incomplete roster and unset group selection cannot open motions") do
      Fixtures::USERS[8].username = "unrelated_example"
      call(54, 1, "open", status: 404)
      Fixtures::USERS[8].username = "excom_test_8"
      Fixtures::GROUPS[101] = (1..7).to_a
      call(54, 1, "open", status: 404)
      Fixtures::GROUPS[101] = (1..8).to_a
      SiteSetting.discourse_excom_polls_board_group = ""
      call(54, 1, "open", status: 404)
      SiteSetting.discourse_excom_polls_board_group = "101"
      assert(!Motion.exists?(post_id: 54))
    end

    check("every director can open, while a non-board secretary cannot open or vote") do
      call(55, 10, "open", status: 404)
      call(55, 8, "open")
      vote(55, 10, "approve", status: 404)
      vote(55, 2)
      call(55, 10, "cancel", request_id: SecureRandom.uuid, status: 409)
    end

    check("an administrator outside the secretary group cannot cancel a failed notice") do
      Fixtures.fail_pm = true
      open_window(56)
      Fixtures::USERS[1].staff = true
      call(56, 1, "cancel", request_id: SecureRandom.uuid, status: 404)
      assert(call(56, 8)["motion"]["can_cancel"])
      call(56, 8, "cancel", request_id: SecureRandom.uuid)
      Fixtures::USERS[1].staff = false
      Fixtures.fail_pm = false
    end

    check("an expired unsent majority PM stays cancelled if delivery recovers during downtime") do
      Fixtures.fail_pm = true
      m = open_window(58)
      Fixtures.now = m.fetch("close_at") + 3600
      Fixtures.fail_pm = false
      2.times { sweep }
      m = call(58, 1)["motion"]
      assert(m["phase"] == "cancelled" && m["notices"].length == 2)
      assert(m["notices"].all? { |n| n["body"].include?("Cancelled without passage") })
    end

    check("America/New_York midnight follows day ten across spring and fall clock changes") do
      [
        [57, Time.utc(2028, 3, 3, 18, 30), Time.utc(2028, 3, 18, 4)],
        [59, Time.utc(2028, 10, 27, 17, 30), Time.utc(2028, 11, 15, 5)],
      ].each do |id, opening, expected|
        Fixtures.now = opening.to_i
        m = open_window(id)
        assert(m["close_at"] == expected.to_i, "Incorrect America/New_York deadline for #{opening}")
        local = Time.at(m["close_at"]).in_time_zone("America/New_York")
        assert([local.hour, local.min, local.sec] == [0, 0, 0])
      end
    end

    check("a failed topic opening retries once within the original notice window") do
      original = open_with_failed_announcement(60)
      Fixtures.now += 59
      sweep
      assert(call(60, 1)["motion"]["notices"] == original["notices"])
      Fixtures.now += 1
      2.times { sweep }
      recovered = call(60, 1)["motion"]
      assert(recovered["notices"].map { |n| n["audience"] } == %w[pm topic])
      assert(recovered["notices"].last["created_at"] == Fixtures.now)
      assert(recovered["notices"].last["body"].include?("Notice period opened"))
      assert(recovered["close_at"] == original["close_at"])
      Fixtures.now += 3600
      vote(60, 6)
      assert(call(60, 1)["motion"]["notices"] == recovered["notices"])
    end

    check("an action at the cutoff cannot revive an opening before the delayed sweep") do
      original = open_with_failed_announcement(61)
      Fixtures.now = original.fetch("close_at")
      vote(61, 6, "object", status: 409)
      view = call(61, 1)["motion"]
      assert(!view["can_vote"] && !view["can_object"])
      assert(view["notices"] == original["notices"])
      sweep
      assert(call(61, 1)["motion"]["phase"] == "passed")
    end

    check("a closing sweep suppresses the stale opening and still announces the outcome") do
      original = open_with_failed_announcement(62)
      Fixtures.now = original.fetch("close_at") + 3600
      2.times { sweep }
      closed = call(62, 1)["motion"]
      assert(closed["phase"] == "passed")
      assert(closed["notices"].length == 3)
      outcomes = closed["notices"].drop(1)
      assert(outcomes.map { |n| n["audience"] }.sort == %w[pm topic])
      assert(outcomes.all? { |n| n["body"].include?("Passed") })
      assert(Motion.find_by!(post_id: 62).next_run_at.nil?)
    end

    check("review supersedes an undelivered topic opening before the deadline") do
      original = open_with_failed_announcement(63)
      Post.find_by(id: 63).raw = "Synthetic replacement language"
      Fixtures.now += 60
      assert(Fixtures.now < original.fetch("close_at"))
      2.times { sweep }
      held = call(63, 10)["motion"]
      assert(held["phase"] == "needs_review" && !held["can_vote"])
      assert(held["notices"].map { |n| n["audience"] } == %w[pm secretary])
      assert(call(63, 1)["motion"]["notices"] == original["notices"])
      assert(Motion.find_by!(post_id: 63).next_run_at.nil?)
    end

    check("roster drift or edited motion blocks automatic finalization") do
      m = open_window(48)
      open_window(49)
      Post.find_by(id: 48).raw = "Edited after opening"
      Fixtures.now = m["close_at"]
      Service.new.process(48)
      assert(Motion.find_by(post_id: 48).state["phase"] == "needs_review")
      Fixtures::GROUPS[101] = (1..7).to_a + [11]
      sweep
      assert(Motion.find_by(post_id: 49).state["phase"] == "needs_review")
      call(49, 11, status: 404)
      Fixtures::GROUPS[101] = (1..8).to_a
    end

    check("public defaults require a board size and use an unlabeled UTC weekday calendar") do
      defaults = %i[board_size time_zone holiday_calendar extra_holidays organization_label].to_h do |key|
        [key, SiteSetting::DEFAULTS.fetch("discourse_excom_polls_#{key}")]
      end
      assert(defaults == { board_size: 0, time_zone: "UTC", holiday_calendar: "weekdays",
                           extra_holidays: "", organization_label: "" })
      with_rules(defaults) do
        call(64, 1, "open", status: 404, board_size: 8)
        assert(!Motion.exists?(post_id: 64))
        with_rules(board_size: 8) do
          m = call(64, 1, "open").fetch("motion")
          assert(m["time_zone"] == "UTC" && m["organization_label"] == "")
        end
      end
    end

    check("a four-seat site controls its threshold, expiration, zone and calendar despite caller overrides") do
      with_other_site do
        m = call(65, 1, "open", **Fixtures::SITE_A_RULES, excom_group_id: 101, secretary_group_id: 102).fetch("motion")
        assert(m["required_approvals"] == 4 && m["can_object"])
        assert(m["organization_label"] == "Synthetic Board B" && m["time_zone"] == "Europe/Paris")
        assert(m["close_at"] == Time.utc(2031, 2, 15, 11).to_i)
        call(65, 5, status: 404)
        call(65, 10, status: 404)
        assert(!call(65, 11)["motion"]["can_vote"])
        (1..3).each { |user| vote(65, user) }
        assert(call(65, 1)["motion"]["phase"] == "voting")
        vote(65, 4, "approve", notice_business_days: 10, time_zone: "UTC")
        m = call(65, 1).fetch("motion")
        # Nov 28 and 29 count under weekdays. The two custom closures shift
        # the twelfth day to Dec 5, ending at midnight Paris time on Dec 6.
        assert(m["phase"] == "notice_open" && m["close_at"] == Time.utc(2030, 12, 5, 23).to_i)
        assert(m["notices"].map { |n| n["audience"] } == %w[pm topic])
        assert(m["notices"].all? { |n| n["body"].include?("Synthetic Board B") && n["body"].include?("Europe/Paris") })
      end
    end

    check("early objection is available only when authorized by the opening site's rules") do
      with_other_site do
        m = call(66, 1, "open").fetch("motion")
        assert(m["can_object"] && m["phase"] == "voting")
        with_rules(Fixtures::SITE_A_RULES) do
          vote(66, 2, "object")
          held = call(66, 11).fetch("motion")
          assert(held["live_meeting_required"] && held["procedural_objections"] == 1)
          assert(held["notices"].map { |n| n["audience"] } == %w[pm topic])
          assert(held["notices"].all? { |n| n["body"].include?("Synthetic Board B") })
          call(67, 1, "open", early_object_option: true)
          assert(!call(67, 1)["motion"]["can_object"])
          vote(67, 2, "object", status: 409)
        end
      end
    end

    check("pending and open motions keep all original site rules after a complete configuration change") do
      with_other_site do
        Fixtures.fail_pm = true
        call(68, 1, "open")
        (1..4).each { |user| vote(68, user) }
        pending = call(68, 1).fetch("motion")
        assert(pending["phase"] == "notice_pending" && pending["notices"].empty?)
        Fixtures.fail_pm = false
        with_rules(Fixtures::SITE_A_RULES) do
          assert(call(68, 1).fetch("motion") == pending)
          assert(call(68, 11)["motion"]["can_cancel"])
          call(68, 10, status: 404)
          Fixtures.now += 60
          sweep
          opened = call(68, 1).fetch("motion")
          assert(opened["phase"] == "notice_open" && opened["required_approvals"] == 4)
          assert(opened["time_zone"] == "Europe/Paris" && opened["organization_label"] == "Synthetic Board B")
          assert(opened["close_at"] == Time.utc(2030, 12, 5, 23).to_i)
          vote(68, 4, "withdraw")
          vote(68, 5, "approve", status: 404)
          Fixtures.now = opened["close_at"]
          sweep
          done = call(68, 11).fetch("motion")
          assert(done["phase"] == "failed" && done["counts"]["approve"] == 3)
          assert(done["notices"].length == 4 && done["notices"].all? { |n| n["body"].include?("Synthetic Board B") })
        end
      end
    end

    check("site changes after notice preserve its announced deadline, threshold and recipients") do
      with_other_site do
        call(69, 1, "open")
        (1..4).each { |user| vote(69, user) }
        original = call(69, 1).fetch("motion")
        assert(original["phase"] == "notice_open")
        with_rules(Fixtures::SITE_A_RULES) do
          assert(call(69, 1).fetch("motion") == original)
          call(69, 10, status: 404)
          Fixtures.now = original["close_at"] - 1
          assert(call(69, 1)["motion"]["can_vote"])
          Fixtures.now += 1
          vote(69, 2, "withdraw", status: 409)
          sweep
          assert(call(69, 11)["motion"]["phase"] == "passed")
        end
      end
    end

    check("invalid site options block new motions and leave no partial rows") do
      [
        { board_size: 0 }, { board_size: 7 }, { minimum_approvals: 10 },
        { voting_months: 0 }, { notice_business_days: 0 }, { time_zone: "Unknown/Nowhere" },
        { notice_business_days: 366 }, { voting_months: 37 }, { extra_holidays: "2031-01-01," },
        { organization_label: "x" * 101 }, { early_object_option: "yes" },
        { holiday_calendar: "unrecognized" }, { extra_holidays: "2030-02-30" },
        { organization_label: "Synthetic Board\nSecond line" },
      ].each do |bad|
        with_rules(bad) do
          call(70, 1, "open", status: 404)
          assert(!Motion.exists?(post_id: 70), "Invalid setting opened a motion: #{bad.keys.first}")
        end
      end
    end

    check("legacy motions without calendar options retain their original New York and Virginia rules") do
      with_other_site do
        with_rules(Fixtures::SITE_A_RULES) { call(71, 1, "open") }
        record = Motion.find_by!(post_id: 71)
        record.update!(state: record.state.except("calendar", "organization_label"))
        legacy = call(71, 1).fetch("motion")
        assert(legacy["time_zone"] == "America/New_York" && legacy["organization_label"] == "")
        (1..5).each { |user| vote(71, user) }
        opened = call(71, 10).fetch("motion")
        assert(opened["phase"] == "notice_open" && opened["required_approvals"] == 5)
        assert(opened["close_at"] == Time.utc(2030, 12, 4, 5).to_i)
        assert(opened["notices"].all? { |n| n["body"].include?("America/New_York") && !n["body"].include?("Synthetic Board B") })
        Fixtures.now = opened["close_at"]
        sweep
        assert(call(71, 1)["motion"]["phase"] == "passed")
      end
    end
  end
end
Requests.run
