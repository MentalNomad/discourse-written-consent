# frozen_string_literal: true

require "time"
$checks = []
def test(name)
  yield
  $checks << name
end
def assert(value, message = "Assertion failed")
  raise message unless value
end
def equal(expected, actual)
  assert(expected == actual, "Expected #{expected.inspect}, got #{actual.inspect}")
end
def rejected
  begin
    yield
  rescue DiscourseExcomPolls::Workflow::InvalidCommand, ArgumentError
    return
  end
  raise "Expected rejection"
end
def epoch(text)
  Time.iso8601(text).to_i
end
def calendar(**options)
  DiscourseExcomPolls::BusinessCalendar.new(zone_id: "test-UTC", to_local: ->(at) { Time.at(at).utc },
    from_local: ->(*parts) { Time.utc(*parts).to_i }, holiday_calendar: "virginia", **options)
end
BASE = epoch("2026-11-13T12:00:00Z")
def motion(**options)
  DiscourseExcomPolls::Workflow.open(id: 1, topic_id: 42, motion: "Authorize the annual report.",
    eligible_user_ids: [1, 2, 3, 4, 5], secretary_user_ids: [5], excom_group_id: 10,
    secretary_group_id: 11, opened_at: BASE, calendar: calendar, **options)
end
def majority(poll)
  [1, 2, 3].each { |id| poll.cast_vote(user_id: id, choice: "approve", at: BASE + id) }
end
def notice(poll)
  majority(poll)
  poll.notice_given(at: BASE + 4, notice_at: BASE + 4, pm_topic_id: 88, pm_post_id: 101)
end

test("default lifetime is two calendar months, including month-end clamping") do
  equal(epoch("2027-01-13T12:00:00Z"), motion.snapshot["close_at"])
  equal(epoch("2027-02-28T12:00:00Z"), calendar.initial_close_at(epoch("2026-12-31T12:00:00Z")))
end
test("threshold counts all five eligible members, not just ballots cast") do
  p = motion
  equal(3, p.snapshot["required_approvals"])
  p.cast_vote(user_id: 1, choice: "approve", at: BASE + 1)
  p.cast_vote(user_id: 2, choice: "abstain", at: BASE + 2)
  equal("voting", p.phase)
  equal([], p.snapshot["effects"])
end
test("odd-sized rosters need a majority of all seats and reach every voter once") do
  [3, 7, 9, 13].each do |size|
    roster = (1..size).to_a
    p = motion(eligible_user_ids: roster, secretary_user_ids: [size])
    threshold = size / 2 + 1
    equal(threshold, p.snapshot["required_approvals"])
    roster.first(threshold - 1).each { |id| p.cast_vote(user_id: id, choice: "approve", at: BASE + id) }
    equal("voting", p.phase)
    p.cast_vote(user_id: threshold, choice: "approve", at: BASE + threshold)
    equal("notice_pending", p.phase)
    equal(roster, p.snapshot["effects"][0]["recipient_user_ids"])
  end
end
test("a shorter configured window still includes the full last business day") do
  p = motion(voting_months: 1, notice_business_days: 1)
  equal(epoch("2026-12-13T12:00:00Z"), p.snapshot["initial_close_at"])
  notice(p)
  equal(epoch("2026-11-17T00:00:00Z"), p.snapshot["close_at"])
  assert(p.ordinary_open?(p.snapshot["close_at"] - 1))
  assert(!p.ordinary_open?(p.snapshot["close_at"]))
end
test("weekday and recurring calendars remain distinct after a snapshot") do
  plain = calendar(holiday_calendar: "weekdays")
  equal(epoch("2026-11-28T00:00:00Z"), plain.close_after_notice(BASE))
  equal("weekdays", motion(calendar: plain).snapshot.dig("calendar", "holiday_calendar"))
  assert(plain.id != calendar.id)
  rejected { DiscourseExcomPolls::Workflow.new(motion.snapshot, calendar: plain) }
end
test("closures are canonical dates and presets and periods must be valid") do
  extra = calendar(extra_holidays: %w[2030-02-16 2030-01-31 2030-01-31])
  equal(%w[2030-01-31 2030-02-16], extra.snapshot["extra_holidays"])
  rejected { calendar(extra_holidays: ["20300216"]) }
  rejected { calendar(extra_holidays: ["2030-02-29"]) }
  rejected { calendar(holiday_calendar: "missing") }
  rejected { motion(voting_months: 0) }
  rejected { motion(voting_months: 37) }
  rejected { motion(notice_business_days: 366) }
