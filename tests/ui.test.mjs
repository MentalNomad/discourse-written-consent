import assert from "node:assert/strict";
import test from "node:test";
import {
  availableChoices,
  consentRequest,
  motionClock,
} from "../assets/javascripts/discourse/lib/written-consent.js";

const before = Date.parse("2028-03-26T00:30:00Z") / 1000;
const after = before + 3600;

test("the saved zone applies to both sides of a daylight-saving transition", () => {
  const clock = motionClock("Europe/Paris");
  assert.equal(clock.zone, "Europe/Paris");
  assert.equal(clock.fallback, false);
  for (const seconds of [before, after]) {
    const expected = new Date(seconds * 1000).toLocaleString(undefined, {
      dateStyle: "long",
      timeStyle: "long",
      timeZone: "Europe/Paris",
    });
    assert.equal(clock.format(seconds), expected);
    assert.notEqual(clock.format(seconds), motionClock("UTC").format(seconds));
  }
});

test("explicit UTC is supported and a missing or unknown zone visibly falls back to UTC", () => {
  const utc = motionClock("UTC");
  assert.equal(utc.fallback, false);
  for (const zone of [undefined, null, "", "  ", "Unknown/Local"]) {
    const fallback = motionClock(zone);
    assert.equal(fallback.zone, "UTC");
    assert.equal(fallback.fallback, true);
    assert.equal(fallback.format(before), utc.format(before));
  }
});

test("a second motion cannot change an earlier motion's displayed times", () => {
  const first = motionClock("Asia/Kathmandu");
  const original = first.format(before);
  assert.notEqual(original, motionClock("Europe/Paris").format(before));
  assert.equal(first.format(before), original);
});

test("read-only and closed responses offer no ballot actions", () => {
  assert.deepEqual(availableChoices({ can_vote: false, can_object: false, my_vote: "approve" }), []);
  assert.deepEqual(availableChoices({ can_vote: true, can_object: false }), [
    "approve", "disapprove", "abstain",
  ]);
  assert.deepEqual(availableChoices({ can_vote: true, can_object: true, my_vote: "approve" }), [
    "approve", "disapprove", "abstain", "object", "withdraw",
  ]);
});

test("site-controlled group, organization and clock settings cannot be supplied by opening or voting", () => {
  assert.deepEqual(consentRequest(42, "open"), [
    "/written-consent/posts/42/open.json", { type: "POST" },
  ]);
  const [, ballot] = consentRequest(42, "ballot", "withdraw");
  assert.deepEqual(Object.keys(ballot.data).sort(), ["choice", "request_id"]);
  assert.equal(ballot.data.choice, "withdraw");
  const [, cancel] = consentRequest(42, "cancel");
  assert.deepEqual(Object.keys(cancel.data), ["request_id"]);
  assert.notEqual(cancel.data.request_id, ballot.data.request_id);
});
