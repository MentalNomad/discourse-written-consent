// Keep the deadline and the notice history on the clock saved with this motion.
// A missing or unsupported zone must never silently select the browser zone.
export function motionClock(zone) {
  const requested = typeof zone === "string" ? zone.trim() : "";
  const options = { dateStyle: "long", timeStyle: "long" };
  let formatter;
  if (requested) {
    try {
      formatter = new Intl.DateTimeFormat(undefined, {
        ...options,
        timeZone: requested,
      });
    } catch (error) {
      if (!(error instanceof RangeError)) {
        throw error;
      }
    }
  }
  const fallback = !formatter;
  if (fallback) {
    formatter = new Intl.DateTimeFormat(undefined, {
      ...options,
      timeZone: "UTC",
    });
  }
  return {
    zone: fallback ? "UTC" : requested,
    fallback,
    format: (seconds) => formatter.format(seconds * 1000),
  };
}

// Only server-granted actions are offered.
export function availableChoices(motion) {
  const choices = motion.can_vote ? ["approve", "disapprove", "abstain"] : [];
  if (motion.can_object) {
    choices.push("object");
  }
  if (motion.can_vote && motion.my_vote) {
    choices.push("withdraw");
  }
  return choices;
}

// On an isolated HTTP staging host, browsers may omit randomUUID().
function requestId() {
  if (crypto.randomUUID) {
    return crypto.randomUUID();
  }
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  return Array.from(bytes, (byte, index) => {
    const separator = [4, 6, 8, 10].includes(index) ? "-" : "";
    return separator + byte.toString(16).padStart(2, "0");
  }).join("");
}

// Retain this request on an ambiguous response. Retrying the original intent
// uses the same ID, even if another ballot has been cast in the meantime.
export function consentRequest(postId, action, choice) {
  const base = `/written-consent/posts/${postId}`;
  switch (action) {
    case "show":
      return [`${base}.json`, { type: "GET" }];
    case "open":
      return [`${base}/open.json`, { type: "POST" }];
    case "ballot":
    case "cancel": {
      const data = { request_id: requestId() };
      if (action === "ballot") {
        data.choice = choice;
      }
      return [`${base}/${action}.json`, { type: "POST", data }];
    }
    default:
      throw new Error("Unknown written consent command");
  }
}