end
test("a configured floor cannot lower a strict majority of an even roster") do
  p = motion(eligible_user_ids: (1..6).to_a, minimum_approvals: 1)
  equal(4, p.snapshot["required_approvals"])
  majority(p)
  equal("voting", p.phase)
end
test("outsiders and invalid options cannot change state") do
  p = motion; original = p.snapshot
  rejected { p.cast_vote(user_id: 99, choice: "approve", at: BASE + 1) }
  rejected { p.cast_vote(user_id: 1, choice: "yes", at: BASE + 1) }
  equal(original, p.snapshot)
end
test("majority queues one provisional notice and waits for effective notice") do
  p = motion; majority(p)
  equal("notice_pending", p.phase)
  equal(p.snapshot["initial_close_at"], p.snapshot["close_at"])
  p.cast_vote(user_id: 4, choice: "approve", at: BASE + 4)
  equal(1, p.snapshot["effects"].count { |e| e["kind"] == "create_group_pm" })
  equal([1, 2, 3, 4, 5], p.snapshot["effects"][0]["recipient_user_ids"])
  equal("Authorize the annual report.", p.snapshot["effects"][0]["motion"])
end
test("failed notice delivery cannot create a passing outcome") do
  p = motion; majority(p)
  assert(p.finalize_if_due(at: BASE + 100 * 86400))
  equal("cancelled", p.phase)
  assert(!p.notice_given(at: BASE + 100 * 86400, notice_at: BASE + 4, pm_topic_id: 88, pm_post_id: 101))
end
test("ten business days exclude Thanksgiving and the following Friday") do
  equal(epoch("2026-12-02T00:00:00Z"), calendar.close_after_notice(BASE))
end
test("holiday calendar includes Election Day, observed New Year and Juneteenth") do
  ["2026-11-03", "2027-12-31", "2027-06-18"].each { |d| assert(!calendar.business_day?(Date.iso8601(d)), d) }
end
test("future years compute the complete weekday holiday set including leap-year and year-boundary observance") do
  expected = {
    2027 => %w[01-01 01-18 02-15 05-31 06-18 07-05 09-06 10-11 11-02 11-11 11-25 11-26 12-24 12-31],
    2028 => %w[01-17 02-21 05-29 06-19 07-04 09-04 10-09 11-07 11-10 11-23 11-24 12-25],
  }
  c = calendar
  expected.each do |year, dates|
    actual = (Date.new(year, 1, 1)..Date.new(year, 12, 31)).select do |d|
      !d.saturday? && !d.sunday? && !c.business_day?(d)
    end
    equal(dates.map { |d| "#{year}-#{d}" }, actual.map(&:iso8601))
  end
end
test("extra holidays shift the last permitted business day and affect the saved calendar identity") do
  c = calendar(extra_holidays: ["2026-11-16"])
  equal(epoch("2026-12-03T00:00:00Z"), c.close_after_notice(BASE))
  equal(epoch("2026-12-02T00:00:00Z"), calendar.close_after_notice(BASE))
  assert(c.id != calendar.id)
end
test("local-clock conversion is reapplied after crossing a DST change") do
  boundary = epoch("2027-03-14T07:00:00Z")
  c = DiscourseExcomPolls::BusinessCalendar.new(zone_id: "test-March-2027-NY", to_local: ->(at) { Time.at(at - (at >= boundary ? 4 : 5) * 3600).utc },
    from_local: ->(y, m, d, h, min, sec) { Time.utc(y, m, d, h, min, sec).to_i + (Date.new(y,m,d) >= Date.new(2027,3,14) ? 4 : 5) * 3600 })
  equal(epoch("2027-03-20T04:00:00Z"), c.close_after_notice(epoch("2027-03-05T13:00:00Z")))
end
test("notice acknowledgement opens the objection option and records the PM thread") do
  p = motion
  assert(!p.object_option_available?)
  majority(p); assert(!p.object_option_available?)
  p.notice_given(at: BASE + 4, notice_at: BASE + 4, pm_topic_id: 88, pm_post_id: 101)
  assert(p.object_option_available?)
  equal(epoch("2026-12-02T00:00:00Z"), p.snapshot["close_at"])
  equal(88, p.snapshot["pm_topic_id"])
  equal(101, p.snapshot["notice_post_id"])
