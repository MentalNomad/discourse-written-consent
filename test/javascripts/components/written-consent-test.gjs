import { click, render, settled } from "@ember/test-helpers";
import { module, test } from "qunit";
import { setupRenderingTest } from "discourse/tests/helpers/component-test";
import pretender, { response } from "discourse/tests/helpers/create-pretender";
import ConsentButton from "discourse/plugins/discourse-excom-polls/discourse/components/written-consent-button";
import ConsentModal from "discourse/plugins/discourse-excom-polls/discourse/components/written-consent-modal";

const model = { postId: 42 };
const closeModal = () => {};
const base = "/written-consent/posts/42";

function requestData(request) {
  return request.requestBody.startsWith("{")
    ? JSON.parse(request.requestBody)
    : Object.fromEntries(new URLSearchParams(request.requestBody));
}

function poll(overrides = {}) {
  return {
    can_open: false,
    motion: {
      phase: "notice_open",
      close_at: 1796140800,
      time_zone: "UTC",
      organization_label: "",
      required_approvals: 5,
      counts: { approve: 5, disapprove: 0, abstain: 0, object: 0 },
      procedural_objections: 0,
      live_meeting_required: false,
      can_vote: true,
      can_object: true,
      my_vote: "approve",
      can_cancel: false,
      notices: [],
      ...overrides,
    },
  };
}

module("Written consent | synthetic member controls", function (hooks) {
  setupRenderingTest(hooks);

  test("the menu requires an affirmative server permission", function (assert) {
    assert.false(ConsentButton.shouldRender({ post: {} }));
    assert.false(
      ConsentButton.shouldRender({ post: { excom_staging_available: false } })
    );
    assert.true(
      ConsentButton.shouldRender({ post: { excom_staging_available: true } })
    );
  });

  test("uses the saved zone for both deadlines and notices and escapes the organization label", async function (assert) {
    const timeZone = "Europe/Paris";
    const motion = poll({
      time_zone: timeZone,
      organization_label: "<em>Example society</em>",
      notices: [
        { audience: "pm", body: "Voting opened", created_at: 1795000000 },
      ],
    });
    pretender.get(`${base}.json`, () => response(motion));
    await render(
      <template><ConsentModal @model={{model}} @closeModal={{closeModal}} /></template>
    );
    await settled();
    const local = (seconds) =>
      new Date(seconds * 1000).toLocaleString(undefined, {
        timeZone,
        dateStyle: "long",
        timeStyle: "long",
      });
    assert.dom(".written-consent-zone").includesText(timeZone);
    assert.dom(".written-consent-zone-fallback").doesNotExist();
    assert.dom(".written-consent-organization").hasText("<em>Example society</em>");
    assert.dom(".written-consent-organization em").doesNotExist();
    assert.dom(".written-consent-deadline").includesText(local(motion.motion.close_at));
    assert.dom(".written-consent-notices time").hasText(local(1795000000));
  });

  test("an unsupported zone displays UTC explicitly without an empty organization heading", async function (assert) {
    pretender.get(`${base}.json`, () =>
      response(poll({ time_zone: "Unknown/Local", organization_label: " " }))
    );
    await render(
      <template><ConsentModal @model={{model}} @closeModal={{closeModal}} /></template>
    );
    await settled();
    assert.dom(".written-consent-organization").doesNotExist();
    assert.dom(".written-consent-zone-fallback").includesText("UTC");
    assert.dom(".written-consent-zone").doesNotExist();
    assert.dom(".written-consent-deadline").exists();
    assert.dom(".written-consent-choice").exists();
  });

  test("the server controls withdrawal and objection availability", async function (assert) {
    pretender.get(`${base}.json`, () =>
      response(poll({ phase: "voting", can_object: false }))
    );
    pretender.post(`${base}/ballot.json`, (request) => {
      const data = requestData(request);
      assert.strictEqual(data.choice, "withdraw");
      assert.ok(data.request_id);
      return response(poll({ my_vote: null }));
    });

    await render(
      <template><ConsentModal @model={{model}} @closeModal={{closeModal}} /></template>
    );
    await settled();
    assert.dom('[data-choice="object"]').doesNotExist();
    await click('[data-choice="withdraw"]');
    assert.dom('[data-choice="withdraw"]').doesNotExist();
    assert.dom('[data-choice="object"]').exists();
  });

  test("an ambiguous response retries the original ballot exactly once", async function (assert) {
    const requests = [];
    pretender.get(`${base}.json`, () => response(poll()));
    pretender.post(`${base}/ballot.json`, (request) => {
      requests.push(requestData(request));
      if (requests.length === 1) {
        return [503, { "Content-Type": "application/json" }, "{}"];
      }
      return response(poll({ my_vote: "abstain" }));
    });
    await render(
      <template><ConsentModal @model={{model}} @closeModal={{closeModal}} /></template>
    );
    await settled();
    await click('[data-choice="abstain"]');
    assert.dom(".written-consent-choice").doesNotExist();
    await click(".written-consent-retry");
    assert.strictEqual(requests.length, 2);
    assert.strictEqual(requests[0].choice, "abstain");
    assert.ok(requests[0].request_id);
    assert.deepEqual(requests[0], requests[1]);
    assert.dom('[data-choice="abstain"]').isDisabled();
  });

  test("retained objections remain visible after withdrawal, with escaped notices in time order", async function (assert) {
    pretender.get(`${base}.json`, () =>
      response(
        poll({
          phase: "deferred",
          can_vote: false,
          can_object: false,
          my_vote: null,
          procedural_objections: 1,
          live_meeting_required: true,
          notices: [
            { audience: "pm", body: "Meeting required", created_at: 200 },
            { audience: "topic", body: "<em>Notice opened</em>", created_at: 100 },
          ],
        })
      )
    );
    await render(
      <template><ConsentModal @model={{model}} @closeModal={{closeModal}} /></template>
    );
    await settled();
    assert.dom(".written-consent-choice").doesNotExist();
    assert.dom(".written-consent-ballots").includesText("0 object");
    assert.dom(".written-consent-objections").includesText("1");
    assert.dom(".written-consent-notices li").exists({ count: 2 });
    assert.dom(".written-consent-notices li:first-child p").hasText("<em>Notice opened</em>");
    assert.dom(".written-consent-notices em").doesNotExist();
    assert.dom(".written-consent-notices li:last-child p").hasText("Meeting required");
  });
});
