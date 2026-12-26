# frozen_string_literal: true

# Run only in an isolated Discourse test database with fabricated accounts.
describe DiscourseExcomPolls::MotionsController do
  fab!(:board) { Fabricate(:group) }
  fab!(:secretaries) { Fabricate(:group) }
  fab!(:members) { 7.times.map { |i| Fabricate(:user, username: "excom_test_board#{i}") } }
  fab!(:secretary) { Fabricate(:user, username: "excom_test_sec") }
  fab!(:outsider) { Fabricate(:user, username: "excom_test_guest") }
  fab!(:category)
  fab!(:source) { Fabricate(:post, topic: Fabricate(:topic, category: category), user: members.first) }

  around do |example|
    old = ENV["DISCOURSE_EXCOM_SYNTHETIC"]
    ENV["DISCOURSE_EXCOM_SYNTHETIC"] = "1"
    example.run
  ensure
    ENV["DISCOURSE_EXCOM_SYNTHETIC"] = old
  end

  before do
    enable_current_plugin
    members.each { |user| board.add(user) }
    secretaries.add(secretary)
    SiteSetting.discourse_excom_polls_enabled = true
    SiteSetting.discourse_excom_polls_board_size = members.size
    SiteSetting.discourse_excom_polls_minimum_approvals = 5
    SiteSetting.discourse_excom_polls_synthetic_category_id = category.id
    SiteSetting.discourse_excom_polls_board_group = board.id.to_s
    SiteSetting.discourse_excom_polls_secretary_group = secretaries.id.to_s
  end

  def base
    "/written-consent/posts/#{source.id}"
  end

  def ballot(member, choice)
    sign_in(member)
    post "#{base}/ballot.json", params: { choice: choice, request_id: SecureRandom.uuid }
  end

  it "checks the same groups for the post control and request actions" do
    sign_in(outsider)
    expect(PostSerializer.new(source, scope: Guardian.new(outsider)).excom_staging_available).to eq(false)
    post "#{base}/open.json"
    expect(response.status).to eq(404)
    sign_in(members.first)
    post "#{base}/open.json"
    expect(response.status).to eq(200)
    ballot(secretary, "approve")
    expect(response.status).to eq(404)
    expect(DiscourseExcomPolls::Receipt.count).to eq(0)
  end

  it "uses the local ledger without creating Discourse posts and retains procedural objections" do
    sign_in(members.first)
    expect do
      post "#{base}/open.json"
      members.first(5).each { |voter| ballot(voter, "approve") }
      expect(response.parsed_body.dig("motion", "phase")).to eq("notice_open")
      ballot(members.last, "object")
      ballot(members.last, "withdraw")
    end.not_to change { Post.count }
    result = response.parsed_body.fetch("motion")
    expect(result.fetch("procedural_objections")).to eq(1)
    expect(result.dig("counts", "object")).to eq(0)
    expect(result.fetch("notices").size).to eq(4)
    expect(response.body).not_to include("delivery_key", "recipient_user_ids", "objector_id")
  end

  it "ignores a changed source post and suspends automatic passage" do
    sign_in(members.first)
    post "#{base}/open.json"
    source.update_columns(raw: "Edited synthetic motion after ballots opened.")
    DiscourseExcomPolls::Service.new.process(source.id)
    get "#{base}.json"
    expect(response.parsed_body.dig("motion", "phase")).to eq("needs_review")
  end
end