end
test("repeated notice acknowledgements cannot restart the timer") do
  p = motion; notice(p); deadline = p.snapshot["close_at"]
  assert(!p.notice_given(at: BASE + 500, notice_at: BASE + 500, pm_topic_id: 99, pm_post_id: 102))
  equal(deadline, p.snapshot["close_at"])
  equal(101, p.snapshot["notice_post_id"])
end
test("delayed acknowledgement retains the actual effective notice time") do
  p = motion; majority(p)
  p.cast_vote(user_id: 4, choice: "approve", at: BASE + 20)
  p.notice_given(at: BASE + 30, notice_at: BASE + 10, pm_topic_id: 88, pm_post_id: 101)
  equal(epoch("2026-12-02T00:00:00Z"), p.snapshot["close_at"])
  event = p.snapshot["events"].find { |e| e["kind"] == "notice_given" }
  equal(BASE + 10, event["notice_at"])
  equal(BASE + 30, event["at"])
  equal("pm_post_created_at", event["timestamp_source"])
end
test("unopposed majority passes at the deadline, with one reply to the same PM") do
  p = motion; notice(p); deadline = p.snapshot["close_at"]
  assert(!p.finalize_if_due(at: deadline - 1))
  assert(p.finalize_if_due(at: deadline))
  equal("passed", p.phase)
  effect = p.snapshot["effects"].find { |e| e["kind"] == "post_outcome" }
  equal(88, effect["pm_topic_id"])
  assert(!p.finalize_if_due(at: deadline + 20))
  equal(1, p.snapshot["effects"].count { |e| e["kind"] == "post_outcome" })
end
test("losing approval during notice does not restart the timer and ends failed") do
  p = motion; notice(p); deadline = p.snapshot["close_at"]
  p.cast_vote(user_id: 3, choice: "disapprove", at: BASE + 5)
  equal(deadline, p.snapshot["close_at"])
  p.finalize_if_due(at: deadline)
  equal("failed", p.phase)
end
test("regaining approval does not generate another provisional notice") do
  p = motion; notice(p)
  p.cast_vote(user_id: 3, choice: "abstain", at: BASE + 5)
  p.cast_vote(user_id: 3, choice: "approve", at: BASE + 6)
  equal(1, p.snapshot["effects"].count { |e| e["kind"] == "create_group_pm" })
end
test("an objection immediately queues agenda referral and ultimately prevents passage") do
  p = motion; notice(p)
  p.cast_vote(user_id: 5, choice: "object", at: BASE + 5)
  equal("notice_open", p.phase)
  assert(p.snapshot["effects"].any? { |e| e["kind"] == "refer_to_next_meeting" })
  p.finalize_if_due(at: p.snapshot["close_at"])
  equal("deferred", p.phase)
end
test("objection PM includes every board member and a non-voting secretary without granting a vote") do
  p = motion(eligible_user_ids: (1..8).to_a, secretary_user_ids: [99])
  (1..5).each { |id| p.cast_vote(user_id: id, choice: "approve", at: BASE + id) }
  p.notice_given(at: BASE + 6, notice_at: BASE + 6, pm_topic_id: 88, pm_post_id: 101)
  p.cast_vote(user_id: 8, choice: "object", at: BASE + 7)
  pm = p.snapshot["effects"].find { |e| e["kind"] == "notify_objection_pm" }
  equal((1..8).to_a + [99], pm["recipient_user_ids"])
  equal([10, 11], pm["recipient_group_ids"])
  equal(88, pm["pm_topic_id"])
  referral = p.snapshot["effects"].find { |e| e["kind"] == "refer_to_next_meeting" }
  equal("secretary_pm", referral["method"])
  equal(pm["key"], referral["notification_key"])
  rejected { p.cast_vote(user_id: 99, choice: "approve", at: BASE + 8) }
