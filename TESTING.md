# Written Consent test coverage

**Discourse integration remains untested.** These checks use synthetic fixtures. They do not establish message delivery, valid corporate action or compliance with any specific rules.

| Exercised path | Result | Coverage |
| --- | --- | --- |
| Standalone Ruby workflow | 64 passed | Thresholds across roster sizes, calendar presets, custom closures, configurable durations, majority loss, withdrawal, procedural objections, strict deadlines, retries and restoration of earlier snapshots |
| JavaScript helpers | 5 passed | Saved motion time zone, daylight saving, explicit UTC fallback, available actions and request fields |
| ActiveRecord 8.0.4 and PostgreSQL 16.11 | 11 passed | Concurrent opens and submissions, duplicate handling, reconnect, rollback, migration reversal, failed writes and the database clock after lock waits |
| Rails 8.0.4 mounted HTTP routes and PostgreSQL | 34 passed | Plugin registration callback, route mount, controller, service, job and local ledger. Includes distinct site configurations, invalid settings, ignored request overrides, policy changes before and after notice, legacy motions, authorization, privacy, cutoff races, failed delivery and suppression of stale announcements |

## Running the checks

- `npm test` runs the Ruby workflow in CRuby 3.4 WebAssembly and the JavaScript helpers in Node. The generated Ruby result file stays in the ignored `test-results/` directory.
- `bash scripts/storage/run.sh` runs the database checks. Add `--integration` to exercise the mounted HTTP routes as well. The runner generates a temporary database password, mounts source read-only, exposes no host ports and removes its temporary containers and network on exit.

The HTTP suite uses in-process Rack requests with synthetic authentication, posts, site settings, groups, Guardian decisions and a controlled clock. It invokes the scheduled job directly. The separate database checks use PostgreSQL time and real locks.

## Remaining verification

Three native Discourse request examples in `spec/requests/written_consent_spec.rb` and six Ember tests in `test/javascripts/components/written-consent-test.gjs` still need an isolated Discourse host. Confirm plugin loading, site settings, actual group and Guardian behavior, CSRF, asset compilation, menu and modal rendering, and automatic job registration there.

This draft only records simulated notices. There is no sender for PMs, email or topic replies and no agenda integration. A future sender would need to verify recipients, preserve the notice creation timestamp and handle skipped or failed email. Independently delivered objections and review resolution still need an administrative workflow.
