# Discourse Written-Consent Prototype

A Ruby model for board motions, vote revocation, business-day deadlines, notice, objections, and auditable results. This is a standalone prototype, not an installable plugin. It returns proposed effects; it does not send email, access a forum, or create posts. No organization data or upstream source excerpts are included.

## Run the tests

Use Node.js 22 or later.

```sh
npm ci --ignore-scripts
npm test
```

The test runner uses a pinned Ruby WebAssembly runtime. See `lib/discourse_excom_polls` for the calendar and workflow, `config` for sample plugin settings, and `tests` for standalone checks. Production use would require Discourse persistence, authorization, job scheduling, and review of the applicable governance rules.