end
test("a secretary already on the board receives one objection PM and retries do not duplicate it") do
  p = motion; notice(p)
  p.cast_vote(user_id: 5, choice: "object", at: BASE + 5)
  p.cast_vote(user_id: 5, choice: "object", at: BASE + 6)
  messages = p.snapshot["effects"].select { |e| e["kind"] == "notify_objection_pm" }
  equal(1, messages.length)
  equal([1, 2, 3, 4, 5], messages[0]["recipient_user_ids"])
end
test("secretary recipients must be configured and receive basis-change review requests") do
  [[], [0], [nil], [5, 5]].each { |ids| rejected { motion(secretary_user_ids: ids) } }
  p = motion(secretary_user_ids: [99])
  p.verify_basis(eligible_user_ids: [1, 2, 3, 4], motion_sha256: p.snapshot["motion_sha256"], at: BASE)
  equal([99], p.snapshot["effects"][0]["recipient_user_ids"])
  equal([11], p.snapshot["effects"][0]["recipient_group_ids"])
  equal([], p.snapshot["effects"][0]["direct_recipient_user_ids"])
end
test("changing a vote cannot erase an objection; agenda referral is deduplicated") do
  p = motion; notice(p)
  p.cast_vote(user_id: 5, choice: "object", at: BASE + 5)
  p.cast_vote(user_id: 5, choice: "approve", at: BASE + 6)
  p.cast_vote(user_id: 4, choice: "object", at: BASE + 7)
  equal(1, p.snapshot["effects"].count { |e| e["kind"] == "refer_to_next_meeting" })
  p.finalize_if_due(at: p.snapshot["close_at"])
  equal("deferred", p.phase)
end
test("an independently delivered early objection can be recorded despite the UI gate") do
  p = motion
  rejected { p.cast_vote(user_id: 5, choice: "object", at: BASE) }
  p.record_objection(user_id: 5, at: BASE, source: "signed email received by secretary")
  notice(p)
  equal("voting", p.phase)
  assert(p.snapshot["effects"].none? { |e| e["kind"] == "create_group_pm" })
  p.finalize_if_due(at: p.snapshot["close_at"])
  equal("deferred", p.phase)
end
test("unanimous approval still observes the requested notice period") do
  p = motion; majority(p)
  [4, 5].each { |id| p.cast_vote(user_id: id, choice: "approve", at: BASE + id) }
  equal("notice_pending", p.phase)
  p.notice_given(at: BASE + 6, notice_at: BASE + 6, pm_topic_id: 88, pm_post_id: 101)
  assert(!p.finalize_if_due(at: p.snapshot["close_at"] - 1))
end
test("notice period can extend beyond the original two-month expiry") do
  p = motion; expiry = p.snapshot["initial_close_at"]
  [1, 2, 3].each { |id| p.cast_vote(user_id: id, choice: "approve", at: expiry - 10 + id) }
  p.notice_given(at: expiry - 1, notice_at: expiry - 1, pm_topic_id: 88, pm_post_id: 101)
  assert(p.snapshot["close_at"] > expiry)
  assert(!p.finalize_if_due(at: expiry))
  equal("notice_open", p.phase)
end
test("independent objections also require a receipt strictly before the announced deadline") do
  [-1, 0, 10].each do |offset|
    p = motion; notice(p); deadline = p.snapshot["close_at"]
    equal(offset.negative?, p.record_objection(user_id: 5, at: deadline + offset, source: "secretary"))
    p.finalize_if_due(at: deadline + 20)
    equal(offset.negative? ? "deferred" : "passed", p.phase)
  end
end
test("expiry without majority fails and creates an outcome notification") do
  p = motion
  p.finalize_if_due(at: p.snapshot["close_at"])
  equal("failed", p.phase)
  equal(nil, p.snapshot["effects"][0]["pm_topic_id"])
end
test("ordinary votes at the deadline cannot change the result") do
  p = motion; notice(p)
  assert(!p.cast_vote(user_id: 3, choice: "disapprove", at: p.snapshot["close_at"]))
  equal("notice_open", p.phase)
  p.finalize_if_due(at: p.snapshot["close_at"])
  equal("passed", p.phase)
end
test("electorate or wording changes suspend automatic passage") do
  p = motion; notice(p)
  assert(!p.verify_basis(eligible_user_ids: [1,2,3,4], motion_sha256: p.snapshot["motion_sha256"], at: BASE + 5))
  equal("needs_review", p.phase)
  assert(!p.finalize_if_due(at: BASE + 100 * 86400))
  p = motion
  assert(!p.verify_basis(eligible_user_ids: [1,2,3,4,5], motion_sha256: "changed", at: BASE))
end
test("a higher configured approval threshold is honored") do
  p = motion(minimum_approvals: 4); majority(p)
  equal("voting", p.phase)
  p.cast_vote(user_id: 4, choice: "approve", at: BASE + 4)
  equal("notice_pending", p.phase)
end
test("persisted workflow reload retains deadline, objection and idempotency keys") do
  p = motion; notice(p); p.cast_vote(user_id: 5, choice: "object", at: BASE + 5)
  restored = DiscourseExcomPolls::Workflow.new(p.snapshot, calendar: calendar)
  equal(p.snapshot, restored.snapshot)
  restored.finalize_if_due(at: restored.snapshot["close_at"])
  equal("deferred", restored.phase)
end
test("invalid periods, backwards timestamps and altered calendar are rejected") do
  rejected { motion(notice_business_days: 0) }
  rejected { motion(minimum_approvals: 9) }
  p = motion; majority(p)
  rejected { p.cast_vote(user_id: 4, choice: "approve", at: BASE) }
  rejected { DiscourseExcomPolls::Workflow.new(p.snapshot, calendar: calendar(extra_holidays: ["2026-11-16"])) }
end

test("withdrawn approval is an attributed revocation and failure if majority is not restored") do
  p = motion; notice(p); deadline = p.snapshot["close_at"]
  assert(p.withdraw_vote(user_id: 3, at: BASE + 5))
  equal(2, p.counts["approve"])
  assert(!p.snapshot["votes"].key?("3"))
  equal(deadline, p.snapshot["close_at"])
  revoked = p.snapshot["events"].select { |e| e["kind"] == "consent_revoked" }
  equal(1, revoked.length)
  equal(3, revoked[0]["user_id"])
  equal(BASE + 5, revoked[0]["at"])
  equal("withdrawal", revoked[0]["reason"])
  equal(p.snapshot["motion_sha256"], revoked[0]["motion_sha256"])
  p.finalize_if_due(at: deadline)
  equal("failed", p.phase)
end
test("reapproval after withdrawal preserves the original deadline and can pass") do
  p = motion; notice(p); deadline = p.snapshot["close_at"]
  p.withdraw_vote(user_id: 3, at: BASE + 5)
  p.cast_vote(user_id: 3, choice: "approve", at: BASE + 6)
  equal(deadline, p.snapshot["close_at"])
  equal(1, p.snapshot["effects"].count { |e| e["kind"] == "create_group_pm" })
  p.finalize_if_due(at: deadline)
  equal("passed", p.phase)
  equal(1, p.snapshot["events"].count { |e| e["kind"] == "consent_revoked" })
end
test("repeated withdrawal and withdrawal without a ballot are audit no-ops") do
  p = motion; notice(p)
  p.withdraw_vote(user_id: 3, at: BASE + 5); original = p.snapshot
  assert(p.withdraw_vote(user_id: 3, at: BASE + 6))
  assert(p.withdraw_vote(user_id: 4, at: BASE + 7))
  equal(original, p.snapshot)
end
test("withdrawal at or after the deadline cannot change a final result") do
  p = motion; notice(p); deadline = p.snapshot["close_at"]
  assert(!p.withdraw_vote(user_id: 3, at: deadline))
  equal("notice_open", p.phase)
  p.finalize_if_due(at: deadline)
  equal("passed", p.phase)
  equal(3, p.counts["approve"])
  assert(!p.withdraw_vote(user_id: 3, at: deadline + 1))
  assert(p.snapshot["events"].none? { |e| e["kind"] == "consent_revoked" })
end
test("only eligible members can withdraw and backwards withdrawals do not mutate state") do
  p = motion(secretary_user_ids: [99]); notice(p); original = p.snapshot
  rejected { p.withdraw_vote(user_id: 99, at: BASE + 5) }
  rejected { p.withdraw_vote(user_id: 3, at: BASE) }
  equal(original, p.snapshot)
end
test("changing approval to disapproval, abstention or objection records revocation") do
  %w[disapprove abstain object].each do |choice|
    p = motion; notice(p)
    p.cast_vote(user_id: 3, choice: choice, at: BASE + 5)
    equal(2, p.counts["approve"])
    revoked = p.snapshot["events"].select { |e| e["kind"] == "consent_revoked" }
    equal(1, revoked.length)
    equal("changed_vote", revoked[0]["reason"])
  end
end
test("withdrawing an abstention clears the ballot without inventing a consent revocation") do
  p = motion; notice(p)
  p.cast_vote(user_id: 4, choice: "abstain", at: BASE + 5)
  p.withdraw_vote(user_id: 4, at: BASE + 6)
  equal(0, p.counts["abstain"])
  equal("abstain", p.snapshot["events"].last["previous"])
  assert(p.snapshot["events"].none? { |e| e["kind"] == "consent_revoked" })
end
test("withdrawing or reselecting an objection retains the referral and sends no duplicate PM") do
  p = motion; notice(p)
  p.cast_vote(user_id: 5, choice: "object", at: BASE + 5)
  p.withdraw_vote(user_id: 5, at: BASE + 6)
  equal(0, p.counts["object"])
  assert(p.snapshot["objections"].key?("5"))
  p.cast_vote(user_id: 5, choice: "approve", at: BASE + 7)
  p.cast_vote(user_id: 5, choice: "object", at: BASE + 8)
  equal(1, p.counts["object"])
  equal(3, p.counts["approve"])
  equal(1, p.snapshot["effects"].count { |e| e["kind"] == "notify_objection_pm" })
  equal(1, p.snapshot["effects"].count { |e| e["kind"] == "refer_to_next_meeting" })
  p.finalize_if_due(at: p.snapshot["close_at"])
  equal("deferred", p.phase)
end
test("all motion PMs include both groups and their deduplicated recipient snapshot") do
  p = motion(secretary_user_ids: [5, 99]); notice(p)
  p.cast_vote(user_id: 4, choice: "object", at: BASE + 5)
  p.finalize_if_due(at: p.snapshot["close_at"])
  %w[create_group_pm notify_objection_pm post_outcome].each do |kind|
    message = p.snapshot["effects"].find { |e| e["kind"] == kind }
    equal([10, 11], message["recipient_group_ids"])
    equal([1, 2, 3, 4, 5, 99], message["recipient_user_ids"])
    equal([1, 2, 3, 4, 5], message["direct_recipient_user_ids"])
    equal("discourse_pm_and_generated_email_v1", message["notice_policy"])
  end
end
test("expiry without majority also includes the secretary group in its outcome PM") do
  p = motion(secretary_user_ids: [99])
  p.finalize_if_due(at: p.snapshot["close_at"])
  message = p.snapshot["effects"].find { |e| e["kind"] == "post_outcome" }
  equal([10, 11], message["recipient_group_ids"])
  equal([1, 2, 3, 4, 5, 99], message["recipient_user_ids"])
end
test("both recipient groups must be valid distinct configured IDs") do
  [0, nil, "excom"].each { |id| rejected { motion(excom_group_id: id) } }
  [0, nil, "corporate_secretary", 10].each { |id| rejected { motion(secretary_group_id: id) } }
end
test("a persisted notice post and a valid server timestamp are required before the timer opens") do
  p = motion; majority(p); original = p.snapshot
  rejected { p.notice_given(at: BASE + 4, notice_at: BASE + 4, pm_topic_id: 88, pm_post_id: 0) }
  rejected { p.notice_given(at: BASE + 4, notice_at: BASE + 5, pm_topic_id: 88, pm_post_id: 101) }
  rejected { p.notice_given(at: BASE + 4, notice_at: BASE + 2, pm_topic_id: 88, pm_post_id: 101) }
  equal(original, p.snapshot)
end
test("persisted state retains revocations, notice evidence and group recipients") do
  p = motion; notice(p)
  p.withdraw_vote(user_id: 3, at: BASE + 5)
  restored = DiscourseExcomPolls::Workflow.new(p.snapshot, calendar: calendar)
  equal(p.snapshot, restored.snapshot)
  restored.finalize_if_due(at: restored.snapshot["close_at"])
  equal("failed", restored.phase)
  outcome = restored.snapshot["effects"].find { |e| e["kind"] == "post_outcome" }
  equal([10, 11], outcome["recipient_group_ids"])
end

test("the topic announces window opening only once after the formal PM exists") do
  p = motion; majority(p)
  assert(p.snapshot["effects"].none? { |e| e["kind"] == "post_topic_announcement" })
  p.notice_given(at: BASE + 30, notice_at: BASE + 10, pm_topic_id: 88, pm_post_id: 101)
  p.notice_given(at: BASE + 40, notice_at: BASE + 40, pm_topic_id: 88, pm_post_id: 102)
  posts = p.snapshot["effects"].select { |e| e["kind"] == "post_topic_announcement" }
  equal(1, posts.length)
  equal("notice_opened", posts[0]["announcement"])
  equal(BASE + 10, posts[0]["notice_at"])
  equal(p.snapshot["close_at"], posts[0]["close_at"])
  equal(42, posts[0]["topic_id"])
  equal(1, posts[0]["motion_id"])
end
test("each distinct objection queues a topic announcement with no duplicates on retry") do
  p = motion; notice(p)
  p.cast_vote(user_id: 5, choice: "object", at: BASE + 5)
  p.cast_vote(user_id: 5, choice: "object", at: BASE + 6)
  p.cast_vote(user_id: 4, choice: "object", at: BASE + 7)
  posts = p.snapshot["effects"].select { |e| e["announcement"] == "objection_received" }
  equal(2, posts.length)
  equal(2, posts.map { |e| e["key"] }.uniq.length)
  assert(posts.all? { |e| e["live_meeting_required"] })
end
test("passed, failed and deferred closures each queue one final topic result") do
  %w[passed failed deferred].each do |outcome|
    p = motion; notice(p)
    p.withdraw_vote(user_id: 3, at: BASE + 5) if outcome == "failed"
    p.cast_vote(user_id: 5, choice: "object", at: BASE + 5) if outcome == "deferred"
    p.finalize_if_due(at: p.snapshot["close_at"])
    p.finalize_if_due(at: p.snapshot["close_at"] + 1)
    posts = p.snapshot["effects"].select { |e| e["announcement"] == "motion_closed" }
    equal(1, posts.length)
    equal(outcome, posts[0]["outcome"])
    equal(p.counts, posts[0]["counts"])
    assert(posts[0]["notice_period_started"])
  end
end
test("expiry before a majority announces failure without claiming a notice window occurred") do
  p = motion
  p.finalize_if_due(at: p.snapshot["close_at"])
  posts = p.snapshot["effects"].select { |e| e["kind"] == "post_topic_announcement" }
  equal(1, posts.length)
  equal("failed", posts[0]["outcome"])
  equal(false, posts[0]["notice_period_started"])
end
test("topic announcement payloads exclude private PM links, recipient rosters and objector identity") do
  p = motion; notice(p)
  p.cast_vote(user_id: 5, choice: "object", at: BASE + 5)
  p.finalize_if_due(at: p.snapshot["close_at"])
  p.snapshot["effects"].select { |e| e["kind"] == "post_topic_announcement" }.each do |post|
    %w[pm_topic_id notice_post_id recipient_user_ids recipient_group_ids direct_recipient_user_ids objector_id motion].each do |key|
      assert(!post.key?(key), "Private field #{key} leaked into topic announcement")
    end
  end
end

test("a delayed worker gives no extra time to withdraw, vote or object") do
  [:withdraw, :vote].each do |action|
    p = motion; notice(p)
    cutoff = p.snapshot["close_at"]
    result = action == :withdraw ? p.withdraw_vote(user_id: 1, at: cutoff) :
      p.cast_vote(user_id: 3, choice: "abstain", at: cutoff)
    assert(!result)
    assert(!p.cast_vote(user_id: 1, choice: "object", at: cutoff + 1))
    equal(3, p.counts["approve"])
    equal(0, p.counts["object"])
    p.finalize_if_due(at: cutoff + 2)
    equal("passed", p.phase)
  end
end
test("strict cutoff is exclusive and independent of when the close worker runs") do
  [-1, 0, 1].each do |offset|
    p = motion; notice(p)
    cutoff = p.snapshot["close_at"]
    equal(offset.negative?, p.cast_vote(user_id: 5, choice: "object", at: cutoff + offset))
    p.finalize_if_due(at: cutoff + 100)
    equal(offset.negative? ? "deferred" : "passed", p.phase)
  end
end
test("an untimely objection does not change a ballot, trigger a referral or generate notices") do
  p = motion; notice(p); before = p.snapshot
  assert(!p.cast_vote(user_id: 1, choice: "object", at: before["close_at"]))
  equal(before, p.snapshot)
end
test("failed notice retries continue beyond 24 hours and cancel at the original two-month expiry") do
  p = motion; majority(p)
  cutoff = p.snapshot["initial_close_at"]
  assert(!p.finalize_if_due(at: BASE + 3 + 86400))
  assert(!p.finalize_if_due(at: cutoff - 1))
  equal("notice_pending", p.phase)
  equal(cutoff, p.snapshot["close_at"])
  assert(!p.notice_given(at: cutoff, notice_at: cutoff, pm_topic_id: 88, pm_post_id: 101))
  p.finalize_if_due(at: cutoff)
  equal("cancelled", p.phase)
end
test("a superseded pending majority cannot reuse a stale notice request") do
  p = motion; majority(p)
  p.withdraw_vote(user_id: 1, at: BASE + 4)
  equal("voting", p.phase)
  assert(!p.notice_given(at: BASE + 5, notice_at: BASE + 5, pm_topic_id: 1, pm_post_id: 2))
  p.cast_vote(user_id: 4, choice: "approve", at: BASE + 6)
  equal(2, p.snapshot["notice_generation"])
  equal("notice_pending", p.phase)
end
test("an independent objection while awaiting notice prevents a stale passing PM") do
  p = motion; majority(p)
  p.record_objection(user_id: 4, at: BASE + 4, source: "secretary")
  equal("voting", p.phase)
  assert(!p.notice_given(at: BASE + 5, notice_at: BASE + 5, pm_topic_id: 1, pm_post_id: 2))
  p.finalize_if_due(at: p.snapshot["initial_close_at"])
  equal("deferred", p.phase)
end
test("outcome and topic preserve procedural counts when objection ballot is cleared") do
  p = motion; notice(p)
  p.cast_vote(user_id: 5, choice: "object", at: BASE + 5)
  p.withdraw_vote(user_id: 5, at: BASE + 6)
  p.finalize_if_due(at: p.snapshot["close_at"])
  results = p.snapshot["effects"].select { |e| e["outcome"] }
  equal(2, results.size)
  results.each do |e|
    equal(0, e["counts"]["object"])
    equal(1, e["procedural_objections"])
    assert(e["live_meeting_required"])
    equal("deferred", e["outcome"])
  end
end
test("a secretary cannot cancel a notice before its first failed attempt") do
  p = motion; majority(p)
  assert(!p.failed_notice?)
  assert(!p.cancel_pending(at: BASE + 5, reason: "authorized_cancellation", actor_id: 5))
  equal("notice_pending", p.phase)
end
test("an older exercise keeps its published deadline and disallows a late objection") do
  p = motion; notice(p)
  old_deadline = epoch("2026-12-01T12:00:04Z")
  prior = p.snapshot.merge("clock" => "same_time", "calendar_id" => calendar.legacy_same_time_id,
                           "cutoff" => "finalization", "close_at" => old_deadline)
  restored = DiscourseExcomPolls::Workflow.new(prior, calendar: calendar)
  equal(old_deadline, restored.snapshot["close_at"])
  assert(!restored.cast_vote(user_id: 1, choice: "object", at: old_deadline))
  restored.finalize_if_due(at: old_deadline + 600)
  equal("passed", restored.phase)
end
test("restoring a previous pending exercise replaces its short timeout with the original expiry") do
  p = motion; majority(p)
  prior = p.snapshot.merge("clock" => "same_time", "calendar_id" => calendar.legacy_same_time_id,
                           "notice_timeout" => "24h", "close_at" => BASE + 86_403, "notice_due_at" => BASE + 86_403)
  restored = DiscourseExcomPolls::Workflow.new(prior, calendar: calendar)
  equal(p.snapshot["initial_close_at"], restored.snapshot["close_at"])
  assert(!restored.finalize_if_due(at: BASE + 86_404))
  assert(restored.notice_given(at: BASE + 90_000, notice_at: BASE + 90_000, pm_topic_id: 88, pm_post_id: 101))
  equal(epoch("2026-12-02T00:00:00Z"), restored.snapshot["close_at"])
end
